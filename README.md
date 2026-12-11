# EEG Studio · UIKit 脑电信号回放实验

一个可离线运行的 iOS Demo。它用原生 Swift 读取 PhysioNet 的真实 EDF+ 数据，按记录时间回放，用 UIKit 绘制波形，用 SnapKit 布局，并用 Accelerate 计算功率谱。界面事件是原始实验标注，并非实时分类结果。

<img src="docs/screenshot.png" alt="EEGStudio 的六通道脑电波形和 Welch 功率谱界面" width="320">

截图中的脑电波形来自 PhysioNet EEG Motor Movement/Imagery Dataset。数据出处及许可见 [DATA_NOTICE.txt](Resources/DATA_NOTICE.txt)。

## 运行

1. 用 **Xcode 26 或更高版本**打开 `EEGStudio.xcodeproj`，选共享 Scheme **EEGStudio** 和 iOS 模拟器。首次构建由 Xcode 通过 Swift Package Manager 获取 SnapKit。工程使用 **Swift 6**，deployment target 为 **iOS 15.0**，适配 iPhone/iPad。
2. 按 **⌘R** 启动。内置文件解析完后点「播放」。能看到六路波形、125 秒的回放进度，以及 T0/T1/T2 实验事件。约 1.6 秒连续样本后出现频谱和频段能量。
3. 用「分析通道」切换单通道频谱，用「原始 / 带通 / 带通+50 Hz / 带通+60 Hz」切换滤波。切换滤波后重新积累连续窗口，避免混用两种处理输出。
4. 「暂停」保留位置，「从头播放」重置进度和滤波状态。失去前台活跃时暂停，不自动恢复。
5. 「数据源」菜单可重载内置样本，或通过系统文件选择器导入 .edf。导入在本地解析，不上传。真机运行需在 Signing & Capabilities 中选择自己的 Team，标识冲突时修改 Bundle Identifier。

内置 **S001R04** 是左右拳运动想象 run，在这个样本中 T0、T1、T2 分别显示为休息、想象左拳、想象右拳。手动导入其他记录时显示标注原文，不将所有记录的 T1/T2 强行映射为左右拳。

## 代码入口

| 文件 | 职责 |
| --- | --- |
| `App/AppDelegate.swift` | UIKit 入口、Scene、窗口及生命周期 |
| `App/StudioViewController.swift` | 文件导入、界面状态、回放控制、通道切换、后台 PSD 作业 |
| `App/Plots.swift` | Core Graphics 多通道波形、按像素列采集 min/max、对数 PSD |
| `Core/EDF.swift` | EDF/EDF+C/EDF+D 文件头、记录、通道标定、TAL 事件和时钟 |
| `Core/DataSource.swift` | 统一数据源及 BLE 协议、EDF 单调时钟回放 |
| `Core/StreamProcessor.swift` | 通用处理管线、滤波状态、断点管理 |
| `Core/RingBuffer.swift` | 固定容量缓冲、批写与时间顺序快照 |
| `Core/SignalProcessing.swift` | Streaming biquad、Accelerate FFT、Welch PSD 和频段积分 |
| `Tests/CoreTests.swift` | SwiftPM/Xcode 共用 XCTest，含真实样本和合成边界样本 |

数据流为 **EDF 文件 → 解析与标定 → 单调时钟上的批量回放 → 流处理与 RingBuffer → 波形快照 / Welch PSD**。UI 主 actor 负责串行处理批次与更新界面，文件读取、解码及 PSD 计算在后台执行。PSD 使用快照，不持有 RingBuffer 的锁。

### EDF 解析、时钟与异常

- 信号头按字段成组，数据区按「记录 → 通道 → 样本」排列。检查头长度、记录步长、字节数、量程、截断和异常 TAL。头记录数为 -1 时按完整数据区推算。
- 普通信号是有符号 16 位小端整数。物理值为 `pMin + (sample - dMin) × (pMax - pMin) / (dMax - dMin)`。解码保留各通道采样率。进入播放器的电压通道再换算成 µV，不能识别的单位不会被假定为 µV。
- EDF+ 的 `EDF Annotations` 是按字节读取的 TAL，保留 onset、可选 duration、多条 UTF‑8 标注和第一路标注通道提供的记录时钟。EDF+D 的空档不补零，不跨空档滤波或做 PSD。空档期间显示上一帧，下一块到来后重建窗口。
- Demo 限制为 64 MiB 的 EDF 文件、256 个解析通道、10 万条记录、20 万条标注。解析支持混合采样率，播放器仅同时回放 1～6 个同采样率的电压通道（1–4000 Hz，总计最多 1200 万个解码采样点）。优先 C3/Cz/C4/O1/Oz/O2，不足时选可用通道。S001R04 解析出 64 路 EEG，默认画 6 路。
- 未实现 BDF、重采样、数据导出、任意拖动定位或所有厂商的非标准 EDF 变体。纯标注 EDF+D 可解析事件，不支持波形回放。

### 回放、线程安全和绘图

