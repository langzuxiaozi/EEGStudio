import UIKit

/// 色值取自已确认的中国色卡。保留动态 UIColor，交给每个视图按自身外观解析。
enum StudioPalette {
    static let page = themed(light: 0xE0E7EF, dark: 0x0B1026)
    static let panel = themed(light: 0xF8F8F8, dark: 0x2B3846)
    static let primaryText = themed(light: 0x0F1A20, dark: 0xF2F3F4)
    static let secondaryText = themed(light: 0x4B5F6D, dark: 0xC8D3D7)
    static let accent = themed(light: 0x2E5D4A, dark: 0xA7D0C8)
    static let onAccent = themed(light: 0xF8F8F8, dark: 0x0F1A20)

    // 先用控件的 trait 解析底色，再加透明度，确保深浅色切换后采用各自的底色。
    static let accentTint = UIColor { traits in
        accent.resolvedColor(with: traits).withAlphaComponent(0.10)
    }
    static let grid = UIColor { traits in
        secondaryText.resolvedColor(with: traits).withAlphaComponent(traits.userInterfaceStyle == .dark ? 0.20 : 0.30)
    }

    private static let channels: [(name: String, color: UIColor)] = [
        ("C3", themed(light: 0x2A5C82, dark: 0x8EC4E9)), // 黛蓝 / 滢蓝
        ("Cz", themed(light: 0x8B5D33, dark: 0xD8C37C)), // 皮弁 / 槐黄
        ("C4", themed(light: 0x5E3C7B, dark: 0xB8A5D2)), // 黛紫 / 霜紫
        ("O1", themed(light: 0x4A6741, dark: 0x8DB67A)), // 松绿 / 荠麦绿
        ("Oz", themed(light: 0x9D4E5C, dark: 0xE4B5C4)), // 胭脂泪 / 烟粉
        ("O2", themed(light: 0x2F4F4F, dark: 0x7AB9C1)) // 鸦青色 / 缥碧
    ]

    static func channelColors(for names: [String]) -> [UIColor] {
        // 导入 EDF 时通道可能缺失、重排或重名。先给已知通道预留颜色，再顺序分配剩余色。
        var available = Set(channels.indices)
        let matches = names.map { name -> Int? in
            guard let index = channels.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }),
                  available.remove(index) != nil else { return nil }
            return index
        }
        var fallback = available.sorted().makeIterator()
        return matches.enumerated().map { offset, match in
            channels[match ?? fallback.next() ?? offset % channels.count].color
        }
    }

    private static func themed(light: UInt32, dark: UInt32) -> UIColor {
        UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((rgb >> 16) & 0xFF) / 255,
                           green: CGFloat((rgb >> 8) & 0xFF) / 255,
                           blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        }
    }
}

final class WaveformView: UIView {
    nonisolated private static let windowDuration = 4.0

    private struct Geometry: Equatable {
        let plot: CGRect
        let scale: CGFloat

        var pointsPerSecond: CGFloat { plot.width / WaveformView.windowDuration }
    }

    private final class Tile {
        let index: Int
        let start: Double
        let layer = CALayer()
        var frames: [EEGFrame] = []

        init(index: Int, start: Double) {
            self.index = index
            self.start = start
        }
    }

