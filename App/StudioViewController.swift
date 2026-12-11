import UIKit
import UniformTypeIdentifiers
import SnapKit

final class StudioViewController: UIViewController, UIDocumentPickerDelegate {
    @MainActor
    private final class DisplayLinkTarget: NSObject {
        weak var controller: StudioViewController?

        init(controller: StudioViewController) { self.controller = controller }

        @objc func tick(_ link: CADisplayLink) {
            // RunLoop 会保留 display link 的 target，弱引用让页面可以正常释放。
            guard let controller else { link.invalidate(); return }
            controller.displayWaveform(link)
        }
    }

    private let sourceInfo = UILabel()
    private let stateLabel = UILabel()
    private let eventLabel = UILabel()
    private let progress = UIProgressView(progressViewStyle: .default)
    private let play = UIButton(type: .system)
    private let restart = UIButton(type: .system)
    private let filter = UISegmentedControl(items: FilterMode.allCases.map(\.rawValue))
    private let spectrumChannel = UIButton(type: .system)
    private let summary = UILabel()
    private let bandLabels = UIStackView()
    private let waveform = WaveformView()
    private let spectrum = SpectrumView()

    private var source: EDFReplaySource?
    private var processor: EEGStreamProcessor?
    private var nextSequence = 0
    private var lead = 0
    private var currentFilterIndex = 0
    private var waveformClock = WaveformPlaybackClock()
    private var displayLink: CADisplayLink?
    private var lastReadout: (host: Double, recording: Double)?
    private var lastAnalysis = 0.0
    private var isExample = false
    private var playback: Task<Void, Never>?
    private var analysis: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var revision = UUID()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "EEG Studio"
        view.backgroundColor = StudioPalette.page
        view.tintColor = StudioPalette.accent
        buildLayout()
        let sample = UIAction(title: "内置 PhysioNet S001R04", image: UIImage(systemName: "waveform")) { [weak self] _ in
            self?.openSample()
        }
        let files = UIAction(title: "从文件导入 EDF", image: UIImage(systemName: "folder")) { [weak self] _ in
            self?.openPicker()
        }
        // iOS 26 的原生导航按钮自带玻璃背景和菜单过渡，由系统按背景调整文字对比度。
        let dataSourceItem = UIBarButtonItem(title: "数据源", image: nil, primaryAction: nil,
                                             menu: UIMenu(children: [sample, files]))
        if #unavailable(iOS 26) {
            dataSourceItem.tintColor = StudioPalette.accent
        }
        navigationItem.rightBarButtonItem = dataSourceItem
        openSample()
    }

    private func buildLayout() {
        let scroll = UIScrollView()
        view.addSubview(scroll)

        let scrollTop: ConstraintItem
        if #available(iOS 26, *) {
            // 让内容滚过系统导航栏后方。自动 inset 负责首屏安全区，顶部渐隐保持标题可读。
            scrollTop = view.snp.top
            scroll.contentInsetAdjustmentBehavior = .automatic
            setContentScrollView(scroll, for: .top)
            scroll.topEdgeEffect.style = .soft
        } else {
            scrollTop = view.safeAreaLayoutGuide.snp.top
        }
        scroll.snp.makeConstraints { make in
            make.top.equalTo(scrollTop)
            make.bottom.equalToSuperview()
            make.leading.trailing.equalTo(view.safeAreaLayoutGuide)
        }

        let content = UIStackView()
        content.axis = .vertical
        content.spacing = 14
        scroll.addSubview(content)
        let horizontalInset: CGFloat = 16
        content.snp.makeConstraints { make in
            // 内容边距相对可滚动区域，宽度相对可见区域，避免内容横向滚动。
            make.top.equalTo(scroll.contentLayoutGuide).offset(16)
            make.leading.trailing.equalTo(scroll.contentLayoutGuide).inset(horizontalInset)
            make.bottom.equalTo(scroll.contentLayoutGuide).inset(20)
            make.width.equalTo(scroll.frameLayoutGuide).offset(-2 * horizontalInset)
        }

        style(sourceInfo, .headline)
        style(stateLabel, .subheadline, color: StudioPalette.secondaryText)
        style(eventLabel, .footnote, color: StudioPalette.secondaryText)
        style(summary, .footnote, color: StudioPalette.secondaryText)
        let attribution = UILabel()
        style(attribution, .caption2, color: StudioPalette.secondaryText)
        attribution.text = "内置数据：Gerwin Schalk / PhysioNet EEGMMIDB v1.0.0 · ODC-By 1.0"

        // 播放与暂停复用同一个主按钮，功能切换由文字表达。实色按钮的文字按主题换色。
        var primary = UIButton.Configuration.filled()
        primary.baseBackgroundColor = StudioPalette.accent
        primary.baseForegroundColor = StudioPalette.onAccent
        play.configuration = primary

        // 次要操作保留系统按钮的尺寸和交互样式，背景使用确认的 10% 主色。
        var secondary = UIButton.Configuration.tinted()
        secondary.baseForegroundColor = StudioPalette.accent
        secondary.background.backgroundColor = StudioPalette.accentTint
        secondary.background.backgroundColorTransformer = nil
        restart.configuration = secondary
        restart.setTitle("从头播放", for: .normal)
        restart.addTarget(self, action: #selector(restartPlayback), for: .touchUpInside)
        play.addTarget(self, action: #selector(togglePlayback), for: .touchUpInside)
        filter.selectedSegmentIndex = 0
        filter.addTarget(self, action: #selector(changeFilter), for: .valueChanged)
        let controls = UIStackView(arrangedSubviews: [play, restart])
        controls.spacing = 8
        controls.distribution = .fillEqually
        controls.snp.makeConstraints { make in
            make.height.greaterThanOrEqualTo(44)
        }
        progress.accessibilityLabel = "回放进度"
        progress.progressTintColor = StudioPalette.accent
        progress.trackTintColor = StudioPalette.accentTint
        waveform.snp.makeConstraints { make in
            make.height.equalTo(280)
        }
        spectrum.snp.makeConstraints { make in
            make.height.equalTo(126)
        }
        spectrumChannel.configuration = secondary
        spectrumChannel.showsMenuAsPrimaryAction = true
        spectrumChannel.contentHorizontalAlignment = .leading
        bandLabels.axis = .vertical
        bandLabels.spacing = 4
        for item in [sourceInfo, stateLabel, progress, controls, filter, eventLabel,
                     section("多通道波形 · 最近 4 秒 · ±100 µV", waveform),
                     section("Welch 功率谱密度", spectrumChannel, summary, spectrum, bandLabels), attribution] {
            content.addArrangedSubview(item)
        }
        setState("正在加载…")
        updateButtons()
    }

    private func style(_ label: UILabel, _ style: UIFont.TextStyle, color: UIColor = StudioPalette.primaryText) {
        label.font = .preferredFont(forTextStyle: style)
        label.textColor = color
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
    }

    private func section(_ title: String, _ views: UIView...) -> UIView {
        let heading = UILabel()
        style(heading, .headline)
        heading.text = title
        heading.accessibilityTraits.insert(.header)
        let panel = UIStackView(arrangedSubviews: [heading] + views)
        panel.axis = .vertical
        panel.spacing = 8
        panel.isLayoutMarginsRelativeArrangement = true
        panel.layoutMargins = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        panel.backgroundColor = StudioPalette.panel
        panel.layer.cornerRadius = 12
        return panel
    }

    private func openSample() {
        guard let url = Bundle.main.url(forResource: "S001R04", withExtension: "edf") else {
            showError("未找到内置样本 S001R04.edf。")
            return
        }
        load(url, example: true)
    }

    private func openPicker() {
        pause()
        // 以副本导入；有些文件提供器仍返回需安全范围访问的 URL。
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        picker.delegate = self
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        guard url.pathExtension.lowercased() == "edf" else { showError("请选择 .edf 文件。"); return }
        load(url, example: false)
    }

    private func load(_ url: URL, example: Bool) {
        pause()
        loading?.cancel()
        setState("正在解析 EDF…")
        let token = UUID()
        revision = token
        // 文件读取和全记录解码不占用主线程。新加载会废弃旧结果。
        loading = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) { () throws -> EDFReplaySource in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let size = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard size.isRegularFile == true, let length = size.fileSize, length <= EDFFile.maxBytes else {
                    throw EEGError.invalidEDF("只支持不超过 64 MiB 的本地文件")
                }
                try Task.checkCancellation()
                let bytes = try Data(contentsOf: url)
                let edf = try EDFFile(data: bytes)
                try Task.checkCancellation()
                return try EDFReplaySource(file: edf, title: "\(url.lastPathComponent) · \(edf.kind.rawValue)")
            }
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled, self.revision == token else { return }
            self.loading = nil
            switch result {
            case .success(let source): self.install(source, example: example)
            case .failure(let error):
                self.setState(self.source == nil ? "未载入数据" : "已暂停")
                self.updateButtons()
                self.showError(error.localizedDescription)
            }
        }
        updateButtons()
    }

    private func install(_ source: EDFReplaySource, example: Bool) {
        self.source = source
        isExample = example
        let meta = source.metadata
        sourceInfo.text = "\(meta.title)   •   \(Int(meta.sampleRate.rounded())) Hz   •   显示 \(meta.channelNames.count) 通道"
        do { processor = try EEGStreamProcessor(metadata: meta) }
        catch {
            processor = nil
            setState("无法初始化信号处理")
            updateButtons()
            showError(error.localizedDescription)
            return
        }
        lead = 0
        currentFilterIndex = 0
        filter.selectedSegmentIndex = 0
        clearHistory()
        nextSequence = 0
        progress.progress = 0
        eventLabel.text = "事件 · 等待回放"
        waveform.configure(names: meta.channelNames, sampleRate: meta.sampleRate)
        rebuildChannelMenu()
        setState("就绪 · 点播放开始")
        updateButtons()
    }

    private func rebuildChannelMenu() {
        guard let names = source?.metadata.channelNames, names.indices.contains(lead) else { return }
        spectrumChannel.setTitle("分析通道  \(names[lead]) ▾", for: .normal)
        // 直接复用波形为该通道分配的动态色，导入非默认通道时也能和上方标签对应。
        spectrum.traceColor = waveform.color(forChannel: lead) ?? StudioPalette.accent
        let options = names.enumerated().map { index, name in
            UIAction(title: name, state: index == lead ? .on : .off) { [weak self] _ in
                guard let self else { return }
                self.lead = index
                self.clearAnalysis()
                self.rebuildChannelMenu()
                self.updateAnalysis(force: true)
            }
        }
        spectrumChannel.menu = UIMenu(title: "分析通道", children: options)
    }

    @objc private func togglePlayback() {
        if playback == nil { beginPlayback() } else { pause() }
    }

    @objc private func restartPlayback() {
        pause()
        nextSequence = 0
        progress.progress = 0
        eventLabel.text = "事件 · 等待回放"
        clearHistory()
        beginPlayback()
    }

    private func beginPlayback() {
        guard playback == nil, loading == nil, let source, processor != nil else { return }
        if nextSequence >= source.frameCount {
            nextSequence = 0
            progress.progress = 0
            clearHistory()
        }
        // Replaceable seam：控制器只从统一数据源接口接收 packet，不读取 EDF 字节或 BLE 分包。
        let input: any EEGDataSource = source
        let start = nextSequence
        playback = Task { [weak self] in
            do {
                for try await packet in input.packets(startingAt: start) {
                    guard let self, !Task.isCancelled else { return }
                    self.consume(packet)
                }
                guard let self, !Task.isCancelled else { return }
                self.playback = nil
                if let end = self.processor?.latest?.time {
                    self.waveformClock.finish(at: end)
                    self.waveform.advance(to: end)
                    self.updateReadout(at: end)
                }
                self.stopWaveformDisplay()
                self.updateAnalysis(force: true)
                self.progress.progress = 1
                self.progress.accessibilityValue = "100%"
                self.setState("回放结束")
                self.updateButtons()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.playback = nil
                self.stopWaveformDisplay()
                self.setState("回放中断")
                self.updateButtons()
                self.showError(error.localizedDescription)
            }
        }
        startWaveformDisplay()
        setState("回放中 · 1×")
        updateButtons()
    }

    func pause() {
        guard playback != nil else { return }
        playback?.cancel()
        playback = nil
        stopWaveformDisplay()
        if let time = waveformClock.time { updateReadout(at: time) }
        updateAnalysis(force: true)
        setState("已暂停")
        updateButtons()
    }

    func shutdown() {
        playback?.cancel()
        analysis?.cancel()
        loading?.cancel()
        stopWaveformDisplay()
    }

    @objc private func changeFilter() {
        guard FilterMode.allCases.indices.contains(filter.selectedSegmentIndex) else { return }
        let oldIndex = currentFilterIndex
        do {
            try processor?.changeFilter(FilterMode.allCases[filter.selectedSegmentIndex])
            currentFilterIndex = filter.selectedSegmentIndex
            resetWaveform()
            clearAnalysis()
        } catch {
            filter.selectedSegmentIndex = oldIndex
            showError(error.localizedDescription)
        }
    }

    private func consume(_ packet: EEGPacket) {
        guard let source, let processor, let last = packet.frames.last,
              last.sequence >= nextSequence, last.sequence < Int.max else { return }
        nextSequence = last.sequence + 1
        let result = processor.append(packet)
        if result.discontinuity {
            resetWaveform()
            clearAnalysis()
        }
        if let first = result.frames.first, let last = result.frames.last {
            waveformClock.receive(first: first.time, last: last.time, next: source.timestamp(of: nextSequence),
                                  sampleInterval: 1 / source.metadata.sampleRate, hostTime: CACurrentMediaTime())
            waveform.append(result.frames)
        }
        updateAnalysis(force: false)
    }

    private func clearHistory() {
        processor?.reset()
        resetWaveform()
        clearAnalysis()
    }

    private func resetWaveform() {
        waveformClock = WaveformPlaybackClock()
        waveform.reset()
        lastReadout = nil
    }

    private func startWaveformDisplay() {
        let link = CADisplayLink(target: DisplayLinkTarget(controller: self), selector: #selector(DisplayLinkTarget.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopWaveformDisplay() {
        displayLink?.invalidate()
        displayLink = nil
        waveformClock.pause()
    }

    private func displayWaveform(_ link: CADisplayLink) {
        let hostTime = link.targetTimestamp
        if let time = waveformClock.advance(hostTime: hostTime) { waveform.advance(to: time) }
        // 进度和标注跟随同一显示时间，降低文字更新频率，避免滚动画面额外触发布局。
        guard let time = waveformClock.time else { return }
        if let lastReadout, time == lastReadout.recording || hostTime - lastReadout.host < 0.1 { return }
        lastReadout = (hostTime, time)
        updateReadout(at: time)
    }

    private func clearAnalysis() {
        analysis?.cancel()
        analysis = nil
        lastAnalysis = 0
        spectrum.value = nil
        summary.text = "等待连续样本…"
        bandLabels.arrangedSubviews.forEach { $0.removeFromSuperview() }
    }

    private func updateReadout(at time: Double) {
        guard let source else { return }
        if let duration = source.metadata.duration, duration > 0 {
            progress.progress = Float(min(1, max(0, time / duration)))
            progress.accessibilityValue = String(format: "%.0f%%", 100 * progress.progress)
            stateLabel.text = String(format: "%@ · %.2f / %.2f s", playback == nil ? "暂停" : "1×", time, duration)
        }
        showEvent(at: time, events: source.events)
    }

    private func updateAnalysis(force: Bool) {
        guard let source, let processor, processor.latest != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard (force || now - lastAnalysis >= 0.5), analysis == nil else { return }
        // 默认 256 点，低采样率用更短窗口，高采样率放大窗口，最多 4096 点。
        let rate = source.metadata.sampleRate
        let exponent = min(12, max(4, Int(log2(rate * 1.6).rounded())))
        let n = 1 << exponent
        let frames = processor.snapshot()
        guard frames.count >= n else {
            summary.text = "等待连续样本 · \(frames.count)/\(n)"
            return
        }
        lastAnalysis = now
        let lead = self.lead
        let values = frames.map { $0.microvolts[lead] }
        analysis = Task { [weak self] in
            let job = Task.detached(priority: .utility) { try WelchPSD.compute(values, sampleRate: rate, size: n) }
            let result = await job.result
            guard let self, !Task.isCancelled else { return }
            self.analysis = nil
            switch result {
            case .success(let value): self.renderSpectrum(value, n: n)
            case .failure(let error): self.summary.text = error.localizedDescription
            }
        }
    }

    private func showEvent(at time: Double, events: [EDFEvent]) {
        var low = 0, high = events.count
        while low < high {
            let mid = (low + high) / 2
            if events[mid].onset <= time { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { eventLabel.text = "事件 · 无"; return }
        let event = events[low - 1]
        if let duration = event.duration, duration > 0, time >= event.onset + duration {
            eventLabel.text = "事件 · 无"; return
        }
        let names = ["T0": "休息", "T1": "想象左拳", "T2": "想象右拳"]
        let text = isExample ? (names[event.text].map { "\(event.text) · \($0)" } ?? event.text) : event.text
        eventLabel.text = "事件 · \(text) @ " + String(format: "%.2f s", event.onset)
    }

    private func renderSpectrum(_ value: Spectrum, n: Int) {
        spectrum.value = value
        let peak = value.peakHz.map { String(format: "%.2f Hz", $0) } ?? "—"
        summary.text = String(format: "峰值 %@ · 窗长 %d · Δf %.3f Hz · PSD 单位 µV²/Hz", peak, n, value.df)
        let bands = value.bandPowers()
        if bandLabels.arrangedSubviews.count != bands.count {
            for _ in bands {
                let label = UILabel()
                style(label, .caption1)
                bandLabels.addArrangedSubview(label)
            }
        }
        for (view, band) in zip(bandLabels.arrangedSubviews, bands) {
            (view as? UILabel)?.text = String(format: "%@   %.2f µV²   ·   %.1f%%", band.name, band.power, band.relative * 100)
        }
    }

    private func setState(_ text: String) { stateLabel.text = text }
    private func updateButtons() {
        let ready = source != nil && processor != nil && loading == nil
        play.setTitle(playback == nil ? "播放" : "暂停", for: .normal)
        play.isEnabled = ready
        restart.isEnabled = ready
        filter.isEnabled = ready
        spectrumChannel.isEnabled = ready
    }

    private func showError(_ message: String) {
        let alert = UIAlertController(title: "无法完成操作", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "确定", style: .default))
        if viewIfLoaded?.window != nil, presentedViewController == nil { present(alert, animated: true) }
        else { setState(message) }
    }
}
