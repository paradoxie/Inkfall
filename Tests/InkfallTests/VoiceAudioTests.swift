import CoreBluetooth
import Foundation
import XCTest
@testable import Inkfall

final class VoiceAudioTests: XCTestCase {
    private let payload = Data([0x71, 0x8F, 0x25])
    // 独立 IMA 实现的 16 位 PCM 结果，避免测试和被测代码共享同一套解码逻辑。
    private let fromZero: [Float] = [11, 17, 16, -7, 10, 44]
    private let fromSync: [Float] = [-761, -557, -618, -1459, -858, 346]
    private let sync: [UInt8] = [0x0A, 2, 0x12, 0x34, 0xFB, 0x2E, 37]
    private let control = CBUUID(string: "AB5E0004-5A21-4F05-BC7D-AF01F617B664")
    private let audio = CBUUID(string: "AB5E0003-5A21-4F05-BC7D-AF01F617B664")

    func testVoiceReadinessRequiresAProtocolResponseAndRecordingRequiresSamples() {
        let monitor = VoiceButtonMonitor()
        var status: [Bool] = [], started = 0
        monitor.onConnectionChanged = { status.append($0) }
        monitor.onFirstAudio = { started += 1 }
        monitor.onAudioSamples = { _ in }
        for malformed in [[0x0B, 1], [4, 0, 99]] as [[UInt8]] { monitor.receive(Data(malformed), from: control) }
        XCTAssertTrue(status.isEmpty)
        XCTAssertEqual(started, 0)
        monitor.receive(Data([0x0B, 1, 0, 0, 0, 0, 0, 0, 0]), from: control)
        monitor.receive(Data([4, 0, 2, 0]), from: control)
        XCTAssertEqual(status, [true])
        XCTAssertEqual(started, 0)
        monitor.receive(payload, from: audio)
        monitor.receive(payload, from: audio)
        XCTAssertEqual(started, 1)
        monitor.stop()
        XCTAssertEqual(status, [true, false])
    }

    func testHighNibbleFirstAcrossNotifications() {
        let decoder = IMAADPCMDecoder()
        let samples = decoder.decode(payload.prefix(1)) + decoder.decode(payload.dropFirst())
        XCTAssertEqual(samples.map { $0 * 32768 }, fromZero)
    }

    func testSyncRestoresSignedPredictorAfterMissingAudio() {
        let decoder = IMAADPCMDecoder()
        _ = decoder.decode(Data(repeating: 0x77, count: 100))
        decoder.synchronize(sync)
        XCTAssertEqual(decoder.decode(payload).map { $0 * 32768 }, fromSync)
        decoder.reset()
        XCTAssertEqual(decoder.decode(payload).map { $0 * 32768 }, fromZero)
    }

    func testMalformedSyncPreservesThePreviousState() {
        let decoder = IMAADPCMDecoder()
        decoder.synchronize(sync)
        for invalid: [UInt8] in [[], [0x0A, 1], [0x0A, 3, 0, 0, 0, 0, 0], [0x0A, 1, 0, 0, 0, 0, 89]] {
            decoder.synchronize(invalid)
        }
        XCTAssertEqual(decoder.decode(payload).map { $0 * 32768 }, fromSync)
    }

    func testRateChangePreservesDurationAndSampleContinuity() {
        let decoder = IMAADPCMDecoder()
        var narrowbandSync = sync
        narrowbandSync[1] = 1
        decoder.synchronize(narrowbandSync)
        let delayed = decoder.decode(payload.prefix(1)) + decoder.decode(payload.dropFirst())
        let samples = delayed + decoder.synchronize(sync)
        let midpoints: [Float] = [-383.727, -797.445, -413.848, -1075.953, -1420.356, -93.591]
        XCTAssertEqual(samples.count, 12)
        for i in fromSync.indices {
            XCTAssertEqual(samples[2 * i] * 32768, midpoints[i], accuracy: 0.002)
            XCTAssertEqual(samples[2 * i + 1] * 32768, fromSync[i])
        }
        XCTAssertEqual(decoder.decode(payload).map { $0 * 32768 }, fromSync)
    }

    func testNarrowbandPacketsPreserveEverySampleAndFlushOnlyOnce() {
        let decoder = IMAADPCMDecoder()
        let bytes = payload + payload + payload + payload
        let pcm = decoder.decode(bytes)
        decoder.reset(codec: .narrowband)
        let full = decoder.decode(bytes) + decoder.finishAudio()
        decoder.reset(codec: .narrowband)
        let packets = bytes.flatMap { decoder.decode(Data([$0])) } + decoder.finishAudio()
        XCTAssertEqual(packets, full)
        XCTAssertEqual(full.count, pcm.count * 2)
        XCTAssertEqual(stride(from: 1, to: full.count, by: 2).map { full[$0] }, pcm)
        XCTAssertTrue(decoder.finishAudio().isEmpty)
    }

