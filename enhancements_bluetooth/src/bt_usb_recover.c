// Intel AX200 蓝牙 USB 设备 (0x8087:0x0029) 免重启自愈工具与零轮询唤醒守护引擎
// 模式：
//   1. 命令行单次检查/恢复：bt_usb_recover [--check] [-f|--force] [--seize]
//   2. 纯事件驱动系统守护：bt_usb_recover --daemon（仅监听 kIOMessageSystemHasPoweredOn，空闲 0% CPU / 0 轮询）
#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include <signal.h>
#include <unistd.h>
#include <sys/stat.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <IOKit/usb/IOUSBLib.h>

#define INTEL_BT_VID          0x8087
#define INTEL_BT_PID          0x0029
#define WAKE_SETTLE_SEC       8
#define RECHECK_WAIT_SEC      4
#define RECOVER_COOLDOWN_SEC  60
#define MAX_LOG_BYTES         (256 * 1024)
#define DEFAULT_LOG_PATH      "/var/log/bt_wake_recover.log"

typedef struct {
    int present;
    int fw_loaded;
    int bt_owned;
    char owner[128];
} bt_usb_status_t;

static io_connect_t g_root_port = 0;
static IONotificationPortRef g_notify_port = NULL;
static io_object_t g_notifier = 0;
static uint64_t g_wake_seq = 0;
static time_t g_last_recover_ts = 0;
static int g_daemon_mode = 0;
static const char *g_log_path = DEFAULT_LOG_PATH;

/* 带时间戳的日志输出；守护模式下写入日志文件并在启动/超大时防膨胀 */
static void log_line(const char *fmt, ...) {
    time_t now = time(NULL);
    struct tm tm_now;
    localtime_r(&now, &tm_now);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tm_now);

    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);

    if (!g_daemon_mode) {
        printf("%s\n", msg);
        return;
    }

    struct stat st;
    if (stat(g_log_path, &st) == 0 && st.st_size > MAX_LOG_BYTES) {
        FILE *f_trunc = fopen(g_log_path, "w");
        if (f_trunc) {
            fprintf(f_trunc, "[%s] [LOG] 日志超过上限，已自动轮转\n", ts);
            fclose(f_trunc);
        }
    }

    FILE *f = fopen(g_log_path, "a");
    if (f) {
        fprintf(f, "[%s] %s\n", ts, msg);
        fclose(f);
    } else {
        fprintf(stderr, "[%s] %s\n", ts, msg);
    }
}

/* 构造 Intel AX200 蓝牙设备 (0x8087:0x0029) 的 IOKit 匹配字典 */
static CFMutableDictionaryRef create_bt_match_dict(void) {
    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    if (!match) {
        return NULL;
    }
    SInt32 vid = INTEL_BT_VID;
    SInt32 pid = INTEL_BT_PID;
    CFNumberRef vid_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &vid);
    CFNumberRef pid_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pid);
    if (!vid_num || !pid_num) {
        if (vid_num) CFRelease(vid_num);
        if (pid_num) CFRelease(pid_num);
        CFRelease(match);
        return NULL;
    }
    CFDictionarySetValue(match, CFSTR(kUSBVendorID), vid_num);
    CFDictionarySetValue(match, CFSTR(kUSBProductID), pid_num);
    CFRelease(vid_num);
    CFRelease(pid_num);
    return match;
}

/* 读取 IORegistry 节点上的布尔属性与独占拥有者信息 */
static void inspect_usb_service(io_service_t service, bt_usb_status_t *out) {
    memset(out, 0, sizeof(*out));
    out->present = 1;

    CFTypeRef fw_val = IORegistryEntryCreateCFProperty(service, CFSTR("FirmwareLoaded"), kCFAllocatorDefault, 0);
    if (fw_val) {
        if (CFGetTypeID(fw_val) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)fw_val)) {
            out->fw_loaded = 1;
        }
        CFRelease(fw_val);
    }

    CFTypeRef owner_val = IORegistryEntryCreateCFProperty(service, CFSTR("UsbExclusiveOwner"), kCFAllocatorDefault, 0);
    if (owner_val) {
        if (CFGetTypeID(owner_val) == CFStringGetTypeID()) {
            CFStringGetCString((CFStringRef)owner_val, out->owner, sizeof(out->owner), kCFStringEncodingUTF8);
            if (strstr(out->owner, "bluetoothd") != NULL) {
                out->bt_owned = 1;
            }
        }
        CFRelease(owner_val);
    }
}

