import Foundation
import Dispatch

struct EEGMetadata: Sendable {
    let title: String
    let channelNames: [String]
    let sampleRate: Double
    let duration: Double?
}

struct EEGFrame: Sendable {
    let sequence: Int
    let time: Double
    let microvolts: [Float]
}

struct EEGPacket: Sendable {
    let frames: [EEGFrame]
}

/// 一个订阅对应一条有界数据流，取消消费时生产者必须停止发送。
/// 按序号递增交付；同一流内通道顺序、单位（µV）和标称采样率不可改变。
protocol EEGDataSource: Sendable {
    var metadata: EEGMetadata { get }
    func packets(startingAt sequence: Int) -> AsyncThrowingStream<EEGPacket, any Error>
}

/// 硬件适配器可实现此协议。BLE 实时流订阅只接受 0（从当前时刻开始，不支持回放定位）。
/// 真实设备适配负责扫描、连接、厂商分包/序号、设备时钟换算；协议层不猜测设备格式。
protocol BLEEEGDataSource: EEGDataSource {
    func disconnect() async
}

struct EDFReplaySource: EEGDataSource {
    let metadata: EEGMetadata
    let events: [EDFEvent]
    private let recordStarts: [Double]
    private let samplesPerRecord: Int
    private let columns: [[Float]]
    var frameCount: Int { recordStarts.count * samplesPerRecord }

    init(file: EDFFile, title: String, selected: [Int]? = nil) throws {
        let electrical = file.channels.indices.filter {
            !file.channels[$0].isAnnotation && file.channels[$0].microvoltFactor != nil
        }
        let preferred = ["C3", "Cz", "C4", "O1", "Oz", "O2"].compactMap { name in
            electrical.first { Self.displayName(file.channels[$0].label).caseInsensitiveCompare(name) == .orderedSame }
        }
        let lead = preferred.first ?? electrical.first
        let defaultSelection: [Int] = lead.map { first in
            let equalRate = (preferred + electrical.filter { !preferred.contains($0) }).filter {
                file.channels[$0].samplesPerRecord == file.channels[first].samplesPerRecord
            }
            return Array(equalRate.prefix(6))
        } ?? []
        let selection = selected ?? defaultSelection
        guard let first = selection.first, selection.count <= 6, Set(selection).count == selection.count,
              selection.allSatisfy({ electrical.contains($0) }) else {
            throw EEGError.unsupported("请选择 1～6 个可换算为微伏的电压通道")
        }
        let count = file.channels[first].samplesPerRecord
        let rate = Double(count) / file.secondsPerRecord
        guard selection.allSatisfy({ file.channels[$0].samplesPerRecord == count }),
              (1...4_000).contains(rate) else {
            throw EEGError.unsupported("回放需要同采样率通道（1～4000 Hz）")
        }
        guard count * file.recordStarts.count <= 12_000_000 / selection.count else {
            throw EEGError.unsupported("所选通道的解码数据超过 Demo 内存上限")
        }
        self.samplesPerRecord = count
        self.recordStarts = file.recordStarts
        self.columns = try selection.map { index in
            guard let factor = file.channels[index].microvoltFactor else {
                throw EEGError.invalidSignal("通道单位不可换算")
            }
            return try file.samples(channel: index, records: 0..<file.recordStarts.count, multiplier: factor)
        }
        self.events = file.events
        self.metadata = EEGMetadata(title: title,
                                    channelNames: selection.map { Self.displayName(file.channels[$0].label) },
                                    sampleRate: rate, duration: file.duration)
    }

    private static func displayName(_ label: String) -> String {
        let name = label.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return name.isEmpty ? "未命名" : name
    }

    func timestamp(of sequence: Int) -> Double? {
        guard (0..<frameCount).contains(sequence) else { return nil }
        return recordStarts[sequence / samplesPerRecord] + Double(sequence % samplesPerRecord) / metadata.sampleRate
    }

    func packets(startingAt sequence: Int) -> AsyncThrowingStream<EEGPacket, any Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(8)) { continuation in
            guard sequence >= 0, sequence <= frameCount else {
                continuation.finish(throwing: EEGError.invalidSignal("回放序号超出范围"))
                return
            }
            guard let firstTime = timestamp(of: sequence) else { continuation.finish(); return }
            let task = Task.detached(priority: .userInitiated) {
                let anchor = DispatchTime.now().uptimeNanoseconds
                let batchSize = max(1, Int((metadata.sampleRate / 25).rounded()))
                var next = sequence
                do {
                    while next < frameCount {
                        try Task.checkCancellation()
                        // 批次不跨 EDF 记录，EDF+D 的真实空档由各记录时间戳决定。
                        let endOfRecord = (next / samplesPerRecord + 1) * samplesPerRecord
                        let end = min(next + batchSize, endOfRecord)
                        guard let finalTime = timestamp(of: end - 1) else { break }
                        let due = UInt64(max(0, finalTime - firstTime) * 1_000_000_000)
                        let elapsed = DispatchTime.now().uptimeNanoseconds - anchor
                        if due > elapsed { try await Task.sleep(nanoseconds: due - elapsed) }
                        try Task.checkCancellation()
                        var frames = [EEGFrame]()
                        frames.reserveCapacity(end - next)
                        for index in next..<end {
                            if let time = timestamp(of: index) {
                                frames.append(EEGFrame(sequence: index, time: time, microvolts: columns.map { $0[index] }))
                            }
                        }
                        if case .terminated = continuation.yield(EEGPacket(frames: frames)) { return }
                        next = end
                    }
                    continuation.finish()
                } catch {
                    // 消费者离开时，取消不是用户可见的回放错误。
                    if Task.isCancelled { continuation.finish() }
                    else { continuation.finish(throwing: error) }
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }
}

/// 单调显示时钟只在开始一段连续回放时对齐一次。后续发包更新数据边界，不重设滚动节奏。
struct WaveformPlaybackClock {
    private static let displayBuffer = 0.060
    private var anchor: (host: Double, recording: Double)?
    private var limit: Double?
    private(set) var time: Double?

    mutating func receive(first: Double, last: Double, next: Double?, sampleInterval: Double, hostTime: Double) {
        if anchor == nil {
            // 恢复播放时延续暂停位置。首包已经覆盖的一段采样时间也计入缓冲。
            let start = time ?? first
            let wait = max(0, Self.displayBuffer - (last - start))
            anchor = (hostTime + wait, start)
        }

        // 低采样率下两点间也可匀速移动，曲线只画已收到的点。真实空档停在上一段最后一点。
        let contiguousNext: Double? = next.flatMap { abs($0 - last - sampleInterval) <= 0.25 * sampleInterval ? $0 : nil }
        limit = contiguousNext ?? last
    }

    /// 返回需要提交给视图的新位置。调度短暂中断后直接追到按时间算出的目标位置。
    mutating func advance(hostTime: Double) -> Double? {
        guard let anchor, let limit, hostTime >= anchor.host else { return nil }
        let nextTime = min(limit, anchor.recording + (hostTime - anchor.host))
        if let time, nextTime <= time { return nil }
        time = nextTime
        return nextTime
    }

    mutating func pause() { anchor = nil }

    mutating func finish(at end: Double) {
        time = end
        pause()
    }
}
