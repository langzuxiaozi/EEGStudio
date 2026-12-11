import Foundation

enum EEGError: LocalizedError, Sendable {
    case invalidEDF(String), unsupported(String), invalidSignal(String)
    var errorDescription: String? {
        switch self {
        case .invalidEDF(let reason): return "EDF 文件无效（\(reason)）"
        case .unsupported(let reason): return "不支持（\(reason)）"
        case .invalidSignal(let reason): return "无法处理信号（\(reason)）"
        }
    }
}

struct EDFEvent: Equatable, Sendable {
    let onset: Double
    let duration: Double?
    let text: String
}

/// 原版 EDF 和 EDF+ 均使用 16 位小端整数。EDF+ 的标注通道例外，按原始字节读取。
struct EDFFile: Sendable {
    enum Kind: String, Sendable { case edf = "EDF", continuous = "EDF+C", discontinuous = "EDF+D" }

    struct Channel: Sendable {
        let label: String
        let unit: String
        let samplesPerRecord: Int
        let isAnnotation: Bool
        let byteOffset: Int
        let physicalMin: Double
        let digitalMin: Int
        let gain: Double

        var microvoltFactor: Double? {
            switch unit.lowercased() {
            case "uv", "µv", "μv": return 1
            case "mv": return 1_000
            case "v": return 1_000_000
            case "nv": return 0.001
            default: return nil
            }
        }
    }

    static let maxBytes = 64 * 1_024 * 1_024
    let kind: Kind
    let channels: [Channel]
    let secondsPerRecord: Double
    let recordStarts: [Double]
    let events: [EDFEvent]
    private let bytes: Data
    private let headerSize: Int
    private let recordBytes: Int

    var duration: Double { (recordStarts.last ?? 0) + secondsPerRecord }

    init(data: Data) throws {
        guard (256...Self.maxBytes).contains(data.count) else {
            throw EEGError.invalidEDF("文件不足 256 字节或超过 64 MiB")
        }
        // Data 切片的 startIndex 可能不是 0，通过相对位置读取固定宽度 ASCII 字段。
        func field(_ start: Int, _ length: Int) throws -> String {
            let lower = data.startIndex + start
            let slice = data[lower..<(lower + length)]
            guard slice.allSatisfy({ (32...126).contains($0) }) else {
                throw EEGError.invalidEDF("文件头包含非 ASCII 字段")
            }
            return String(decoding: slice, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
        guard try field(0, 8) == "0" else { throw EEGError.unsupported("只支持 EDF/EDF+，不支持 BDF") }
        guard let count = Int(try field(252, 4)), (1...256).contains(count),
              let header = Int(try field(184, 8)), header == 256 + 256 * count, header <= data.count,
              let seconds = Double(try field(244, 8)), seconds.isFinite, seconds >= 0, seconds <= 86_400,
              let declared = Int(try field(236, 8)), declared >= -1 else {
            throw EEGError.invalidEDF("通道数量、头长度、记录数量或记录时长不合法")
        }

        let mode = try field(192, 44)
        let format: Kind
        if mode.hasPrefix("EDF+C") { format = .continuous }
        else if mode.hasPrefix("EDF+D") { format = .discontinuous }
        else if mode.hasPrefix("EDF+") { throw EEGError.unsupported("未知 EDF+ 类型") }
        else { format = .edf }

        // 信号头是按字段分组存放，不是每个通道连续占 256 字节。
        func signalField(_ group: Int, _ width: Int, _ channel: Int) throws -> String {
            try field(256 + group * count + width * channel, width)
        }
        var items: [Channel] = []
        var stride = 0
        for idx in 0..<count {
            let label = try signalField(0, 16, idx)
            let annotation = label == "EDF Annotations"
            let unit = try signalField(96, 8, idx)
            guard let size = Int(try signalField(216, 8, idx)), (1...1_000_000).contains(size),
                  let pMin = Double(try signalField(104, 8, idx)),
                  let pMax = Double(try signalField(112, 8, idx)),
                  let dMin = Int(try signalField(120, 8, idx)),
                  let dMax = Int(try signalField(128, 8, idx)),
                  (Int(Int16.min)...Int(Int16.max)).contains(dMin),
                  (Int(Int16.min)...Int(Int16.max)).contains(dMax),
                  dMax > dMin, pMax != pMin, pMin.isFinite, pMax.isFinite,
                  (pMax - pMin).isFinite else {
                throw EEGError.invalidEDF("通道 \(idx + 1) 的采样数或标定量程不合法")
            }
            items.append(Channel(label: label, unit: unit, samplesPerRecord: size,
                                 isAnnotation: annotation, byteOffset: stride,
                                 physicalMin: pMin, digitalMin: dMin, gain: (pMax - pMin) / Double(dMax - dMin)))
            stride += size * 2
        }

        let payload = data.count - header
        let actual = payload / stride
        guard payload % stride == 0, declared == -1 || declared == actual, (1...100_000).contains(actual) else {
            throw EEGError.invalidEDF("文件截断、记录数不匹配或超出 Demo 上限")
        }

        let talChannels = items.filter(\.isAnnotation)
        if (format != .edf && talChannels.isEmpty) || (format == .edf && !talChannels.isEmpty) {
            throw EEGError.invalidEDF("格式与 EDF Annotations 信号不匹配")
        }
        if seconds == 0, format != .discontinuous || items.contains(where: { !$0.isAnnotation }) {
            throw EEGError.unsupported("此 Demo 仅支持 EDF+D 的零时长纯标注记录")
        }

        var starts = [Double]()
        starts.reserveCapacity(actual)
        var annotations = [EDFEvent]()
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for record in 0..<actual {
                if record.isMultiple(of: 32) { try Task.checkCancellation() }
                let offset = header + record * stride
                var clock: Double?
                for (index, channel) in talChannels.enumerated() {
                    let lower = offset + channel.byteOffset
                    let tal = try Self.parseTAL(raw[lower..<(lower + channel.samplesPerRecord * 2)],
                                                needsClock: index == 0)
                    if index == 0 { clock = tal.clock }
                    guard annotations.count + tal.events.count <= 200_000 else {
                        throw EEGError.unsupported("标注事件超过 20 万条")
                    }
                    annotations.append(contentsOf: tal.events)
                }
                let start = clock ?? Double(record) * seconds
                let tolerance = 0.000_001
                guard abs(start) <= 1e9,
                      record > 0 || (start >= 0 && start < 1) else {
                    throw EEGError.invalidEDF("首条记录时钟无效")
                }
                if let previous = starts.last {
                    let expected = previous + seconds
                    guard start >= expected - tolerance,
                          format != .continuous || abs(start - expected) <= tolerance else {
                        throw EEGError.invalidEDF("EDF+ 记录时间重叠或 EDF+C 存在断点")
                    }
                }
                // EDF+C 的连续时钟用首记录时间和样本序号推导，避免逐条累积误差。
                starts.append(format == .continuous ? (starts.first ?? start) + Double(record) * seconds : start)
            }
        }
        self.bytes = data
        self.headerSize = header
        self.recordBytes = stride
        self.kind = format
        self.channels = items
        self.secondsPerRecord = seconds
        self.recordStarts = starts
        self.events = annotations.sorted { $0.onset < $1.onset }
    }

    /// 将指定通道解码成物理值。解析器保留各通道的独立采样率，不做隐式重采样。
    func samples(channel index: Int, records: Range<Int>, multiplier: Double = 1) throws -> [Float] {
        guard channels.indices.contains(index), !channels[index].isAnnotation,
              records.lowerBound >= 0, records.upperBound <= recordStarts.count,
              multiplier.isFinite else { throw EEGError.invalidSignal("通道、记录区间或比例无效") }
        let channel = channels[index]
        let size = records.count * channel.samplesPerRecord
        guard size <= 12_000_000 else { throw EEGError.unsupported("单次解码超过 1200 万采样") }
        return try bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var result = [Float]()
            result.reserveCapacity(size)
            for record in records {
                if record.isMultiple(of: 32) { try Task.checkCancellation() }
                var offset = headerSize + record * recordBytes + channel.byteOffset
                for _ in 0..<channel.samplesPerRecord {
                    let digital = Int(Int16(bitPattern: UInt16(raw[offset]) | UInt16(raw[offset + 1]) << 8))
                    let value = Float((channel.physicalMin + Double(digital - channel.digitalMin) * channel.gain) * multiplier)
                    guard value.isFinite else { throw EEGError.invalidEDF("标定后采样值溢出") }
                    result.append(value)
                    offset += 2
                }
            }
            return result
        }
    }

