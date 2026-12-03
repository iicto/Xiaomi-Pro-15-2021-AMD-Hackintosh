/*
 * 小米笔记本 Pro 15 锐龙版 (R7 5800H) 智能自适应温控与能效调度引擎 v2
 *
 * 相比 v1 的核心工程升级：
 * 1. 静态链接 libryzenadj + DirectHW 直连后端，消除反复 posix_spawn 子进程与 dyld 开销；
 * 2. 取消每 2 秒盲写 SSD 的 live-telemetry 磁盘 I/O，改为仅在档位变化或收到 SIGUSR1 时刷盘；
 * 3. 引入“全核平均 + 单核峰值 (max_core_cpu)”双维评估与 Race-to-Idle 突发激励，兼顾单核秒响应与低载极致静音；
 * 4. 按档位下发 --apu-skin-temp (STT) 与 --apu-slow-limit，消除小米 EC 36°C 表面墙对高负载的隐形锁频；
 * 5. 支持 --test-probe 只读校验 DirectHW 与 PM Table 物理直读准确性；
 * 6. 完全兼容既有手动固定档位模式与 SIGHUP 重载。
 */

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <mach/processor_info.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "ryzenadj.h"

extern char **environ;

#define POLL_INTERVAL_SEC        2
#define EC_REFRESH_INTERVAL_SEC  60
#define WAKE_JUMP_THRESHOLD_SEC  10
#define MAX_LOG_BYTES            (512 * 1024)
#define MAX_TRACKED_CORES        64

#define RYZENADJ_BIN      "/usr/local/bin/ryzenadj-macos"
#define STATE_DIR         "/usr/local/var/ryzenadj"
#define MODE_FILE         STATE_DIR "/governor-mode"
#define PROFILE_FILE      STATE_DIR "/active-profile"
#define ARGS_FILE         STATE_DIR "/active-args"
#define LOAD_FILE         STATE_DIR "/live-telemetry"
#define LOG_FILE          "/var/log/ryzenadj_autoscale.log"

typedef enum {
    TIER_IDLE   = 0,
    TIER_MEDIUM = 1,
    TIER_HIGH   = 2,
    TIER_TURBO  = 3
} PowerTier;

typedef struct {
    const char *name;
    bool max_perf;
    int  tctl_temp;
    int  apu_skin_temp;
    int  stapm_mw;
    int  fast_mw;
    int  slow_mw;
    int  apu_slow_mw;
    int  vrm_ma;
    int  vrmmax_ma;
} TierProfile;

typedef struct {
    double avg_cpu;
    double max_core_cpu;
    bool   valid;
} CpuSample;

// 针对小米 Pro 15 (R7 5800H Cezanne) 精调的四级插电 / 电池矩阵（含分级 STT 表面温度墙）
// 插电状态下默认开启 max_perf 释放 SMU 快速升频响应（避免 --power-saving 拖慢 3.5K WindowServer/iGPU 帧率），温度与功耗仍由 56°C/65°C 墙严格控制
static const TierProfile kAcProfiles[4] = {
    {"auto-ac-idle",   true,  56, 37, 12000, 16000, 12000, 12000, 30000, 55000},
    {"auto-ac-medium", true,  65, 41, 20000, 26000, 20000, 20000, 40000, 68000},
    {"auto-ac-high",   true,  76, 45, 26000, 32000, 25000, 25000, 46000, 75000},
    {"auto-ac-turbo",  true,  85, 49, 32000, 40000, 32000, 30000, 52000, 82000},
};

static const TierProfile kBattProfiles[4] = {
    {"auto-batt-idle",   false, 52, 36, 10000, 13000, 10000, 10000, 28000, 45000},
    {"auto-batt-medium", false, 58, 40, 14000, 18000, 14000, 14000, 32000, 55000},
    {"auto-batt-high",   false, 66, 43, 20000, 24000, 18000, 18000, 38000, 65000},
    // 电池模式下最高锁定 66°C High 兼顾性能与电池寿命
    {"auto-batt-high",   false, 66, 43, 20000, 24000, 18000, 18000, 38000, 65000},
};