- 调度用 `DispatchTime.now().uptimeNanoseconds`，每包以源时间线上最后一帧的绝对截止点调度，避免逐次累积 sleep 误差。约 25 批/秒，速度 1×，不保证硬实时。
- 每个回放流保留最新 8 批。消费过慢时旧批次可丢弃。序号跳变、时间戳不连续或坏采样会重置滤波与窗口，避免把缺样当成连续数据。
- RingBuffer 的存储、写游标和计数由同一把 NSLock 保护。波形增量接收已处理样本，PSD 每约 0.5 秒读取一次按时间排序的完整快照。两者均在锁外处理。波形显示饱和于 ±100 µV，分析读取未裁剪值。
- 波形用 `CADisplayLink` 和单调显示时钟移动最近 4 秒窗口，目标刷新率为 60 Hz，内置样本启动时预留约 60 ms 显示缓冲。网格和通道名缓存为静态内容，曲线按约 0.5 秒的时间分块栅格化，低采样率会增大分块时长以保留相邻点的连线。每个像素列保留 min/max，屏幕刷新时直接平移已有分块。暂停时冻结当前位置，连续段断开时重建窗口。

### 滤波和频谱

- 带通为二阶高通 1 Hz 串联二阶低通，低通最高 45 Hz、低采样率时自动降低。可在带通前串联 Q=30 的 50 或 60 Hz 陷波。因果 IIR 会改变相位并有起始瞬态。截止频率达到 Nyquist 时拒绝并保留原设置。
- Welch 使用 50% 重叠的周期 Hann 窗，分段去均值。160 Hz 数据用 256 点 FFT，格距 0.625 Hz。iOS 用 `vDSP_fft_zipD`，虚部置零的复数 FFT 避免实数打包的额外尺度。Linux 参考 FFT 仅用于跨平台测试。
- 分段按 `|FFT|² / (sampleRate × Σwindow²)` 归一化，单边谱仅加倍非 DC、非 Nyquist 的项，再跨窗口平均。PSD 单位 µV²/Hz，图上以相对 1 µV²/Hz 的 dB 显示。频段积分用线性 PSD 乘 Δf，单位 µV²。
- δ [0.5, 4)、θ [4, 8)、α [8, 13)、β [13, 30)、γ [30, 45) Hz。相对比例以这五段功率之和为分母。频段不能直接判定情绪、疾病或意图。

### 扩展 BLE

1. 实现 `BLEEEGDataSource`，在设备适配器的串行队列或 actor 上处理 CoreBluetooth 连接、厂商 GATT 数据与分包。按真实协议标定 ADC 并输出 µV。
2. `metadata` 声明固定通道顺序和采样率，实时源不提供 duration。以设备采样计数和设备时钟计算帧序号及时间戳，不将回调的到达时间当作样本时间。
3. 用有界 `AsyncThrowingStream` 发布批次。取消订阅时结束生产任务，连接错误传给消费者，显式断开调用 `disconnect()`。建议用录下的设备包验证丢包、重复与设备时钟重置。
4. 直接复用 `EEGStreamProcessor`、RingBuffer、波形、滤波和 PSD。现有页面的进度、事件和续播位置属于 EDF 页面，接 BLE 需要补上连接状态并从参数 0 开始订阅，不把暂停/重播当作设备 seek。工程没有绑定厂商 SDK，也未实现设备扫描页或真实 BLE 接入。

## 测试与验证状态

**已验证**

- macOS SwiftPM 以警告视为错误构建，**13 项 XCTest 通过**。覆盖真实 EDF、回放续播、环形缓冲、流断点和 Accelerate Welch 数值缩放，并验证显示时钟跨 EDF 记录、暂停恢复和真实空档的行为。
- PhysioNet 样本断言包含 65 个信号头（64 EEG、1 标注）、160 Hz、125 秒、每通道 20,000 点、30 个实验事件。另从文件字节核对了 C3 的前 8 点。
- iOS 模拟器 Release 构建通过。工程文件、共享 Scheme、资源引用和 Info.plist 通过静态检查。

**未验证**

- 波形改动后的真机刷新间隔和 CPU 开销待实测。最低版本 iOS 15 上的文件导入和 BLE 硬件也待实测。

在 macOS 上运行：

```bash
swift test -Xswiftc -warnings-as-errors
xcodebuild -list -project EEGStudio.xcodeproj
xcrun simctl list devices available
```

测试目标最低版本为 iOS 17。请从可用设备列表选一个符合版本要求的模拟器，将下面的占位值换成它的 UUID：

```bash
xcodebuild test \
  -project EEGStudio.xcodeproj \
  -scheme EEGStudio \
  -destination 'platform=iOS Simulator,id=YOUR_SIMULATOR_UDID' \
  CODE_SIGNING_ALLOWED=NO
```

也可用 **⌘U**。手动验收顺序建议为：首次播放 → 暂停再恢复 → 切换滤波和分析通道 → 从头播放 → 导入损坏 EDF → 重载样本 → 退后台确认没有自动续播。可启用 Scheme Diagnostics 中的 Thread Sanitizer 重跑并发测试。

## 数据与规格

`Resources/S001R04.edf` 为未修改的官方样本。SHA-256 为 `3d161f88e1c00632585287d2ce584c2bc0f08862438eb255ea8723e00fac693d`。macOS 校验命令为 `shasum -a 256 Resources/S001R04.edf`。完整出处、许可和论文引用见一并打包的 `Resources/DATA_NOTICE.txt`。

- [PhysioNet 数据集](https://physionet.org/content/eegmmidb/1.0.0/) · [原始 EDF](https://physionet.org/files/eegmmidb/1.0.0/S001/S001R04.edf) · [ODC-By 1.0 数据许可](https://physionet.org/content/eegmmidb/view-license/1.0.0/)
- [EDF](https://www.edfplus.info/specs/edf.html) · [EDF+](https://www.edfplus.info/specs/edfplus.html) · [Accelerate vDSP_fft_zipD](https://developer.apple.com/documentation/accelerate/vdsp_fft_zipd)
