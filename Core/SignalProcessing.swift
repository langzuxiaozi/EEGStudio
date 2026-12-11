import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

enum FilterMode: String, CaseIterable, Sendable {
    case raw = "原始", band = "带通", notch50 = "带通+50 Hz", notch60 = "带通+60 Hz"
}

/// Direct Form II Transposed：每个通道持有独立历史，跨批次延续。
struct Biquad {
    let b0: Double, b1: Double, b2: Double, a1: Double, a2: Double
    private var z1 = 0.0, z2 = 0.0
    enum Shape { case lowPass, highPass, notch }

    init(_ shape: Shape, frequency: Double, rate: Double, q: Double = 1 / sqrt(2.0)) throws {
        guard rate.isFinite, frequency.isFinite, frequency > 0, frequency < rate / 2,
              q.isFinite, q > 0 else { throw EEGError.invalidSignal("滤波截止频率必须低于 Nyquist") }
        let omega = 2 * Double.pi * frequency / rate
        let cosine = cos(omega), alpha = sin(omega) / (2 * q)
        let scale = 1 + alpha
        let coefficients: (Double, Double, Double)
        switch shape {
        case .lowPass: coefficients = ((1 - cosine) / 2, 1 - cosine, (1 - cosine) / 2)
        case .highPass: coefficients = ((1 + cosine) / 2, -(1 + cosine), (1 + cosine) / 2)
        case .notch: coefficients = (1, -2 * cosine, 1)
        }
        (b0, b1, b2) = (coefficients.0 / scale, coefficients.1 / scale, coefficients.2 / scale)
        (a1, a2) = (-2 * cosine / scale, (1 - alpha) / scale)
    }

    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

struct FilterBank {
    private var states: [[Biquad]]
    private let initial: [Biquad]

    init(mode: FilterMode, rate: Double, channelCount: Int) throws {
        guard (1...256).contains(channelCount) else { throw EEGError.invalidSignal("滤波通道数无效") }
        var chain: [Biquad] = []
        if mode != .raw {
            if mode == .notch50 || mode == .notch60 {
                chain.append(try Biquad(.notch, frequency: mode == .notch50 ? 50 : 60, rate: rate, q: 30))
            }
            chain.append(try Biquad(.highPass, frequency: 1, rate: rate))
            chain.append(try Biquad(.lowPass, frequency: min(45, rate * 0.45), rate: rate))
        }
        initial = chain
        states = Array(repeating: chain, count: channelCount)
    }

    mutating func reset() { states = Array(repeating: initial, count: states.count) }

    mutating func process(_ frame: EEGFrame) -> EEGFrame? {
        guard frame.microvolts.count == states.count, frame.microvolts.allSatisfy(\.isFinite) else { return nil }
        if initial.isEmpty { return frame }
        var values = frame.microvolts
        for channel in values.indices {
            var value = Double(values[channel])
            for stage in states[channel].indices { value = states[channel][stage].process(value) }
            let output = Float(value)
            guard output.isFinite else { reset(); return nil }
            values[channel] = output
        }
        return EEGFrame(sequence: frame.sequence, time: frame.time, microvolts: values)
    }
}

struct BandPower: Sendable {
    let name: String
    let power: Double
    let relative: Double
}

struct Spectrum: Sendable {
    let df: Double
    let density: [Double]

    var peakHz: Double? {
        guard let index = density.indices.dropFirst().max(by: { density[$0] < density[$1] }),
              density[index] > 0 else { return nil }
        return Double(index) * df
    }

    func bandPowers() -> [BandPower] {
        let bands: [(String, Double, Double)] = [
            ("δ", 0.5, 4), ("θ", 4, 8), ("α", 8, 13), ("β", 13, 30), ("γ", 30, 45)
        ]
        var powers = Array(repeating: 0.0, count: bands.count)
        for (index, value) in density.enumerated() {
            let f = Double(index) * df
            if let band = bands.firstIndex(where: { f >= $0.1 && f < $0.2 }) {
                powers[band] += value * df
            }
        }
        let total = powers.reduce(0, +)
        return bands.enumerated().map { index, band in
            BandPower(name: band.0, power: powers[index], relative: total > 0 ? powers[index] / total : 0)
        }
    }
}

enum WelchPSD {
    /// 半重叠 Hann 窗，逐段去均值。单边 PSD 的单位为 µV²/Hz。
    static func compute(_ values: [Float], sampleRate: Double, size n: Int = 256) throws -> Spectrum {
        guard (16...8192).contains(n), n.nonzeroBitCount == 1, values.count >= n, values.count <= 65_536,
              (1...4_000).contains(sampleRate), values.allSatisfy(\.isFinite) else {
            throw EEGError.invalidSignal("PSD 窗长、输入长度、采样率或数据无效")
        }
        let window = (0..<n).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(n)) }
        let normalizer = sampleRate * window.reduce(0) { $0 + $1 * $1 }
        let segments = 1 + (values.count - n) / (n / 2)
        var output = Array(repeating: 0.0, count: n / 2 + 1)
        #if canImport(Accelerate)
        let log2n = vDSP_Length(n.trailingZeroBitCount)
        guard let setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2)) else {
            throw EEGError.invalidSignal("无法建立 vDSP FFT")
        }
        defer { vDSP_destroy_fftsetupD(setup) }
        #endif
        for segment in 0..<segments {
            let start = segment * (n / 2)
            let mean = values[start..<(start + n)].reduce(0.0) { $0 + Double($1) } / Double(n)
            var real = (0..<n).map { (Double(values[start + $0]) - mean) * window[$0] }
            var imaginary = Array(repeating: 0.0, count: n)
            #if canImport(Accelerate)
            // 使用复数前向 FFT，虚部填 0，避免实数打包 FFT 的额外缩放。
            try real.withUnsafeMutableBufferPointer { re in
                try imaginary.withUnsafeMutableBufferPointer { im in
                    guard let r = re.baseAddress, let i = im.baseAddress else {
                        throw EEGError.invalidSignal("FFT 无法取得缓冲区")
                    }
                    var split = DSPDoubleSplitComplex(realp: r, imagp: i)
                    vDSP_fft_zipD(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                }
            }
            #else
            referenceFFT(real: &real, imaginary: &imaginary)
            #endif
            for k in output.indices {
                let fold = k == 0 || k == n / 2 ? 1.0 : 2.0
                output[k] += (real[k] * real[k] + imaginary[k] * imaginary[k]) * fold / normalizer
            }
        }
        return Spectrum(df: sampleRate / Double(n), density: output.map { $0 / Double(segments) })
    }

    #if !canImport(Accelerate)
    /// 非 Apple 平台的数值测试备选实现，iOS 不编译这一分支。
    private static func referenceFFT(real: inout [Double], imaginary: inout [Double]) {
        let n = real.count
        var j = 0
        for i in 1..<n {
            var bit = n >> 1
            while j & bit != 0 { j ^= bit; bit >>= 1 }
            j ^= bit
            if i < j { real.swapAt(i, j) }
        }
        var width = 2
        while width <= n {
            for begin in stride(from: 0, to: n, by: width) {
                for k in 0..<(width / 2) {
                    let angle = -2 * Double.pi * Double(k) / Double(width)
                    let a = begin + k, b = a + width / 2
                    let r = real[b] * cos(angle) - imaginary[b] * sin(angle)
                    let i = real[b] * sin(angle) + imaginary[b] * cos(angle)
                    real[b] = real[a] - r
                    imaginary[b] = imaginary[a] - i
                    real[a] += r
                    imaginary[a] += i
                }
            }
            width *= 2
        }
    }
    #endif
}