/* 聚合查询当前总线上 Intel 蓝牙状态；返回匹配到的首个 IOUSBHostDevice（需调用方 release） */
static io_service_t query_bt_usb_status(bt_usb_status_t *out) {
    memset(out, 0, sizeof(*out));
    CFMutableDictionaryRef match = create_bt_match_dict();
    if (!match) {
        return 0;
    }
    io_iterator_t iter = 0;
    IOReturn kr = IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter);
    if (kr != kIOReturnSuccess || !iter) {
        return 0;
    }
    io_service_t svc = IOIteratorNext(iter);
    IOObjectRelease(iter);
    if (svc) {
        inspect_usb_service(svc, out);
    }
    return svc;
}

/* 对单个 Intel 蓝牙设备执行 USBDeviceOpen + ResetDevice + USBDeviceReEnumerate */
static int reenumerate_device(io_service_t dev_service, int seize) {
    IOCFPlugInInterface **plug_in = NULL;
    SInt32 score = 0;
    IOReturn kr = IOCreatePlugInInterfaceForService(
        dev_service,
        kIOUSBDeviceUserClientTypeID,
        kIOCFPlugInInterfaceID,
        &plug_in,
        &score
    );
    if (kr != kIOReturnSuccess || !plug_in) {
        log_line("[ERROR] IOCreatePlugInInterfaceForService 失败: 0x%08x", kr);
        return -1;
    }

    IOUSBDeviceInterface187 **dev = NULL;
    HRESULT res = (*plug_in)->QueryInterface(
        plug_in,
        CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID187),
        (LPVOID *)&dev
    );
    (*plug_in)->Release(plug_in);

    if (res != S_OK || !dev) {
        log_line("[ERROR] QueryInterface(IOUSBDeviceInterface187) 失败: 0x%08x", (unsigned int)res);
        return -1;
    }

    UInt32 loc = 0;
    (*dev)->GetLocationID(dev, &loc);
    log_line("[INFO] 目标蓝牙设备 LocationID = 0x%08x", (unsigned int)loc);

    kr = (*dev)->USBDeviceOpen(dev);
    if (kr != kIOReturnSuccess && seize) {
        log_line("[WARN] USBDeviceOpen 返回 0x%08x，尝试 USBDeviceOpenSeize...", kr);
        kr = (*dev)->USBDeviceOpenSeize(dev);
    }
    if (kr == kIOReturnExclusiveAccess && geteuid() == 0) {
        log_line("[WARN] 遭遇内核独占锁 (0xe00002c5)，临时终止 bluetoothd 释放端口后重试...");
        system("killall -9 bluetoothd >/dev/null 2>&1");
        usleep(250000);
        kr = (*dev)->USBDeviceOpen(dev);
        if (kr != kIOReturnSuccess && seize) {
            kr = (*dev)->USBDeviceOpenSeize(dev);
        }
    }
    if (kr != kIOReturnSuccess) {
        log_line("[ERROR] 打开 USB 设备失败: 0x%08x（需无进程独占或加 --seize / sudo）", kr);
        (*dev)->Release(dev);
        return -1;
    }

    IOReturn r1 = (*dev)->ResetDevice(dev);
    IOReturn r2 = (*dev)->USBDeviceReEnumerate(dev, 0);
    log_line("[USB] ResetDevice -> 0x%08x, USBDeviceReEnumerate(0) -> 0x%08x", r1, r2);

    (*dev)->USBDeviceClose(dev);
    (*dev)->Release(dev);
    return (r2 == kIOReturnSuccess) ? 0 : -1;
}

/* 等待固件注入完成（最多等待 4 秒），然后重拉系统级 bluetoothd */
static int wait_fw_and_kickstart_bluetoothd(void) {
    for (int i = 0; i < 8; i++) {
        usleep(500000);
        bt_usb_status_t st;
        io_service_t svc = query_bt_usb_status(&st);
        if (svc) {
            IOObjectRelease(svc);
        }
        if (st.fw_loaded) {
            log_line("[INFO] 固件已成功重新加载（耗时 %.1fs）", (i + 1) * 0.5);
            break;
        }
    }

    if (geteuid() != 0) {
        log_line("[HINT] 请以 root 权限执行: sudo launchctl kickstart -kp system/com.apple.bluetoothd");
        return 0;
    }

    log_line("[ACTION] 正在重启 system/com.apple.bluetoothd...");
    int rc = system("launchctl kickstart -kp system/com.apple.bluetoothd >/dev/null 2>&1");
    log_line("[INFO] launchctl kickstart 返回码: %d", rc);
    return (rc == 0) ? 0 : -1;
}