    /// TAL 结构：有符号起点、可选 0x15 + 时长、0x14 分隔的多条文本、NUL 结尾。
    private static func parseTAL(_ data: Slice<UnsafeRawBufferPointer>, needsClock: Bool)
    throws -> (clock: Double?, events: [EDFEvent]) {
        var cursor = data.startIndex
        var clock: Double?
        var events = [EDFEvent]()
        while cursor < data.endIndex, data[cursor] != 0 {
            guard let nul = data[cursor...].firstIndex(of: 0) else { throw EEGError.invalidEDF("TAL 缺少 NUL") }
            let payload = data[cursor..<nul]
            let parts = payload.split(separator: 0x14, omittingEmptySubsequences: false)
            guard parts.count >= 3, let stamp = parts.first, parts.last?.isEmpty == true else {
                throw EEGError.invalidEDF("TAL 缺少文本分隔符")
            }
            let time = stamp.split(separator: 0x15, omittingEmptySubsequences: false)
            guard (1...2).contains(time.count),
                  let sign = time[0].first, sign == 43 || sign == 45,
                  let onset = Double(String(decoding: time[0], as: UTF8.self)), onset.isFinite else {
                throw EEGError.invalidEDF("TAL 起点不合法")
            }
            var duration: Double?
            if time.count == 2 {
                guard let length = Double(String(decoding: time[1], as: UTF8.self)),
                      length.isFinite, length >= 0 else { throw EEGError.invalidEDF("TAL 时长不合法") }
                duration = length
            }
            if cursor == data.startIndex, needsClock {
                guard parts[1].isEmpty, duration == nil else { throw EEGError.invalidEDF("缺少记录时钟 TAL") }
                clock = onset
            }
            for label in parts.dropFirst().dropLast() where !label.isEmpty {
                guard let text = String(bytes: label, encoding: .utf8) else {
                    throw EEGError.invalidEDF("TAL 文本不是 UTF-8")
                }
                events.append(EDFEvent(onset: onset, duration: duration, text: text))
            }
            cursor = nul + 1
        }
        guard (!needsClock || clock != nil), data[cursor...].allSatisfy({ $0 == 0 }) else {
            throw EEGError.invalidEDF("标注通道缺少时钟或 NUL 填充无效")
        }
        return (clock, events)
    }
}
