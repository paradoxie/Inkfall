import AppKit
import Carbon
import IOKit.hid
import XCTest
@testable import ChromecastRemoteBridge

final class BridgeInputTests: XCTestCase {
    func testOnlySupportedBluetoothHardwareMatches() {
        let matches = ChromecastRemote.hidMatches
        XCTAssertEqual(Set(matches.compactMap { $0[kIOHIDTransportKey] as? String }), ["Bluetooth", "BluetoothLowEnergy"])
        for match in matches {
            XCTAssertEqual(match[kIOHIDVendorIDKey] as? Int, 0x18D1)
            XCTAssertEqual(match[kIOHIDProductIDKey] as? Int, 0x9450)
        }
        XCTAssertTrue(ChromecastRemote.matchesPnP(Data([2, 0xD1, 0x18, 0x50, 0x94, 0, 1])))
        XCTAssertFalse(ChromecastRemote.matchesPnP(Data([2, 0xD1, 0x18, 0x51, 0x94, 0, 1])))
        XCTAssertFalse(ChromecastRemote.matchesPnP(Data([0, 0xD1, 0x18, 0x50, 0x94, 0, 1])))
        XCTAssertFalse(ChromecastRemote.matchesPnP(Data()))
        XCTAssertTrue(ChromecastRemote.matchesName(" Chromecast Remote "))
        XCTAssertFalse(ChromecastRemote.matchesName("Other Remote"))
    }

    func testOnlyBackFromAConnectedRemoteCanCancelOncePerPress() {
        let monitor = RemoteKeyMonitor()
        var cancellations = 0
        monitor.onBackPressed = { cancellations += 1 }
        let back = Data([0x24, 0x02]), up = Data([0, 0])
        monitor.deviceAdded(1, result: kIOReturnSuccess)
        monitor.deviceAdded(2, result: kIOReturnNotPermitted)
        monitor.receive(back, reportID: 2, from: 2)
        monitor.receive(back, reportID: 1, from: 1)
        monitor.receive(Data([3]) + back, reportID: 2, from: 1)
        for code: UInt16 in [0x41, 0x42, 0x43, 0x44, 0x45, 0x223, 0xE9, 0xEA, 0xE2, 0x77, 0x78, 0x189, 0x19E] {
            monitor.receive(Data([UInt8(truncatingIfNeeded: code), UInt8(code >> 8)]), reportID: 2, from: 1)
        }
        XCTAssertEqual(cancellations, 0)
        monitor.receive(Data([2]) + back, reportID: 2, from: 1)
        monitor.receive(up, reportID: 2, from: 2)
        monitor.receive(back, reportID: 2, from: 1)
        XCTAssertEqual(cancellations, 1)
        monitor.receive(up, reportID: 2, from: 1)
        monitor.receive(back, reportID: 2, from: 1)
        monitor.deviceRemoved(1)
        monitor.receive(back, reportID: 2, from: 1)
        XCTAssertEqual(cancellations, 2)
        monitor.deviceAdded(1, result: kIOReturnSuccess)
        monitor.receive(back, reportID: 2, from: 1)
        XCTAssertEqual(cancellations, 3)
    }

    func testConnectionStatusDependsOnVoiceEvenWithoutHIDPermission() {
        let monitor = RemoteKeyMonitor()
        let model = BridgeViewModel()
        monitor.onStatusChanged = { model.keyState = $0 }
        XCTAssertEqual(model.connectionText, "语音未连接")
        monitor.deviceAdded(1, result: kIOReturnNotPermitted)
        XCTAssertEqual(model.keyState, .needsPermission)
        model.voiceConnected = true
        XCTAssertEqual(model.connectionText, "语音已连接")
        monitor.deviceAdded(2, result: kIOReturnSuccess)
        XCTAssertEqual(model.connectionText, "语音已连接")
        let mic = UUID()
        model.voiceDevices = [VoiceDevice(id: UUID(), name: "Remote"), VoiceDevice(id: mic, name: "Remote")]
        model.activeVoice = mic
        XCTAssertEqual(model.connectionText, "语音已连接 · \(mic.uuidString.suffix(4))")
        model.voiceConnected = false
        XCTAssertEqual(model.connectionText, "语音未连接")
    }

