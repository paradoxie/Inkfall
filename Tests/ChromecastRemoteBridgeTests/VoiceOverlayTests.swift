import AppKit
import IOKit
import SwiftUI
import XCTest
@testable import ChromecastRemoteBridge

final class VoiceOverlayTests: XCTestCase {
    func testActiveStagesCanBeDistinguishedWithMotionDisabled() {
        let stages: [RemoteVoiceOverlayState] = [.preparing, .recording, .finalizing, .writing]
        XCTAssertEqual(Set(stages.map(\.indicatorSymbol)).count, stages.count)
        XCTAssertEqual(stages.map(\.progressLabel), ["准备听写", nil, "正在识别", "正在输入"])
    }

    func testShortSoundTravelsAcrossDotsWithoutSkippingASample() {
        var meter = DictationLevelMeter()
        let quiet = DictationLevelMeter()
        for step in 0...9 {
            let time = 10 + Double(step) * 0.06
            _ = meter.append(Array(repeating: step == 0 ? 1 : 0, count: 960), at: time)
            let responses = (0..<5).map { index in
                meter.dotAmplitude(index, at: time + 0.06, waveMix: 0)
                    - quiet.dotAmplitude(index, at: time + 0.06, waveMix: 0)
            }
            if step < 9 {
                XCTAssertGreaterThan(responses.max()!, 0.04)
            } else {
                XCTAssertEqual(responses.max()!, 0, accuracy: 0.001)
            }
        }
    }

    func testDotMovementStaysContinuousThroughLoudAndQuietPackets() {
        var meter = DictationLevelMeter()
        for step in 0..<16 {
            let time = 10 + Double(step) * 0.06
            _ = meter.append(Array(repeating: step.isMultiple(of: 2) ? 1 : 0, count: 960), at: time)
            for index in 0..<5 {
                var previous = meter.dotAmplitude(index, at: time, waveMix: 0)
                for frame in 1...4 {
                    let now = time + min(Double(frame) / 60, 0.06)
                    let next = meter.dotAmplitude(index, at: now, waveMix: 0)
                    XCTAssertTrue((0...1).contains(next))
                    XCTAssertLessThan(abs(next - previous), 0.15)
                    previous = next
                }
            }
        }
    }

    func testProcessingMotionSettlesBelowTheRecordingPeak() {
        var meter = DictationLevelMeter()
        let packet = Array(repeating: Float(1), count: 960)
        _ = meter.append(Array(repeating: 1, count: 960 * 9), at: 10.9)
        for frame in 0..<100 {
            let time = 11 + Double(frame) / 60
            if frame.isMultiple(of: 4) { _ = meter.append(packet, at: time) }
            for dot in 0..<5 {
                let wave = meter.dotAmplitude(dot, at: time, waveMix: 1)
                XCTAssertLessThan(abs(wave - 0.24), 0.12)
                XCTAssertLessThan(wave, meter.dotAmplitude(dot, at: time, waveMix: 0))
            }
        }
        let quiet = DictationLevelMeter()
        XCTAssertEqual(meter.dotAmplitude(2, at: 13.2, waveMix: 0), quiet.dotAmplitude(2, at: 13.2, waveMix: 0))
    }

    func testOnlyInsertedOrCorrectedCharactersAnimate() {
        let model = RemoteVoiceOverlayModel()
        model.transcript = "今天👩‍💻"
        model.transcript += "三点开会"
        XCTAssertEqual(model.arrivingText, NSRange(location: "今天👩‍💻".utf16.count, length: 4))
        model.transcript = "今天👩‍💻四点开会"
        let correction = NSRange(location: "今天👩‍💻".utf16.count, length: 1)
        XCTAssertEqual(model.arrivingText, correction)
        model.transcript = "今天👩‍💻四点开会"
        XCTAssertEqual(model.arrivingText, correction)
        model.transcript = "今天👩‍🎨四点开会"
        XCTAssertEqual(model.arrivingText, NSRange(location: 2, length: "👩‍🎨".utf16.count))
        model.transcript = "今天四点开会"
        XCTAssertEqual(model.arrivingText.length, 0)
        model.transcript = ""
        model.transcript = "今天"
        XCTAssertEqual(model.arrivingText, NSRange(location: 0, length: 2))
    }