static volatile sig_atomic_t g_running = 1;
static volatile sig_atomic_t g_reload = 0;
static volatile sig_atomic_t g_dump_telemetry = 0;

static void handle_sigterm(int sig) {
    (void)sig;
    g_running = 0;
}

static void handle_sighup(int sig) {
    (void)sig;
    g_reload = 1;
}

static void handle_sigusr1(int sig) {
    (void)sig;
    g_dump_telemetry = 1;
}

static void ensure_parent_dir(const char *path) {
    char buf[512];
    snprintf(buf, sizeof(buf), "%s", path);
    for (char *p = buf + 1; *p; ++p) {
        if (*p == '/') {
            *p = '\0';
            mkdir(buf, 0755);
            *p = '/';
        }
    }
}

static void write_text_file(const char *path, const char *content) {
    ensure_parent_dir(path);
    char tmp[560];
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    FILE *fp = fopen(tmp, "w");
    if (!fp) {
        return;
    }
    fputs(content, fp);
    fclose(fp);
    chmod(tmp, 0666);
    chown(tmp, 501, 20);
    rename(tmp, path);
}

static bool read_text_file(const char *path, char *out, size_t cap) {
    FILE *fp = fopen(path, "r");
    if (!fp) {
        return false;
    }
    size_t n = fread(out, 1, cap - 1, fp);
    fclose(fp);
    out[n] = '\0';
    while (n > 0 && (out[n - 1] == '\n' || out[n - 1] == '\r' || out[n - 1] == ' ')) {
        out[--n] = '\0';
    }
    return true;
}

static void log_msg(const char *fmt, ...) {
    ensure_parent_dir(LOG_FILE);
    struct stat st;
    if (stat(LOG_FILE, &st) == 0 && st.st_size > MAX_LOG_BYTES) {
        char old_path[560];
        snprintf(old_path, sizeof(old_path), "%s.old", LOG_FILE);
        rename(LOG_FILE, old_path);
    }

    time_t now = time(NULL);
    struct tm tm_now;
    localtime_r(&now, &tm_now);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tm_now);

    FILE *fp = fopen(LOG_FILE, "a");
    if (!fp) {
        return;
    }
    fprintf(fp, "[%s] ", ts);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(fp, fmt, ap);
    va_end(ap);
    fputc('\n', fp);
    fclose(fp);
}

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

// 采样全部逻辑核平均负载及最高单核负载（识别 Race-to-Idle 单核突发场景）
static CpuSample sample_cpu_metrics(void) {
    static bool initialized = false;
    static natural_t tracked_cores = 0;
    static uint64_t prev_used[MAX_TRACKED_CORES] = {0};
    static uint64_t prev_total[MAX_TRACKED_CORES] = {0};

    CpuSample result = {0.0, 0.0, false};
    natural_t num_cpus = 0;
    processor_info_array_t cpu_info = NULL;
    mach_msg_type_number_t num_cpu_info = 0;

    kern_return_t kr = host_processor_info(mach_host_self(),
                                           PROCESSOR_CPU_LOAD_INFO,
                                           &num_cpus,
                                           &cpu_info,
                                           &num_cpu_info);
    if (kr != KERN_SUCCESS || !cpu_info || num_cpus == 0) {
        return result;
    }

    natural_t count = num_cpus < MAX_TRACKED_CORES ? num_cpus : MAX_TRACKED_CORES;
    uint64_t sum_d_used = 0;
    uint64_t sum_d_total = 0;
    double max_core = 0.0;

    for (natural_t i = 0; i < count; ++i) {
        integer_t *ticks = ((integer_t *)cpu_info) + i * CPU_STATE_MAX;
        uint64_t u  = (uint64_t)ticks[CPU_STATE_USER] + (uint64_t)ticks[CPU_STATE_NICE];
        uint64_t s  = (uint64_t)ticks[CPU_STATE_SYSTEM];
        uint64_t id = (uint64_t)ticks[CPU_STATE_IDLE];
        uint64_t used  = u + s;
        uint64_t total = used + id;

        if (initialized && i < tracked_cores) {
            uint64_t du = used - prev_used[i];
            uint64_t dt = total - prev_total[i];
            sum_d_used += du;
            sum_d_total += dt;
            if (dt > 0) {
                double pct = (double)du * 100.0 / (double)dt;
                if (pct > max_core) {
                    max_core = pct;
                }
            }
        }
        prev_used[i] = used;
        prev_total[i] = total;
    }

    vm_deallocate(mach_task_self(), (vm_address_t)cpu_info, num_cpu_info * sizeof(integer_t));

    if (!initialized || tracked_cores != count) {
        tracked_cores = count;
        initialized = true;
        return result;
    }

    result.avg_cpu = (sum_d_total > 0) ? ((double)sum_d_used * 100.0 / (double)sum_d_total) : 0.0;
    result.max_core_cpu = max_core;
    result.valid = true;
    return result;
}

