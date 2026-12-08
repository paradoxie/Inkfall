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

    @MainActor func testIndicatorStaysVisibleFromPreparationThroughDeliveryWithoutTakingFocus() throws {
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

        overlay.showRecording()
        XCTAssertFalse(overlay.model.showsPreview)
        overlay.updateLevels(Array(repeating: 0.2, count: 960))
        XCTAssertGreaterThan(try XCTUnwrap(overlay.model.levels.last), 0)
        overlay.updateTranscript("今天", stablePrefix: "")
        XCTAssertTrue(overlay.model.showsPreview)
        screen.origin.x -= screen.width
        overlay.updateTranscript("今天下雨", stablePrefix: "今天")
        XCTAssertEqual(panel.frame.midX, screen.midX, accuracy: 1)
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
        XCTAssertFalse(panel.isVisible)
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

    @MainActor func testUnpairedRemotePressPreservesClickableCaretRecovery() async throws {
        let app = NSApplication.shared
        let existing = Set(app.windows.map(ObjectIdentifier.init))
        let overlay = RemoteVoiceOverlayController(visibleFrame: { NSRect(x: -94_000, y: 0, width: 1000, height: 800) })
        defer { overlay.hideImmediately() }
        let keys = RemoteKeyMonitor(), settings = BridgeViewModel()
        settings.keymap["0x019E"] = KeymapStore.defaultMappings["voice"]
        let delegate = AppDelegate(viewModel: settings, keyMonitor: keys, voiceOverlay: overlay)
        defer { withExtendedLifetime(delegate) {} }
        keys.deviceAdded(1, result: kIOReturnSuccess, identity: "first")
        keys.deviceAdded(2, result: kIOReturnSuccess, identity: "second")
        func pressDictation(from device: UInt) {
            keys.receive(Data([0x9E, 0x01]), reportID: 2, from: device)
            keys.receive(Data([0, 0]), reportID: 2, from: device)
        }
        pressDictation(from: 1)
        XCTAssertEqual(overlay.model.state, .notice("请在设置中关联当前语音遥控器的按键"))
        var chosen: Int?
        overlay.model.onChooseCaret = { chosen = $0 }
        overlay.showRecovery(turn: 7, reason: .chooseCaret, canRetry: true)
        pressDictation(from: 2)
        XCTAssertEqual(overlay.model.state, .recoverable(turn: 7, reason: .chooseCaret))
        let panel = try XCTUnwrap(app.windows.compactMap { $0 as? NSPanel }.first { !existing.contains(ObjectIdentifier($0)) })
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.ignoresMouseEvents)
        try await press("在此输入", in: accessibleContent(of: panel))
        XCTAssertEqual(chosen, 7)
    }

    @MainActor func testIdleNoticeDoesNotOverwriteActiveOrRecoverableOverlay() {
        _ = NSApplication.shared
        let overlay = RemoteVoiceOverlayController(visibleFrame: { NSRect(x: -96_000, y: 0, width: 1000, height: 800) })
        defer { overlay.hideImmediately() }

        overlay.showNoticeIfIdle("🖱 鼠标模式已开启")
        XCTAssertEqual(overlay.model.state, .notice("🖱 鼠标模式已开启"))
        overlay.showNoticeIfIdle("⌨️ 已切回普通按键模式")
        XCTAssertEqual(overlay.model.state, .notice("⌨️ 已切回普通按键模式"))

        overlay.showRecovery(turn: 2, reason: .unconfirmed, canRetry: true)
        overlay.showNoticeIfIdle("请在设置中关联当前语音遥控器的按键")
        XCTAssertEqual(overlay.model.state, .recoverable(turn: 2, reason: .unconfirmed))

        overlay.present(.review(original: "旧句", candidate: "新句", canReplace: true, note: nil))
        overlay.showNoticeIfIdle("🖱 鼠标模式已开启")
        XCTAssertEqual(overlay.model.state, .review(original: "旧句", candidate: "新句", canReplace: true, note: nil))

        overlay.showRecording()
        overlay.showNoticeIfIdle("已关联这只遥控器")
        XCTAssertEqual(overlay.model.state, .recording)

        overlay.showWriting("测试完成")
        overlay.showDelivery(.confirmed, turn: 2, canRetry: true)
        XCTAssertEqual(overlay.model.state, .hidden)
        overlay.showNoticeIfIdle("🖱 鼠标模式已开启")
        XCTAssertEqual(overlay.model.state, .notice("🖱 鼠标模式已开启"))
    }
}