    func testPreviewOnlyScrollsByWholeLines() throws {
        let sentence = "今天上午的会议改到下午三点，请大家提前十分钟到场。项目进度和接下来的安排会放在同一份文档里，方便大家随时查看，也欢迎大家把自己的建议补充到最后一页。"
        var previous: [Int] = []
        for length in 60...sentence.count {
            let text = String(sentence.prefix(length))
            let ranges = RemoteVoiceOverlayModel.previewLines(text)
            let starts = ranges.map(\.location)
            XCTAssertEqual(starts.count, 3)
            XCTAssertEqual(ranges.last?.upperBound, text.utf16.count)
            if !previous.isEmpty && starts != previous {
                XCTAssertEqual(starts.dropLast(), previous.dropFirst())
            }
            previous = starts
        }
        let mixed = "第 1 行\n第 2 行\n👩‍💻 Swift\n第 4 行"
        let lines = RemoteVoiceOverlayModel.previewLines(mixed)
        XCTAssertEqual(lines.map { (mixed as NSString).substring(with: $0).trimmingCharacters(in: .newlines) },
                       ["第 2 行", "👩‍💻 Swift", "第 4 行"])
    }

    @MainActor func testFailureRegainsItsCompactFrameAfterModelOffer() async throws {
        let app = NSApplication.shared
        let existing = Set(app.windows.map(ObjectIdentifier.init))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = QwenModelStore(transfer: QwenModelDownload(directory: directory))
        let overlay = RemoteVoiceOverlayController(modelStore: { _ in store }, visibleFrame: { NSRect(x: -97_000, y: 0, width: 1000, height: 800) })
        defer { overlay.hideImmediately() }
        let failure = RemoteVoiceOverlayState.failed("系统听写中断，请重新开始")
        overlay.present(failure)
        let panel = try XCTUnwrap(app.windows.compactMap { $0 as? NSPanel }.first { !existing.contains(ObjectIdentifier($0)) })
        panel.contentView?.layoutSubtreeIfNeeded()
        let compactFrame = panel.frame
        overlay.present(.modelOffer(message: "下载增强模型", model: .fast, recoveredTurn: nil, containsPreview: false))
        try await Task.sleep(for: .milliseconds(100))
        panel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(panel.frame.height, compactFrame.height)
        overlay.present(failure)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(panel.frame, compactFrame)
    }

    @MainActor private func accessibleContent(of panel: NSPanel) throws -> NSHostingView<AnyView> {
        let content = try XCTUnwrap(panel.contentView as? NSHostingView<AnyView>)
        content.rootView = AnyView(content.rootView.environment(\.accessibilityEnabled, true))
        content.layoutSubtreeIfNeeded()
        return content
    }

    @MainActor private func press(_ title: String, in content: NSHostingView<AnyView>) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            for item in content.accessibilityChildren() ?? [] {
                let node = item as AnyObject
                if node.accessibilityRole?() == .button, node.accessibilityLabel?() == title || node.accessibilityTitle?() == title {
                    XCTAssertEqual(node.accessibilityPerformPress?(), true)
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        XCTFail("缺少可操作的按钮 " + title)
    }

    @MainActor func testMissingModelOffersAClickableDownloadWithoutTakingFocus() async throws {
        let app = NSApplication.shared
        let existing = Set(app.windows.map(ObjectIdentifier.init))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = QwenModelStore(transfer: QwenModelDownload(directory: root))
        let overlay = RemoteVoiceOverlayController(modelStore: { _ in store }, visibleFrame: { NSRect(x: -93_000, y: 0, width: 1280, height: 800) })
        defer { overlay.hideImmediately() }
        var chosen: QwenModel?, copied: Int?
        overlay.model.onModelDownload = { chosen = $0 }
        overlay.model.onCopy = { copied = $0; overlay.dismissUnconfirmed() }
        overlay.model.onKeep = { overlay.hideImmediately() }
        overlay.showSpeechFailure("系统听写未开启", hint: .setupRequired, recoveredTurn: 3, containsPreview: true, hasRuntime: true)
        let panel = try XCTUnwrap(app.windows.compactMap { $0 as? NSPanel }.first { !existing.contains(ObjectIdentifier($0)) })
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.isKeyWindow)
        let content = try accessibleContent(of: panel)
        guard case .modelOffer(_, let model, 3, true) = overlay.model.state else { return XCTFail("应显示模型下载入口和部分结果") }
        try await press("下载本地模型", in: content)
        XCTAssertEqual(chosen, model)
        try await press("复制预览", in: content)
        XCTAssertEqual(copied, 3)
        XCTAssertEqual(overlay.model.state, .modelOffer(message: "系统听写未开启", model: model, recoveredTurn: nil, containsPreview: false))
        try await press("关闭", in: content)
        XCTAssertFalse(panel.isVisible)
        overlay.showSpeechFailure("未识别到语音", hint: .none, hasRuntime: true)
        XCTAssertEqual(overlay.model.state, .failed("未识别到语音"))
        overlay.showSpeechFailure("系统听写未开启", hint: .setupRequired, recoveredTurn: 3, containsPreview: true, hasRuntime: false)
        XCTAssertEqual(overlay.model.state, .recoverable(turn: 3, reason: .preview))
        XCTAssertFalse(store.active)
    }