/* 执行一次完整的故障评估与免重启恢复 */
static int run_recover_once(int force, int seize) {
    bt_usb_status_t st;
    io_service_t svc = query_bt_usb_status(&st);
    if (!svc) {
        log_line("[WARN] USB 总线未检测到 Intel AX200 (0x%04x:0x%04x)", INTEL_BT_VID, INTEL_BT_PID);
        return 2;
    }

    if (st.fw_loaded && st.bt_owned && !force) {
        log_line("[OK] 蓝牙健康 (FirmwareLoaded=Yes, Owner=%s)，跳过恢复", st.owner);
        IOObjectRelease(svc);
        return 0;
    }

    // 仅在缺失 FirmwareLoaded 时直接重枚举；若固件已在但 bluetoothd 未占住，先温和重拉
    if (st.fw_loaded && !st.bt_owned && !force) {
        log_line("[WARN] 固件已加载但尚未由 bluetoothd 独占 (Owner=%s)，先重拉 bluetoothd...",
                 st.owner[0] ? st.owner : "无");
        IOObjectRelease(svc);
        if (geteuid() != 0) {
            return 3;
        }
        system("launchctl kickstart -kp system/com.apple.bluetoothd >/dev/null 2>&1");
        sleep(3);
        bt_usb_status_t recheck;
        svc = query_bt_usb_status(&recheck);
        if (!svc) {
            return 2;
        }
        if (recheck.fw_loaded && recheck.bt_owned) {
            log_line("[SUCCESS] 重拉 bluetoothd 后恢复正常 (Owner=%s)", recheck.owner);
            IOObjectRelease(svc);
            return 0;
        }
        st = recheck;
    }

    log_line("[ACTION] 检测到蓝牙异常 (FirmwareLoaded=%s, Owner=%s, force=%d)，执行 USB 端口重枚举...",
             st.fw_loaded ? "Yes" : "No", st.owner[0] ? st.owner : "无", force);
    int rc = reenumerate_device(svc, seize);
    IOObjectRelease(svc);
    if (rc != 0) {
        return 1;
    }
    wait_fw_and_kickstart_bluetoothd();
    return 0;
}

/* 唤醒后延迟检查逻辑：在主串行队列运行，避免与正常睡眠/唤醒流程产生竞态 */
static void perform_wake_check(uint64_t expected_seq, const char *trigger_reason) {
    if (expected_seq != g_wake_seq) {
        return;
    }

    bt_usb_status_t st;
    io_service_t svc = query_bt_usb_status(&st);
    if (svc) {
        IOObjectRelease(svc);
    }

    if (st.present && st.fw_loaded && st.bt_owned) {
        log_line("[WAKE:%s] 状态正常 (FirmwareLoaded=Yes, Owner=%s)", trigger_reason, st.owner);
        return;
    }

    if (!st.present) {
        log_line("[WAKE:%s] USB 端口尚未就绪，%ds 后复查...", trigger_reason, RECHECK_WAIT_SEC);
    } else {
        log_line("[WAKE:%s] 首次巡检未就绪 (FirmwareLoaded=%s, Owner=%s)，%ds 后二次确认...",
                 trigger_reason, st.fw_loaded ? "Yes" : "No", st.owner[0] ? st.owner : "无", RECHECK_WAIT_SEC);
    }

    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)RECHECK_WAIT_SEC * NSEC_PER_SEC),
        dispatch_get_main_queue(),
        ^{
            if (expected_seq != g_wake_seq) {
                return;
            }
            bt_usb_status_t st2;
            io_service_t s2 = query_bt_usb_status(&st2);
            if (s2) {
                IOObjectRelease(s2);
            }
            if (st2.present && st2.fw_loaded && st2.bt_owned) {
                log_line("[WAKE:%s] 二次确认正常 (FirmwareLoaded=Yes, Owner=%s)", trigger_reason, st2.owner);
                return;
            }
            if (!st2.present) {
                log_line("[WARN] USB 总线持续未见 0x%04x:0x%04x，本次跳过免重启恢复", INTEL_BT_VID, INTEL_BT_PID);
                return;
            }
            time_t now = time(NULL);
            if (now - g_last_recover_ts < RECOVER_COOLDOWN_SEC) {
                log_line("[INFO] 处于 %ds 冷却期内，跳过重复自愈", RECOVER_COOLDOWN_SEC);
                return;
            }
            g_last_recover_ts = now;
            run_recover_once(0, 1);
        }
    );
}