    private let clipLayer = CALayer()
    private let contentLayer = CALayer()
    private var channelColors: [UIColor] = []
    private var names: [String] = []
    private var tiles: [Tile] = []
    private var tileDuration = 0.5
    private var origin: Double?
    private var displayTime: Double?
    private var geometry: Geometry?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        isOpaque = false
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityLabel = "最近四秒多通道波形"
        clipLayer.masksToBounds = true
        clipLayer.isHidden = true
        clipLayer.addSublayer(contentLayer)
        layer.addSublayer(clipLayer)
        if #available(iOS 17, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) {
                (view: WaveformView, _: UITraitCollection) in view.invalidateAppearance()
            }
        }
    }

    func configure(names: [String], sampleRate: Double) {
        reset()
        self.names = names
        channelColors = StudioPalette.channelColors(for: names)
        // 低采样率时让相邻点最多跨一个分块边界，才能用边界两侧各一个样本精确接线。
        tileDuration = max(0.5, 2 / sampleRate)
        invalidateAppearance()
    }

    func color(forChannel index: Int) -> UIColor? {
        channelColors.indices.contains(index) ? channelColors[index] : nil
    }

    func reset() {
        origin = nil
        displayTime = nil
        clipLayer.isHidden = true
        for tile in tiles { tile.layer.removeFromSuperlayer() }
        tiles.removeAll(keepingCapacity: true)
    }

    func append(_ frames: [EEGFrame]) {
        guard let first = frames.first else { return }
        let origin = self.origin ?? first.time
        self.origin = origin
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for frame in frames {
            let offset = frame.time - origin
            guard let index = Int(exactly: floor(offset / tileDuration)) else { continue }
            if let current = tiles.last, current.index == index {
                current.frames.append(frame)
                continue
            }

            let tile = Tile(index: index, start: origin + Double(index) * tileDuration)
            if let previous = tiles.last, let last = previous.frames.last {
                // 两块共享跨界线段，各自在自己的位图边缘裁剪，边界既不断线也不重复覆盖。
                tile.frames.append(last)
                previous.frames.append(frame)
                rasterize(previous)
            }
            tile.frames.append(frame)
            tiles.append(tile)
            contentLayer.addSublayer(tile.layer)
        }
        if let tail = tiles.last { rasterize(tail) }
        CATransaction.commit()
    }

    func advance(to time: Double) {
        guard displayTime != time else { return }
        displayTime = time
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 按显示位置回收，给 4 秒窗口保留真实数据与显示缓冲之间的余量。
        let leftEdge = time - Self.windowDuration
        let previousStart = tiles.first?.start
        while let first = tiles.first, first.start + tileDuration < leftEdge {
            tiles.removeFirst().layer.removeFromSuperlayer()
        }
        if let geometry, let start = tiles.first?.start, start != previousStart {
            // 以最左缓存块为坐标原点，长录制也能保持亚像素移动精度。这里只改图层坐标。
            for tile in tiles { position(tile, in: geometry, relativeTo: start) }
        }
        updateScrollPosition()
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let next = bounds.width > 60 && bounds.height > 9
            ? Geometry(plot: CGRect(x: 45, y: 4, width: bounds.width - 47, height: bounds.height - 9),
                       scale: max(1, contentScaleFactor)) : nil
        guard geometry != next else { return }
        geometry = next
        setNeedsDisplay()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let next {
            clipLayer.frame = next.plot
            contentLayer.bounds = clipLayer.bounds
            contentLayer.position = CGPoint(x: clipLayer.bounds.midX, y: clipLayer.bounds.midY)
            for tile in tiles { rasterize(tile) }
        }
        updateScrollPosition()
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        setNeedsLayout()
    }

    @available(iOS, introduced: 8.0, deprecated: 17.0)
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 17), traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            invalidateAppearance()
        }
    }

    private func invalidateAppearance() {
        // CGImage 已烘焙曲线颜色。外观改变时让所有可见分块按新配色重建，包括暂停状态。
        geometry = nil
        setNeedsLayout()
        setNeedsDisplay()
    }

    private func updateScrollPosition() {
        guard let geometry, let start = tiles.first?.start, let displayTime else {
            clipLayer.isHidden = true
            return
        }
        let offset = geometry.plot.width - (displayTime - start) * geometry.pointsPerSecond
        contentLayer.setAffineTransform(CGAffineTransform(translationX: offset, y: 0))
        clipLayer.isHidden = false
    }

    // UIView 的背板仅保存网格和通道标签。移动波形只更新容器图层的变换。
    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), let geometry, !names.isEmpty else { return }
        let plot = geometry.plot
        context.setStrokeColor(StudioPalette.grid.resolvedColor(with: traitCollection).cgColor)
        context.setLineWidth(0.5)
        for tick in 0...4 {
            let x = plot.minX + plot.width * CGFloat(tick) / 4
            context.move(to: CGPoint(x: x, y: plot.minY))
            context.addLine(to: CGPoint(x: x, y: plot.maxY))
        }
        let lane = plot.height / CGFloat(names.count)
        for index in names.indices {
            let mid = plot.minY + lane * (CGFloat(index) + 0.5)
            context.move(to: CGPoint(x: plot.minX, y: mid))
            context.addLine(to: CGPoint(x: plot.maxX, y: mid))
        }
        context.strokePath()

        let font = UIFont.monospacedSystemFont(ofSize: 10, weight: .medium)
        for index in names.indices {
            let mid = plot.minY + lane * (CGFloat(index) + 0.5)
            let color = channelColors[index].resolvedColor(with: traitCollection)
            (names[index] as NSString).draw(in: CGRect(x: 0, y: mid - 7, width: plot.minX - 3, height: 14),
                                            withAttributes: [.font: font, .foregroundColor: color])
        }
    }

    private func rasterize(_ tile: Tile) {
        guard let geometry, let start = tiles.first?.start, !names.isEmpty else { return }
        let width = geometry.pointsPerSecond * tileDuration
        let size = CGSize(width: width, height: geometry.plot.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = geometry.scale
        format.preferredRange = .standard
        // 分块在主线程串行发布，位图生成后只读。每包通常只画尾块，已完成块由合成器复用。
        let image = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            drawTile(tile, geometry: geometry, in: renderer.cgContext)
        }
        guard let bitmap = image.cgImage else { return }
        tile.layer.contentsScale = geometry.scale
        // 位图宽高向上取整到物理像素，只映射实际绘图区域，避免分块被拉伸。
        tile.layer.contentsRect = CGRect(x: 0, y: 0, width: min(1, width * geometry.scale / CGFloat(bitmap.width)),
                                         height: min(1, size.height * geometry.scale / CGFloat(bitmap.height)))
        position(tile, in: geometry, relativeTo: start)
        tile.layer.contents = bitmap
    }

    private func position(_ tile: Tile, in geometry: Geometry, relativeTo start: Double) {
        let pointsPerSecond = geometry.pointsPerSecond
        tile.layer.frame = CGRect(x: (tile.start - start) * pointsPerSecond, y: 0,
                                  width: pointsPerSecond * tileDuration, height: geometry.plot.height)
    }

    private func drawTile(_ tile: Tile, geometry: Geometry, in context: CGContext) {
        let lane = geometry.plot.height / CGFloat(names.count)
        let pointsPerSecond = geometry.pointsPerSecond
        for index in names.indices {
            let mid = lane * (CGFloat(index) + 0.5)
            context.saveGState()
            context.clip(to: CGRect(x: 0, y: mid - lane / 2,
                                    width: pointsPerSecond * tileDuration, height: lane))
            context.setStrokeColor(channelColors[index].resolvedColor(with: traitCollection).cgColor)
            context.setLineWidth(1)
            context.setLineJoin(.bevel)
            var column: Int?
            var x: CGFloat = 0
            var lo: CGFloat = mid, hi: CGFloat = mid, firstY: CGFloat = mid, lastY: CGFloat = mid
            var hasPath = false
            // 像素列固定在采样时间轴上。用连续路径串联首尾，在同一列保留振幅极值。
            func flush() {
                guard column != nil else { return }
                let entry = CGPoint(x: x, y: firstY)
                if hasPath { context.addLine(to: entry) } else { context.move(to: entry) }
                if lo < hi {
                    context.addLine(to: CGPoint(x: x, y: lo))
                    context.addLine(to: CGPoint(x: x, y: hi))
                    context.addLine(to: CGPoint(x: x, y: lastY))
                }
                hasPath = true
            }
            for frame in tile.frames where frame.microvolts.indices.contains(index) {
                let sampleX = (frame.time - tile.start) * pointsPerSecond
                guard let sampleColumn = Int(exactly: floor(sampleX * geometry.scale)) else { continue }
                let amplitude = CGFloat(max(-100, min(100, frame.microvolts[index])))
                let y = mid - amplitude / 100 * lane * 0.45
                if sampleColumn != column {
                    flush()
                    column = sampleColumn
                    x = sampleX
                    lo = y
                    hi = y
                    firstY = y
                } else {
                    lo = min(lo, y)
                    hi = max(hi, y)
                }
                lastY = y
            }
            flush()
            context.strokePath()
            context.restoreGState()
        }
    }
}