    func testVoiceWakeFollowsFirstUsableHIDAndReconnect() {
        let monitor = RemoteKeyMonitor()
        var wakes = 0
        monitor.onRemoteWake = { wakes += 1 }
        monitor.deviceAdded(1, result: kIOReturnNotPermitted)
        XCTAssertEqual(wakes, 0)
        monitor.deviceAdded(1, result: kIOReturnSuccess)
        monitor.deviceAdded(2, result: kIOReturnSuccess)
        monitor.receive(Data([0x42, 0]), reportID: 2, from: 2)
        monitor.receive(Data([0, 0]), reportID: 2, from: 2)
        XCTAssertEqual(wakes, 1)
        monitor.deviceRemoved(1)
        monitor.deviceRemoved(2)
        monitor.deviceAdded(3, result: kIOReturnSuccess)
        XCTAssertEqual(wakes, 2)
    }

    func testReplacementUsesLiveCandidatesAndSkipsFailedAttempts() {
        let previous = UUID(), replacement = UUID()
        let live = [(previous, "Chromecast Remote"), (replacement, "Chromecast Voice Remote")]
        XCTAssertEqual(ChromecastRemote.nextCandidate([live[1]], excluding: []), replacement)
        XCTAssertEqual(ChromecastRemote.nextCandidate(live, excluding: [previous]), replacement)
        XCTAssertNil(ChromecastRemote.nextCandidate([], excluding: [previous]))
    }

    func testMissingAccessibilityFieldStillAllowsPasteOnlyWhileTargetIsCurrent() throws {
        try XCTSkipIf(IsSecureEventInputEnabled(), "Secure input disables dictation")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["10"]
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }

        var frontmost: pid_t? = process.processIdentifier
        let target = try XCTUnwrap(DictationTarget.capture { frontmost })
        XCTAssertNil(target.focusedField())
        XCTAssertTrue(target.acceptsKeyboardInput)
        frontmost = nil
        XCTAssertFalse(target.acceptsKeyboardInput)
    }

    func testUnicodeInputPreservesLongTextAndSurrogatePairs() throws {
        let input = String(repeating: "语", count: 19) + "🎙️中文 👩🏽‍💻\n第二行" + String(repeating: "字", count: 42)
        var result = ""
        for character in input {
            let events = try XCTUnwrap(SystemEventPoster.unicodeEvents(for: character))
            XCTAssertEqual(events.map(\.type), [.keyDown, .keyUp])
            for event in events {
                var units = [UniChar](repeating: 0, count: 20), length = 0
                event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
                let part = String(decoding: units.prefix(length), as: UTF16.self)
                XCTAssertEqual(part, String(character))
                if event.type == .keyDown { result += part }
            }
        }
        XCTAssertEqual(result, input)
    }

    @MainActor func testMissingReleaseDestinationDoesNotTouchThePasteboard() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("保留", forType: .string)
        let before = board.changeCount
        let delivery = await SystemEventPoster.pasteText("不要误填", to: nil) { true }
        XCTAssertEqual(delivery, .unconfirmed)
        XCTAssertEqual(board.changeCount, before)
    }

    func testExtendedGraphemeLongerThanAKeyboardEventCannotBePartiallyDispatched() {
        let character = "a" + String(repeating: "\u{0301}", count: 24)
        XCTAssertEqual(character.count, 1)
        XCTAssertNil(SystemEventPoster.unicodeEvents(for: Character(character)))
    }

    @MainActor private func withEditor(_ body: (Process, URL, NSPasteboard) async throws -> Void) async throws {
        try XCTSkipUnless(SystemEventPoster.isAccessibilityTrusted() && !IsSecureEventInputEnabled(), "需要本机辅助功能权限")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/DictationEditor.swift")
        let binary = directory.appendingPathComponent("Editor")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = ["swiftc", fixture.path, "-o", binary.path]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0)
        let ready = directory.appendingPathComponent("ready")
        let child = Process()
        child.executableURL = binary
        child.arguments = [ready.path, board.name.rawValue]
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: ready.path), child.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(child.isRunning)
        try await body(child, directory, board)
    }

    @MainActor private func setEditor(_ mode: String, in directory: URL) async throws {
        let done = directory.appendingPathComponent("done")
        try? FileManager.default.removeItem(at: done)
        try mode.write(to: directory.appendingPathComponent("command"), atomically: true, encoding: .utf8)
        let limit = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: done.path), ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path))
    }

    @MainActor func testCancelledCorrectionKeepsCaretAndComplexTextIsInsertedWithoutClipboard() async throws {
        try await withEditor(checkCorrection)
    }

    @MainActor func testOverlayGetsOnlyEditorGeometryWithoutMovingSelection() async throws {
        try await withEditor { child, directory, board in
            let app = DictationTarget.prepareApplication(child.processIdentifier)
            let target = try XCTUnwrap(DictationTarget.capture(frontmostPID: { child.processIdentifier }))
            let field = try XCTUnwrap(target.focusedField())
            let before = try XCTUnwrap(DictationTarget.position(in: field))
            let count = board.changeCount
            let bounds = try XCTUnwrap(DictationTarget.overlayAvoidanceBounds(in: app))
            XCTAssertGreaterThan(bounds.height, 0)
            XCTAssertLessThan(bounds.height, 140)
            XCTAssertEqual(before, DictationTarget.position(in: field))
            XCTAssertEqual(count, board.changeCount)
            try await setEditor("table", in: directory)
            XCTAssertNil(DictationTarget.overlayAvoidanceBounds(in: app))
        }
    }

    @MainActor func testDelayedEditorOnlyResolvesInTheUnchangedReleaseWindow() async throws {
        try await withEditor { child, directory, _ in
            var activity: UInt64 = 0
            func capture() throws -> DictationTarget.Destination {
                try XCTUnwrap(.capture(activity: { activity }, frontmostPID: { child.processIdentifier }))
            }
            let field = try XCTUnwrap(capture().target.focusedField())
            for mode in ["interaction", "otherWindow", "field"] {
                try await setEditor("opaque", in: directory)
                let release = try capture()
                XCTAssertNil(release.target.focusedField())
                if mode == "interaction" { activity += 1 }
                let pending = Task { @MainActor in
                    await SystemEventPoster.pasteText("听写", to: release) { true }
                }
                try await Task.sleep(for: .milliseconds(60))
                try await setEditor(mode, in: directory)
                let result = await pending.value
                if mode == "field" {
                    XCTAssertEqual(result, .confirmed)
                    try await waitForValue("前听写后", in: field)
                } else {
                    XCTAssertNotEqual(result, .confirmed)
                    try await waitForValue("前旧稿后", in: field)
                }
            }
        }
    }

    @MainActor func testEmptyEditorCanProveFocusWithoutAnAppLevelCaret() async throws {
        try await withEditor { child, directory, board in
            func capture() throws -> DictationTarget.Destination {
                try XCTUnwrap(.capture(activity: { 0 }, frontmostPID: { child.processIdentifier }))
            }
            try await setEditor("field", in: directory)
            let field = try XCTUnwrap(capture().target.focusedField())
            let count = board.changeCount
            for mode in ["marked", "indirect", "noSelection", "unknownAtEnd"] {
                try await setEditor(mode, in: directory)
                let text = mode == "marked" ? "测试一下语音输入" : String(repeating: "长句输入", count: 11)
                let result = await SystemEventPoster.pasteText(text, to: try capture()) { true }
                XCTAssertEqual(result, .confirmed, mode)
                try await waitForValue((mode == "unknownAtEnd" ? "前" : "") + text, in: field)
            }
            try await setEditor("marked", in: directory)
            let original = try capture()
            try await setEditor("moved", in: directory)
            let moved = await SystemEventPoster.pasteText("不要输入", to: original) { true }
            XCTAssertNotEqual(moved, .confirmed)
            try await setEditor("conflict", in: directory)
            let conflict = await SystemEventPoster.pasteText("不要输入", to: try capture()) { true }
            XCTAssertNotEqual(conflict, .confirmed)
            try await waitForValue("", in: field)
            try await setEditor("draftWithoutCaret", in: directory)
            let unreadable = await SystemEventPoster.pasteText("不要输入", to: try capture()) { true }
            XCTAssertEqual(unreadable, .needsCaret)
            try await waitForValue("前旧稿后", in: field)
            try await setEditor("marked", in: directory)
            var receipt: DictationTarget.Insertion?
            let chosen = await SystemEventPoster.typeAtChosenCaret("可以修订", to: try capture(), onConfirmed: { receipt = $0 }) { true }
            XCTAssertEqual(chosen, .confirmed)
            XCTAssertTrue(receipt?.canReplace == true)
            XCTAssertEqual(board.changeCount, count)
        }
    }

    @MainActor func testChangedSelectionAndDroppedFinalChunkDoNotConfirm() async throws {
        try await withEditor { child, directory, _ in
            func capture() throws -> DictationTarget.Destination {
                try XCTUnwrap(.capture(activity: { 0 }, frontmostPID: { child.processIdentifier }))
            }
            try await setEditor("longSelectionA", in: directory)
            let destination = try capture()
            let field = try XCTUnwrap(destination.target.focusedField())
            try await setEditor("longSelectionB", in: directory)
            let changed = await SystemEventPoster.pasteText("替换", to: destination) { true }
            XCTAssertEqual(changed, .needsCaret)
            try await waitForValue("前" + String(repeating: "选", count: 24) + "新稿后", in: field)
            for mode in ["dropLastKnown", "dropLastUnknown"] {
                try await setEditor(mode, in: directory)
                let prefix = String(repeating: "测", count: 20)
                let result = await SystemEventPoster.pasteText(prefix + "后", to: try capture()) { true }
                XCTAssertEqual(result, .interrupted(remaining: "后"), mode)
                try await waitForValue("前" + prefix + "后", in: field)
            }
        }
    }

    @MainActor private func checkCorrection(child: Process, directory: URL, board: NSPasteboard) async throws {
        var activity: UInt64 = 0
        func capture() -> DictationTarget.Destination? {
            DictationTarget.Destination.capture(activity: { activity }, frontmostPID: { child.processIdentifier })
        }
        let deadline = ContinuousClock.now + .seconds(5)
        var captured = capture()
        while captured?.target.focusedField() == nil, child.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
            captured = capture()
        }
        let destination = try XCTUnwrap(captured)
        let field = try XCTUnwrap(destination.target.focusedField())
        var insertion: DictationTarget.Insertion?
        let first = await SystemEventPoster.pasteText("听写", to: destination, onConfirmed: { insertion = $0 }) { true }
        XCTAssertEqual(first, .confirmed)
        let receipt = try XCTUnwrap(insertion)
        let protected = NSPasteboardItem()
        protected.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([protected]))
        let count = board.changeCount
        let cancelled = await SystemEventPoster.pasteText("已取消的修订", replacing: receipt) {
            DictationTarget.position(in: field)?.length == 0
        }
        XCTAssertEqual(cancelled, .unconfirmed)
        XCTAssertEqual(DictationTarget.position(in: field), receipt.after)
        XCTAssertTrue(receipt.canReplace)
        XCTAssertEqual(board.changeCount, count)

        var multiline: DictationTarget.Insertion?
        let changed = await SystemEventPoster.pasteText("两行\n修订", replacing: receipt, onConfirmed: { multiline = $0 }) { true }
        XCTAssertEqual(changed, .confirmed)
        XCTAssertEqual(board.changeCount, count)
        let replacement = try XCTUnwrap(multiline)
        board.clearContents()
        board.setString("原剪贴板", forType: .string)
        let character = "a" + String(repeating: "\u{0301}", count: 24)
        let corrected = await SystemEventPoster.pasteText(character, replacing: replacement) { true }
        XCTAssertEqual(corrected, .confirmed)
        XCTAssertEqual(board.string(forType: .string), "原剪贴板")

        func setEditor(_ mode: String) async throws {
            try await self.setEditor(mode, in: directory)
        }
        try await setEditor("甲")
        let old = capture()
        try await setEditor("乙")
        let switched = await SystemEventPoster.pasteText("错位", to: old) { true }
        XCTAssertEqual(switched, .needsCaret)
        let staleClick = await SystemEventPoster.typeAtChosenCaret("错位", to: old) { true }
        XCTAssertEqual(staleClick, .unconfirmed)
        XCTAssertEqual(DictationTarget.text(in: field, range: CFRange(location: 0, length: 4)), "前乙稿后")
        try await setEditor("table")
        XCTAssertNil(capture())
        try await setEditor("乙")
        let interrupted = capture()
        activity += 1
        let afterInteraction = await SystemEventPoster.pasteText("错位", to: interrupted) { true }
        XCTAssertEqual(afterInteraction, .needsCaret)
        try await setEditor("opaque")
        let opaque = capture()
        let automatic = await SystemEventPoster.pasteText("口述", to: opaque) { true }
        XCTAssertEqual(automatic, .needsCaret)
        let explicit = await SystemEventPoster.typeAtChosenCaret("口述", to: opaque) { true }
        XCTAssertEqual(explicit, .dispatched)
        try await setEditor("field")
        try await waitForValue("前口述后", in: field)
        XCTAssertEqual(DictationTarget.text(in: field, range: CFRange(location: 0, length: 4)), "前口述后")
        XCTAssertEqual(board.string(forType: .string), "原剪贴板")
    }

    @MainActor func testWrittenTextIsConfirmedInAnEditorWithOnlyValueReadback() async throws {
        try await withEditor { child, directory, _ in
            try await setEditor("valueOnly", in: directory)
            let destination = try XCTUnwrap(DictationTarget.Destination.capture(activity: { 0 }, frontmostPID: { child.processIdentifier }))
            let field = try XCTUnwrap(destination.target.focusedField())
            let phrase = "测试一下语音效果"
            let existing = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
            let overlay = RemoteVoiceOverlayController(visibleFrame: { NSRect(x: -90_000, y: 0, width: 800, height: 600) })
            defer { overlay.hideImmediately() }
            overlay.showWriting(phrase)
            let panel = try XCTUnwrap(NSApplication.shared.windows.compactMap { $0 as? NSPanel }.first { !existing.contains(ObjectIdentifier($0)) })
            XCTAssertTrue(panel.isVisible)
            var receipt: DictationTarget.Insertion?
            let result = await SystemEventPoster.pasteText(phrase, to: destination, onConfirmed: { receipt = $0 }) { true }
            var actual: CFTypeRef?
            XCTAssertEqual(AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &actual), .success)
            XCTAssertEqual(actual as? String, phrase)
            var range = CFRange(location: 0, length: phrase.utf16.count)
            let span = try XCTUnwrap(AXValueCreate(.cfRange, &range))
            for key in [kAXStringForRangeParameterizedAttribute, kAXAttributedStringForRangeParameterizedAttribute] {
                var value: CFTypeRef?
                _ = AXUIElementCopyParameterizedAttributeValue(field, key as CFString, span, &value)
                XCTAssertNil(value, key)
            }
            XCTAssertEqual(result, .confirmed)
            XCTAssertTrue(receipt?.canReplace == true)
            overlay.showDelivery(result, turn: 1, canRetry: true)
            XCTAssertEqual(overlay.model.state, .hidden)
            XCTAssertTrue(panel.ignoresMouseEvents)
            XCTAssertFalse(panel.isKeyWindow)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertFalse(panel.isVisible)

            try await setEditor("valueOnlySelection", in: directory)
            let selection = try XCTUnwrap(DictationTarget.Destination.capture(activity: { 0 }, frontmostPID: { child.processIdentifier }))
            let before = try XCTUnwrap(DictationTarget.position(in: field))
            let check = try XCTUnwrap(DictationTarget.valueReadback(for: "同句", in: field, from: before))
            XCTAssertFalse(check())
            let replacement = await SystemEventPoster.pasteText("同句", to: selection) { true }
            XCTAssertEqual(replacement, .confirmed)
            try await waitForValue("同句🎙️同句同句", in: field)
        }
    }

    @MainActor func testActivityAfterInsertionDoesNotHideAConfirmedWrite() async throws {
        try await withEditor { child, _, _ in
            var activity: UInt64 = 0
            let destination = try XCTUnwrap(DictationTarget.Destination.capture(activity: { activity }, frontmostPID: { child.processIdentifier }))
            let field = try XCTUnwrap(destination.target.focusedField())
            let phrase = "测试一下语音效果"
            let result = Task { @MainActor in await SystemEventPoster.pasteText(phrase, to: destination) { true } }
            try await waitForValue("前" + phrase + "后", in: field)
            activity += 1
            let delivery = await result.value
            XCTAssertEqual(delivery, .confirmed)
        }
    }

    @MainActor private func waitForValue(_ expected: String, in field: AXUIElement) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        var actual: CFTypeRef?
        repeat {
            try await Task.sleep(for: .milliseconds(10))
            _ = AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &actual)
        } while actual as? String != expected && .now < deadline
        XCTAssertEqual(actual as? String, expected)
    }

    @MainActor func testExactFieldValueCanConfirmWithAStaleCaretButCannotAuthorizeCorrection() async throws {
        try await withEditor { child, directory, _ in
            try await setEditor("staleCaret", in: directory)
            let destination = try XCTUnwrap(DictationTarget.Destination.capture(activity: { 0 }, frontmostPID: { child.processIdentifier }))
            let field = try XCTUnwrap(destination.target.focusedField())
            let before = DictationTarget.position(in: field)
            let phrase = "测试一下语音效果"
            var receipt: DictationTarget.Insertion?
            let result = await SystemEventPoster.pasteText(phrase, to: destination, onConfirmed: { receipt = $0 }) { true }
            try await waitForValue(phrase, in: field)
            XCTAssertEqual(DictationTarget.position(in: field), before)
            XCTAssertEqual(result, .confirmed)
            XCTAssertNil(receipt)
        }
    }

    @MainActor func testRevertedWriteOrLostFocusShowsRecovery() async throws {
        try await withEditor { child, directory, _ in
            let overlay = RemoteVoiceOverlayController(visibleFrame: { NSRect(x: -90_000, y: 0, width: 800, height: 600) })
            defer { overlay.hideImmediately() }
            for mode in ["乙", "table"] {
                try await setEditor("乙", in: directory)
                let destination = try XCTUnwrap(DictationTarget.Destination.capture(activity: { 0 }, frontmostPID: { child.processIdentifier }))
                let field = try XCTUnwrap(destination.target.focusedField())
                let result = Task { @MainActor in await SystemEventPoster.pasteText("测试", to: destination) { true } }
                try await waitForValue("前测试后", in: field)
                try await setEditor(mode, in: directory)
                let delivery = await result.value
                XCTAssertEqual(delivery, mode == "table" ? .dispatched : .unconfirmed)
                overlay.showDelivery(delivery, turn: 1)
                XCTAssertEqual(overlay.model.state, .recoverable(turn: 1, reason: mode == "table" ? .dispatched : .unconfirmed))
                try await waitForValue(mode == "table" ? "前测试后" : "前乙稿后", in: field)
            }
        }
    }

    @MainActor func testAnEditorThatHidesItsTextKeepsRecoveryAfterDispatch() async throws {
        try await withEditor { child, directory, _ in
            try await setEditor("unreadable", in: directory)
            let destination = try XCTUnwrap(DictationTarget.Destination.capture(activity: { 0 }, frontmostPID: { child.processIdentifier }))
            let field = try XCTUnwrap(destination.target.focusedField())
            let phrase = "测试一下语音效果"
            let delivery = await SystemEventPoster.pasteText(phrase, to: destination) { true }
            var value: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &value)
            XCTAssertNil(value)
            XCTAssertEqual(delivery, .dispatched)
            try await setEditor("field", in: directory)
            try await waitForValue(phrase, in: field)
        }
    }

    @MainActor func testKeyboardDeliveryConfirmsEveryChunkInABackgroundEditor() async throws {
        try await withEditor { child, directory, _ in
            try await setEditor("typed", in: directory)
            XCTAssertNotEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, child.processIdentifier)
            let destination = try XCTUnwrap(DictationTarget.Destination.capture(activity: { 0 }, frontmostPID: { child.processIdentifier }))
            let field = try XCTUnwrap(destination.target.focusedField())
            XCTAssertFalse(DictationTarget.canReplaceSelection(in: field))
            let phrase = "测试一下语音效果" + String(repeating: "连续听写", count: 6)
            let result = await SystemEventPoster.pasteText(phrase, to: destination) { true }
            try await waitForValue("前" + phrase + "后", in: field)
            XCTAssertEqual(result, .confirmed)
            XCTAssertNotEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, child.processIdentifier)
        }
    }

    func testRecoveredDraftsFollowRecordingOrderWhenDeliveriesFinishOutOfOrder() {
        var recovery = DictationRecovery()
        recovery.save("后一句的已识别部分", turn: 3)
        recovery.save("前一句写入待核对", turn: 2)
        XCTAssertEqual(recovery.entries.map(\.turn), [2, 3])
    }

    func testRecoveryExpiresIndividuallyAndRetainsTheLatestCompleteDrafts() {
        let now = ContinuousClock.now
        var recovery = DictationRecovery()
        for turn in 0..<12 {
            recovery.save("重复内容", turn: turn, at: now + .seconds(turn))
        }
        XCTAssertEqual(recovery.entries.map(\.turn), Array(4..<12))
        recovery.remove(turn: 5)
        recovery.expire(at: now + .seconds(606))
        XCTAssertEqual(recovery.entries.map(\.turn), Array(7..<12))
        recovery.save("修订", turn: 11, at: now + .seconds(607))
        XCTAssertEqual(recovery.entries.filter { $0.turn == 11 }.map(\.text), ["修订"])
        let long = String(repeating: "稿", count: 100_000)
        recovery.save(long, turn: 12, at: now + .seconds(608))
        XCTAssertEqual(recovery.entries.map(\.text), [long])
        recovery.expire(at: now + .seconds(1208))
        XCTAssertTrue(recovery.entries.isEmpty)
    }

    func testDiagnosticLogHasAHardSizeLimit() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("test.log")
        let limit = BridgeLogger.maximumBytes
        try BridgeLogger.append(Data(repeating: 1, count: limit), to: url)
        try BridgeLogger.append(Data([2]), to: url)
        try BridgeLogger.append(Data(repeating: 3, count: limit + 1), to: url)
        XCTAssertEqual(try Data(contentsOf: url), Data([2]))
    }

    func testRecognitionRequestRequiresLocalAudioProcessing() {
        XCTAssertTrue(RemoteVoiceDictationManager.makeOnDeviceRequest().requiresOnDeviceRecognition)
        XCTAssertEqual(RemoteVoiceDictationManager.makeOnDeviceRequest().contextualStrings, [])
        let request = RemoteVoiceDictationManager.makeOnDeviceRequest(terms: ["飞书", "Visual Studio Code"])
        XCTAssertTrue(request.requiresOnDeviceRecognition)
        XCTAssertEqual(request.contextualStrings, ["飞书", "Visual Studio Code"])
    }

    func testIgnoredOrPartialWritesCannotReportSuccess() {
        let before = DictationTarget.Position(location: 0, length: 0, count: 0)
        XCTAssertFalse(DictationTarget.confirms("听写", before: before, after: before) { _ in
            XCTFail("The control did not change"); return "听写"
        })
        let partial = DictationTarget.Position(location: 1, length: 0, count: 1)
        XCTAssertFalse(DictationTarget.confirms("听写", before: before, after: partial) { _ in "听" })
        let full = DictationTarget.Position(location: 2, length: 0, count: 2)
        XCTAssertFalse(DictationTarget.confirms("听写", before: before, after: full) { _ in "同音" })
        XCTAssertFalse(DictationTarget.confirms("听写", before: before, after: full) { _ in nil })
    }

    func testWebPlaceholderAndSelectionCheckOnlyTheInsertedRange() {
        let text = "听写🎙️", size = text.utf16.count
        let placeholder = DictationTarget.Position(location: 1, length: 0, count: 1, emptyParagraph: true)
        let end = DictationTarget.Position(location: size, length: 0, count: size)
        XCTAssertTrue(DictationTarget.confirms(text, before: placeholder, after: end) { range in
            XCTAssertEqual(range.location, 0); XCTAssertEqual(range.length, size); return text
        })
        let selection = DictationTarget.Position(location: 3, length: size, count: size + 7)
        let replaced = DictationTarget.Position(location: 3 + size, length: 0, count: size + 7)
        XCTAssertTrue(DictationTarget.confirms(text, before: selection, after: replaced) { range in
            XCTAssertEqual(range.location, 3); XCTAssertEqual(range.length, size); return text
        })
        let one = DictationTarget.Position(location: 1, length: 0, count: 1)
        XCTAssertTrue(DictationTarget.confirms("好", before: placeholder, after: one) { _ in "好" })
        XCTAssertFalse(DictationTarget.confirms("好", before: one, after: one) { _ in "好" })
        let hintLength = "和 Codex 一起工作".utf16.count
        let hint = DictationTarget.Position(location: hintLength, length: 0, count: hintLength, emptyParagraph: true)
        XCTAssertTrue(DictationTarget.confirms(text, before: hint, after: end) { range in
            XCTAssertEqual(range.location, 0); XCTAssertEqual(range.length, size); return text
        })
        let sameSize = String(repeating: "字", count: hintLength)
        XCTAssertTrue(DictationTarget.confirms(sameSize, before: hint, after: hint, changedDuringInput: true) { _ in sameSize })
    }

    func testMovingTheCaretOverExistingIdenticalTextCannotConfirmDelivery() {
        let before = DictationTarget.Position(location: 0, length: 0, count: 2)
        let moved = DictationTarget.Position(location: 2, length: 0, count: 2)
        XCTAssertFalse(DictationTarget.confirms("听写", before: before, after: moved) { _ in "听写" })
    }

    func testCursorMovementWithUnknownDocumentLengthCannotConfirmIdenticalText() {
        let before = DictationTarget.Position(location: 0, length: 0, count: nil)
        let after = DictationTarget.Position(location: 2, length: 0, count: nil)
        XCTAssertFalse(DictationTarget.confirms("听写", before: before, after: after) { _ in "听写" })
        XCTAssertTrue(DictationTarget.confirms("听写", before: before, after: after, changedDuringInput: true) { _ in "听写" })
    }

    func testInvalidReportedRangesCannotOverflowDuringVerification() {
        let end = DictationTarget.Position(location: 0, length: 0, count: 4)
        for before in [DictationTarget.Position(location: NSNotFound, length: 0, count: nil),
                       .init(location: 1, length: 0, count: Int.max), .init(location: 0, length: 8, count: 4)] {
            XCTAssertFalse(DictationTarget.confirms("听写", before: before, after: end) { _ in XCTFail(); return nil })
        }
    }

    func testEditorRollbackResetsTheConfirmationInterval() {
        var confirmation = DictationTarget.Confirmation()
        let start = ContinuousClock.now
        XCTAssertFalse(confirmation.observe(true, at: start))
        XCTAssertFalse(confirmation.observe(false, at: start + .milliseconds(145)))
        XCTAssertFalse(confirmation.observe(true, at: start + .milliseconds(180)))
        XCTAssertFalse(confirmation.observe(true, at: start + .milliseconds(300)))
        XCTAssertTrue(confirmation.observe(true, at: start + .milliseconds(410)))
    }
}