/* IOKit 系统电源状态回调：仅在进入睡眠时放行并在唤醒后安排一次性延迟检查 */
static void power_callback(void *refcon, io_service_t service, natural_t msg_type, void *msg_arg) {
    (void)refcon;
    (void)service;
    switch (msg_type) {
        case kIOMessageCanSystemSleep:
            IOAllowPowerChange(g_root_port, (long)msg_arg);
            break;
        case kIOMessageSystemWillSleep:
            g_wake_seq++;
            IOAllowPowerChange(g_root_port, (long)msg_arg);
            break;
        case kIOMessageSystemHasPoweredOn: {
            uint64_t seq = ++g_wake_seq;
            dispatch_after(
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)WAKE_SETTLE_SEC * NSEC_PER_SEC),
                dispatch_get_main_queue(),
                ^{
                    perform_wake_check(seq, "S3_WAKE");
                }
            );
            break;
        }
        default:
            break;
    }
}

/* 优雅清理信号处理，退出事件监听循环 */
static void cleanup_and_exit(int sig) {
    log_line("[STOP] 收到信号 %d，退出蓝牙唤醒自愈守护", sig);
    if (g_notifier) {
        IODeregisterForSystemPower(&g_notifier);
        g_notifier = 0;
    }
    if (g_notify_port) {
        IONotificationPortDestroy(g_notify_port);
        g_notify_port = NULL;
    }
    if (g_root_port) {
        IOServiceClose(g_root_port);
        g_root_port = 0;
    }
    exit(0);
}

/* 启动纯事件驱动唤醒守护模式 */
static int run_daemon(void) {
    g_daemon_mode = 1;
    g_root_port = IORegisterForSystemPower(NULL, &g_notify_port, power_callback, &g_notifier);
    if (g_root_port == MACH_PORT_NULL || !g_notify_port) {
        log_line("[FATAL] IORegisterForSystemPower 注册失败");
        return 1;
    }

    IONotificationPortSetDispatchQueue(g_notify_port, dispatch_get_main_queue());

    signal(SIGTERM, SIG_IGN);
    signal(SIGINT, SIG_IGN);
    signal(SIGUSR1, SIG_IGN);

    dispatch_source_t sig_term = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(sig_term, ^{ cleanup_and_exit(SIGTERM); });
    dispatch_resume(sig_term);

    dispatch_source_t sig_int = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(sig_int, ^{ cleanup_and_exit(SIGINT); });
    dispatch_resume(sig_int);

    // 支持手动发送 SIGUSR1 立即执行一次状态巡检并按需触发自愈（便于验证与排障）
    dispatch_source_t sig_usr1 = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGUSR1, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(sig_usr1, ^{
        uint64_t seq = ++g_wake_seq;
        perform_wake_check(seq, "SIGUSR1");
    });
    dispatch_resume(sig_usr1);

    // 启动瞬间打印当前状态，并在 12 秒后执行一次开机兜底巡检（兼顾热重启固件未注）
    bt_usb_status_t boot_st;
    io_service_t svc = query_bt_usb_status(&boot_st);
    if (svc) {
        IOObjectRelease(svc);
    }
    log_line("[START] 蓝牙唤醒事件守护已就绪 (pid=%d, 0轮询, FirmwareLoaded=%s, Owner=%s)",
             getpid(), boot_st.fw_loaded ? "Yes" : "No", boot_st.owner[0] ? boot_st.owner : "无");

    uint64_t boot_seq = ++g_wake_seq;
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, 12LL * NSEC_PER_SEC),
        dispatch_get_main_queue(),
        ^{
            perform_wake_check(boot_seq, "BOOT_INIT");
        }
    );

    dispatch_main();
    return 0;
}

int main(int argc, char **argv) {
    int force = 0;
    int seize = 0;
    int check_only = 0;
    int daemon_mode = 0;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-f") == 0 || strcmp(argv[i], "--force") == 0) {
            force = 1;
        } else if (strcmp(argv[i], "--seize") == 0) {
            seize = 1;
        } else if (strcmp(argv[i], "--check") == 0) {
            check_only = 1;
        } else if (strcmp(argv[i], "--daemon") == 0) {
            daemon_mode = 1;
        } else {
            printf("用法: %s [--daemon | --check | -f|--force] [--seize]\n", argv[0]);
            return 1;
        }
    }

    if (daemon_mode) {
        return run_daemon();
    }

    if (check_only) {
        bt_usb_status_t st;
        io_service_t svc = query_bt_usb_status(&st);
        if (!svc) {
            printf("[CHECK] 未检测到 0x%04x:0x%04x 设备\n", INTEL_BT_VID, INTEL_BT_PID);
            return 2;
        }
        io_name_t cls;
        IOObjectGetClass(svc, cls);
        IOObjectRelease(svc);
        printf("[CHECK] 节点类别=%s FirmwareLoaded=%s Owner=%s\n",
               cls, st.fw_loaded ? "Yes" : "No", st.owner[0] ? st.owner : "无");
        return (st.fw_loaded && st.bt_owned) ? 0 : 3;
    }

    return run_recover_once(force, seize);
}