final class SpectrumView: UIView {
    var value: Spectrum? { didSet { setNeedsDisplay() } }
    var traceColor = StudioPalette.accent { didSet { setNeedsDisplay() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        isOpaque = false
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityLabel = "功率谱密度图"
        // 暂停时频谱没有新数据触发绘制，单独监听外观变化以更新已有图像。
        if #available(iOS 17, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) {
                (view: SpectrumView, _: UITraitCollection) in view.setNeedsDisplay()
            }
        }
    }

    @available(iOS, introduced: 8.0, deprecated: 17.0)
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 17), traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            setNeedsDisplay()
        }
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), let value, value.density.count > 1,
              bounds.width > 65, bounds.height > 30 else { return }
        let plot = CGRect(x: 45, y: 6, width: bounds.width - 52, height: bounds.height - 25)
        let maxHz = min(65, Double(value.density.count - 1) * value.df)
        let maxBin = min(value.density.count - 1, Int(maxHz / value.df))
        let db = value.density.prefix(maxBin + 1).map { 10 * log10(max(1e-12, $0)) }
        let high = max(-80, (db.max() ?? 0) + 4)
        let low = high - 60
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedSystemFont(ofSize: 9, weight: .regular),
            .foregroundColor: StudioPalette.secondaryText.resolvedColor(with: traitCollection)
        ]
        context.setStrokeColor(StudioPalette.grid.resolvedColor(with: traitCollection).cgColor)
        context.setLineWidth(0.5)
        for tick in 0...3 {
            let y = plot.minY + plot.height * CGFloat(tick) / 3
            context.move(to: CGPoint(x: plot.minX, y: y))
            context.addLine(to: CGPoint(x: plot.maxX, y: y))
            let label = String(format: "%.0f dB", high - Double(tick) * 20)
            (label as NSString).draw(at: CGPoint(x: 0, y: y - 5), withAttributes: attributes)
        }
        context.strokePath()
        let axis = String(format: "%.1f Hz", maxHz)
        let axisWidth = (axis as NSString).size(withAttributes: attributes).width
        ("0 Hz" as NSString).draw(at: CGPoint(x: plot.minX, y: plot.maxY + 3), withAttributes: attributes)
        (axis as NSString).draw(at: CGPoint(x: plot.maxX - axisWidth, y: plot.maxY + 3), withAttributes: attributes)
        context.setStrokeColor(traceColor.resolvedColor(with: traitCollection).cgColor)
        context.setLineWidth(1.5)
        for (index, valueDB) in db.enumerated() {
            let x = plot.minX + plot.width * CGFloat(Double(index) * value.df / maxHz)
            let y = plot.minY + plot.height * CGFloat((high - max(low, valueDB)) / 60)
            let point = CGPoint(x: x, y: y)
            if index == 0 { context.move(to: point) } else { context.addLine(to: point) }
        }
        context.strokePath()
    }
}