static bool is_on_ac_power(void) {
    bool on_ac = true;
    CFTypeRef blob = IOPSCopyPowerSourcesInfo();
    if (blob) {
        CFStringRef src_type = IOPSGetProvidingPowerSourceType(blob);
        if (src_type) {
            on_ac = CFEqual(src_type, CFSTR(kIOPSACPowerValue));
        }
        CFRelease(blob);
    }
    return on_ac;
}

static ryzen_access ensure_ryzen_handle(ryzen_access ry, bool force_reinit) {
    if (force_reinit && ry != NULL) {
        cleanup_ryzenadj(ry);
        ry = NULL;
    }
    if (ry == NULL) {
        ry = init_ryzenadj();
    }
    return ry;
}

static void record_profile_state(const TierProfile *p) {
    char profile_buf[64];
    snprintf(profile_buf, sizeof(profile_buf), "%s\n", p->name);
    write_text_file(PROFILE_FILE, profile_buf);

    char args_buf[320];
    snprintf(args_buf, sizeof(args_buf),
             "%s --tctl-temp=%d --apu-skin-temp=%d --stapm-limit=%d --fast-limit=%d --slow-limit=%d --apu-slow-limit=%d --vrm-current=%d --vrmmax-current=%d\n",
             p->max_perf ? "--max-performance" : "--power-saving",
             p->tctl_temp, p->apu_skin_temp,
             p->stapm_mw, p->fast_mw, p->slow_mw, p->apu_slow_mw,
             p->vrm_ma, p->vrmmax_ma);
    write_text_file(ARGS_FILE, args_buf);
}

static bool apply_tier_direct(ryzen_access *ry_slot, const TierProfile *p, bool write_state) {
    ryzen_access ry = ensure_ryzen_handle(*ry_slot, false);
    if (!ry) {
        return false;
    }

    int err = 0;
    err |= (p->max_perf ? set_max_performance(ry) : set_power_saving(ry));
    err |= set_tctl_temp(ry, (uint32_t)p->tctl_temp);
    err |= set_apu_skin_temp_limit(ry, (uint32_t)p->apu_skin_temp);
    err |= set_stapm_limit(ry, (uint32_t)p->stapm_mw);
    err |= set_fast_limit(ry, (uint32_t)p->fast_mw);
    err |= set_slow_limit(ry, (uint32_t)p->slow_mw);
    err |= set_apu_slow_limit(ry, (uint32_t)p->apu_slow_mw);
    err |= set_vrm_current(ry, (uint32_t)p->vrm_ma);
    err |= set_vrmmax_current(ry, (uint32_t)p->vrmmax_ma);

    if (err != 0) {
        // 若遇到休眠后 DirectHW 连接陈旧，重建句柄并重试一次
        ry = ensure_ryzen_handle(ry, true);
        if (!ry) {
            *ry_slot = NULL;
            return false;
        }
        err = 0;
        err |= (p->max_perf ? set_max_performance(ry) : set_power_saving(ry));
        err |= set_tctl_temp(ry, (uint32_t)p->tctl_temp);
        err |= set_apu_skin_temp_limit(ry, (uint32_t)p->apu_skin_temp);
        err |= set_stapm_limit(ry, (uint32_t)p->stapm_mw);
        err |= set_fast_limit(ry, (uint32_t)p->fast_mw);
        err |= set_slow_limit(ry, (uint32_t)p->slow_mw);
        err |= set_apu_slow_limit(ry, (uint32_t)p->apu_slow_mw);
        err |= set_vrm_current(ry, (uint32_t)p->vrm_ma);
        err |= set_vrmmax_current(ry, (uint32_t)p->vrmmax_ma);
    }

    *ry_slot = ry;
    if (err == 0 && write_state) {
        record_profile_state(p);
    }
    return err == 0;
}