    @MainActor func testIndicatorStaysVisibleFromPreparationThroughDeliveryWithoutTakingFocus() async throws {
        let app = NSApplication.shared
        let existing = Set(app.windows.map(ObjectIdentifier.init))
        var screen = NSRect(x: -90_000, y: 0, width: 1280, height: 800)
        let overlay = RemoteVoiceOverlayController(visibleFrame: { screen })
        defer { overlay.hideImmediately() }
        overlay.showPreparing()
        let panel = try XCTUnwrap(app.windows.compactMap { $0 as? NSPanel }.first { !existing.contains(ObjectIdentifier($0)) })
        XCTAssertEqual(panel.frame.midX, screen.midX, accuracy: 1)
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllApplications))
        XCTAssertEqual(overlay.model.state.progressLabel, "准备听写")
        let capsuleFrame = panel.frame

        overlay.showRecording()
        XCTAssertFalse(overlay.model.showsPreview)
        overlay.updateLevels(Array(repeating: 0.2, count: 960))
        XCTAssertGreaterThan(try XCTUnwrap(overlay.model.meter.levels.last), 0)
        overlay.updateTranscript("今天", stablePrefix: "")
        XCTAssertTrue(overlay.model.showsPreview)
        overlay.updateTranscript("", stablePrefix: "")
        XCTAssertEqual(overlay.model.transcript, "今天")
        XCTAssertEqual(panel.frame, capsuleFrame)
        let preview = try XCTUnwrap(app.windows.compactMap { $0 as? NSPanel }.first {
            $0 !== panel && !existing.contains(ObjectIdentifier($0)) && $0.isVisible
        })
        XCTAssertTrue(preview.ignoresMouseEvents)
        XCTAssertFalse(preview.canBecomeKey)
        screen.origin.x -= screen.width
        overlay.updateTranscript("今天下雨", stablePrefix: "今天")
        XCTAssertEqual(panel.frame.midX, screen.midX, accuracy: 1)
        XCTAssertEqual(preview.frame.midX, panel.frame.midX, accuracy: 1)
        overlay.showFinalizing()
        XCTAssertEqual(overlay.model.state.progressLabel, "正在识别")
        XCTAssertEqual(overlay.model.transcript, "今天下雨")
        overlay.showWriting("今天下雨。")
        overlay.updateTranscript("过期预览", stablePrefix: "")
        XCTAssertEqual(overlay.model.state.progressLabel, "正在输入")
        XCTAssertEqual(overlay.model.stablePrefix, "今天下雨。")
        XCTAssertEqual(overlay.model.transcript, "今天下雨。")
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.isKeyWindow)
        overlay.showDelivery(.confirmed, turn: 1)
        XCTAssertEqual(overlay.model.state, .hidden)
        XCTAssertTrue(panel.ignoresMouseEvents)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(preview.isVisible)
        XCTAssertEqual(overlay.model.state, .hidden)
    }

    @MainActor func testCaretAvoidanceStaysFixedUntilTheNextRecording() throws {
        let app = NSApplication.shared
        let existing = Set(app.windows.map(ObjectIdentifier.init))
        let screen = NSRect(x: -91_000, y: 200, width: 1100, height: 800)
        let overlay = RemoteVoiceOverlayController(visibleFrame: { screen })
        defer { overlay.hideImmediately() }
        overlay.showPreparing()
        let panel = try XCTUnwrap(app.windows.compactMap { $0 as? NSPanel }.first { !existing.contains(ObjectIdentifier($0)) })
        let original = panel.frame
        let caret = NSRect(x: screen.midX, y: screen.minY + 120, width: 0, height: 18)
        overlay.avoidCaret(caret)
        let shifted = panel.frame
        XCTAssertGreaterThan(shifted.minY, caret.maxY)
        overlay.showRecording(transcript: "一句")
        overlay.avoidCaret(caret.offsetBy(dx: 100, dy: 100))
        overlay.updateTranscript(String(repeating: "更长的一句", count: 18), stablePrefix: "")
        overlay.showFinalizing()
        XCTAssertEqual(panel.frame, shifted)
        overlay.showPreparing()
        overlay.avoidCaret(caret.offsetBy(dx: 330, dy: 0))
        XCTAssertEqual(panel.frame, original)
    }

    @MainActor func testHandsFreeAndProgressHintsNeverLeakIntoTheNextRecording() async throws {
        let overlay = RemoteVoiceOverlayController(visibleFrame: { NSRect(x: -92_000, y: 0, width: 1000, height: 800) })
        defer { overlay.hideImmediately() }
        overlay.showPreparing()
        overlay.model.handsFree = true
        overlay.showRecording()
        XCTAssertTrue(overlay.model.handsFree)
        overlay.showFinalizing()
        XCTAssertTrue(overlay.model.showProgress)
        overlay.showWriting("短按")
        XCTAssertTrue(overlay.model.showProgress)
        overlay.showPreparing()
        overlay.showRecording()
        overlay.showFinalizing()
        XCTAssertFalse(overlay.model.showProgress)
        try await Task.sleep(for: .milliseconds(480))
        XCTAssertTrue(overlay.model.showProgress)
        overlay.showWriting("完成")
        overlay.showPreparing()
        overlay.showRecording()
        try await Task.sleep(for: .milliseconds(480))
        XCTAssertFalse(overlay.model.showProgress)
        XCTAssertFalse(overlay.model.handsFree)
    }

    @MainActor func testPendingRecoveryWaitsForNextRecordingAndExcludesClearedTurns() async throws {
        let overlay = RemoteVoiceOverlayController(visibleFrame: { NSRect(x: -92_000, y: 0, width: 1000, height: 800) })
        defer { overlay.hideImmediately() }
        overlay.showWriting("已经输入剩余部分")
        overlay.showDelivery(.interrupted(remaining: "剩余部分"), turn: 1)
        XCTAssertEqual(overlay.model.state, .recoverable(turn: 1, reason: .remaining))
        XCTAssertEqual(DictationRecovery.Reason.remaining.copyTitle, "复制剩余部分")
        overlay.showPreparing()
        overlay.showRecording()
        overlay.deferRecovery(2)
        overlay.keepRecoveries([2])
        XCTAssertEqual(overlay.model.state, .recording)
        overlay.showWriting("后一句")
        overlay.showDelivery(.confirmed, turn: 3)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(overlay.model.state, .notice("有 1 条听写待核对，可从菜单取回"))
        overlay.hideImmediately()
        XCTAssertEqual(overlay.model.state, .hidden)
    }

    @MainActor func testShortUtteranceAndNewRecordingDoNotLoseTheirIndicator() async throws {
        _ = NSApplication.shared
        let overlay = RemoteVoiceOverlayController(visibleFrame: { NSRect(x: -95_000, y: 0, width: 1000, height: 800) })
        defer { overlay.hideImmediately() }
        overlay.showRecording()
        overlay.showFinalizing()
        overlay.showWriting("好")
        XCTAssertTrue(overlay.model.showsPreview)
        overlay.showDelivery(.confirmed, turn: 1)
        overlay.showPreparing()
        overlay.showRecording()
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(overlay.model.state, .recording)
        XCTAssertFalse(overlay.model.showsPreview)
        overlay.hideImmediately()
        overlay.updateTranscript("已取消的一句", stablePrefix: "")
        XCTAssertEqual(overlay.model.state, .hidden)
        XCTAssertTrue(overlay.model.transcript.isEmpty)
    }

    @MainActor func testNonVoiceButtonsPreserveClickableCaretRecovery() async throws {
        let app = NSApplication.shared
        let existing = Set(app.windows.map(ObjectIdentifier.init))
        let overlay = RemoteVoiceOverlayController(visibleFrame: { NSRect(x: -94_000, y: 0, width: 1000, height: 800) })
        defer { overlay.hideImmediately() }
        let keys = RemoteKeyMonitor()
        let delegate = AppDelegate(keyMonitor: keys, voiceOverlay: overlay)
        defer { withExtendedLifetime(delegate) {} }
        keys.deviceAdded(1, result: kIOReturnSuccess)
        func pressNonVoiceKeys() {
            for packet in [[0x9E, 1], [0x89, 1], [0x41, 0], [0x24, 2]] as [[UInt8]] {
                keys.receive(Data(packet), reportID: 2, from: 1)
                keys.receive(Data([0, 0]), reportID: 2, from: 1)
            }
        }
        pressNonVoiceKeys()
        XCTAssertEqual(overlay.model.state, .hidden)
        var chosen: Int?
        overlay.model.onChooseCaret = { chosen = $0 }
        overlay.showRecovery(turn: 7, reason: .chooseCaret, canRetry: true)
        pressNonVoiceKeys()
        XCTAssertEqual(overlay.model.state, .recoverable(turn: 7, reason: .chooseCaret))
        let panel = try XCTUnwrap(app.windows.compactMap { $0 as? NSPanel }.first { !existing.contains(ObjectIdentifier($0)) })
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.ignoresMouseEvents)
        try await press("在此输入", in: accessibleContent(of: panel))
        XCTAssertEqual(chosen, 7)
        var copied: Int?
        var retried = false
        overlay.model.onCopy = { copied = $0 }
        overlay.model.onRetry = { retried = true }
        try await press("复制这次听写", in: accessibleContent(of: panel))
        XCTAssertEqual(copied, 7)
        try await press("常用词重识别", in: accessibleContent(of: panel))
        XCTAssertTrue(retried)
        overlay.showRecovery(turn: 8, reason: .remaining)
        try await press("复制剩余部分", in: accessibleContent(of: panel))
        XCTAssertEqual(copied, 8)
    }

    @MainActor func testIdleNoticeDoesNotOverwriteActiveOrRecoverableOverlay() {
        _ = NSApplication.shared
        let overlay = RemoteVoiceOverlayController(visibleFrame: { NSRect(x: -96_000, y: 0, width: 1000, height: 800) })
        defer { overlay.hideImmediately() }

        overlay.showNoticeIfIdle("遥控器听写已在运行")
        XCTAssertEqual(overlay.model.state, .notice("遥控器听写已在运行"))
        overlay.showNoticeIfIdle("语音已连接")
        XCTAssertEqual(overlay.model.state, .notice("语音已连接"))

        overlay.showRecovery(turn: 2, reason: .unconfirmed, canRetry: true)
        overlay.showNoticeIfIdle("遥控器听写已在运行")
        XCTAssertEqual(overlay.model.state, .recoverable(turn: 2, reason: .unconfirmed))

        overlay.present(.review(original: "旧句", candidate: "新句", canReplace: true, note: nil))
        overlay.showNoticeIfIdle("遥控器听写已在运行")
        XCTAssertEqual(overlay.model.state, .review(original: "旧句", candidate: "新句", canReplace: true, note: nil))

        overlay.showRecording()
        overlay.showNoticeIfIdle("遥控器听写已在运行")
        XCTAssertEqual(overlay.model.state, .recording)

        overlay.showWriting("测试完成")
        overlay.showDelivery(.confirmed, turn: 2, canRetry: true)
        XCTAssertEqual(overlay.model.state, .hidden)
        overlay.showNoticeIfIdle("遥控器听写已在运行")
        XCTAssertEqual(overlay.model.state, .notice("遥控器听写已在运行"))
    }
}
