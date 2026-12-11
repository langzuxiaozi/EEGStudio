import Dispatch
import Foundation
import XCTest
@testable import EEGStudio

final class CoreTests: XCTestCase {
    func testPlainEDFCalibrationAndMixedRates() throws {
        let file = try EDFFile(data: Fixture.make(format: "", secondaryLead: true))
        XCTAssertEqual(file.kind, .edf)
        XCTAssertEqual(file.channels.map(\.samplesPerRecord), [4, 2])
        XCTAssertEqual(file.recordStarts, [0, 1])
        XCTAssertEqual(file.duration, 2)
        XCTAssertEqual(try file.samples(channel: 0, records: 0..<2), [-100, 0, 100, 50, -100, 0, 100, 50])
        XCTAssertEqual(try file.samples(channel: 1, records: 0..<1, multiplier: 1000), [-10_000, 10_000])
        XCTAssertThrowsError(try EDFReplaySource(file: file, title: "Mixed", selected: [0, 1]))
        XCTAssertThrowsError(try file.samples(channel: 2, records: 0..<1))
    }

    func testEDFCWithUnknownCountAndMultipleUTF8Events() throws {
        let file = try EDFFile(data: Fixture.make(format: "EDF+C", recordCount: "-1"))
        XCTAssertEqual(file.kind, .continuous)
        XCTAssertEqual(file.recordStarts, [0.25, 1.25])
        XCTAssertEqual(file.events, [
            EDFEvent(onset: 0.5, duration: 0.75, text: "左拳"),
            EDFEvent(onset: 0.5, duration: 0.75, text: "T1")
        ])
        XCTAssertThrowsError(try file.samples(channel: 1, records: 0..<1))
    }

    func testEDFDKeepsGapAndTiming() throws {
        let data = Fixture.make(format: "EDF+D", secondStart: "+3.25")
        let file = try EDFFile(data: data)
        let source = try EDFReplaySource(file: file, title: "Gap")
        XCTAssertEqual(file.recordStarts, [0.25, 3.25])
        XCTAssertEqual(source.timestamp(of: 3), 1)
        XCTAssertEqual(source.timestamp(of: 4), 3.25)
        XCTAssertNil(source.timestamp(of: 8))
        XCTAssertThrowsError(try EDFFile(data: Fixture.make(format: "EDF+C", secondStart: "+3.25")))
        XCTAssertThrowsError(try EDFFile(data: Fixture.make(format: "EDF+D", secondStart: "+0.75")))
    }

    func testRejectsTruncatedBadCalibrationAndBadTAL() throws {
        let data = Fixture.make(format: "EDF+C")
        XCTAssertThrowsError(try EDFFile(data: Data(data.dropLast())))
        XCTAssertThrowsError(try EDFFile(data: Fixture.make(format: "EDF+C", recordCount: "3")))
        XCTAssertThrowsError(try EDFFile(data: Fixture.make(format: "EDF+C", secondStart: "bad")))
        var bad = Fixture.make(format: "")
        bad.replaceSubrange(256 + 128..<256 + 136, with: Fixture.field("-100", 8))
        XCTAssertThrowsError(try EDFFile(data: bad))
        // Data 可能是非零起点的切片，固定字段读取仍按相对偏移。
        let padded = Data([0, 0, 0]) + data
        XCTAssertEqual(try EDFFile(data: padded.dropFirst(3)).recordStarts.count, 2)
    }

    func testBundledPhysioNetRecording() throws {
        #if SWIFT_PACKAGE
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/S001R04.edf")
        #else
        let url = try XCTUnwrap(Bundle.main.url(forResource: "S001R04", withExtension: "edf"))
        #endif
        let file = try EDFFile(data: Data(contentsOf: url))
        let source = try EDFReplaySource(file: file, title: "S001R04")
        XCTAssertEqual(file.kind, .continuous)
        XCTAssertEqual(file.channels.count, 65)
        XCTAssertEqual(source.metadata.channelNames.map { $0.lowercased() }, ["c3", "cz", "c4", "o1", "oz", "o2"])
        XCTAssertEqual(source.metadata.sampleRate, 160)
        XCTAssertEqual(source.frameCount, 20_000)
        XCTAssertEqual(file.duration, 125)
        XCTAssertEqual(file.events.first, EDFEvent(onset: 0, duration: 4.2, text: "T0"))
        XCTAssertTrue(file.events.contains { $0.text == "T1" })
        XCTAssertTrue(file.events.contains { $0.text == "T2" })
        let c3 = try XCTUnwrap(file.channels.firstIndex { $0.label.lowercased().hasPrefix("c3.") })
        let firstSecond = try file.samples(channel: c3, records: 0..<1)
        XCTAssertEqual(firstSecond.count, 160)
        XCTAssertEqual(Array(firstSecond.prefix(8)), [4, -27, -71, -53, -50, -44, -49, -46])
        XCTAssertEqual(file.events.count, 30)
    }