static bool reapply_manual_args(const char *raw_args) {
    if (access(RYZENADJ_BIN, X_OK) != 0) {
        return false;
    }
    char buf[512];
    snprintf(buf, sizeof(buf), "%s", raw_args);

    char *argv[32];
    int argc = 0;
    argv[argc++] = (char *)RYZENADJ_BIN;

    char *saveptr = NULL;
    for (char *tok = strtok_r(buf, " \t\r\n", &saveptr);
         tok && argc < 31;
         tok = strtok_r(NULL, " \t\r\n", &saveptr)) {
        argv[argc++] = tok;
    }
    argv[argc] = NULL;
    if (argc <= 1) {
        return false;
    }

    pid_t pid = -1;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    int rc = posix_spawn(&pid, RYZENADJ_BIN, &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) {
        return false;
    }

    int status = 0;
    if (waitpid(pid, &status, 0) < 0) {
        return false;
    }
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

static bool is_auto_mode_enabled(void) {
    char mode[64] = {0};
    if (!read_text_file(MODE_FILE, mode, sizeof(mode))) {
        write_text_file(MODE_FILE, "auto\n");
        return true;
    }
    return strcmp(mode, "auto") == 0;
}

static void dump_telemetry_now(bool cur_auto, bool cur_ac, double raw_cpu, double ema_cpu,
                               double max_core, PowerTier current_tier) {
    char telemetry[256];
    snprintf(telemetry, sizeof(telemetry),
             "mode=%s power=%s cpu_raw=%.1f%% cpu_ema=%.1f%% max_core=%.1f%% tier=%d ts=%lld\n",
             cur_auto ? "auto" : "manual",
             cur_ac ? "AC" : "Battery",
             raw_cpu, ema_cpu, max_core, (int)current_tier, (long long)monotonic_ms());
    write_text_file(LOAD_FILE, telemetry);
}

// 计算目标档位：结合平均占用 + 单核突发 + 宽防抖窗口抑制 Idle<->Medium 横跳
static PowerTier evaluate_next_tier(PowerTier current, double ema_cpu, double max_core,
                                      bool on_ac, int *up_streak, int *down_streak) {
    PowerTier target = current;
    const bool single_core_burst = (max_core >= 82.0);

    switch (current) {
        case TIER_IDLE:
            *down_streak = 0;
            if (on_ac && ema_cpu >= 80.0) {
                if (++(*up_streak) >= 2) { target = TIER_TURBO; *up_streak = 0; }
            } else if (ema_cpu >= 52.0) {
                if (++(*up_streak) >= 2) { target = TIER_HIGH; *up_streak = 0; }
            } else if (ema_cpu >= 25.0 || single_core_burst) {
                if (++(*up_streak) >= 2) { target = TIER_MEDIUM; *up_streak = 0; }
            } else {
                *up_streak = 0;
            }
            break;

        case TIER_MEDIUM:
            if (on_ac && ema_cpu >= 80.0) {
                *down_streak = 0;
                if (++(*up_streak) >= 2) { target = TIER_TURBO; *up_streak = 0; }
            } else if (ema_cpu >= 52.0) {
                *down_streak = 0;
                if (++(*up_streak) >= 2) { target = TIER_HIGH; *up_streak = 0; }
            } else if (ema_cpu < 12.0 && max_core < 45.0) {
                *up_streak = 0;
                if (++(*down_streak) >= 8) { target = TIER_IDLE; *down_streak = 0; }
            } else {
                *up_streak = 0;
                *down_streak = 0;
            }
            break;

        case TIER_HIGH:
            if (on_ac && ema_cpu >= 80.0) {
                *down_streak = 0;
                if (++(*up_streak) >= 3) { target = TIER_TURBO; *up_streak = 0; }
            } else if (ema_cpu < 38.0 && max_core < 75.0) {
                *up_streak = 0;
                if (++(*down_streak) >= 7) { target = TIER_MEDIUM; *down_streak = 0; }
            } else {
                *up_streak = 0;
                *down_streak = 0;
            }
            break;

        case TIER_TURBO:
            *up_streak = 0;
            if (!on_ac) {
                target = TIER_HIGH;
                *down_streak = 0;
            } else if (ema_cpu < 64.0) {
                if (++(*down_streak) >= 8) { target = TIER_HIGH; *down_streak = 0; }
            } else {
                *down_streak = 0;
            }
            break;
    }
    return target;
}

static int run_readonly_probe(void) {
    ryzen_access ry = init_ryzenadj();
    if (!ry) {
        fprintf(stderr, "probe failed: init_ryzenadj returned NULL\n");
        return 1;
    }
    enum ryzen_family fam = get_cpu_family(ry);
    int bios_ver = get_bios_if_ver(ry);
    int tbl_err = refresh_table(ry);
    printf("family=%d bios_if_ver=0x%x refresh_table=%d\n", (int)fam, bios_ver, tbl_err);
    if (tbl_err == 0) {
        printf("tctl=%.1f/%.0fC stt_apu=%.1f/%.0fC socket=%.1fW stapm=%.0fW fast=%.0fW slow=%.0fW\n",
               get_tctl_temp_value(ry), get_tctl_temp(ry),
               get_apu_skin_temp_value(ry), get_apu_skin_temp_limit(ry),
               get_socket_power(ry),
               get_stapm_limit(ry), get_fast_limit(ry), get_slow_limit(ry));
    }
    cleanup_ryzenadj(ry);
    return tbl_err == 0 ? 0 : 2;
}

static void install_signal_handler(int sig, void (*handler)(int)) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handler;
    sigemptyset(&sa.sa_mask);
    // 明确不设置 SA_RESTART，使 SIGUSR1 可毫秒级唤醒 sleep 刷出瞬时遥测
    sa.sa_flags = 0;
    sigaction(sig, &sa, NULL);
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--test-probe") == 0) {
        return run_readonly_probe();
    }

    install_signal_handler(SIGTERM, handle_sigterm);
    install_signal_handler(SIGINT, handle_sigterm);
    install_signal_handler(SIGHUP, handle_sighup);
    install_signal_handler(SIGUSR1, handle_sigusr1);

    sample_cpu_metrics(); // 预热基线 tick

    ryzen_access ry = NULL;
    bool last_auto = is_auto_mode_enabled();
    bool last_ac = is_on_ac_power();
    PowerTier current_tier = TIER_IDLE;
    double raw_cpu = 0.0;
    double max_core = 0.0;
    double ema_cpu = 0.0;
    int up_streak = 0;
    int down_streak = 0;
    bool need_force_apply = true;
    bool need_telemetry_write = true;

    time_t last_wall = time(NULL);
    time_t last_refresh_wall = last_wall;

    log_msg("🚀 小米 Pro 15 智能温控引擎 v2 已启动 (DirectHW直连 | 零轮询写盘 | 单核Race-to-Idle | 采样%ds | 模式=%s)",
            POLL_INTERVAL_SEC, last_auto ? "auto" : "manual");

    while (g_running) {
        sleep(POLL_INTERVAL_SEC);
        if (!g_running) {
            break;
        }

        time_t now_wall = time(NULL);
        long wall_delta = (long)(now_wall - last_wall);
        last_wall = now_wall;

        bool wake_detected = (wall_delta > POLL_INTERVAL_SEC + WAKE_JUMP_THRESHOLD_SEC);
        if (wake_detected) {
            log_msg("🌙 -> ☀️ 检测到系统休眠唤醒 (间隔 %ld 秒)，重置 DirectHW 句柄并恢复 SMU 参数", wall_delta);
            ry = ensure_ryzen_handle(ry, true);
            need_force_apply = true;
            need_telemetry_write = true;
        }

        if (g_reload) {
            g_reload = 0;
            need_force_apply = true;
            need_telemetry_write = true;
        }

        CpuSample sample = sample_cpu_metrics();
        if (sample.valid) {
            raw_cpu = sample.avg_cpu;
            max_core = sample.max_core_cpu;
            ema_cpu = 0.5 * raw_cpu + 0.5 * ema_cpu;
        }

        bool cur_auto = is_auto_mode_enabled();
        bool cur_ac = is_on_ac_power();

        if (cur_auto != last_auto) {
            log_msg("🔄 温控托管模式切换: %s -> %s", last_auto ? "auto" : "manual", cur_auto ? "auto" : "manual");
            last_auto = cur_auto;
            up_streak = down_streak = 0;
            need_telemetry_write = true;
            if (cur_auto) {
                need_force_apply = true;
            }
        }

        bool ec_refresh_due = ((long)(now_wall - last_refresh_wall) >= EC_REFRESH_INTERVAL_SEC);

        if (cur_auto) {
            if (cur_ac != last_ac) {
                log_msg("🔌 供电状态切换: %s -> %s", last_ac ? "AC插电" : "电池", cur_ac ? "AC插电" : "电池");
                last_ac = cur_ac;
                need_force_apply = true;
                need_telemetry_write = true;
            }

            PowerTier next_tier = evaluate_next_tier(current_tier, ema_cpu, max_core, cur_ac, &up_streak, &down_streak);
            bool tier_changed = (next_tier != current_tier);
            current_tier = next_tier;

            const TierProfile *prof = cur_ac ? &kAcProfiles[current_tier] : &kBattProfiles[current_tier];

            if (tier_changed || need_force_apply) {
                if (apply_tier_direct(&ry, prof, true)) {
                    log_msg("⚡ [%s] 均载=%4.1f%% (平滑 %4.1f%%) 单核峰值=%4.1f%% -> %s (%d°C | STT %d°C | STAPM %dW / Fast %dW | %dA/%dA)",
                            wake_detected ? "唤醒自愈" : (tier_changed ? "负载调档" : "初始化/切源"),
                            raw_cpu, ema_cpu, max_core, prof->name,
                            prof->tctl_temp, prof->apu_skin_temp,
                            prof->stapm_mw / 1000, prof->fast_mw / 1000,
                            prof->vrm_ma / 1000, prof->vrmmax_ma / 1000);
                    last_refresh_wall = now_wall;
                    need_force_apply = false;
                    need_telemetry_write = true;
                } else {
                    log_msg("⚠️ 直连应用档位 %s 失败（DirectHW 暂未就绪），下周期重试", prof->name);
                }
            } else if (ec_refresh_due) {
                if (apply_tier_direct(&ry, prof, false)) {
                    last_refresh_wall = now_wall;
                }
            }
        } else {
            if (need_force_apply || ec_refresh_due) {
                char active_args[512] = {0};
                if (read_text_file(ARGS_FILE, active_args, sizeof(active_args)) && active_args[0] != '\0') {
                    if (reapply_manual_args(active_args)) {
                        if (wake_detected || need_force_apply) {
                            log_msg("🛡️ [手动锁定兜底] 已刷新当前锁定参数: %s", active_args);
                        }
                        last_refresh_wall = now_wall;
                        need_force_apply = false;
                    }
                }
            }
        }

        // 仅在状态跃迁或收到 SIGUSR1 查询信号时刷出瞬时遥测，彻底消除日常每 2s 磨盘写操作
        if (g_dump_telemetry) {
            g_dump_telemetry = 0;
            need_telemetry_write = true;
        }
        if (need_telemetry_write) {
            dump_telemetry_now(cur_auto, cur_ac, raw_cpu, ema_cpu, max_core, current_tier);
            need_telemetry_write = false;
        }
    }

    cleanup_ryzenadj(ry);
    log_msg("🛑 智能自适应温控引擎 v2 已安全退出。");
    return 0;
}
