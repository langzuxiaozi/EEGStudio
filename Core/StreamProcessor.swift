import Foundation

/// EDF 回放和 BLE 都可共用这段信号处理。由调用者在单个队列或 actor 上串行驱动，
/// 快照底层仍使用线程安全的 RingBuffer；不允许跨断点估计频谱。
final class EEGStreamProcessor {
    private let metadata: EEGMetadata
    private let ring: RingBuffer<EEGFrame>
    private var bank: FilterBank
    private(set) var latest: EEGFrame?
    private var needsReset = false

    init(metadata: EEGMetadata, mode: FilterMode = .raw) throws {
        guard (1...4_000).contains(metadata.sampleRate),
              (1...256).contains(metadata.channelNames.count),
              let ring = RingBuffer<EEGFrame>(capacity: Int(ceil(metadata.sampleRate * 4)) + 1) else {
            throw EEGError.invalidSignal("数据源的采样率或通道数无效")
        }
        self.metadata = metadata
        self.ring = ring
        self.bank = try FilterBank(mode: mode, rate: metadata.sampleRate, channelCount: metadata.channelNames.count)
    }

    func changeFilter(_ mode: FilterMode) throws {
        // 先创建配置，再替换旧状态。配置失败时维持原始状态。
        bank = try FilterBank(mode: mode, rate: metadata.sampleRate, channelCount: metadata.channelNames.count)
        reset()
    }

    func reset() {
        bank.reset()
        ring.removeAll()
        latest = nil
        needsReset = false
    }

    /// 只交付本批最终留在环形缓冲中的已处理样本，绘图可以增量消费这些样本。
    /// discontinuity 表示旧的波形和 PSD 历史已失效，包括断点发生在同一批次内部的情况。
    @discardableResult
    func append(_ packet: EEGPacket) -> (frames: [EEGFrame], discontinuity: Bool) {
        let step = 1 / metadata.sampleRate
        var processed = [EEGFrame]()
        processed.reserveCapacity(packet.frames.count)
        var discontinuity = false
        for frame in packet.frames {
            guard frame.sequence >= 0, frame.time.isFinite else { continue }
            if let latest, frame.sequence <= latest.sequence || frame.time <= latest.time { continue }
            let gap = latest.map { frame.sequence - $0.sequence != 1 || abs(frame.time - $0.time - step) > 0.25 * step } ?? false
            if gap || needsReset {
                bank.reset()
                ring.removeAll()
                processed.removeAll(keepingCapacity: true)
                needsReset = false
                discontinuity = true
            }
            latest = frame
            if let value = bank.process(frame) {
                processed.append(value)
            } else {
                ring.removeAll()
                processed.removeAll(keepingCapacity: true)
                needsReset = true
                discontinuity = true
            }
        }
        ring.append(contentsOf: processed)
        return (processed, discontinuity)
    }

    func snapshot() -> [EEGFrame] { ring.snapshot() }
}