    @MainActor
    func testReplayResumeAndEnd() async throws {
        let file = try EDFFile(data: Fixture.make(format: ""))
        let source = try EDFReplaySource(file: file, title: "Replay")
        var consumed = [EEGFrame]()
        for try await packet in source.packets(startingAt: 6) {
            consumed.append(contentsOf: packet.frames)
        }
        XCTAssertEqual(consumed.map(\.sequence), [6, 7])
        XCTAssertEqual(consumed.map(\.time), [1.5, 1.75])
        XCTAssertEqual(consumed.map(\.microvolts), [[100], [50]])
        var invalid = source.packets(startingAt: -1).makeAsyncIterator()
        do {
            _ = try await invalid.next()
            XCTFail("无效序号必须抛出错误")
        } catch is EEGError {
            // 预期错误
        }
    }

    func testWaveformClockKeepsDisplayStepAcrossShortEDFPacket() throws {
        // 160 Hz 的每条 EDF 记录为 1 秒，末包只有 4 个点。用确定性时钟复现实际分包节奏。
        let hostStart = 100.0
        let rate = 160.0
        let packets = (0..<2).flatMap { record in
            stride(from: 0, to: 160, by: 6).map { start in
                (first: record * 160 + start, last: record * 160 + min(start + 6, 160) - 1)
            }
        }
        var clock = WaveformPlaybackClock()
        var nextPacket = 0
        for tick in 4...114 {
            let elapsed = Double(tick) / 60
            while nextPacket < packets.count, Double(packets[nextPacket].last) / rate <= elapsed {
                let packet = packets[nextPacket]
                let last = Double(packet.last) / rate
                clock.receive(first: Double(packet.first) / rate, last: last, next: Double(packet.last + 1) / rate,
                              sampleInterval: 1 / rate, hostTime: hostStart + last)
                nextPacket += 1
            }
            let displayed = try XCTUnwrap(clock.advance(hostTime: hostStart + elapsed))
            XCTAssertEqual(displayed, elapsed - 0.060, accuracy: 1e-9)
        }
    }

    func testWaveformClockResumesFromPauseAndStopsAtRealGap() throws {
        var clock = WaveformPlaybackClock()
        clock.receive(first: 0, last: 0, next: 1, sampleInterval: 1, hostTime: 100)
        XCTAssertEqual(try XCTUnwrap(clock.advance(hostTime: 100.56)), 0.5, accuracy: 1e-9)
        clock.pause()
        XCTAssertNil(clock.advance(hostTime: 110))

        // 下一实际样本在 1 秒，再下一点在 4 秒，显示时钟停在真断点的左侧。
        clock.receive(first: 1, last: 1, next: 4, sampleInterval: 1, hostTime: 200)
        XCTAssertEqual(try XCTUnwrap(clock.advance(hostTime: 200.1)), 0.6, accuracy: 1e-9)
        XCTAssertEqual(clock.advance(hostTime: 202), 1)
        XCTAssertNil(clock.advance(hostTime: 203))
    }

    func testRingWrapAndReset() throws {
        let buffer = try XCTUnwrap(RingBuffer<Int>(capacity: 3))
        XCTAssertNil(RingBuffer<Int>(capacity: 0))
        buffer.append(contentsOf: [1, 2])
        buffer.append(contentsOf: [3, 4, 5, 6])
        XCTAssertEqual(buffer.snapshot(), [4, 5, 6])
        XCTAssertEqual(buffer.snapshot(last: 2), [5, 6])
        XCTAssertEqual(buffer.snapshot(last: -1), [])
        buffer.removeAll()
        XCTAssertEqual(buffer.snapshot(), [])
    }

    func testRingConcurrentBatchesAreAtomic() throws {
        let buffer = try XCTUnwrap(RingBuffer<Int>(capacity: 512))
        DispatchQueue.concurrentPerform(iterations: 128) { index in
            buffer.append(contentsOf: [index * 2, index * 2 + 1])
            _ = buffer.snapshot(last: 8)
        }
        let values = buffer.snapshot()
        XCTAssertEqual(Set(values), Set(0..<256))
        XCTAssertEqual(values.count, 256)
        for i in stride(from: 0, to: values.count, by: 2) {
            XCTAssertEqual(values[i] % 2, 0)
            XCTAssertEqual(values[i] + 1, values[i + 1])
        }
    }

    func testStreamBreakResetsHistoryAndDropsDuplicate() throws {
        let meta = EEGMetadata(title: "Live", channelNames: ["C3"], sampleRate: 4, duration: nil)
        let processor = try EEGStreamProcessor(metadata: meta)
        func frame(_ sequence: Int, _ time: Double, _ value: Float = 1) -> EEGFrame {
            EEGFrame(sequence: sequence, time: time, microvolts: [value])
        }
        let initial = processor.append(EEGPacket(frames: [frame(0, 0), frame(1, 0.25)]))
        XCTAssertFalse(initial.discontinuity)
        XCTAssertEqual(initial.frames.map(\.sequence), [0, 1])
        let duplicate = processor.append(EEGPacket(frames: [frame(1, 0.25)]))
        XCTAssertFalse(duplicate.discontinuity)
        XCTAssertTrue(duplicate.frames.isEmpty)
        let gap = processor.append(EEGPacket(frames: [frame(2, 2), frame(3, 2.25)]))
        XCTAssertTrue(gap.discontinuity)
        XCTAssertEqual(gap.frames.map(\.sequence), [2, 3])
        XCTAssertEqual(processor.snapshot().map(\.sequence), [2, 3])
        let invalid = processor.append(EEGPacket(frames: [frame(4, 2.5), frame(5, 2.75, .nan), frame(6, 3)]))
        XCTAssertTrue(invalid.discontinuity)
        XCTAssertEqual(invalid.frames.map(\.sequence), [6])
        XCTAssertEqual(processor.snapshot().map(\.sequence), [6])
        XCTAssertTrue(processor.append(EEGPacket(frames: [frame(8, 3.5)])).discontinuity)
        XCTAssertEqual(processor.snapshot().map(\.sequence), [8])
    }

