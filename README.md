# Xiaomi Pro 15 2021 AMD (Ryzen 7 5800H) Hackintosh macOS Sequoia

<p align="center">
  <img src="https://img.shields.io/badge/OpenCore-1.0.6-blue.svg" alt="OpenCore Version">
  <img src="https://img.shields.io/badge/macOS-Sequoia%2015.x-success.svg" alt="macOS Sequoia">
  <img src="https://img.shields.io/badge/CPU-AMD%20Ryzen%207%205800H-orange.svg" alt="AMD Ryzen 7 5800H">
  <img src="https://img.shields.io/badge/GPU-Cezanne%20Vega%208-red.svg" alt="Radeon Vega 8">
  <img src="https://img.shields.io/badge/Display-3.5K%20E4%20OLED%20(16--step)-brightgreen.svg" alt="OLED Hardware Dimming">
  <img src="https://img.shields.io/badge/License-MIT-green.svg" alt="License">
</p>

[English](#english) | [简体中文](#简体中文)

---

## 简体中文

本项目为 **小米笔记本 Pro 15 2021 锐龙版（AMD Ryzen 7 5800H）** 运行 **macOS Sequoia 15.x** 的开箱即用 OpenCore EFI 与系统全功能增强套件。

经过深度调试与内核级打通，本项目不仅实现了图形硬件加速，还根治了 AMD 笔记本黑苹果中常见的四大顽疾：**OLED 原生硬件调光与小太阳**、**小米主板 EC 撞墙与动态温控调频**、**Intel AX200 蓝牙休眠唤醒免重启自愈**、**机身双数字麦克风阵列**，并新增**原生机身 FPC 指纹识别与菜单栏指纹电源助手**。

> ⚠️ **三码脱敏警示**：  
> 本开源仓库中的 `EFI/OC/config.plist` 已对 Apple ID 三码彻底脱敏（使用 `C02XXXXXXXXX` 占位符）。  
> 在直接用于物理机引导前，**请务必运行 `python3 ./tools/regen_smbios.py` 生成您专用的独立三码**，以防 iCloud / iMessage 服务冲突。

---

### 硬件规格与工作状态

| 组件 | 详细硬件参数 | 工作状态 | 关键驱动 / 方案说明 |
| :--- | :--- | :---: | :--- |
| **处理器 (CPU)** | AMD Ryzen 7 5800H (8C16T, 3.2GHz ~ 4.4GHz) | ✅ 完美 | 官方内核补丁 + `SMCProcessorAMD` |
| **图形卡 (iGPU)** | AMD Radeon Vega 8 (Cezanne, 2GB UMA) | ✅ 完美 | `NootedRed.kext 1.3.5`（整合 OLED 与 APFS 校验 + 修复 `initLazy` 自递归崩溃 + VCN2 硬件解码） |
| **显示屏 (Display)** | 15.6" 3.5K (3456x2160) 三星 E4 OLED 屏 | ✅ 完美 | 16格硬件亮度平滑调节 + 第0格断电 + 苹果原生小太阳 |
| **无线网卡 (Wi-Fi)** | Intel Wi-Fi 6 AX200 160MHz | ✅ 完美 | `AirportItlwm.kext 2.5.1` (Sequoia 专用版) |
| **蓝牙 (Bluetooth)** | Intel AX200 Bluetooth 5.2 | ✅ 完美 | `IntelBluetoothFirmware` + 原生 C `bt_usb_recover` 秒级自愈 |
| **音频声卡 (Audio)** | Realtek ALC256 | ✅ 完美 | `AppleALC.kext` (alcid=11) + 双扬声器立体声 |
| **数字麦克风 (Mic)** | 内建数字双麦克风阵列 (AuxKC) | ✅ 完美 | `AMDMicrophoneContinuity.kext` + 未压缩 AuxKC 架构 |
| **指纹识别 (Touch ID)** | Fingerprint Cards (`10a5:xxxx`) | ✅ 完美 | 纯用户态 IOKit + TLS-PSK (`fpcd` / `pam_fpc.so` / `FpcUnlock` / `FpcEnroll` / 菜单栏助手) |
| **触摸板与键盘** | I2C-HID 精密触摸板 + 背光键盘 | ✅ 完美 | `VoodooI2C` + 三指轻点关窗 + 物理快捷键支持 |
| **温控与风扇** | 动态 SMU 控制 (突破小米 EC 36℃ 降频墙) | ✅ 完美 | `ryzenadj-autoscale v2` + `DirectHW` 零子进程常驻引擎 + 菜单栏实时切档 |
| **休眠与唤醒** | S3 Deep Sleep (合盖休眠 / 开盖唤醒) | ✅ 完美 | 最优 `pmset` 策略 + 原生光感唤醒自愈 |

---

### 项目目录结构

```text
.
├── EFI/                              # OpenCore 引导目录 (标准 EFI 结构)
│   ├── BOOT/
│   │   └── BOOTx64.efi
│   └── OC/
│       ├── ACPI/                     # 定制 SSDT 补丁
│       ├── Drivers/                  # OpenCore 运行时驱动
│       ├── Kexts/                    # 核心内核驱动扩展
│       └── config.plist              # 核心配置文件 (已脱敏)
├── enhancements_thermal/             # 温控与降噪套件 (ryzenadj-autoscale)
├── enhancements_oled_gesture/        # OLED 16格硬件调光与三指轻触插件
├── enhancements_bluetooth/           # Intel AX200 S3 唤醒免重启自愈守护
├── enhancements_microphone/          # 内建麦克风 AuxKC 驱动与部署脚本
├── enhancements_fingerprint/         # FPC 纯用户态指纹识别全栈与「指纹电源助手.app」
├── tools/                            # 自动化三码生成工具 (regen_smbios.py + macserial)
├── install.sh                        # 全功能一键安装部署脚本
├── uninstall.sh                      # 完整卸载还原脚本
└── README.md                         # 项目说明文档
```

---

### 快速开始

#### 第 1 步：主板 BIOS 推荐设置
开机长按 `F2` 进入 BIOS 设置：
- **Secure Boot**：必须设置为 **Disabled**（关闭安全启动）；
- **Shared Memory (显存/UMA)**：建议保留默认 `2GB`；
- **SATA Mode**：AHCI（小米默认）。

#### 第 2 步：生成独立三码并部署 EFI
1. 克隆本项目：
   ```bash
   git clone https://github.com/your-username/Xiaomi-Pro-15-2021-AMD-Hackintosh.git
   cd Xiaomi-Pro-15-2021-AMD-Hackintosh
   ```
2. 生成专属于您机器的独立合法三码：
   ```bash
   python3 ./tools/regen_smbios.py
   ```
3. 挂载您电脑系统的 ESP/EFI 分区，将本仓库根目录下的 `EFI/BOOT` 与 `EFI/OC` 复制合并到 EFI 分区中。（注意：请保留现有的 `EFI/Microsoft` 文件夹以避免 Windows 引导丢失）。

#### 第 3 步：一键安装系统增强套件
启动进入 macOS 桌面后，打开「终端」进入本仓库目录，执行一键部署脚本：
```bash
chmod +x ./install.sh ./uninstall.sh
sudo ./install.sh
```
脚本将全自动部署：
1. `ryzenadj-autoscale` 动态温控 Daemon（日常待机 52~56℃，插电开启 `max_perf` 顺滑响应，高负荷动态睿频）；
2. `bt_usb_recover` 蓝牙唤醒自愈系统服务；
3. `MagicGesture` 三指轻点关窗与原生 16 格 OLED 调光小太阳浮层；
4. 构建并注入内建双数字麦克风 AuxKC 驱动（可加 `--skip-mic` 跳过）；
5. 部署 FPC 指纹驱动栈（`sudo` 免密、锁屏/系统认证框代填、十指独立录入 App）与菜单栏常驻「指纹电源助手.app」（可加 `--skip-fpc` 跳过）。

#### 第 4 步：授予系统辅助功能权限
1. 打开 **系统设置 -> 隐私与安全性 -> 辅助功能**；
2. 点击 `+` 号添加 `/Applications/MagicGesture.app` 与 `/Applications/FpcUnlock.app` 并勾选允许；
3. 按下快捷键 `Command + Shift + G`，输入 `/bin/zsh` 加入并勾选开启；
4. 若未在安装时完成指纹录入，可点击菜单栏「指纹电源助手」快速调起或终端执行 `sudo fpctid passwd` 与 `sudo fpctid enroll 5`；
5. 正常重启一次电脑即可生效全部硬件功能。

---

## English

This repository provides an out-of-the-box OpenCore EFI and macOS system enhancement suite for **Xiaomi Mi Notebook Pro 15 2021 AMD (Ryzen 7 5800H)** running **macOS Sequoia 15.x**.

### Highlights
- **NootedRed 1.3.5 Enhanced**: Integrates 1.3.5 OLED & APFS verification support with an upstream `BootConfig::initLazy` self-recursion boot crash fix.
- **16-Step Native OLED Hardware Dimming**: Real hardware-level PWM brightness stepping with zero-brightness screen-off, alongside native macOS sun brightness OSD overlay.
- **Dynamic Thermal Management (RyzenAdj AutoScale v2) & Menu Bar Utility**: Completely overrides Xiaomi EC firmware limits (36°C premature throttling) with zero-overhead in-process SMU adjustments and `max_perf` AC tuning, paired with the menu bar `指纹电源助手.app` (`FpPowerMenu`).
- **Userland FPC Fingerprint Authentication (`10a5:xxxx`)**: Pure userland IOKit + TLS-PSK + PAM stack supporting Touch-to-`sudo`, lock-screen & authentication prompt auto-fill (`FpcUnlock`), and multi-finger GUI enrollment (`FpcEnroll`).
- **Intel AX200 S3 Sleep/Wake Self-Healing (`bt_usb_recover`)**: Fixes the infamous `pipe stalled` USB controller state after S3 resume within 2~3 seconds without requiring a system reboot.
- **Built-in Digital Dual Microphone Array**: AuxKC-injected kernel extension enabling crystal-clear internal microphone capture.

### SMBIOS Notice
The `EFI/OC/config.plist` is fully sanitized with placeholder serials (`C02XXXXXXXXX`). Please run `python3 ./tools/regen_smbios.py` before booting to generate a fresh and unique serial set for Apple ID services.

---

## 许可证 / License
本项目采用 [MIT License](LICENSE) 授权开源。仅供黑苹果技术研究交流，禁止用于商业非法用途。