    func testLegacyAudioIsIndependentOfNotificationBoundaries() {
        let data = Data([0, 1, 0, 0xFB, 0x2E, 37]) + payload + Data([0, 2, 0, 0, 0, 0]) + payload
        func decode(_ lengths: [Int]) -> [Float] {
            let decoder = IMAADPCMDecoder()
            decoder.reset(codec: .wideband, legacyFrameLength: 9)
            var start = 0
            return lengths.flatMap { length in
                defer { start += length }
                return decoder.decode(data.subdata(in: start..<start + length))
            }
        }
        let reference = decode([9, 9])
        XCTAssertEqual(reference.count, 12)
        for cut in 0...9 { XCTAssertEqual(decode([cut, 9, 9 - cut]), reference) }
    }

    func testLegacyFrameHeadersAreNotDecodedAsAudio() {
        let decoder = IMAADPCMDecoder()
        decoder.reset(codec: .wideband, legacyFrameLength: 9)
        let first = Data([0, 1, 0, 0xFB, 0x2E, 37]) + payload
        let invalid = Data([0, 2, 0, 0, 0, 99]) + payload
        let last = Data([0, 3, 0, 0, 0, 0]) + payload
        XCTAssertTrue(decoder.decode(first.prefix(4)).isEmpty)
        let samples = decoder.decode(first.dropFirst(4) + invalid + last)
        XCTAssertEqual(samples.map { $0 * 32768 }, fromSync + fromZero)
    }

    func testHoldAndReleaseRouteAudioAtTheAnnouncedRate() {
        let monitor = VoiceButtonMonitor()
        var presses = 0, releases = 0
        var samples: [Float] = []
        monitor.onVoicePressed = { presses += 1 }
        monitor.onVoiceReleased = { releases += 1 }
        monitor.onAudioSamples = { samples += $0 }
        let start = Data([4, 3, 1, 17])
        monitor.receive(start, from: control)
        monitor.receive(payload, from: audio)
        monitor.receive(start, from: control)
        monitor.receive(Data(sync), from: control)
        monitor.receive(payload, from: audio)
        monitor.receive(Data([0, 2]), from: control)
        XCTAssertEqual(presses, 1)
        XCTAssertEqual(releases, 1)
        XCTAssertEqual(samples.count, 18)
        XCTAssertEqual(samples.suffix(6).map { $0 * 32768 }, fromSync)
    }

    func testCloseWaitsForTrailingAudioAndCompletesOnce() {
        let monitor = VoiceButtonMonitor()
        var samples: [Float] = []
        var completed = 0
        monitor.receive(Data([4, 0, 2, 0]), from: control)
        monitor.onAudioSamples = { samples += $0 }
        monitor.stopMicrophone { completed += 1 }
        XCTAssertEqual(completed, 0)
        monitor.receive(payload, from: audio)
        monitor.receive(Data([0, 0]), from: control)
        monitor.receive(payload, from: audio)
        monitor.receive(Data([0, 0]), from: control)
        XCTAssertEqual(completed, 1)
        XCTAssertEqual(samples.map { $0 * 32768 }, fromZero)
    }

    func testConnectionLossDuringRecordingAndDrainRecoversAudioWithoutCommittingOrExpanding() {
        for draining in [false, true] {
            let monitor = VoiceButtonMonitor()
            let pipeline = DictationPipeline { _, _, _, done in done(.text("已收到的前半句。")) }
            var results: [SpeechOutput] = []
            pipeline.begin(keepingAudio: true, onRawFinal: { _ in XCTFail() }) { output, audio in
                results.append(output)
                XCTAssertTrue(audio.isEmpty)
            }
            monitor.onAudioSamples = pipeline.append
            monitor.onStreamEnded = { reason in
                guard let reason else { return XCTFail() }
                pipeline.markInterrupted(reason)
                if !draining { pipeline.finish() }
            }
            monitor.receive(Data([4, 3, 2, 17]), from: control)
            monitor.receive(payload, from: audio)
            if draining { monitor.stopMicrophone(completion: pipeline.finish) }
            monitor.stop()
            monitor.stop()
            XCTAssertEqual(results, [.failed("遥控器连接中断", recovered: "已收到的前半句")])
            pipeline.begin { results.append($0) }
            pipeline.append([0.2])
            pipeline.finish()
            XCTAssertEqual(results.last, .text("已收到的前半句"))
        }
    }

    func testLegacySyncDropsAnIncompleteFrame() {
        let monitor = VoiceButtonMonitor()
        var samples: [Float] = []
        monitor.onAudioSamples = { samples += $0 }
        monitor.receive(Data([0x0B, 0, 4, 0, 3, 0, 9, 0, 5]), from: control)
        monitor.receive(Data([4]), from: control)
        monitor.receive(Data([0, 5, 0, 0]), from: audio)
        monitor.receive(Data([0x0A, 0, 6]), from: control)
        monitor.receive(Data([0, 6, 0, 0xFB, 0x2E]), from: audio)
        monitor.receive(Data([37]) + payload, from: audio)
        XCTAssertEqual(samples.map { $0 * 32768 }, fromSync)
    }
}