    func testWelchPeakScalingAndBandPower() throws {
        let signal = (0..<640).map { Float(8 * sin(2 * Double.pi * 10 * Double($0) / 160)) }
        let result = try WelchPSD.compute(signal, sampleRate: 160)
        XCTAssertEqual(try XCTUnwrap(result.peakHz), 10, accuracy: 0.000_001)
        XCTAssertEqual(result.df, 0.625)
        XCTAssertEqual(result.density.reduce(0, +) * result.df, 32, accuracy: 0.01)
        XCTAssertEqual(result.bandPowers()[2].relative, 1, accuracy: 0.000_01)
        XCTAssertNil(try WelchPSD.compute(Array(repeating: 0, count: 256), sampleRate: 160).peakHz)
        XCTAssertThrowsError(try WelchPSD.compute(signal, sampleRate: 160, size: 250))
        XCTAssertThrowsError(try WelchPSD.compute(Array(repeating: .infinity, count: 256), sampleRate: 160))
    }

    func testFilterNotchAndIndependentChannels() throws {
        XCTAssertThrowsError(try FilterBank(mode: .notch60, rate: 100, channelCount: 1))
        var notch = try FilterBank(mode: .notch50, rate: 160, channelCount: 2)
        let outputs = try (0..<1600).map { index -> [Float] in
            let x = 2 * Double.pi * Double(index) / 160
            let sample = EEGFrame(sequence: index, time: Double(index) / 160,
                                  microvolts: [Float(sin(50 * x)), Float(sin(10 * x))])
            return try XCTUnwrap(notch.process(sample)).microvolts
        }
        let tail = outputs.suffix(160)
        let rms = (0..<2).map { channel in
            sqrt(tail.reduce(0.0) { $0 + Double($1[channel]) * Double($1[channel]) } / Double(tail.count))
        }
        XCTAssertLessThan(rms[0], 0.01)
        XCTAssertGreaterThan(rms[1], 0.65)
        notch.reset()
        XCTAssertEqual(notch.process(EEGFrame(sequence: 0, time: 0, microvolts: [0, 0]))?.microvolts, [0, 0])
    }
}

private enum Fixture {
    static func field(_ value: String, _ size: Int) -> Data {
        let bytes = Data(value.utf8)
        return bytes + Data(repeating: 32, count: size - bytes.count)
    }

    static func make(format: String, recordCount: String = "2", secondStart: String = "+1.25",
                     secondaryLead: Bool = false) -> Data {
        let annotated = !format.isEmpty
        let labels = ["C3"] + (annotated ? ["EDF Annotations"] : (secondaryLead ? ["C4"] : []))
        let units = ["uV"] + (annotated ? [""] : (secondaryLead ? ["mV"] : []))
        let count = labels.count
        let fields: [(String, Int)] = [
            ("0", 8), ("X", 80), ("Fixture", 80), ("01.01.26", 8), ("12.00.00", 8),
            (String(256 * (count + 1)), 8), (format, 44), (recordCount, 8), ("1", 8), (String(count), 4)
        ]
        var data = fields.reduce(into: Data()) { $0.append(field($1.0, $1.1)) }
        let items: [([String], Int)] = [
            (labels, 16), (Array(repeating: "", count: count), 80), (units, 8),
            (["-100", "-10"], 8), (["100", "10"], 8), (["-100", "-10"], 8), (["100", "10"], 8),
            (Array(repeating: "", count: count), 80), (["4", annotated ? "32" : "2"], 8),
            (Array(repeating: "", count: count), 32)
        ]
        for (values, width) in items {
            for value in values.prefix(count) { data.append(field(value, width)) }
        }
        for index in 0..<2 {
            let values: [Int16] = [-100, 0, 100, 50] + (secondaryLead ? [-10, 10] : [])
            for value in values {
                let bits = UInt16(bitPattern: value)
                data.append(UInt8(truncatingIfNeeded: bits))
                data.append(UInt8(bits >> 8))
            }
            if annotated {
                let clock = index == 0 ? "+0.25" : secondStart
                let events = index == 0 ? "+0.5\u{15}0.75\u{14}左拳\u{14}T1\u{14}\0" : ""
                let tal = Data((clock + "\u{14}\u{14}\0" + events).utf8)
                data.append(tal)
                data.append(Data(repeating: 0, count: 64 - tal.count))
            }
        }
        return data
    }
}
