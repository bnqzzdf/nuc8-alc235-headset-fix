# nuc8-alc235-headset-fix

[中文说明](#中文说明) | [English](#english)

---

## 中文说明

解决 **Intel NUC8（如 NUC8i5BEK / NUC8i5BEH，Realtek ALC235 `0x10ec0235`）黑苹果 macOS** 使用前置 3.5mm 4 段带麦耳机（TRRS）时，开机或**熄屏/睡眠唤醒后人声发虚、缥缈（类似消音伴奏）以及单测左/右声道时两边同时发声**的问题。

### 现象与根因分析

当「人声发虚」与「音频 MIDI 设置 -> 配置扬声器中单独点击左/右声道仍两边同时响」**同时出现**时，本质上是 **3.5mm 耳机公共地线（GND）悬空**，导致左右发声单元串联在 $L$ 与 $R$ 信号之间：
- 居中人声（$L \approx R$）同相抵消（$L - R \approx 0$）→ 人声发虚/空洞；
- 单测左声道（$R=0$）或右声道（$L=0$）时，电流同时串联流过左右单元 → 两边一起响。

在 Intel NUC8（子系统 ID `0x8086:0x2074`，Codec `Realtek ALC235 / 0x10ec0235`，底层属 ALC255 架构）上：
1. AppleALC 内置的 `ALC235` `layout-id = 8`（Intel NUC8）未配置 `WakeConfigData`、耳机 EAPD（`0x21`）以及节点 `0x20` 的 Combo Jack COEF 寄存器；全部 24 个 `ALC235` 预设均未写入切换 CTIA/OMTP/TRS 接地的核心寄存器 `0x20[0x45]`。
2. 当系统经历**熄屏唤醒 / 睡眠唤醒**后，ALC235 内部寄存器复位：

| 寄存器 | 唤醒后异常复位值 | 正常值（CTIA 4段耳麦，参考 Linux `patch_realtek.c` `coef0255`） |
| :--- | :--- | :--- |
| `0x20 COEF 0x45` | `0x5089`（地线悬空） | **`0xd489`**（CTIA 接地模式，同时兼容普通 3 段 TRS 耳机） |
| `0x20 COEF 0x1b` | `0x0a0b` | **`0x0c2b`** |
| `0x57 COEF 0x03` | `0x86a6` | **`0x8ea6`** |
| `0x19 PinCtrl` | `0x02` | **`0x24`**（开启外置麦偏置） |
| `0x21 EAPD` | `0x00` / `0x02` | **`0x02`**（确保耳机功放使能） |

### 为什么不用现成的 `ALCPlugFix-Swift`？
1. 本机存在两个 HDA Codec（`0x10ec0235` Realtek ALC235 与 `0x8086280b` Intel HDMI/DP），直接取首个 `ALCUserClientProvider` 可能误发到 HDMI 声卡。
2. `ALCPlugFix-Swift` 默认仅监听整机睡眠唤醒（`didWakeNotification`）与启动时的默认输出设备，**不监听熄屏唤醒（`screensDidWakeNotification`）**，且若默认输出曾切换过蓝牙/USB DAC，容易漏掉内置耳机的事件。

本工具（`nuc8-alc235-fix`）采用原生 Swift + IOKit + CoreAudio 编写（无需 `sudo`、约 7 MB 内存、0% CPU）：
- 精准按 Vendor ID `0x10ec0235` 定位 ALC235；
- 同时监听**开机登录、整机睡眠唤醒、熄屏唤醒、锁屏解锁、3.5mm 插拔**及**内置耳机空闲唤醒**；
- 每次触发先回读寄存器，仅在检测到复位偏移时才写入修复，正常时不写入（零爆音）。

### 前置条件（OpenCore 配置）
1. 已加载 `Lilu.kext` + `AppleALC.kext`（推荐 `ALC235` `layout-id = 29`，带基础 `0x20` COEF 与唤醒重初始化；`layout-id = 8` / `14` 亦可配合使用）。
2. 在 `config.plist` -> `NVRAM` -> `Add` -> `7C436110-AB2A-4BBB-A880-FE41995C9F82` -> `boot-args` 中加入 **`alcverbs=1`**（或在声卡 `DeviceProperties` 下加入 `alc-verbs` = `<01000000>`），重启生效。
3. 本机已安装 Xcode Command Line Tools（用于编译 `swiftc`，首次运行如未安装可通过 `xcode-select --install` 安装）。

### 安装与使用

```bash
git clone https://github.com/bnqzzdf/nuc8-alc235-headset-fix.git
cd nuc8-alc235-headset-fix
chmod +x install.sh uninstall.sh
./install.sh
```

常用命令：
```bash
# 查看当前 ALC235 底层寄存器实时状态
~/.local/bin/nuc8-alc235-fix --status

# 手动立即检查并修复一次
~/.local/bin/nuc8-alc235-fix --once

# 查看自动修复日志
cat ~/Library/Logs/nuc8-alc235-fix.log

# 彻底卸载
./uninstall.sh
```

### 进阶：原生消除静音空闲后开始播放时的爆音（Pop）

如果在系统静音约 30 秒后，再次点开视频或音频前听到耳机里「啪」地响一声，这是因为 `AppleALC` 内置的 `ALC235` 预设将 `AFGLowPowerState` 设为 `<03000000>`（D3 深度休眠 + 停时钟，`AFG 0x01 = 0x0233`），恢复播放瞬间上电导致模拟功放冲击。

实测 ALC235（`0x10ec0235`）硬件原生支持完整的 `D0 / D1 / D2 / D3` 状态（`0xf00 0x0f` = `0xc000001f`）。由于 `AppleALC` 内置的 `HDAConfigDefault` 会覆盖 OpenCore `DeviceProperties` 中的 `AFGLowPowerState`，无需任何静音保活补丁，只需直接修改 `EFI/OC/Kexts/AppleALC.kext/Contents/Info.plist`：
1. 在 `HDAConfigDefault` 中找到对应 `CodecID = 283902517`（`0x10ec0235`）和你正在使用的 `LayoutID`（如 `29` 或 `8`）；
2. 将该条目下的 `AFGLowPowerState` 从 `AwAAAA==`（`03000000`，D3）改为 **`AQAAAA==`（`01000000`，D1 浅休眠）**；
3. 保存并用 `plutil -lint` 校验通过后重启。

重启后在音频静音空闲时检查：
- `ioreg -rxn HDEF | grep AFGLowPowerState` 显示 `<01000000>`；
- `AFG 0x01` 电源状态（`0xf05`）停留在 `0x00000011`（D1）而不再掉入 `0x00000233`（D3），实测静音后重新播放不再出现爆音。

---

## English

Fixes hollow/phase-cancelled vocals ("karaoke effect") and stereo channel crosstalk (testing Left or Right alone in Audio MIDI Setup plays in both ears) on **Intel NUC8 (NUC8i5BEK / NUC8i5BEH, Realtek ALC235 `0x10ec0235`) running Hackintosh macOS** with a 4-pole TRRS headset — especially after **display sleep/wake or system sleep/wake**.

### Root Cause

Both symptoms together indicate a **floating headphone ground (GND)**, placing the left and right drivers in series across `L` and `R`:
- Centered vocals ($L \approx R$) cancel out ($L - R \approx 0$).
- Testing Left or Right individually drives current through both drivers in series.

On Intel NUC8 (`0x8086:0x2074`, Realtek **ALC235 `0x10ec0235`**, which shares the `ALC269_TYPE_ALC255` codec architecture in Linux `sound/pci/hda/patch_realtek.c`), the front 3.5mm combo jack's CTIA/OMTP/TRS ground switch is controlled by vendor COEF registers on Node `0x20` and `0x57`. None of AppleALC's built-in `ALC235` layouts initialize `0x20[0x45]`, and after display/system wake the codec resets:

| Register | Broken Post-Wake Value | Fixed Value (CTIA, Linux `coef0255`) |
| :--- | :--- | :--- |
| `0x20 COEF 0x45` | `0x5089` (floating GND) | **`0xd489`** (CTIA mode; also works with 3-pole TRS) |
| `0x20 COEF 0x1b` | `0x0a0b` | **`0x0c2b`** |
| `0x57 COEF 0x03` | `0x86a6` | **`0x8ea6`** |
| `0x19 PinCtrl` | `0x02` | **`0x24`** (Ext Mic IN_EN + VREF_80) |
| `0x21 EAPD` | `0x00` / `0x02` | **`0x02`** |

### Features
- Lightweight native Swift LaunchAgent (user-level, no `sudo` required, ~7 MB RAM, 0% CPU).
- Explicitly matches codec vendor ID `0x10ec0235` so it never writes to Intel HDMI/DP (`0x8086280b`).
- Monitors **login/startup, system wake (IOKit + NSWorkspace), display wake (`screensDidWakeNotification`), screen unlock, CoreAudio jack plug/unplug (`AppleHDAEngineOutput`), and idle audio wake**.
- Read-before-write idempotency: only writes verbs when a register reset is detected (no pops/clicks).

### Prerequisites
1. OpenCore with `Lilu.kext` + `AppleALC.kext` (`layout-id = 29` recommended for NUC8 ALC235, or `8` / `14`).
2. Add `alcverbs=1` to `boot-args` (or `alc-verbs` = `<01000000>` in `DeviceProperties`), then reboot.
3. Xcode Command Line Tools (`swiftc`).

### Install & Uninstall

```bash
./install.sh
```

```bash
# Inspect live registers
~/.local/bin/nuc8-alc235-fix --status

# Run one-shot check/fix
~/.local/bin/nuc8-alc235-fix --once

# Uninstall cleanly
./uninstall.sh
```

### Bonus: Eliminating Idle-to-Playback Pop Natively (`AFGLowPowerState = 01000000`)

If you hear an audible pop in your headphones right before audio/video playback starts after ~30 seconds of silence, this is caused by `AppleALC`'s built-in `ALC235` presets setting `AFGLowPowerState` to `<03000000>` (D3 + CLKSTOP, `AFG 0x01 = 0x0233`).

ALC235 (`0x10ec0235`) natively supports `D0 / D1 / D2 / D3` (`0xf00 0x0f` = `0xc000001f`). Because `AppleALC`'s `HDAConfigDefault` overrides `AFGLowPowerState` in OpenCore `DeviceProperties`, you can fix this natively without any background silent-stream workaround:
1. Open `EFI/OC/Kexts/AppleALC.kext/Contents/Info.plist` and locate your `ALC235` (`CodecID = 283902517`) entry for your active `LayoutID` (e.g., `29` or `8`).
2. Change `AFGLowPowerState` from `AwAAAA==` (`03000000`, D3) to **`AQAAAA==` (`01000000`, D1)**.
3. Validate with `plutil -lint` and reboot.

After rebooting, `ioreg -rxn HDEF | grep AFGLowPowerState` reports `<01000000>`, `AFG 0x01` idles cleanly in D1 (`0x00000011`) instead of D3+CLKSTOP (`0x00000233`), and the idle-to-playback pop is eliminated.

### License
MIT
