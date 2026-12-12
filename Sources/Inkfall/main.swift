import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import CoreBluetooth
import CoreGraphics
import CoreText
import Foundation
import IOKit.hid
import Speech
import SwiftUI

private final class MainScheduler {
    private var timer: DispatchSourceTimer?
    private var work: DispatchWorkItem?
    var isScheduled: Bool { timer != nil || work != nil }

    func after(_ seconds: TimeInterval, _ action: @escaping () -> Void) {
        cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.work = nil
            action()
        }
        work = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func repeating(_ interval: TimeInterval, _ action: @escaping () -> Void) {
        cancel()
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + interval, repeating: interval)
        source.setEventHandler(handler: action)
        timer = source
        source.resume()
    }

    func cancel() {
        work?.cancel(); work = nil
        timer?.cancel(); timer = nil
    }

    deinit { cancel() }
}

// MARK: - Paths & Logger

enum AppPaths {
    static let identifier = Bundle.main.bundleIdentifier ?? "com.paradoxie.inkfall"
    static let supportDir = supportDirectory(in: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])

    static func supportDirectory(in root: URL) -> URL {
        let current = root.appendingPathComponent("Inkfall", isDirectory: true)
        let legacy = root.appendingPathComponent("ChromecastRemoteBridge", isDirectory: true)
        // 旧版仍可能持有听写锁或未完成的模型下载，升级时复用原目录。
        if !FileManager.default.fileExists(atPath: current.path), FileManager.default.fileExists(atPath: legacy.path) { return legacy }
        return current
    }

    static let dataDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Inkfall", isDirectory: true)
    static var logURL: URL { dataDir.appendingPathComponent("Inkfall.log") }
    static var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(identifier).plist")
    }

    static func acquireForwardingLock(at file: URL = supportDir.appendingPathComponent("forward.lock")) throws -> FileHandle {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = Darwin.open(file.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EWOULDBLOCK) }
        return handle
    }

    static func hasLoginItem(at url: URL = launchAgentURL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileWriteFileExists) }
        return true
    }

    static func updateLoginItem(at url: URL, executable: URL, migrating: Bool = false) throws {
        if migrating {
            guard try hasLoginItem(at: url),
                  let old = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any],
                  old["Label"] as? String == identifier,
                  old["ProgramArguments"] as? [String] == ["/Applications/ChromecastRemoteBridge.app/Contents/MacOS/ChromecastRemoteBridge"],
                  old["RunAtLoad"] as? Bool == true, old["KeepAlive"] as? Bool == false, old.count == 4 else { return }
        }
        let plist: [String: Any] = ["Label": identifier, "ProgramArguments": [executable.path], "RunAtLoad": true, "KeepAlive": false]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url, options: .atomic)
    }

    static func loginExecutable(in bundle: Bundle = .main) throws -> URL {
        let location = bundle.bundleURL.resolvingSymlinksInPath()
        guard location.pathExtension == "app", let executable = bundle.executableURL,
              !location.pathComponents.contains("AppTranslocation"),
              try location.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly != true else {
            throw CocoaError(.fileWriteVolumeReadOnly)
        }
        return executable.resolvingSymlinksInPath()
    }
}

final class InkfallLogger {
    static let shared = InkfallLogger()
    static let maximumBytes = 1_048_576
    private let queue = DispatchQueue(label: "com.paradoxie.inkfall.logger")
    private let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private init() { try? FileManager.default.createDirectory(at: AppPaths.dataDir, withIntermediateDirectories: true) }

    func log(_ message: String) {
        let at = Date()
        queue.async {
            try? FileManager.default.createDirectory(at: AppPaths.dataDir, withIntermediateDirectories: true)
            try? Self.append(Data("[\(self.formatter.string(from: at))] \(message)\n".utf8), to: AppPaths.logURL)
        }
    }

    static func append(_ data: Data, to url: URL) throws {
        guard data.count <= maximumBytes else { return }
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard flock(handle.fileDescriptor, LOCK_EX) == 0 else { return }
        if try handle.seekToEnd() > UInt64(maximumBytes - data.count) {
            try handle.truncate(atOffset: 0)
            try handle.seek(toOffset: 0)
        }
        try handle.write(contentsOf: data)
    }
}

// MARK: - System Event Poster

enum DictationDelivery: Equatable {
    case confirmed, dispatched, unconfirmed
    case interrupted(remaining: String)
    case needsCaret

    var recoveryReason: DictationRecovery.Reason? {
        switch self {
        case .confirmed: return nil
        case .dispatched: return .dispatched
        case .needsCaret: return .chooseCaret
        case .unconfirmed, .interrupted: return .unconfirmed
        }
    }
}

enum SystemEventPoster {
    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted() && CGPreflightPostEventAccess()
    }

    @MainActor static func pasteText(_ text: String, to destination: DictationTarget.Destination? = nil,
                                     replacing insertion: DictationTarget.Insertion? = nil,
                                     after previous: DictationTarget.Insertion? = nil, joinClauses: Bool = false,
                                     onConfirmed: ((DictationTarget.Insertion) -> Void)? = nil,
                                     while isCurrent: () -> Bool) async -> DictationDelivery {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, isCurrent(), !Task.isCancelled,
              isAccessibilityTrusted(), !IsSecureEventInputEnabled() else { return .unconfirmed }

        let destination = await destination?.resolvingFocus(while: isCurrent)
        guard let target = insertion?.target ?? destination?.target else { return .unconfirmed }
        if insertion == nil, destination?.isCurrent(after: previous) != true {
            return target.allowsExplicitTyping ? .needsCaret : .unconfirmed
        }
        guard let field = target.focusedField(),
              var before = DictationTarget.position(in: field, checkPlaceholder: insertion == nil) else { return .unconfirmed }
        if let insertion, !insertion.canReplace { return .unconfirmed }
        var separator = ""
        if joinClauses, insertion == nil, let previous, previous.ends(in: field, at: before) {
            separator = DictationPunctuation.separator(after: previous.original, before: text)
        }
        let input = separator + text
        // 旧版借助下面的快捷键输入，恢复剪贴板时可能覆盖其他应用刚复制的内容。
        // Cmd + V
        // 保密或尚未兑现的剪贴板内容必须原样保留。
        let atomic = !DictationTarget.isWebEditor(field) && DictationTarget.canReplaceSelection(in: field)
        let canType = input.allSatisfy { $0.utf16.count <= unicodeEventLimit } && input.unicodeScalars.allSatisfy {
            $0.properties.generalCategory != .control || ($0 == "\n" && DictationTarget.isMultiline(field))
        }
        guard atomic || (canType && DictationTarget.supportsRangeReadback(field, count: before.count)) else {
            return insertion == nil && canType && target.allowsExplicitTyping ? .needsCaret : .unconfirmed
        }
        var selectedOriginal = false, dispatched = false
        defer {
            if selectedOriginal, !dispatched { insertion?.restoreCaretIfSelected(in: field) }
        }
        if let insertion {
            guard await insertion.selectOriginal(in: field, while: isCurrent) else { return .unconfirmed }
            selectedOriginal = true
            guard let selection = DictationTarget.position(in: field), selection.location == insertion.location,
                  selection.length == insertion.length else { return .unconfirmed }
            before = selection
        }
        let activity = target.activity()
        func stillFocused() -> Bool {
            isCurrent() && !Task.isCancelled && target.activity() == activity && target.hasFocus(field)
        }
        guard stillFocused(), insertion != nil || destination?.isCurrent(after: previous) == true,
              let selection = DictationTarget.position(in: field),
              selection.location == before.location, selection.length == before.length, selection.count == before.count else { return .unconfirmed }

        var batchBefore = before, batchContext = DictationTarget.Context(field, before)
        var verifiedEnd = input.startIndex
        let valueReadback = DictationTarget.valueReadback(for: input, in: field, from: before)
        func matchesPrefix(_ end: String.Index) -> Bool {
            // 只有从空框开始、逐批全文一致时，才能在选区接口缺失时继续。
            guard end > input.startIndex, valueReadback != nil, before.count == 0 || before.emptyParagraph else { return false }
            return DictationTarget.matchesValue(String(input[..<end]), in: field, checkPlaceholder: before.emptyParagraph)
        }
        func unchangedSinceBatch() -> Bool {
            guard let live = DictationTarget.position(in: field) else { return matchesPrefix(verifiedEnd) }
            return live.location == batchBefore.location && live.length == batchBefore.length && live.count == batchBefore.count
                && DictationTarget.Context(field, live) == batchContext
        }
        func contentChanged() -> Bool {
            guard before.count == nil || batchBefore.count == nil, let now = DictationTarget.position(in: field) else { return false }
            // 前几批成功不能证明末批写入，光标后的原文也可能恰好与末字相同。
            let originalRange = DictationTarget.Position(location: batchBefore.location, length: batchBefore.length, count: now.count)
            return DictationTarget.Context(field, originalRange).changed(from: batchContext)
        }
        // 通过真实编辑事件提交整段文字。直接设置 AXValue 可能只更新画面，遗漏网页的 input 事件。
        if atomic {
            guard stillFocused() else { return .unconfirmed }
            let status = DictationTarget.replaceSelection(in: field, with: input)
            guard status == .success || status == .cannotComplete else { return .unconfirmed }
            dispatched = true
        } else {
            var index = input.startIndex
            var replaced = insertion?.original.utf16.count
            while index != input.endIndex {
                let batchStart = index
                let end = unicodeBatchEnd(in: input, from: index)
                let chunk = String(input[index..<end])
                guard stillFocused(), unchangedSinceBatch() else { return .interrupted(remaining: String(input[index...])) }
                guard let events = unicodeEvents(forText: chunk == "\n" ? "\r" : chunk) else { return .unconfirmed }
                dispatched = true
                for event in events { event.postToPid(target.pid) }
                index = end
                if index < input.endIndex {
                    let deadline = ContinuousClock.now + .milliseconds(500)
                    var progressed = false
                    repeat {
                        guard stillFocused() else { break }
                        let caret = DictationTarget.position(in: field)
                        if caret == nil, matchesPrefix(index) {
                            let count = input[..<index].utf16.count
                            batchBefore = .init(location: count, length: 0, count: count)
                            batchContext = DictationTarget.Context(field, batchBefore)
                        } else if caret?.length == 0,
                           DictationTarget.containsInsertedText(chunk, in: field, from: batchBefore, changedDuringInput: contentChanged(), replacedLength: replaced),
                           let receipt = target.insertion(of: chunk, from: batchBefore, in: field) {
                            batchBefore = receipt.after
                            batchContext = receipt.context
                        } else {
                            if let caret, caret.length != 0, caret != batchBefore { break }
                            try? await Task.sleep(for: .milliseconds(8))
                            continue
                        }
                        verifiedEnd = index
                        replaced = nil
                        progressed = true
                        break
                    } while ContinuousClock.now < deadline
                    if !progressed {
                        let applied = target.hasFocus(field) && DictationTarget.containsInsertedText(
                            chunk, in: field, from: batchBefore, changedDuringInput: contentChanged(), replacedLength: replaced)
                        return .interrupted(remaining: String(input[(applied ? index : batchStart)...]))
                    }
                }
            }
        }

        let deadline = ContinuousClock.now + .seconds(2)
        var confirmation = DictationTarget.Confirmation()
        repeat {
            guard isCurrent(), !Task.isCancelled else { return .unconfirmed }
            guard target.hasFocus(field) else { return .dispatched }
            // 已读到原位置的文字后，其他按键不应打断只读复核。首次读回仍须能归因于本次写入。
            let canUseRange = confirmation.firstMatch != nil || target.activity() == activity
            guard canUseRange || valueReadback != nil else { return .dispatched }
            let rangeMatches = canUseRange && DictationTarget.containsInsertedText(
                input, in: field, from: before, changedDuringInput: contentChanged(), replacedLength: insertion?.original.utf16.count)
            let matches = rangeMatches || valueReadback?() == true
            if confirmation.observe(matches, at: .now) {
                if let receipt = target.insertion(of: text, afterPrefixOfLength: separator.utf16.count, from: before, in: field) { onConfirmed?(receipt) }
                return .confirmed
            }
            try? await Task.sleep(for: .milliseconds(35))
        } while ContinuousClock.now < deadline
        guard isCurrent(), !Task.isCancelled else { return .unconfirmed }
        if verifiedEnd > input.startIndex, stillFocused(), unchangedSinceBatch() {
            return .interrupted(remaining: String(input[verifiedEnd...]))
        }
        return target.hasFocus(field) && DictationTarget.canReadContent(in: field) ? .unconfirmed : .dispatched
    }

    @MainActor static func typeAtChosenCaret(_ text: String, to destination: DictationTarget.Destination?,
                                             onConfirmed: ((DictationTarget.Insertion) -> Void)? = nil,
                                             while isCurrent: () -> Bool) async -> DictationDelivery {
        guard let destination else { return .unconfirmed }
        let result = await pasteText(text, to: destination, onConfirmed: onConfirmed, while: isCurrent)
        if result != .needsCaret { return result }
        guard destination.canTypeWithoutReadback, text.allSatisfy({ $0.utf16.count <= unicodeEventLimit }),
              text.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control && !CharacterSet.newlines.contains($0) }) else { return .unconfirmed }
        let activity = destination.target.activity()
        var i = text.startIndex
        while i < text.endIndex {
            guard isCurrent(), !Task.isCancelled, destination.target.allowsExplicitTyping,
                  activity == destination.target.activity() else { return .interrupted(remaining: String(text[i...])) }
            let end = unicodeBatchEnd(in: text, from: i)
            guard let events = unicodeEvents(forText: String(text[i..<end])) else { return .unconfirmed }
            for event in events { event.postToPid(destination.target.pid) }
            i = end
            if i < text.endIndex { try? await Task.sleep(for: .milliseconds(12)) }
        }
        return .dispatched
    }

    private static let unicodeEventLimit = 20

    static func unicodeEvents(for character: Character) -> [CGEvent]? {
        unicodeEvents(forText: String(character))
    }

    private static func unicodeBatchEnd(in text: String, from start: String.Index) -> String.Index {
        if text[start] == "\n" { return text.index(after: start) }
        var end = start, units = 0
        while end < text.endIndex, text[end] != "\n" {
            let next = units + text[end].utf16.count
            if next > unicodeEventLimit { break }
            units = next
            text.formIndex(after: &end)
        }
        return end
    }

    private static func unicodeEvents(forText text: String) -> [CGEvent]? {
        let units = Array(text.utf16)
        guard !units.isEmpty, units.count <= unicodeEventLimit,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return nil }
        units.withUnsafeBufferPointer { buffer in
            for event in [down, up] {
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress!)
            }
        }
        return [down, up]
    }
}

// MARK: - Voice Recognition & HUD Floating Overlay

enum RemoteVoiceOverlayState: Equatable {
    case hidden, preparing, recording, finalizing, writing, retrying
    case failed(String), notice(String)
    case modelOffer(message: String, model: QwenModel, recoveredTurn: Int?, containsPreview: Bool)
    case recoverable(turn: Int, reason: DictationRecovery.Reason)
    case review(original: String, candidate: String, canReplace: Bool, note: String?)

    var recoveryTurn: Int? {
        switch self {
        case .recoverable(let turn, _), .modelOffer(_, _, let turn?, _): turn
        default: nil
        }
    }

    var progressLabel: String? {
        switch self {
        case .preparing: "准备听写"
        case .finalizing: "正在识别"
        case .writing: "正在输入"
        default: nil
        }
    }

    var indicatorSymbol: String {
        switch self {
        case .preparing: "hourglass"
        case .finalizing: "waveform"
        case .writing: "arrow.up.doc.fill"
        default: "mic.fill"
        }
    }

    var motionPhase: CGFloat {
        switch self {
        case .preparing: 0
        case .recording: 1
        case .finalizing: 2
        default: 3
        }
    }
}

@Observable final class RemoteVoiceOverlayModel {
    var state: RemoteVoiceOverlayState = .hidden
    private(set) var arrivingText = NSRange()
    var transcript = "" {
        didSet {
            guard transcript != oldValue else { return }
            // 识别器可能只改正句中一个字，前后未变的内容都应保持静止。
            var before = oldValue[...], after = transcript[...]
            while let c = before.first, c == after.first { before.removeFirst(); after.removeFirst() }
            while let c = before.last, c == after.last { before.removeLast(); after.removeLast() }
            arrivingText = NSRange(after.startIndex..<after.endIndex, in: transcript)
        }
    }
    var stablePrefix = ""
    // 波形按显示帧读取音量，音频包不必触发文字、按钮和玻璃布局刷新。
    @ObservationIgnored var meter = DictationLevelMeter()
    var glassEnergy: CGFloat = 0
    var canRetry = false
    var handsFree = false
    var showProgress = false
    var showsPreview: Bool {
        switch state {
        case .recording, .finalizing, .writing: !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default: false
        }
    }
    // 从句首断行，新增一个字不应改变前两行的起点。
    static func previewLines(_ text: String) -> ArraySlice<NSRange> {
        let attributed = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14)])
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        var lines: [NSRange] = []
        var start = 0
        while start < attributed.length {
            let length = CTTypesetterSuggestLineBreak(typesetter, start, 296)
            guard length > 0 else { break }
            lines.append(NSRange(location: start, length: length))
            start += length
        }
        return lines.suffix(3)
    }

    var onFinishAndPaste: (() -> Void)?
    var onCancel: (() -> Void)?
    var onCopy: ((Int) -> Void)?
    var onChooseCaret: ((Int) -> Void)?
    var onRetry: (() -> Void)?
    var onModelDownload: (@MainActor (QwenModel) -> Void)?
    var onKeep: (() -> Void)?
    var onCopyCandidate: (() -> Void)?
    var onReplace: (() -> Void)?
}

// MARK: - Voice Recognition Floating Overlay (RemoteHub Style)

final class RemoteVoiceOverlayController {
    let model = RemoteVoiceOverlayModel()
    private let modelStore: @MainActor (QwenModel) -> QwenModelStore
    private let visibleFrame: () -> NSRect?
    private let hideScheduler = MainScheduler()
    private let progressScheduler = MainScheduler()
    private var avoidedRect: NSRect?
    private var pendingRecovery = Set<Int>()
    private var panel: RemoteVoiceFloatingPanel?
    private var previewPanel: RemoteVoiceFloatingPanel?

    init(modelStore: @escaping @MainActor (QwenModel) -> QwenModelStore = QwenModelStore.store(for:),
         visibleFrame: @escaping () -> NSRect? = { (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame }) {
        self.modelStore = modelStore
        self.visibleFrame = visibleFrame
    }

    func present(_ state: RemoteVoiceOverlayState, autoHide overrideDuration: TimeInterval? = nil) {
        hideScheduler.cancel()
        progressScheduler.cancel()
        model.showProgress = (state == .finalizing && model.state == .recording && model.handsFree)
            || (state == .writing && model.state == .finalizing && model.showProgress)
        if state.progressLabel != nil && !model.showProgress {
            progressScheduler.after(0.4) { [weak self] in self?.model.showProgress = true }
        }
        let expanding = state.recoveryTurn != nil && model.state.recoveryTurn == nil
        model.state = state
        presentPanel(expanding: expanding)
        let duration: TimeInterval? = overrideDuration ?? {
            switch state {
            case .failed: return 5
            case .recoverable: return 7
            case .notice: return 3
            default: return nil
            }
        }()
        if let duration { hideScheduler.after(duration) { [weak self] in self?.hideImmediately() } }
    }

    func showNoticeIfIdle(_ message: String, duration: TimeInterval = 1.4) {
        switch model.state {
        case .hidden, .notice: present(.notice(message), autoHide: duration)
        default: break
        }
    }

    func showPreparing() {
        if let turn = model.state.recoveryTurn { pendingRecovery.insert(turn) }
        avoidedRect = nil
        model.handsFree = false
        model.transcript = ""; model.stablePrefix = ""; model.canRetry = false
        present(.preparing)
    }

    func avoidCaret(_ rect: NSRect) {
        guard model.state == .preparing || model.state == .recording, avoidedRect == nil else { return }
        avoidedRect = rect
        presentPanel(raise: false)
    }

    func showRecording(transcript: String = "") {
        model.transcript = transcript; model.stablePrefix = ""
        model.meter = DictationLevelMeter(); model.glassEnergy = 0
        present(.recording)
    }

    func updateLevels(_ samples: [Float]) {
        guard model.state == .recording else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if model.meter.transitionStart > 0, now - model.meter.transitionStart > 0.4 {
            model.meter = DictationLevelMeter()
        }
        guard model.meter.append(samples, at: now) else { return }
        let energy = model.meter.targetEnergy
        if abs(energy - model.glassEnergy) >= 0.08 || (energy == 0 && model.glassEnergy != 0) {
            model.glassEnergy = energy
        }
    }

    func updateTranscript(_ text: String, stablePrefix: String) {
        guard model.state == .recording, !text.isEmpty else { return }
        guard text != model.transcript || stablePrefix != model.stablePrefix else { return }
        model.transcript = text; model.stablePrefix = stablePrefix
        presentPanel(raise: false)
    }

    func showFinalizing() { present(.finalizing) }

    func showWriting(_ text: String) {
        model.transcript = text; model.stablePrefix = text
        present(.writing)
    }

    func showDelivery(_ delivery: DictationDelivery, turn: Int, canRetry: Bool = false) {
        if case .interrupted(let rest) = delivery, !rest.isEmpty, rest != model.transcript {
            return showRecovery(turn: turn, reason: .remaining, canRetry: canRetry)
        }
        if let reason = delivery.recoveryReason { return showRecovery(turn: turn, reason: reason, canRetry: canRetry) }
        guard model.state == .writing, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return hideImmediately()
        }
        progressScheduler.cancel()
        panel?.ignoresMouseEvents = true
        withAnimation(.easeOut(duration: 0.12)) {
            model.state = .hidden
            model.transcript = ""; model.stablePrefix = ""
        }
        hideScheduler.after(0.12) { [weak self] in self?.hideImmediately() }
    }

    func deferRecovery(_ turn: Int) {
        pendingRecovery.insert(turn)
        if model.state == .hidden && !hideScheduler.isScheduled { showPendingRecovery() }
    }

    func keepRecoveries(_ turns: [Int]) {
        pendingRecovery.formIntersection(turns)
    }

    private func showPendingRecovery() {
        guard !pendingRecovery.isEmpty else { return }
        let count = pendingRecovery.count
        pendingRecovery.removeAll()
        present(.notice("有 \(count) 条听写待核对，可从菜单取回"))
    }

    func showRecovery(turn: Int, reason: DictationRecovery.Reason, canRetry: Bool = false) {
        pendingRecovery.remove(turn)
        model.canRetry = canRetry
        present(.recoverable(turn: turn, reason: reason))
    }

    func showSpeechFailure(_ message: String, hint: SpeechFailureHint, recoveredTurn: Int? = nil,
                           containsPreview: Bool = false, hasRuntime: Bool = QwenModelStore.hasRuntime) {
        let choice = hint != .none && hasRuntime ? MainActor.assumeIsolated {
            QwenModelStore.suggestedDownload(preferred: .preferred, store: modelStore)
        } : nil
        if let choice { present(.modelOffer(message: message, model: choice, recoveredTurn: recoveredTurn, containsPreview: containsPreview)) }
        else if let recoveredTurn { showRecovery(turn: recoveredTurn, reason: containsPreview ? .preview : .incomplete) }
        else { present(.failed(message)) }
    }

    func dismissUnconfirmed() {
        if case .recoverable = model.state { hideImmediately() }
        if case .modelOffer(let message, let choice, _?, _) = model.state {
            present(.modelOffer(message: message, model: choice, recoveredTurn: nil, containsPreview: false))
        }
    }

    func hideImmediately() {
        hideScheduler.cancel()
        progressScheduler.cancel()
        avoidedRect = nil
        model.handsFree = false
        model.state = .hidden; model.transcript = ""; model.stablePrefix = ""; model.canRetry = false
        panel?.resignKey()
        panel?.orderOut(nil)
        previewPanel?.orderOut(nil)
        showPendingRecovery()
    }

    private func presentPanel(raise: Bool = true, expanding: Bool = false) {
        let panel = self.panel ?? makePanel(AnyView(RemoteVoiceOverlayView(model: model, modelStore: modelStore)))
        self.panel = panel
        let inset: CGFloat = 14
        let (width, height): (CGFloat, CGFloat) = {
            switch model.state {
            case .preparing, .recording, .finalizing, .writing: return (152, 52)
            case .recoverable: return (model.canRetry ? 294 : 250, 86)
            case .retrying: return (252, 50)
            case .notice(let text): return (min(520, max(250, CGFloat(text.count) * 14 + 52)), 50)
            case .failed: return (252, 68)
            case .modelOffer: return (326, 158)
            case .review: return (420, 224)
            default: return (186, 50)
            }
        }()
        let size = NSSize(width: width + inset * 2, height: height + inset * 2)
        switch model.state {
        case .recording, .recoverable, .modelOffer, .review, .retrying: panel.ignoresMouseEvents = false
        default: panel.ignoresMouseEvents = true
        }
        let screen = avoidedRect.flatMap { caret in
            NSScreen.screens.first { $0.frame.contains(CGPoint(x: caret.midX, y: caret.midY)) }?.visibleFrame
        }
        if let visible = screen ?? visibleFrame() {
            var y = visible.minY + 24 - inset
            // 按三行预览预留空间，避免说到一半浮层跳位。
            let footprint = NSRect(x: visible.midX - 178, y: y, width: 356, height: 164)
            if let caret = avoidedRect, footprint.intersects(caret.insetBy(dx: -8, dy: -8)) {
                y = max(y, min(visible.maxY - footprint.height, caret.maxY + 8))
            }
            let frame = NSRect(x: (visible.midX - size.width / 2).rounded(),
                               y: y.rounded(),
                               width: size.width, height: size.height)
            if panel.frame != frame { panel.setFrame(frame, display: false) }
        }
        if (!panel.isVisible || expanding), !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let layer = panel.contentView?.layer {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = expanding ? 0.55 : 0; fade.toValue = 1
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = expanding ? 0.93 : 0.97; scale.toValue = 1
            let entrance = CAAnimationGroup()
            entrance.animations = [fade, scale]; entrance.duration = 0.16
            entrance.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(entrance, forKey: "capsuleEntrance")
        }
        if raise || !panel.isVisible { panel.orderFrontRegardless() }
        guard model.showsPreview else {
            if let previewPanel, previewPanel.isVisible { previewPanel.orderOut(nil) }
            return
        }

        // 预览独立于可点击的胶囊，长短变化时不会挪动控件，也不会拦截编辑器的鼠标事件。
        let preview = previewPanel ?? makePanel(AnyView(RemoteVoiceTranscriptPreview(model: model)))
        previewPanel = preview
        preview.ignoresMouseEvents = true
        let previewWidth: CGFloat = 328 + 2 * inset
        let previewFrame = NSRect(x: (panel.frame.midX - previewWidth / 2).rounded(),
                                  y: panel.frame.maxY - 2 * inset + 4, width: previewWidth, height: 80 + 2 * inset)
        if preview.frame != previewFrame { preview.setFrame(previewFrame, display: false) }
        if !preview.isVisible {
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = preview.contentView?.layer {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0.62; fade.toValue = 1
                let lift = CABasicAnimation(keyPath: "transform.translation.y")
                lift.fromValue = layer.isGeometryFlipped ? 2 : -2; lift.toValue = 0
                let entrance = CAAnimationGroup()
                entrance.animations = [fade, lift]; entrance.duration = 0.16
                entrance.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(entrance, forKey: "previewEntrance")
            }
            preview.orderFrontRegardless()
        }
    }

    private func makePanel(_ view: AnyView) -> RemoteVoiceFloatingPanel {
        let panel = RemoteVoiceFloatingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isRestorable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .transient, .ignoresCycle]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        let content = NSHostingView(rootView: AnyView(view.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(14)))
        // 窗口由当前状态定位，旧卡片的最小尺寸会把下一条提示推到屏幕下方。
        content.sizingOptions = []
        content.wantsLayer = true
        panel.contentView = content
        return panel
    }
}

private final class RemoteVoiceFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct RemoteVoiceOverlayView: View {
    let model: RemoteVoiceOverlayModel
    let modelStore: @MainActor (QwenModel) -> QwenModelStore
    @State private var isCapsuleHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isAnimating: Bool {
        switch model.state {
        case .preparing, .recording, .finalizing, .writing: return true
        default: return false
        }
    }

    var body: some View {
        Group {
            switch model.state {
            case .hidden:
                EmptyView()
            case .modelOffer(let message, let choice, let turn, let containsPreview):
                RemoteVoiceSurface(form: .preview, glassStyle: .regular, interactive: true) {
                    DictationModelOfferView(message: message, model: choice, store: modelStore(choice),
                                            containsPreview: containsPreview,
                                            download: { model.onModelDownload?(choice) },
                                            copyPartial: turn.map { id in { model.onCopy?(id) } },
                                            dismiss: { model.onKeep?() })
                }
            case .failed(let message):
                RemoteVoiceSurface(glassStyle: .regular) {
                    Text(message).font(.system(size: 12, weight: .semibold)).foregroundStyle(.red)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 200)
                }
            case .recoverable(let turn, let reason):
                RemoteVoiceSurface(form: .preview, glassStyle: .regular, interactive: true) {
                    VStack(spacing: 10) {
                        Label(reason.guidance, systemImage: reason == .chooseCaret ? "text.cursor" : "exclamationmark.circle")
                            .font(.system(size: 13, weight: .semibold))
                        HStack(spacing: 14) {
                            let choose = reason == .chooseCaret
                            let copyLabel = reason.copyTitle == "复制听写" ? "复制这次听写" : reason.copyTitle
                            Button {
                                if choose { model.onChooseCaret?(turn) } else { model.onCopy?(turn) }
                            } label: {
                                Text(choose ? "在此输入" : reason.copyTitle)
                                    .padding(.horizontal, 12).frame(height: 26)
                                    .foregroundStyle(.white)
                                    .background(Color(red: 0.02, green: 0.37, blue: 0.80), in: Capsule())
                            }
                            .accessibilityLabel(choose ? "在此输入" : copyLabel)
                            if choose {
                                Button(reason.copyTitle) { model.onCopy?(turn) }.accessibilityLabel(copyLabel)
                            }
                            if model.canRetry {
                                Button("常用词重识别") { model.onRetry?() }.fontWeight(.medium)
                            }
                        }
                        .font(.system(size: 12, weight: .semibold)).buttonStyle(.plain)
                        .frame(height: 26)
                    }
                    .frame(width: model.canRetry ? 262 : 218)
                }
            case .retrying:
                RemoteVoiceSurface(glassStyle: .regular, shimmerActive: true, interactive: true) {
                    HStack(spacing: 9) {
                        Text("正在用常用词重识别")
                        Button("取消") { model.onKeep?() }.buttonStyle(.plain)
                    }.font(.system(size: 12, weight: .medium))
                }
            case .notice(let message):
                RemoteVoiceSurface(glassStyle: .regular) {
                    Text(message).font(.system(size: 12, weight: .medium)).lineLimit(1)
                }
            case .review(let original, let candidate, let canReplace, let note):
                DictationReviewView(original: original, candidate: candidate, canReplace: canReplace, note: note,
                                    keep: { model.onKeep?() }, copy: { model.onCopyCandidate?() }, replace: { model.onReplace?() })
            default:
                unifiedCapsule
            }
        }
        .onChange(of: model.state) { _, state in
            if state != .recording { isCapsuleHovered = false }
        }
    }

    private var unifiedCapsule: some View {
        let hoveringControls = model.state == .recording && isCapsuleHovered
        let handsFree = model.state == .recording && model.handsFree
        let hint = handsFree ? "再按结束" : (reduceMotion || model.showProgress ? model.state.progressLabel : nil)
        let phase = model.state.motionPhase
        // 圆点先让出空间，避免提示和按钮在过渡帧中压住圆点。
        let reveal: AnyTransition = reduceMotion ? .identity : .asymmetric(
            insertion: .opacity.animation(.easeOut(duration: 0.10).delay(0.13)),
            removal: .opacity.animation(.easeOut(duration: 0.06))
        )
        return RemoteVoiceSurface(
            glassStyle: .clear,
            shimmerActive: model.state == .preparing || model.state == .finalizing,
            recording: model.state == .recording ? model : nil,
            interactive: model.state == .recording
        ) {
            HStack(spacing: 4) {
                HStack(spacing: 4) {
                    RemoteVoiceBadge(model: model)
                    TimelineView(.animation(paused: !isAnimating || reduceMotion || model.state == .writing)) { _ in
                        RemoteVoiceLiquidDots(meter: model.meter, time: ProcessInfo.processInfo.systemUptime,
                                              phase: phase, reduceMotion: reduceMotion)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: phase)
                    }
                    if !hoveringControls, let hint {
                        Text(hint).fixedSize().contentTransition(reduceMotion ? .identity : .opacity).transition(reveal)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(model.state.progressLabel ?? (handsFree ? "正在聆听，再按结束，返回键取消" : "正在聆听，遥控器返回键取消"))
                if hoveringControls {
                    HStack(spacing: 4) {
                        Button { model.onCancel?() } label: { Text("取消").frame(width: 28, height: 30).contentShape(Rectangle()) }
                        Button { model.onFinishAndPaste?() } label: { Text("完成").frame(width: 28, height: 30).contentShape(Rectangle()) }
                            .foregroundStyle(Color(nsColor: .linkColor))
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .transition(reveal)
                }
            }
            .frame(width: 126, height: 32)
            .font(.system(size: 12, weight: .semibold))
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: hoveringControls)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: hint)
        }
        .onHover { isCapsuleHovered = $0 }
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }
}

extension DictationRecovery.Reason {
    var guidance: String {
        switch self {
        case .chooseCaret: "请先点选要输入的位置"
        case .dispatched: "已发送，请先核对输入框"
        case .unconfirmed: "未确认写入，请先核对输入框"
        case .remaining: "写入中断，请核对已输入的部分"
        default: rawValue
        }
    }

    var copyTitle: String {
        switch self {
        case .preview: "复制预览"
        case .incomplete: "复制已识别部分"
        case .remaining: "复制剩余部分"
        default: "复制听写"
        }
    }
}

private struct RemoteVoiceBadge: View {
    let model: RemoteVoiceOverlayModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let energy = reduceMotion || model.state != .recording ? 0 : model.glassEnergy * 0.45
        let shape = RoundedRectangle(cornerRadius: 8.5, style: .continuous)
        return ZStack {
            shape
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.25, green: 0.72, blue: 1.0),
                            Color(red: 0.06, green: 0.50, blue: 0.98),
                            Color(red: 0.02, green: 0.38, blue: 0.92)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            // 顶部液态弧面高光（随相位极轻摆动）
            shape
                .fill(
                    RadialGradient(
                        colors: [Color.white.opacity(0.52 + Double(energy) * 0.16), Color.white.opacity(0.08), Color.clear],
                        center: UnitPoint(x: 0.35, y: 0.14),
                        startRadius: 1,
                        endRadius: 20
                    )
                )
                .offset(x: energy)
                .clipShape(shape)
            // 底部二次折射冰蓝反光
            shape
                .fill(
                    LinearGradient(
                        colors: [Color.clear, Color(red: 0.55, green: 0.92, blue: 1.0).opacity(0.28 + Double(energy) * 0.18)],
                        startPoint: .center,
                        endPoint: .bottom
                    )
                )
            shape
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.78), Color(red: 0.62, green: 0.92, blue: 1.0).opacity(0.26), Color.white.opacity(0.22)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.85
                )
            Image(systemName: model.state.indicatorSymbol)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.white)
                .contentTransition(reduceMotion ? .identity : .opacity)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: model.state.indicatorSymbol)
                .shadow(color: .black.opacity(0.24), radius: 2, y: 1)
        }
        .frame(width: 28, height: 28)
        .shadow(color: Color(red: 0.10, green: 0.56, blue: 1.0).opacity(0.34 + Double(energy) * 0.32), radius: 7, y: 2.5)
        .animation(reduceMotion ? nil : .smooth(duration: 0.20), value: energy)
    }
}

@available(macOS 15.0, *)
private struct RemoteVoiceInk: TextRenderer {
    let incoming: NSRange
    let elapsed: Double

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            guard elapsed < 0.2, incoming.length > 0,
                  let start = line.flatMap(\.characterIndices).min() else { context.draw(line); continue }
            for run in line {
                for (glyph, index) in zip(run, run.characterIndices) {
                    let offset = start.distance(to: index) - incoming.location
                    guard offset >= 0, offset < incoming.length else { context.draw(glyph); continue }
                    // 一批字同时可读，错峰只影响落定的时间，不让长句排队。
                    let delay = min(0.06, Double(offset) * 0.018)
                    let remaining = pow(1 - min(1, max(0, elapsed - delay) / 0.14), 2)
                    var ink = context
                    ink.opacity *= 1 - 0.64 * remaining
                    ink.translateBy(x: 0, y: 1.6 * remaining)
                    ink.draw(glyph, options: .disablesSubpixelQuantization)
                }
            }
        }
    }
}

private struct RemoteVoiceTranscriptPreview: View {
    let model: RemoteVoiceOverlayModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if model.showsPreview {
            let lines = RemoteVoiceOverlayModel.previewLines(model.transcript)
            let text = model.transcript as NSString
            let stableEnd = model.stablePrefix.utf16.count
            let ink = scheme == .dark ? Color.white : Color(red: 0.06, green: 0.11, blue: 0.19)
            RemoteVoiceSurface(form: .preview, glassStyle: .regular) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(lines, id: \.location) { range in
                        let count = min(range.length, max(0, stableEnd - range.location))
                        let stable = text.substring(with: NSRange(location: range.location, length: count)).trimmingCharacters(in: .newlines)
                        let tentative = text.substring(with: NSRange(location: range.location + count, length: range.length - count)).trimmingCharacters(in: .newlines)
                        let row = Text("\(Text(stable).foregroundColor(ink.opacity(0.92)))\(Text(tentative).foregroundColor(ink.opacity(0.74)))")
                        Group {
                            if reduceMotion || model.state == .writing {
                                row
                            } else if #available(macOS 15.0, *) {
                                let change = NSIntersectionRange(range, model.arrivingText)
                                let local = NSRange(location: change.location - range.location, length: change.length)
                                row.keyframeAnimator(initialValue: 0.2, trigger: stable + tentative) { content, elapsed in
                                    content.textRenderer(RemoteVoiceInk(incoming: local, elapsed: elapsed))
                                } keyframes: { _ in
                                    MoveKeyframe(0.0)
                                    LinearKeyframe(0.2, duration: 0.2)
                                }
                            } else {
                                row.contentTransition(.opacity).animation(.easeOut(duration: 0.14), value: stable + tentative)
                            }
                        }
                        .contentTransition(.identity)
                        .font(.system(size: 14))
                        .lineLimit(1).minimumScaleFactor(0.9)
                        .frame(width: 298, height: 18, alignment: .leading)
                        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                                removal: .move(edge: .top).combined(with: .opacity)))
                    }
                }
                .clipped()
                .padding(.vertical, 2)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(model.transcript)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.17), value: lines.last?.location)
            .transition(.opacity)
        }
    }
}

private struct RemoteVoiceSurface<Content: View>: View {
    enum Form { case capsule, preview }
    enum GlassStyle { case clear, regular }

    var form: Form = .capsule
    var glassStyle: GlassStyle = .clear
    var shimmerActive: Bool = false
    var recording: RemoteVoiceOverlayModel?
    var interactive: Bool = false
    @ViewBuilder let content: Content

    @State private var pointerNormalized: CGPoint?
    @State private var surfaceSize: CGSize = .zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let shape = RemoteVoiceSurfaceShape(isPreview: form == .preview)
        let fill = dark ? Color(red: 0.08, green: 0.13, blue: 0.21) : Color(red: 0.96, green: 0.98, blue: 1)
        let padded = content
            .foregroundStyle(dark ? Color.white : Color(red: 0.06, green: 0.11, blue: 0.19))
            .padding(.horizontal, form == .preview ? 12 : 11)
            .padding(.vertical, form == .preview ? 10 : 8)
            .background(shape.fill(fill.opacity(glassStyle == .clear ? 0.48 : 0.78)))

        Group {
            if reduceTransparency || contrast == .increased {
                padded.background(shape.fill(fill))
                    .overlay(shape.stroke(Color.primary.opacity(0.5), lineWidth: 1).allowsHitTesting(false))
            } else if #available(macOS 26.0, *) {
                modernLiquidGlassBody(padded)
            } else {
                legacyGlassBody(padded)
            }
        }
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { surfaceSize = proxy.size }
                    .onChange(of: proxy.size) { _, newSize in surfaceSize = newSize }
            }
        )
        .onContinuousHover(coordinateSpace: .local) { phase in
            guard interactive, !reduceMotion, !reduceTransparency, contrast != .increased else { return }
            switch phase {
            case .active(let location):
                guard surfaceSize.width > 1, surfaceSize.height > 1 else { return }
                pointerNormalized = CGPoint(
                    x: min(1, max(0, location.x / surfaceSize.width)),
                    y: min(1, max(0, location.y / surfaceSize.height))
                )
            case .ended: pointerNormalized = nil
            }
        }
        .onChange(of: interactive) { _, active in if !active { pointerNormalized = nil } }
    }

    @available(macOS 26.0, *)
    @ViewBuilder
    private func modernLiquidGlassBody<V: View>(_ inner: V) -> some View {
        if form == .preview {
            let rect = RoundedRectangle(cornerRadius: 16, style: .continuous)
            inner
                .glassEffect(.regular, in: rect)
                .overlay {
                    RemoteVoiceLiquidOptics(
                        isPreview: true,
                        isClearStyle: false,
                        shimmerActive: shimmerActive,
                        recording: recording,
                        pointer: pointerNormalized
                    )
                }
                .shadow(color: .black.opacity(0.22), radius: 14, x: 0, y: 6)
        } else {
            inner
                .glassEffect(glassStyle == .clear ? .clear : .regular, in: Capsule())
                .overlay {
                    RemoteVoiceLiquidOptics(
                        isPreview: false,
                        isClearStyle: glassStyle == .clear,
                        shimmerActive: shimmerActive,
                        recording: recording,
                        pointer: pointerNormalized
                    )
                }
                .shadow(color: .black.opacity(0.24), radius: 14, x: 0, y: 6)
        }
    }

    @ViewBuilder
    private func legacyGlassBody<V: View>(_ inner: V) -> some View {
        let shape = RemoteVoiceSurfaceShape(isPreview: form == .preview)
        inner
            .background { shape.fill(.ultraThinMaterial) }
            .overlay {
                RemoteVoiceLiquidOptics(
                    isPreview: form == .preview,
                    isClearStyle: glassStyle == .clear,
                    shimmerActive: shimmerActive,
                    recording: recording,
                    pointer: pointerNormalized
                )
            }
            .shadow(color: .black.opacity(0.22), radius: 12, x: 0, y: 5)
    }
}

/// 多层物理光学液态玻璃叠层：
/// 1) 内部顶穹弯月反射 + 缓慢游走的柔和焦散光场（随人声能量呼吸）
/// 2) 菲涅尔顶底倒角脊线 + 三通道微弱棱镜色散光弧（青 / 白 / 淡紫）+ 内倒角二次折射环
/// 3) 鼠标悬停实时镜面追光高光与局部边缘增亮
private struct RemoteVoiceLiquidOptics: View {
    let isPreview: Bool
    let isClearStyle: Bool
    let shimmerActive: Bool
    let recording: RemoteVoiceOverlayModel?
    let pointer: CGPoint?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        opticsContent.opacity(isPreview ? 0.32 : isClearStyle ? 0.82 : 0.52)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    @ViewBuilder
    private var opticsContent: some View {
        let dark = colorScheme == .dark
        let boost = reduceMotion ? 0 : Double(recording?.glassEnergy ?? 0) * 0.15
        let shape = RemoteVoiceSurfaceShape(isPreview: isPreview)
        let domeX = pointer?.x ?? 0.45

        ZStack {
            // 1. 顶部穹顶弯月反射 + 浅色模式底部微弱玻璃厚度内阴影
            if dark {
                shape
                    .fill(
                        LinearGradient(
                            gradient: Gradient(stops: [
                                .init(color: Color.white.opacity(0.22 * (isClearStyle ? 1.0 : 0.72)), location: 0.00),
                                .init(color: Color.white.opacity(0.06 * (isClearStyle ? 1.0 : 0.65)), location: 0.28),
                                .init(color: Color.clear, location: 0.52)
                            ]),
                            startPoint: UnitPoint(x: domeX, y: 0),
                            endPoint: UnitPoint(x: 0.5, y: 1)
                        )
                    )
                    .blendMode(.plusLighter)
            } else {
                shape
                    .fill(
                        LinearGradient(
                            gradient: Gradient(stops: [
                                .init(color: Color.white.opacity(isClearStyle ? 0.52 : 0.36), location: 0.00),
                                .init(color: Color.white.opacity(0.08), location: 0.34),
                                .init(color: Color.clear, location: 0.64),
                                .init(color: Color(red: 0.28, green: 0.42, blue: 0.68).opacity(isClearStyle ? 0.08 : 0.05), location: 1.00)
                            ]),
                            startPoint: UnitPoint(x: domeX, y: 0),
                            endPoint: UnitPoint(x: 0.5, y: 1)
                        )
                    )
            }

            // 2. 内部焦散流动光场（深色用 plusLighter 提亮，浅色用冷蓝/淡紫玻璃折射色彩防过曝）
            if shimmerActive && !reduceMotion {
                let intensity = isClearStyle ? 0.035 : 0.02
                let tint1 = dark ? Color(red: 0.48, green: 0.88, blue: 1.0) : Color(red: 0.22, green: 0.66, blue: 0.98)
                let tint2 = dark ? Color(red: 0.74, green: 0.64, blue: 1.0) : Color(red: 0.56, green: 0.44, blue: 0.95)
                GeometryReader { box in
                    let size = box.size
                    caustic(tint1, radius: isPreview ? 140 : 72)
                        .phaseAnimator([false, true]) { light, far in
                            light.position(x: size.width * (far ? 0.56 : 0.10), y: size.height * (far ? 0.53 : 0.21))
                        } animation: { _ in .easeInOut(duration: 3.9) }
                    caustic(tint2, radius: isPreview ? 130 : 66)
                        .phaseAnimator([false, true]) { light, far in
                            light.position(x: size.width * (far ? 0.48 : 0.92), y: size.height * (far ? 0.49 : 0.82))
                        } animation: { _ in .easeInOut(duration: 5.1) }
                        .opacity(0.78)
                }
                .opacity(intensity)
                .blendMode(dark ? .plusLighter : .normal)
            }

            // 3. 鼠标实时镜面追光光斑（Pointer Specular Glint）
            if let p = pointer {
                let pt = UnitPoint(x: p.x, y: p.y)
                shape
                    .fill(
                        RadialGradient(
                            colors: dark
                                ? [Color.white.opacity(0.24), Color(red: 0.66, green: 0.92, blue: 1.0).opacity(0.08), Color.clear]
                                : [Color.white.opacity(0.68), Color(red: 0.32, green: 0.70, blue: 1.0).opacity(0.14), Color.clear],
                            center: pt,
                            startRadius: 1,
                            endRadius: isPreview ? 110 : 62
                        )
                    )
                    .blendMode(dark ? .plusLighter : .normal)
            }

            // 4. 浅色壁纸极细物理外轮廓（保证高亮度白背景下玻璃边界清晰利落）
            if !dark {
                strokeShape(inset: 0)
                    .stroke(Color(red: 0.15, green: 0.24, blue: 0.40).opacity(0.14), lineWidth: 0.7)
            }

            // 5. 静态物理菲涅尔顶底折射脊线（顶部强天光 + 底部二次内反射）
            strokeShape(inset: 0.5)
                .stroke(
                    LinearGradient(
                        gradient: Gradient(stops: dark
                            ? [
                                .init(color: Color.white.opacity(0.62), location: 0.00),
                                .init(color: Color.white.opacity(0.14), location: 0.34),
                                .init(color: Color.white.opacity(0.06), location: 0.66),
                                .init(color: Color(red: 0.78, green: 0.92, blue: 1.0).opacity(0.30), location: 1.00)
                            ]
                            : [
                                .init(color: Color.white.opacity(0.95), location: 0.00),
                                .init(color: Color.white.opacity(0.32), location: 0.35),
                                .init(color: Color(red: 0.30, green: 0.52, blue: 0.82).opacity(0.10), location: 0.70),
                                .init(color: Color(red: 0.25, green: 0.55, blue: 0.92).opacity(0.28), location: 1.00)
                            ]),
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: isClearStyle ? 1.1 : 0.95
                )
                .blendMode(dark ? .plusLighter : .normal)

            // 6. 三通道棱镜色散流动光弧（冰青 / 晶透白 / 淡紫，相位微错位模拟玻璃色散）
            if shimmerActive && !reduceMotion {
                let prismGain = isClearStyle ? 0.46 : 0.28
                // 冷青波长通道（-10° 相位偏移）
                let cyan = (dark ? Color(red: 0.40, green: 0.88, blue: 1.0) : Color(red: 0.14, green: 0.64, blue: 0.98)).opacity(0.43 * prismGain)
                // 主晶透镜面高光通道（0°）
                let glint = Color.white.opacity(isClearStyle ? 0.88 : 0.65)
                // 极淡紫晶波长通道（+11° 相位偏移）
                let violet = (dark ? Color(red: 0.80, green: 0.68, blue: 1.0) : Color(red: 0.52, green: 0.38, blue: 0.96)).opacity(0.35 * prismGain)
                GeometryReader { box in
                    let side = hypot(box.size.width, box.size.height) + 2
                    AngularGradient(stops: [
                        .init(color: glint, location: 0), .init(color: violet, location: 0.031),
                        .init(color: .clear, location: 0.20), .init(color: .clear, location: 0.37),
                        .init(color: cyan, location: 0.472), .init(color: glint.opacity(0.7), location: 0.5),
                        .init(color: violet, location: 0.531), .init(color: .clear, location: 0.68),
                        .init(color: .clear, location: 0.82), .init(color: cyan, location: 0.972),
                        .init(color: glint, location: 1)
                    ], center: .center)
                    .frame(width: side, height: side)
                    // 非匀速优雅巡游角度：避免机械单调转圈，模拟环境光掠过曲面倒角
                    .phaseAnimator([false, true]) { ring, far in
                        ring.rotationEffect(.degrees(far ? 158 : -24))
                    } animation: { _ in .easeInOut(duration: 6.8) }
                    .position(x: box.size.width / 2, y: box.size.height / 2)
                }
                .opacity(0.86 + 0.14 * boost)
                .mask(strokeShape(inset: 0.65).stroke(lineWidth: isClearStyle ? 1.5 : 1.1))
                .blendMode(dark ? .plusLighter : .normal)
            }

            // 7. 鼠标落点边缘折射增亮（光标靠近哪侧，哪侧倒角亮起高光弧）
            if let p = pointer {
                let rad = atan2(Double(p.y - 0.5), Double(p.x - 0.5))
                if !dark {
                    chromaticRimArc(
                        angle: Angle(radians: rad),
                        tint: Color(red: 0.22, green: 0.64, blue: 1.0),
                        opacity: 0.52,
                        lineWidth: 1.8,
                        additive: false
                    )
                }
                chromaticRimArc(
                    angle: Angle(radians: rad),
                    tint: Color.white,
                    opacity: dark ? 0.68 : 0.92,
                    lineWidth: 1.3,
                    additive: dark
                )
            }

            // 8. 内缩二次折射倒角环（模拟玻璃实体壁厚感）
            strokeShape(inset: 2.2)
                .stroke(
                    LinearGradient(
                        colors: dark
                            ? [
                                Color.white.opacity(isClearStyle ? 0.36 : 0.23),
                                Color.white.opacity(0.02),
                                Color(red: 0.65, green: 0.92, blue: 1.0).opacity(isClearStyle ? 0.12 : 0.06),
                                Color.white.opacity(isClearStyle ? 0.26 : 0.16)
                            ]
                            : [
                                Color.white.opacity(isClearStyle ? 0.72 : 0.48),
                                Color.clear,
                                Color(red: 0.22, green: 0.56, blue: 0.95).opacity(isClearStyle ? 0.16 : 0.10),
                                Color.white.opacity(isClearStyle ? 0.45 : 0.30)
                            ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )
                .opacity(dark ? 0.78 + 0.22 * boost : 1)
                .blendMode(dark ? .plusLighter : .normal)
        }
        .clipShape(shape)
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: boost)
    }

    private func strokeShape(inset: CGFloat) -> RemoteVoiceSurfaceShape {
        RemoteVoiceSurfaceShape(isPreview: isPreview, inset: inset)
    }

    private func caustic(_ tint: Color, radius: CGFloat) -> some View {
        RadialGradient(colors: [tint, .clear], center: .center, startRadius: 2, endRadius: radius)
            .frame(width: radius * 2, height: radius * 2)
    }

    private func chromaticRimArc(angle: Angle, tint: Color, opacity: Double, lineWidth: CGFloat, additive: Bool) -> some View {
        let clamped = min(0.95, max(0, opacity))
        let stops: [Gradient.Stop] = [
            .init(color: tint.opacity(clamped), location: 0.00),
            .init(color: tint.opacity(clamped * 0.32), location: 0.11),
            .init(color: .clear, location: 0.24),
            .init(color: .clear, location: 0.76),
            .init(color: tint.opacity(clamped * 0.32), location: 0.89),
            .init(color: tint.opacity(clamped), location: 1.00)
        ]
        return strokeShape(inset: 0.65)
            .stroke(
                AngularGradient(gradient: Gradient(stops: stops), center: .center, angle: angle),
                lineWidth: lineWidth
            )
            .blendMode(additive ? .plusLighter : .normal)
    }
}

private struct RemoteVoiceSurfaceShape: Shape {
    let isPreview: Bool
    var inset: CGFloat = 0
    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: inset, dy: inset)
        guard isPreview else { return Capsule().path(in: r) }
        return RoundedRectangle(cornerRadius: max(4, 16 - inset), style: .continuous).path(in: r)
    }
}

extension DictationLevelMeter {
    func dotAmplitude(_ index: Int, at time: TimeInterval, waveMix: CGFloat) -> CGFloat {
        // 相邻圆点共享采样，短音会连续传到下一点，不会隔一帧消失。
        let pulse = CGFloat((sin(time * 5.2 + Double(index) * 0.78) + 1) * 0.5)
        let wave = 0.24 + 0.11 * CGFloat(sin(time * 4.7 - Double(index) * 1.05))
        if waveMix >= 1 { return wave }
        func sample(_ offset: Int) -> CGFloat {
            CGFloat(level(forDot: index + offset, of: levels.count, at: time))
        }
        // 遥控器停止送包时，最后一个响音也应自然衰减。
        let fade = CGFloat(min(1, max(0, (time - transitionStart - 0.16) / 0.24)))
        let volume = (sample(0) + 2 * sample(1) + 3 * sample(2) + 4 * sample(3) + 3 * sample(4)) / 13
            * (1 - fade * fade * (3 - 2 * fade))
        let voice = 0.08 + volume * 0.58 + pulse * (0.08 + 0.26 * volume)
        return voice + (wave - voice) * waveMix
    }
}

private struct RemoteVoiceLiquidDots: View, Animatable {
    let meter: DictationLevelMeter
    let time: TimeInterval
    var phase: CGFloat
    let reduceMotion: Bool
    private let dotCount = 5
    @Environment(\.colorScheme) private var colorScheme
    var animatableData: CGFloat {
        get { phase }
        set { phase = newValue }
    }

    var body: some View {
        let dark = colorScheme == .dark
        let gradient = Gradient(colors: dark
            ? [.white, Color(red: 0.84, green: 0.96, blue: 1.0), Color(red: 0.62, green: 0.88, blue: 1.0)]
            : [Color(red: 0.42, green: 0.78, blue: 1.0), Color(red: 0.08, green: 0.48, blue: 0.96), Color(red: 0.04, green: 0.32, blue: 0.80)])
        Canvas { context, size in
            let settle = min(1, max(0, phase - 1))
            let spacing = min(13.7, max(0, size.width - 6) / 4) * (1 - 0.17 * settle)
            let compact = min(1, max(0, (spacing - 6) / 5))
            for index in 0..<dotCount {
                let amplitude = meter.dotAmplitude(index, at: time, waveMix: settle)
                let idle = 0.23 + 0.065 * CGFloat(sin(time * 2.9))
                let amp = reduceMotion ? 0.24 : phase < 1 ? idle + (amplitude - idle) * phase
                    : amplitude + (0.24 - amplitude) * max(0, phase - 2)
                let diameter = 4.1 + compact * 1.5 + amp * 1.6
                let x = size.width / 2 + CGFloat(index - dotCount / 2) * spacing
                let y = size.height / 2 + (0.24 - amp) * 5.6
                let height = diameter * (1 + amp * 0.06)
                let rect = CGRect(x: x - diameter / 2, y: y - height / 2, width: diameter, height: height)
                context.opacity = reduceMotion ? 0.9 : 0.82 + amp * 0.18
                context.fill(Path(ellipseIn: rect), with: .radialGradient(gradient,
                    center: CGPoint(x: rect.minX + diameter * 0.34, y: rect.minY + diameter * 0.28),
                    startRadius: 0.3, endRadius: diameter * 0.78))
            }
        }
        .frame(height: 24)
        .shadow(color: (dark ? Color.cyan : .blue).opacity(0.20), radius: 2.5, y: dark ? 0 : 1)
        .allowsHitTesting(false)
    }
}

// MARK: - Log Stream Monitor

enum ChromecastRemote {
    static let vendorID = 0x18D1
    static let productID = 0x9450
    static let hidMatches: [[String: Any]] = [kIOHIDTransportBluetoothValue, kIOHIDTransportBluetoothLowEnergyValue].map {
        [kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: productID, kIOHIDTransportKey: $0]
    }

    static func matchesPnP(_ data: Data) -> Bool {
        let bytes = Array(data)
        guard bytes.count == 7, bytes[0] == 1 || bytes[0] == 2 else { return false }
        let vendor = Int(bytes[1]) | Int(bytes[2]) << 8
        let product = Int(bytes[3]) | Int(bytes[4]) << 8
        return vendor == vendorID && product == productID
    }

    static func matchesName(_ name: String?) -> Bool {
        guard let name else { return false }
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["chromecast remote", "chromecast voice remote", "chromecast with google tv remote"].contains(normalized)
    }

    static func nextCandidate(_ live: [(id: UUID, name: String?)], excluding skipped: Set<UUID>) -> UUID? {
        live.filter { !skipped.contains($0.id) }.min {
            let lhs = matchesName($0.name), rhs = matchesName($1.name)
            return lhs == rhs ? $0.id.uuidString < $1.id.uuidString : lhs
        }?.id
    }
}

enum RemoteKeyState {
    case disconnected, ready, needsPermission, unavailable
}

final class RemoteKeyMonitor {
    private var manager: IOHIDManager?
    private var devices: [UInt: IOReturn] = [:]
    private var backHeld = Set<UInt>()
    private var managerDenied = false
    private var lastAccessGranted = false
    private var lastHIDActivity: ContinuousClock.Instant?

    var onBackPressed: (() -> Void)?
    var onStatusChanged: ((RemoteKeyState) -> Void)?
    var onRemoteWake: (() -> Void)?

    var state: RemoteKeyState {
        if devices.values.contains(kIOReturnSuccess) { return .ready }
        if managerDenied || devices.values.contains(where: Self.permissionDenied) { return .needsPermission }
        return devices.isEmpty ? .disconnected : .unavailable
    }

    private static func permissionDenied(_ result: IOReturn) -> Bool {
        result == kIOReturnNotPermitted || result == kIOReturnNotPrivileged
    }

    private static func fromContext(_ context: UnsafeMutableRawPointer?) -> RemoteKeyMonitor? {
        context.map { Unmanaged<RemoteKeyMonitor>.fromOpaque($0).takeUnretainedValue() }
    }

    func start() {
        guard manager == nil else { return }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        self.manager = manager
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerSetDeviceMatchingMultiple(manager, ChromecastRemote.hidMatches as CFArray)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, result, _, device in
            RemoteKeyMonitor.fromContext(ctx)?.deviceAdded(UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque()), result: result)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, device in
            RemoteKeyMonitor.fromContext(ctx)?.deviceRemoved(UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque()))
        }, context)
        IOHIDManagerRegisterInputReportCallback(manager, { ctx, result, sender, type, reportID, report, length in
            guard let sender, result == kIOReturnSuccess, type == kIOHIDReportTypeInput, reportID == 2, length == 2 || length == 3 else { return }
            RemoteKeyMonitor.fromContext(ctx)?.receive(Data(bytes: report, count: length), reportID: reportID, from: UInt(bitPattern: sender))
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        managerDenied = Self.permissionDenied(IOHIDManagerOpen(manager, 0))
        lastAccessGranted = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        onStatusChanged?(state)
    }

    func stop() {
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(manager, 0)
            self.manager = nil
        }
        backHeld.removeAll(); devices.removeAll(); managerDenied = false
        onStatusChanged?(state)
    }

    func retryAfterPermissionChange() {
        guard state == .needsPermission else { return }
        let granted = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        if granted && !lastAccessGranted { stop(); start() }
        lastAccessGranted = granted
    }

    func deviceAdded(_ id: UInt, result: IOReturn) {
        let wasReady = state == .ready
        devices[id] = result
        onStatusChanged?(state)
        if !wasReady, state == .ready { lastHIDActivity = .now; onRemoteWake?() }
    }

    func deviceRemoved(_ id: UInt) {
        devices.removeValue(forKey: id); backHeld.remove(id)
        onStatusChanged?(state)
    }

    func receive(_ data: Data, reportID: UInt32, from id: UInt) {
        guard devices[id] == kIOReturnSuccess, reportID == 2 else { return }
        let bytes = Array(data)
        guard bytes.count == 2 || (bytes.count == 3 && bytes[0] == 2) else { return }
        let usage = UInt16(bytes[bytes.count - 2]) | UInt16(bytes[bytes.count - 1]) << 8
        if usage != 0 {
            let now = ContinuousClock.now
            if let lastHIDActivity, now - lastHIDActivity >= .seconds(4) {
                backHeld.removeAll()
                onRemoteWake?()
            }
            lastHIDActivity = now
        }
        guard usage == 0x0224 else { backHeld.remove(id); return }
        if backHeld.insert(id).inserted { onBackPressed?() }
    }
}

// MARK: - IMA-ADPCM Decoder & Speech Dictation

final class IMAADPCMDecoder {
    enum Codec: UInt8 {
        case narrowband = 1, wideband = 2
    }

    private static let indexTable: [Int] = [
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8
    ]
    private static let stepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
        19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
        130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
        337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
        876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
        2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
        5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]

    private var predictor = 0
    private var stepIndex = 0
    private var codec: Codec = .wideband
    private var legacyFrameLength: Int?
    private var pendingFrame = Data()
    // 8 kHz 升采样用对称半带滤波器抑制镜像频率，七个采样的前瞻跨蓝牙包保留。
    private static let midpoint: [Float] = [-0.0006311783, 0.0035354382, -0.010417469, 0.023978124,
                                             -0.048502174, 0.09317811, -0.18999003, 0.62884917]
    private var history = [Float](repeating: 0, count: 16)
    private var head = 0, pendingNarrow = 0

    func reset(codec: Codec = .wideband, legacyFrameLength: Int? = nil) {
        self.codec = codec
        self.legacyFrameLength = legacyFrameLength
        pendingFrame.removeAll(keepingCapacity: true)
        history = [Float](repeating: 0, count: 16)
        head = 0
        pendingNarrow = 0
        predictor = 0
        stepIndex = 0
    }

    @discardableResult func synchronize(_ bytes: [UInt8]) -> [Float] {
        if legacyFrameLength != nil, bytes.count == 3, bytes[0] == 0x0A {
            pendingFrame.removeAll(keepingCapacity: true)
            return []
        }
        guard bytes.count >= 7, bytes[0] == 0x0A, let codec = Codec(rawValue: bytes[1]),
              bytes[6] < Self.stepTable.count else { return [] }
        let tail = codec != self.codec ? finishAudio() : []
        self.codec = codec
        restorePredictor(high: bytes[4], low: bytes[5], index: bytes[6])
        return tail
    }

    private func restorePredictor(high: UInt8, low: UInt8, index: UInt8) {
        predictor = Int(Int16(bitPattern: UInt16(high) << 8 | UInt16(low)))
        stepIndex = Int(index)
    }

    func decode(_ data: Data) -> [Float] {
        var result: [Float] = []
        result.reserveCapacity(data.count * (codec == .narrowband ? 4 : 2))
        guard let length = legacyFrameLength else {
            decodePayload(data, into: &result)
            return result
        }
        guard length > 6 else { return result }
        pendingFrame.append(data)
        while pendingFrame.count >= length {
            let frame = pendingFrame.prefix(length)
            let header = Array(frame.prefix(6))
            if header[5] < Self.stepTable.count {
                restorePredictor(high: header[3], low: header[4], index: header[5])
                decodePayload(frame.dropFirst(6), into: &result)
            }
            pendingFrame.removeFirst(length)
        }
        return result
    }

    private func decodePayload(_ data: Data, into result: inout [Float]) {
        func stepSample(_ nibble: UInt8) {
            let step = Self.stepTable[stepIndex]
            var diff = step >> 3
            if (nibble & 4) != 0 { diff += step }
            if (nibble & 2) != 0 { diff += step >> 1 }
            if (nibble & 1) != 0 { diff += step >> 2 }
            if (nibble & 8) != 0 {
                predictor -= diff
            } else {
                predictor += diff
            }
            predictor = max(-32768, min(32767, predictor))
            stepIndex += Self.indexTable[Int(nibble & 0x0F)]
            stepIndex = max(0, min(88, stepIndex))
            // Speech 接收固定 16 kHz，8 kHz 切换时也要保持语速和跨包连续性。
            let sample = Float(predictor) / 32768
            if codec == .narrowband { interpolate(sample, into: &result) }
            else { result.append(sample) }
        }

        for byte in data {
            stepSample(byte >> 4)
            stepSample(byte & 0x0F)
        }
    }

    private func interpolate(_ sample: Float, into result: inout [Float]) {
        history[head] = sample
        head = (head + 1) & 15
        guard pendingNarrow == 7 else { pendingNarrow += 1; return }
        var mid: Float = 0
        for i in Self.midpoint.indices {
            mid += Self.midpoint[i] * (history[(head + i) & 15] + history[(head + 15 - i) & 15])
        }
        result.append(max(-1, min(32767.0 / 32768, mid)))
        result.append(history[(head + 8) & 15])
    }

    func finishAudio() -> [Float] {
        guard pendingNarrow > 0 else { return [] }
        var tail: [Float] = []
        for _ in 0..<7 { interpolate(0, into: &tail) }
        history = [Float](repeating: 0, count: 16)
        head = 0
        pendingNarrow = 0
        return tail
    }
}

final class RemoteVoiceDictationManager {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let audioFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private lazy var qwen = QwenModelStore.libraryURL.map { QwenSpeech(libraryURL: $0) }
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let finishScheduler = MainScheduler()
    private var applePartial: String?
    private var appleCompletion: ((SpeechOutput) -> Void)?
    private var generation = 0

    var enhanced: Bool { QwenModelStore.hasRuntime && QwenModel.preferred.available() != nil }

    func prepare(onReady: @escaping (String?, SpeechFailureHint) -> Void) {
        if enhanced { onReady(nil, .none); return }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            onReady(canUseApple ? nil : "系统普通话听写暂不可用", canUseApple ? .none : .offerLocalModel)
        case .notDetermined:
            SFSpeechRecognizer.requestAuthorization { status in
                DispatchQueue.main.async {
                    onReady(status == .authorized ? "语音权限已开启，请再按语音键" : "系统语音识别未获授权", status == .authorized ? .none : .setupRequired)
                }
            }
        default: onReady("系统语音识别未获授权", .setupRequired)
        }
    }

    static func makeOnDeviceRequest(terms: [String] = []) -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        request.contextualStrings = terms
        return request
    }

    func recognize(_ samples: [Float], terms: [String], preview: Progress?, completion: @escaping (SpeechOutput) -> Void) {
        guard let model = QwenModel.preferred.available(), let qwen else {
            recognizeWithApple(samples, terms: terms, preview: preview, completion: completion); return
        }
        let epoch = generation
        qwen.transcribe(samples, model: model, terms: terms, preview: preview) { [weak self] output in
            guard let self, self.generation == epoch, preview?.isCancelled != true else { completion(.failed("听写已取消")); return }
            if case .failed(let message, let partial, let tentative, _) = output {
                if self.canUseApple { self.recognizeWithApple(samples, terms: terms, preview: preview, completion: completion); return }
                if !self.enhanced { completion(.failed(message, recovered: partial, containsPreview: tentative, hint: .setupRequired)); return }
            }
            completion(output)
        }
    }

    func preflight() { if let model = QwenModel.preferred.available() { qwen?.preflight(model) } }

    func warmUp() { if let model = QwenModel.preferred.available() { qwen?.warmUp(model) } }

    func retry(_ samples: [Float], prompt: String) async -> SpeechOutput {
        guard let model = QwenModel.preferred.available(), let qwen else { return .failed("重识别需要本地模型", hint: .setupRequired) }
        return await qwen.retry(samples, model: model, prompt: prompt)
    }

    private var canUseApple: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized && recognizer?.isAvailable == true && recognizer?.supportsOnDeviceRecognition == true
    }

    static func appleFailure(_ error: NSError, partial: String? = nil) -> SpeechOutput {
        func fail(_ message: String, _ hint: SpeechFailureHint) -> SpeechOutput {
            .failed(message, recovered: partial, containsPreview: partial != nil, hint: hint)
        }
        var cause: NSError? = error
        for _ in 0..<8 {
            guard let current = cause else { break }
            switch (current.domain, current.code) {
            case ("kLSRErrorDomain", 201): return fail("系统听写未开启", .setupRequired)
            case ("kLSRErrorDomain", 102): return fail("系统听写缺少语言资源", .setupRequired)
            case ("kAFAssistantErrorDomain", 1700): return fail("系统语音识别未获授权", .setupRequired)
            case ("kAFAssistantErrorDomain", 1110): return fail("未识别到语音，请再说一次", .none)
            case ("kLSRErrorDomain", 301): return fail("听写已取消", .none)
            default: cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
            }
        }
        return fail("系统听写暂时中断", .offerLocalModel)
    }

    private func recognizeWithApple(_ samples: [Float], terms: [String], preview: Progress?, completion: @escaping (SpeechOutput) -> Void) {
        guard preview?.isCancelled != true else { completion(.failed("听写已取消")); return }
        guard canUseApple, let recognizer else { completion(.failed("系统普通话听写暂不可用", hint: .offerLocalModel)); return }
        guard !samples.isEmpty else { completion(.text("")); return }
        let count = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: count),
              let channel = buffer.floatChannelData?[0] else { completion(.failed("无法准备音频")); return }
        buffer.frameLength = count
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        let req = Self.makeOnDeviceRequest(terms: terms)
        request = req; applePartial = nil; appleCompletion = completion
        preview?.cancellationHandler = { [weak self, weak req] in
            DispatchQueue.main.async {
                if let self, let req, self.request === req { self.finishApple(.failed("听写已取消"), cancelTask: true) }
            }
        }
        task = recognizer.recognitionTask(with: req) { [weak self, weak req] result, error in
            DispatchQueue.main.async {
                guard let self, let req, self.request === req else { return }
                if let text = result?.bestTranscription.formattedString, !text.isEmpty { self.applePartial = text }
                if let error { self.finishApple(Self.appleFailure(error as NSError, partial: self.applePartial)) }
                else if let result, result.isFinal { self.finishApple(.text(result.bestTranscription.formattedString)) }
            }
        }
        req.append(buffer); req.endAudio()
        // 中文句尾和同音词可能在最终回调中才校正，超时仅用于识别服务失去响应。
        finishScheduler.after(max(5, Double(count) / 16000 + 3)) { [weak self, weak req] in
            guard let self, let req, self.request === req else { return }
            self.finishApple(.failed("系统听写未响应", recovered: self.applePartial, containsPreview: self.applePartial != nil, hint: .offerLocalModel), cancelTask: true)
        }
    }

    func cancel() {
        generation += 1
        finishApple(.failed("听写已取消"), cancelTask: true)
        qwen?.discardContext()
    }

    private func finishApple(_ result: SpeechOutput, cancelTask: Bool = false) {
        finishScheduler.cancel()
        request = nil; applePartial = nil
        let previous = task; task = nil
        let completion = appleCompletion; appleCompletion = nil
        if cancelTask { previous?.cancel() }
        completion?(result)
    }
}

// MARK: - CoreBluetooth Voice Button Monitor

struct VoiceDevice: Identifiable, Equatable {
    let id: UUID
    let name: String
    var label: String { name + " · " + id.uuidString.suffix(4) }
}

final class VoiceButtonMonitor: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let deviceInfoUUID = CBUUID(string: "180A")
    private let pnpUUID = CBUUID(string: "2A50")
    private let voiceServiceUUID = CBUUID(string: "AB5E0001-5A21-4F05-BC7D-AF01F617B664")
    private let voiceTXCharUUID = CBUUID(string: "AB5E0002-5A21-4F05-BC7D-AF01F617B664")
    private let voiceRXCharUUID = CBUUID(string: "AB5E0003-5A21-4F05-BC7D-AF01F617B664")
    private let voiceControlCharUUID = CBUUID(string: "AB5E0004-5A21-4F05-BC7D-AF01F617B664")

    private struct AudioState {
        var txChar: CBCharacteristic?
        var writes: [[UInt8]] = []
        var waitingForWrite = false
        var hasReceivedAudio = false
        var capabilitiesRequested = false
        var capabilityQuerySent = false
        var usesVersionOne = false
        var legacyCodec = IMAADPCMDecoder.Codec.narrowband
        var requestedLegacyCodec: IMAADPCMDecoder.Codec?
        var legacyFrameLength: Int?
        var usesStartSearch = true
        var isVoicePressed = false
        var activeStreamID: UInt8?
        var openingMicrophone = false
    }

    private var preferredDevice: UUID?
    private(set) var availableDevices: [VoiceDevice] = [] {
        didSet { if oldValue != availableDevices { onDevicesChanged?(availableDevices) } }
    }
    var activeDevice: UUID? { voiceReady ? peripheral?.identifier : nil }
    var hasReceivedAudio: Bool { audio.hasReceivedAudio }
    var onDevicesChanged: (([VoiceDevice]) -> Void)?
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var audio = AudioState()
    private let reconnectScheduler = MainScheduler()
    private let connectionDeadline = MainScheduler()
    private let audioDeadline = MainScheduler()
    private let writeDeadline = MainScheduler()
    private let extendScheduler = MainScheduler()
    private let drainScheduler = MainScheduler()
    private var attempted = Set<UUID>()
    private var incompatible = Set<UUID>()
    private var running = false
    private var voiceReady = false {
        didSet { if voiceReady != oldValue { onConnectionChanged?(voiceReady) } }
    }
    private let decoder = IMAADPCMDecoder()
    private var onDrained: (() -> Void)?

    var onVoicePressed: (() -> Void)?
    var onVoiceReleased: (() -> Void)?
    var onFirstAudio: (() -> Void)?
    var onAudioSamples: (([Float]) -> Void)?
    var onStreamEnded: ((String?) -> Void)?
    var onConnectionChanged: ((Bool) -> Void)?

    func start() {
        running = true
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        } else { connectIfAvailable() }
    }

    func stop() { running = false; clearConnection() }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard running else { return }
        if central.state == .poweredOn { connectIfAvailable(); return }
        clearConnection(); availableDevices = []; attempted.removeAll(); incompatible.removeAll()
        if central.state == .unauthorized { InkfallLogger.shared.log("蓝牙权限未授权，遥控器语音暂不可用") }
    }

    func remoteDidWake() {
        if reconnectScheduler.isScheduled { connectIfAvailable(retryAfter: 0.3) }
    }

    func selectDevice(_ id: UUID) {
        guard availableDevices.contains(where: { $0.id == id }) else { return }
        preferredDevice = id; attempted.remove(id)
        if peripheral?.identifier != id { clearConnection(); connectIfAvailable() }
    }

    @discardableResult func refreshDevices() -> [CBPeripheral] {
        guard let central, central.state == .poweredOn else { availableDevices = []; return [] }
        // 仅尝试系统当前已连接的设备，配对历史中的离线遥控器不会阻塞替换设备。
        var candidates = central.retrieveConnectedPeripherals(withServices: [voiceServiceUUID])
        for remote in central.retrieveConnectedPeripherals(withServices: [CBUUID(string: "1812")])
            where ChromecastRemote.matchesName(remote.name) && !candidates.contains(remote) {
            candidates.append(remote)
        }
        availableDevices = candidates.filter { !incompatible.contains($0.identifier) }
            .map { VoiceDevice(id: $0.identifier, name: $0.name ?? "遥控器") }.sorted { $0.label < $1.label }
        return candidates
    }

    private func connectIfAvailable(retryAfter delay: TimeInterval = 4) {
        guard running, peripheral == nil, let central, central.state == .poweredOn else { return }
        reconnectScheduler.cancel()
        let candidates = refreshDevices()
        let live = Set(candidates.map(\.identifier))
        incompatible.formIntersection(live); attempted.formIntersection(live)
        let chosen = preferredDevice.flatMap { id in candidates.first { $0.identifier == id && !incompatible.contains(id) } }
        let next = chosen.flatMap { attempted.contains($0.identifier) ? nil : $0.identifier }
            ?? ChromecastRemote.nextCandidate(candidates.map { ($0.identifier, $0.name) }, excluding: incompatible.union(attempted))
        guard let remote = candidates.first(where: { $0.identifier == next }) else {
            attempted.removeAll(); scheduleReconnect(after: delay); return
        }
        attempted.insert(remote.identifier)
        peripheral = remote; remote.delegate = self
        connectionDeadline.after(8) { [weak self, weak remote] in
            if let self, let remote, self.peripheral === remote { self.tryNext(remote) }
        }
        central.connect(remote, options: nil)
    }

    private func scheduleReconnect(after delay: TimeInterval) {
        guard running, central?.state == .poweredOn else { return }
        reconnectScheduler.after(delay) { [weak self] in self?.connectIfAvailable() }
    }

    private func clearConnection() {
        reconnectScheduler.cancel(); connectionDeadline.cancel()
        let previous = peripheral; peripheral = nil; previous?.delegate = nil
        if let previous, central?.state == .poweredOn, previous.state != .disconnected {
            central?.cancelPeripheralConnection(previous)
        }
        voiceReady = false
        resetAudioConnection()
    }

    private func tryNext(_ remote: CBPeripheral, incompatibleDevice: Bool = false) {
        guard remote === peripheral else { return }
        if incompatibleDevice { incompatible.insert(remote.identifier) }
        clearConnection(); scheduleReconnect(after: 0.2)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        if peripheral === self.peripheral { peripheral.discoverServices([voiceServiceUUID, deviceInfoUUID]) }
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) { tryNext(peripheral) }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) { tryNext(peripheral) }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === self.peripheral else { return }
        guard error == nil, let services = peripheral.services else { tryNext(peripheral); return }
        guard services.contains(where: { $0.uuid == voiceServiceUUID }) else { tryNext(peripheral, incompatibleDevice: true); return }
        if let info = services.first(where: { $0.uuid == deviceInfoUUID }) {
            peripheral.discoverCharacteristics([pnpUUID], for: info)
        } else { verifyIdentity(of: peripheral, pnp: nil) }
    }

    private func verifyIdentity(of remote: CBPeripheral, pnp: Data?) {
        let matches = pnp.map(ChromecastRemote.matchesPnP) ?? ChromecastRemote.matchesName(remote.name)
        guard matches, let service = remote.services?.first(where: { $0.uuid == voiceServiceUUID }) else {
            tryNext(remote, incompatibleDevice: true); return
        }
        remote.discoverCharacteristics([voiceTXCharUUID, voiceRXCharUUID, voiceControlCharUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === self.peripheral else { return }
        guard error == nil, let chars = service.characteristics else { tryNext(peripheral); return }
        if service.uuid == deviceInfoUUID {
            if let pnp = chars.first(where: { $0.uuid == pnpUUID }) { peripheral.readValue(for: pnp) }
            else { verifyIdentity(of: peripheral, pnp: nil) }
            return
        }
        guard service.uuid == voiceServiceUUID,
              let tx = chars.first(where: { $0.uuid == voiceTXCharUUID }),
              tx.properties.contains(.write) || tx.properties.contains(.writeWithoutResponse),
              let rx = chars.first(where: { $0.uuid == voiceRXCharUUID }),
              let control = chars.first(where: { $0.uuid == voiceControlCharUUID }) else {
            tryNext(peripheral, incompatibleDevice: true); return
        }
        audio.txChar = tx
        for char in [rx, control] where !char.isNotifying { peripheral.setNotifyValue(true, for: char) }
        requestCapabilities(for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral else { return }
        guard error == nil, characteristic.isNotifying, let service = characteristic.service else { tryNext(peripheral); return }
        requestCapabilities(for: service)
    }

    private func requestCapabilities(for service: CBService) {
        guard !audio.capabilitiesRequested, audio.txChar != nil, let chars = service.characteristics,
              chars.contains(where: { $0.uuid == voiceRXCharUUID && $0.isNotifying }),
              chars.contains(where: { $0.uuid == voiceControlCharUUID && $0.isNotifying }) else { return }
        audio.capabilitiesRequested = true
        sendCommand([0x0A, 0x01, 0x00, 0x00, 0x03, 0x03])
    }

    private func acknowledgeVoiceChannel() { connectionDeadline.cancel(); voiceReady = true }

    private func sendCommand(_ bytes: [UInt8]) {
        if bytes.first == 0x0E && audio.writes.contains(bytes) { return }
        audio.writes.append(bytes)
        flushWrites()
    }

    private func flushWrites() {
        guard let peripheral, let txChar = audio.txChar, !audio.waitingForWrite else { return }
        while let bytes = audio.writes.first {
            if txChar.properties.contains(.write) {
                audio.waitingForWrite = true
                writeDeadline.after(5) { [weak self, weak peripheral] in
                    if let self, let peripheral, self.audio.waitingForWrite { self.tryNext(peripheral) }
                }
                peripheral.writeValue(Data(bytes), for: txChar, type: .withResponse)
                return
            }
            guard peripheral.canSendWriteWithoutResponse else { return }
            audio.writes.removeFirst()
            peripheral.writeValue(Data(bytes), for: txChar, type: .withoutResponse)
            if bytes.first == 0x0A {
                audio.capabilityQuerySent = true
                if availableDevices.count == 1 { connectionDeadline.cancel() }
            }
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        if peripheral === self.peripheral { flushWrites() }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral, characteristic === audio.txChar, audio.waitingForWrite, !audio.writes.isEmpty else { return }
        writeDeadline.cancel()
        let command = audio.writes.removeFirst()
        audio.waitingForWrite = false
        if error != nil { tryNext(peripheral); return }
        // Legacy firmware can acknowledge the GATT write without a capabilities packet.
        if command.first == 0x0A { audio.capabilityQuerySent = true; connectionDeadline.cancel() }
        flushWrites()
    }

    func startMicrophone() -> Bool {
        guard voiceReady || audio.capabilityQuerySent, peripheral?.state == .connected, audio.txChar != nil else { return false }
        if audio.activeStreamID == nil && !audio.openingMicrophone {
            audio.openingMicrophone = true
            audio.requestedLegacyCodec = audio.usesVersionOne ? nil : audio.legacyCodec
            decoder.reset(codec: audio.usesVersionOne ? .wideband : audio.legacyCodec, legacyFrameLength: audio.legacyFrameLength)
            sendCommand(audio.usesVersionOne ? [0x0C, 0x01] : [0x0C, 0x00, audio.legacyCodec.rawValue])
        }
        if !audio.hasReceivedAudio, !audioDeadline.isScheduled {
            audioDeadline.after(4) { [weak self] in
                if let self, !self.audio.hasReceivedAudio { self.onStreamEnded?("遥控器未返回麦克风音频，请重试") }
            }
        }
        if !extendScheduler.isScheduled {
            extendScheduler.repeating(5) { [weak self] in
                if let self, self.audio.usesVersionOne, let id = self.audio.activeStreamID { self.sendCommand([0x0E, id]) }
            }
        }
        return true
    }

    func stopMicrophone(completion: @escaping () -> Void) {
        audioDeadline.cancel(); extendScheduler.cancel(); drainScheduler.cancel()
        onDrained = completion
        let pending = audio.waitingForWrite ? 1 : 0
        if audio.writes.count > pending { audio.writes.removeSubrange(pending...) }
        guard audio.activeStreamID != nil || audio.openingMicrophone else { finishDraining(); return }
        sendCommand(audio.usesVersionOne ? [0x0D, audio.activeStreamID ?? 0] : [0x0D])
        // 等遥控器送完尾包再结束识别。部分兼容固件不会确认关闭。
        drainScheduler.after(0.5) { [weak self] in self?.finishDraining() }
    }

    private func finishDraining() {
        drainScheduler.cancel()
        audio.openingMicrophone = false; audio.activeStreamID = nil; audio.hasReceivedAudio = false
        deliverDecoderTail(); onAudioSamples = nil
        let completion = onDrained; onDrained = nil
        completion?()
    }

    private func deliver(_ samples: [Float]) {
        guard !samples.isEmpty, let onAudioSamples else { return }
        if !audio.hasReceivedAudio {
            acknowledgeVoiceChannel(); audio.hasReceivedAudio = true; audioDeadline.cancel(); onFirstAudio?()
        }
        onAudioSamples(samples)
    }

    private func deliverDecoderTail() {
        let tail = decoder.finishAudio()
        if !tail.isEmpty { onAudioSamples?(tail) }
    }

    private func resetAudioConnection() {
        writeDeadline.cancel(); audioDeadline.cancel(); extendScheduler.cancel()
        audio = AudioState()
        if onAudioSamples != nil {
            deliverDecoderTail(); onAudioSamples = nil; onStreamEnded?("遥控器连接中断")
        }
        if onDrained != nil { finishDraining() }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral else { return }
        if characteristic.uuid == pnpUUID {
            guard error == nil, let data = characteristic.value else { tryNext(peripheral); return }
            verifyIdentity(of: peripheral, pnp: data); return
        }
        guard audio.capabilitiesRequested else { return }
        if error != nil { tryNext(peripheral); return }
        if let data = characteristic.value { receive(data, from: characteristic.uuid) }
    }

    func receive(_ data: Data, from characteristic: CBUUID) {
        if characteristic == voiceRXCharUUID { deliver(decoder.decode(data)); return }
        guard characteristic == voiceControlCharUUID else { return }
        let bytes = [UInt8](data)
        switch bytes.first {
        case 0x0B where bytes.count >= 9 && (bytes[1] == 1 || bytes[1] == 0 && bytes[2] == 4):
            acknowledgeVoiceChannel()
            audio.usesVersionOne = bytes[1] == 1
            audio.usesStartSearch = audio.usesVersionOne && bytes[4] == 0
            if !audio.usesVersionOne, bytes[1] == 0, bytes[2] == 4 {
                audio.usesStartSearch = true
                audio.legacyCodec = bytes[4] & 2 == 0 ? .narrowband : .wideband
                let length = Int(bytes[5]) << 8 | Int(bytes[6])
                audio.legacyFrameLength = length > 6 ? length : nil
            }
        case 0x04:
            guard bytes.count == 1 || (bytes.count >= 3 && IMAADPCMDecoder.Codec(rawValue: bytes[2]) != nil) else { return }
            acknowledgeVoiceChannel(); audio.openingMicrophone = false
            if bytes.count >= 3, let codec = IMAADPCMDecoder.Codec(rawValue: bytes[2]) {
                let id: UInt8 = bytes.count >= 4 ? bytes[3] : (bytes[1] == 0 ? 0 : 0xFF)
                if bytes[1] == 3 && audio.isVoicePressed && audio.activeStreamID == id { return }
                if onDrained != nil && bytes[1] != 0 { finishDraining() }
                audio.usesVersionOne = true; audio.legacyFrameLength = nil; audio.activeStreamID = id
                decoder.reset(codec: codec)
                if bytes[1] == 3 { audio.isVoicePressed = true; onVoicePressed?() }
                else if bytes[1] == 1 { onVoicePressed?() }
            } else if bytes.count == 1 {
                audio.activeStreamID = 0
                decoder.reset(codec: audio.requestedLegacyCodec ?? audio.legacyCodec, legacyFrameLength: audio.legacyFrameLength)
            }
        case 0x0A:
            deliver(decoder.synchronize(bytes))
        case 0x08 where audio.usesStartSearch:
            acknowledgeVoiceChannel(); onVoicePressed?()
        case 0x00:
            deliverDecoderTail(); audio.activeStreamID = nil; audio.openingMicrophone = false
            let released = bytes.count >= 2 && bytes[1] == 2 && audio.isVoicePressed
            audio.isVoicePressed = false
            if onDrained != nil { finishDraining() }
            else if released { onVoiceReleased?() }
            else if bytes.count < 2 || bytes[1] != 4 { onStreamEnded?(nil) }
        case 0x0C where audio.openingMicrophone:
            audio.openingMicrophone = false; onStreamEnded?("遥控器麦克风未能开启")
        default: break
        }
    }
}

// MARK: - SwiftUI Settings View & ViewModel

final class InkfallViewModel: ObservableObject {
    @Published var downloadToShow: QwenModel?
    @Published var isAccessibilityTrusted = false
    @Published var isDictationEnabled = true
    @Published var keyState = RemoteKeyState.disconnected
    @Published var voiceConnected = false
    @Published var voiceDevices: [VoiceDevice] = []
    @Published var activeVoice: UUID?
    @Published var lastSignalSummary = ""
    var connectionText: String {
        guard voiceConnected else { return "语音未连接" }
        if voiceDevices.count > 1, let activeVoice {
            return "语音已连接 · \(activeVoice.uuidString.suffix(4))"
        }
        return "语音已连接"
    }

    weak var controller: AppDelegate?
}

private func formatBytes(_ value: Int) -> String {
    value == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .decimal)
}

struct DictationModelOfferView: View {
    let message: String
    let model: QwenModel
    @ObservedObject var store: QwenModelStore
    let containsPreview: Bool
    let download: () -> Void
    var copyPartial: (() -> Void)?
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(store.installed ? "本地模型已就绪，按语音键重试" : message).font(.headline)
            Text("离线听写 · Qwen \(model.title) · \(formatBytes(store.total))").font(.subheadline).foregroundStyle(.secondary)
            HStack {
                Button(store.dictationActionTitle, action: download).buttonStyle(.borderedProminent).tint(.accentColor)
                if let copyPartial { Button(containsPreview ? "复制预览" : "复制已识别部分", action: copyPartial) }
                Spacer()
                Button("关闭", action: dismiss)
            }
        }
        .frame(width: 282, alignment: .leading)
    }
}

struct QwenModelSettings: View {
    @AppStorage(QwenModel.preferenceKey) private var preferred = QwenModel.recommended
    @ObservedObject private var fast = QwenModelStore.fast
    @ObservedObject private var accurate = QwenModelStore.accurate
    @Binding var downloadToShow: QwenModel?

    var body: some View {
        let selection = Binding(get: { downloadToShow ?? preferred }, set: { preferred = $0; downloadToShow = nil })
        let active = preferred.available { $0 == .accurate ? accurate.installed && !accurate.needsRepair : fast.installed && !fast.needsRepair }
        VStack(alignment: .leading, spacing: 6) {
            Picker("听写模型", selection: selection) {
                Text(QwenModel.accurate.title).tag(QwenModel.accurate)
                Text(QwenModel.fast.title).tag(QwenModel.fast)
            }.pickerStyle(.segmented)
            QwenDownloadView(store: selection.wrappedValue == .accurate ? accurate : fast, activeModel: active)
                .id(selection.wrappedValue)
        }
        .task {
            while !Task.isCancelled {
                fast.refreshAvailability(); accurate.refreshAvailability()
                if (try? await Task.sleep(for: .seconds(2))) == nil { return }
            }
        }
    }
}

struct QwenDownloadView: View {
    @ObservedObject var store: QwenModelStore
    var activeModel: QwenModel?
    @State private var confirmDiscard = false

    private var status: String {
        switch store.phase {
        case .idle: ""
        case .preparing: "正在检查本机文件"
        case .transferring(let source): "正在下载 · \(source)"
        case .waiting(let message), .failed(let message): message
        case .verifying(let name): name == "model.safetensors" ? "正在校验模型权重" : "正在校验 \(name)"
        case .installing: "正在启用模型"
        case .pausing: "正在保存进度"
        case .paused: "已暂停，进度已保存"
        }
    }

    private var details: String {
        var text = "\(store.received * 100 / store.total)% · \(formatBytes(store.received)) / \(formatBytes(store.total))"
        if let rate = store.bytesPerSecond, rate >= 1, store.received < store.total {
            let seconds = Int(ceil(Double(store.total - store.received) / rate))
            text += " · \(formatBytes(Int(rate)))/s · 约 \(seconds < 60 ? "\(seconds) 秒" : "\((seconds + 59) / 60) 分钟")"
        }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(store.needsRepair ? "所选模型需要修复" : activeModel.map { "本地听写已就绪 · \($0.title)" } ?? "下载完成后即可离线听写")
                Spacer()
                if store.active {
                    Button("暂停") { store.pause() }.disabled(store.phase == .pausing || store.phase == .installing)
                } else {
                    if store.hasSavedDownload { Button("清除下载…") { confirmDiscard = true } }
                    Button(store.hasSavedDownload ? "继续下载" : (store.installed || store.needsRepair ? "校验并修复" : "下载本地模型（\(formatBytes(store.total))）")) {
                        store.install()
                    }
                }
            }
            if store.phase != .idle {
                ProgressView(value: Double(store.received), total: Double(store.total)).accessibilityLabel("模型下载进度")
                HStack(alignment: .firstTextBaseline) {
                    Text(status).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Text(details).monospacedDigit()
                }.font(.caption).foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
        .alert("清除未完成的模型下载？", isPresented: $confirmDiscard) {
            Button("保留进度", role: .cancel) {}
            Button("清除下载", role: .destructive) { store.discard() }
        } message: { Text("下次需要重新下载已清除的部分。") }
    }
}

private extension View {
    func settingsCard(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(Color(nsColor: .controlBackgroundColor))
            .clipShape(shape)
            .overlay(shape.stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1))
    }
}

struct SettingsRootView: View {
    @ObservedObject var model: InkfallViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerCard
            VStack(alignment: .leading, spacing: 14) {
                if QwenModelStore.hasRuntime {
                    QwenModelSettings(downloadToShow: $model.downloadToShow)
                    Divider()
                }
                DictationVocabularySettings()
            }
            .padding(16).settingsCard(radius: 14)
        }
        .padding(18)
        .frame(width: 620)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
        .onDisappear { model.downloadToShow = nil }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LinearGradient(colors: [.accentColor, .accentColor.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    Image(systemName: "mic.fill")
                        .font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                }.frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 4) {
                    Text("落字 · Inkfall").font(.system(size: 15, weight: .semibold))
                    HStack(spacing: 8) {
                        statusPill(color: model.voiceConnected ? .green : .orange, text: model.connectionText)
                        statusPill(color: model.isAccessibilityTrusted ? .blue : .orange,
                                   text: model.isAccessibilityTrusted ? "辅助功能已授权" : "需要辅助功能权限")
                    }
                }
                Spacer()
                Toggle("启用听写", isOn: Binding(get: { model.isDictationEnabled }, set: { enabled in
                    if enabled != model.isDictationEnabled { model.controller?.toggleEnabled() }
                })).toggleStyle(.switch).controlSize(.small)
            }
            if model.voiceDevices.count > 1 || !model.isAccessibilityTrusted || model.keyState == .needsPermission {
                HStack(spacing: 12) {
                    if model.voiceDevices.count > 1 {
                        Menu("选择语音遥控器") {
                            ForEach(model.voiceDevices) { device in Button(device.label) { model.controller?.chooseMicrophone(device.id) } }
                        }
                    }
                    if model.keyState == .needsPermission {
                        Button("启用返回键取消听写") { model.controller?.requestInputMonitoring() }
                            .help("仅返回键和唤醒重连需要输入监控权限，语音键可独立使用。")
                    }
                    Spacer()
                    if !model.isAccessibilityTrusted {
                        Button("授权辅助功能") { model.controller?.requestAccessibility() }
                            .buttonStyle(.borderedProminent)
                    }
                }.controlSize(.small)
            }
            Divider()
            Text(model.isDictationEnabled ? "按住语音键说话，松开输入。也可以短按开始，再按结束。" : "听写已暂停")
                .font(.callout).foregroundStyle(.secondary)
            if model.isDictationEnabled && !model.lastSignalSummary.isEmpty {
                Text(model.lastSignalSummary).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16).settingsCard(radius: 14)
    }

    private func statusPill(color: Color, text: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
        }.padding(.horizontal, 8).padding(.vertical, 3).background(color.opacity(0.10)).clipShape(Capsule())
    }
}

// MARK: - AppDelegate & Menu Bar UI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private lazy var statusMenuItem = menuItem("正在连接语音遥控器…", icon: "dot.radiowaves.left.and.right")
    private lazy var recoverDictationItem = menuItem("复制待取回的听写", #selector(copyUnconfirmedDictation))
    private lazy var correctDictationItem = menuItem("修改上一句听写…", #selector(editLastDictation))
    private lazy var retryDictationItem = menuItem("常用词重识别上一句…", #selector(retryLastDictation))
    private lazy var enabledMenuItem = menuItem("启用听写", #selector(toggleEnabled), icon: "mic")
    private lazy var accessibilityMenuItem = menuItem("授予辅助功能权限...", #selector(requestAccessibility), icon: "lock.shield")
    private lazy var launchAtLoginMenuItem = menuItem("开机自动启动", #selector(toggleLaunchAtLogin), icon: "sunrise")

    private let viewModel: InkfallViewModel
    private lazy var settingsWindow: NSWindow = {
        let window = NSWindow(contentRect: .zero,
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "落字 · 听写设置"
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: SettingsRootView(model: viewModel))
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.center()
        return window
    }()
    private let voiceOverlay: RemoteVoiceOverlayController

    private var lastTrustedState: Bool?
    private let keyMonitor: RemoteKeyMonitor
    private let voiceMonitor = VoiceButtonMonitor()
    private let dictationManager = RemoteVoiceDictationManager()
    private lazy var dictation = DictationPipeline(decode: dictationManager.recognize)
    private enum DictationPhase { case idle, authorizing, recording, draining }
    private var dictationPhase = DictationPhase.idle
    private var dictationStartDate: Date?
    private var lastDictationStop: Date?
    private var queuedDictationPress: (date: Date, released: Bool)?
    private var lastAudioAt = Date()
    private var dictationGeneration = 0
    private var inputGeneration = 0
    private var pendingInput: Task<Void, Never>?
    private var destinations: [Int: DictationTarget.Destination] = [:]
    private struct RecentDictation {
        let turn: Int
        let segments: [DictationSegment]
        let style: DictationTextStyle
        let expires = ContinuousClock.now + DictationRecovery.lifetime
        var original: String
        var insertion: DictationTarget.Insertion?
        var beforeCorrection: String?
        var lastPrompt: String?
        var candidate: String?
    }
    private var recent: RecentDictation?
    private var retryTask: Task<Void, Never>?
    private var deliveringTurn: Int?
    private var dictationBusy: Bool { dictationPhase != .idle || dictation.isProcessing || deliveringTurn != nil }
    private var vocabulary: DictationVocabulary {
        DictationVocabulary(UserDefaults.standard.string(forKey: DictationVocabulary.key) ?? DictationVocabulary.initial)
    }
    private var canRetryLastDictation: Bool { recent?.segments.isEmpty == false && vocabulary.prompt != nil }
    private var recovery = DictationRecovery()
    private var correctionPanel: NSPanel?
    private var dictationTimeout = MainScheduler()
    private var accessibilityPoll = MainScheduler()

    private static let duplicateLaunch = Notification.Name("com.paradoxie.inkfall.duplicateLaunch")
    private var forwardingLock: FileHandle?

    init(viewModel: InkfallViewModel = InkfallViewModel(), keyMonitor: RemoteKeyMonitor = RemoteKeyMonitor(),
         voiceOverlay: RemoteVoiceOverlayController = RemoteVoiceOverlayController()) {
        self.viewModel = viewModel
        self.keyMonitor = keyMonitor
        self.voiceOverlay = voiceOverlay
        super.init()
        keyMonitor.onBackPressed = { [weak self] in self?.cancelCurrentRecording() }
    }

    @objc private func duplicateDidLaunch(_ notification: Notification) {
        if !dictationBusy { voiceOverlay.showNoticeIfIdle("落字已在运行") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        do { forwardingLock = try AppPaths.acquireForwardingLock() }
        catch {
            if let error = error as? POSIXError, error.code == .EWOULDBLOCK {
                DistributedNotificationCenter.default().post(name: Self.duplicateLaunch, object: nil)
            }
            NSApp.terminate(nil)
            return
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(duplicateDidLaunch(_:)), name: Self.duplicateLaunch, object: nil)
        _ = (QwenModelStore.fast, QwenModelStore.accurate)
        setupMenuBar()
        viewModel.controller = self
        if AppPaths.identifier == "com.marzer.chromecast-remote-bridge", launchAtLoginMenuItem.state == .on {
            do { try AppPaths.updateLoginItem(at: AppPaths.launchAgentURL, executable: AppPaths.loginExecutable(), migrating: true) }
            catch { persistenceFailed(error) }
        }
        setupMonitors()
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sessionBecameInactive), name: name, object: nil)
        }
        let trusted = SystemEventPoster.isAccessibilityTrusted(prompt: true)
        lastTrustedState = trusted
        InkfallLogger.shared.log("落字已启动，辅助功能权限 \(trusted ? "已授权" : "未授权")")
        refreshStatusUI()
        accessibilityPoll.repeating(2.0) { [weak self] in
            self?.keyMonitor.retryAfterPermissionChange()
            self?.refreshStatusUI()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard forwardingLock != nil else { return }
        DistributedNotificationCenter.default().removeObserver(self, name: Self.duplicateLaunch, object: nil)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        accessibilityPoll.cancel()
        cancelDictation(); keyMonitor.stop(); voiceMonitor.stop()
        InkfallLogger.shared.log("落字已退出")
    }

    private func menuItem(_ title: String, _ action: Selector? = nil, icon: String? = nil, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if action != nil { item.target = self }
        if let icon { item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
        return item
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "落字 · Inkfall")
            button.image?.isTemplate = true
            button.toolTip = "落字 · Inkfall"
        }

        for item in [correctDictationItem, retryDictationItem, recoverDictationItem] { item.isHidden = true }
        statusMenuItem.isEnabled = false
        enabledMenuItem.state = viewModel.isDictationEnabled ? .on : .off
        launchAtLoginMenuItem.state = (try? AppPaths.hasLoginItem()) == true ? .on : .off

        let menu = NSMenu()
        menu.items = [
            statusMenuItem, correctDictationItem, retryDictationItem, recoverDictationItem, .separator(),
            enabledMenuItem, accessibilityMenuItem,
            menuItem("听写设置…", #selector(openSettingsWindow), icon: "slider.horizontal.3", key: ","),
            launchAtLoginMenuItem, menuItem("查看运行日志", #selector(openLogFile), icon: "terminal"),
            .separator(), menuItem("退出落字", #selector(quitApp), icon: "power", key: "q")
        ]
        statusItem.menu = menu
    }

    fileprivate func chooseMicrophone(_ id: UUID) {
        voiceMonitor.selectDevice(id)
    }

    private func setupMonitors() {
        voiceMonitor.onDevicesChanged = { [weak self] in self?.viewModel.voiceDevices = $0 }
        keyMonitor.onRemoteWake = { [weak self] in self?.voiceMonitor.remoteDidWake() }
        keyMonitor.onStatusChanged = { [weak self] state in
            guard let self else { return }
            self.viewModel.keyState = state
            self.voiceMonitor.refreshDevices()
            self.refreshStatusUI()
        }
        voiceMonitor.onConnectionChanged = { [weak self] ready in
            guard let self else { return }
            self.viewModel.voiceConnected = ready
            self.viewModel.activeVoice = self.voiceMonitor.activeDevice
            if ready && self.viewModel.isDictationEnabled { self.dictationManager.preflight() }
            self.refreshStatusUI()
        }
        voiceMonitor.onFirstAudio = { [weak self] in
            guard let self, self.dictationPhase == .recording else { return }
            self.voiceOverlay.showRecording()
            self.viewModel.lastSignalSummary = "遥控器麦克风 → 正在聆听..."
        }
        voiceMonitor.onVoicePressed = { [weak self] in self?.toggleRemoteDictation() }
        voiceMonitor.onVoiceReleased = { [weak self] in self?.handleDictationRelease() }
        voiceMonitor.onStreamEnded = { [weak self] in self?.stopRemoteDictation(interruption: $0) }
        dictation.onCapacityReached = { [weak self] in self?.stopRemoteDictation(interruption: "待识别录音已满") }
        dictation.onSetupRequired = { [weak self] in self?.stopRemoteDictation(interruption: $0) }
        dictation.onPreview = { [weak self] text in
            if let self, self.dictationPhase == .recording { self.voiceOverlay.updateTranscript(text, stablePrefix: self.dictation.stablePrefix) }
        }
        let ov = voiceOverlay.model
        ov.onFinishAndPaste = { [weak self] in self?.stopRemoteDictation() }
        ov.onCancel = { [weak self] in self?.cancelCurrentRecording() }
        ov.onRetry = { [weak self] in self?.retryLastDictation() }
        ov.onReplace = { [weak self] in if let last = self?.recent, let text = last.candidate { self?.applyCorrection(text, turn: last.turn) } }
        ov.onKeep = { [weak self] in self?.cancelRetry(); self?.voiceOverlay.hideImmediately() }
        ov.onModelDownload = { [weak self] proposed in
            guard let self else { return }
            guard let model = QwenModelStore.suggestedDownload(preferred: proposed, store: QwenModelStore.store(for:)) else {
                self.voiceOverlay.present(.notice("本地模型已就绪，按语音键重试")); return
            }
            self.viewModel.downloadToShow = model
            QwenModelStore.store(for: model).downloadForDictation()
            self.voiceOverlay.hideImmediately()
            self.openSettingsWindow()
        }
        ov.onCopyCandidate = { [weak self] in
            guard let self else { return }
            self.expireDictation()
            guard let text = self.recent?.candidate else { return }
            if self.copyDictation(text) { self.voiceOverlay.present(.notice("已复制新结果")) }
            else { self.showCandidate(note: "复制失败，请重试") }
        }
        ov.onChooseCaret = { [weak self] turn in
            guard let self, self.dictationPhase == .idle else { return }
            self.expireDictation()
            guard let entry = self.recovery.entries.first(where: { $0.turn == turn }) else { return }
            let generation = self.dictationGeneration
            let destination = DictationTarget.Destination.capture()
            self.voiceOverlay.showWriting(entry.text)
            self.queueDictationResult(turn) { controller, epoch in
                var receipt: DictationTarget.Insertion?
                let delivery = await SystemEventPoster.typeAtChosenCaret(entry.text, to: destination, onConfirmed: { receipt = $0 }) { controller.inputGeneration == epoch }
                guard controller.inputGeneration == epoch else { return }
                if delivery == .confirmed {
                    controller.recovery.remove(turn: turn)
                    if controller.recent?.turn == turn, controller.recent?.original == entry.text { controller.recent?.insertion = receipt }
                }
                if case .interrupted(let rest) = delivery { controller.recovery.save(rest, turn: turn) }
                if controller.dictationPhase == .idle, controller.dictationGeneration == generation {
                    controller.voiceOverlay.showDelivery(delivery, turn: turn)
                } else if delivery.recoveryReason != nil {
                    controller.voiceOverlay.deferRecovery(turn)
                }
            }
        }
        ov.onCopy = { [weak self] turn in
            guard let self else { return }
            self.expireDictation()
            guard let entry = self.recovery.entries.first(where: { $0.turn == turn }), self.copyDictation(entry.text) else { return }
            self.recovery.remove(turn: turn); self.refreshStatusUI(); self.voiceOverlay.dismissUnconfirmed()
        }
        keyMonitor.start(); voiceMonitor.start()
    }

    private func handleDictationRelease() {
        if let queued = queuedDictationPress {
            if Date().timeIntervalSince(queued.date) >= 0.45 { queuedDictationPress = nil }
            else { queuedDictationPress?.released = true }
        }
        guard let start = dictationStartDate else { return }
        dictationStartDate = nil
        // 按住超过 0.45 秒后松开：自动结束录音并上屏；短按则保持持续聆听直到再次按语音键
        if Date().timeIntervalSince(start) >= 0.45 {
            stopRemoteDictation()
        } else {
            voiceOverlay.model.handsFree = true
            guard dictationPhase == .recording else { return }
            // HTT 松键会关闭物理音频流；短按听写需要显式开启后续采集。
            if !voiceMonitor.startMicrophone() { stopRemoteDictation() }
        }
    }

    private func toggleRemoteDictation() {
        guard viewModel.isDictationEnabled else { return }
        switch dictationPhase {
        case .idle: startRemoteDictation()
        case .recording: stopRemoteDictation()
        case .authorizing: cancelCurrentRecording()
        case .draining: queuedDictationPress = queuedDictationPress == nil ? (Date(), false) : nil
        }
    }

    private func startRemoteDictation(at press: Date = Date()) {
        guard dictation.canBegin else {
            voiceOverlay.present(.notice("正在处理前面的录音，请稍后再说"))
            return
        }
        guard SystemEventPoster.isAccessibilityTrusted() else {
            voiceOverlay.present(.failed("请先授予辅助功能权限，以便输入听写文字"))
            return
        }
        cancelRetry()
        dictationPhase = .authorizing
        dictationStartDate = press
        let pause = lastDictationStop.map { press.timeIntervalSince($0) }
        dictationGeneration += 1
        let epoch = dictationGeneration
        voiceOverlay.showPreparing()
        dictationManager.prepare { [weak self] message, hint in
            guard let self, self.dictationGeneration == epoch, self.dictationPhase == .authorizing else { return }
            if let message {
                self.dictationPhase = .idle
                self.dictationStartDate = nil
                self.viewModel.lastSignalSummary = message
                if hint == .none { self.voiceOverlay.present(.notice(message)) }
                else { self.voiceOverlay.showSpeechFailure(message, hint: hint) }
                return
            }
            let vocabulary = self.vocabulary
            let terms = vocabulary.firstPassTerms(enabled: UserDefaults.standard.bool(forKey: DictationVocabulary.firstPassKey))
            let style = UserDefaults.standard.string(forKey: DictationTextStyle.key).flatMap(DictationTextStyle.init(rawValue:)) ?? .chat
            let shortcuts = UserDefaults.standard.data(forKey: DictationShortcut.key).map(DictationShortcut.saved) ?? []
            var expansion: String?
            self.dictation.begin(keepingAudio: self.dictationManager.enhanced && vocabulary.prompt != nil, terms: terms, style: style,
                                 onRawFinal: { expansion = DictationShortcut.expansion(for: $0, in: shortcuts) }) { [weak self] output, segments in
                self?.completeRemoteDictation(output, segments: segments, turn: epoch, pause: pause, style: style, expansion: expansion)
            }
            self.voiceMonitor.onAudioSamples = { [weak self] samples in
                guard let self, !samples.isEmpty else { return }
                self.lastAudioAt = Date()
                self.voiceOverlay.updateLevels(samples)
                self.dictation.append(samples)
            }
            guard self.voiceMonitor.startMicrophone() else {
                self.voiceMonitor.onAudioSamples = nil
                self.dictation.abandonUnopenedTurn()
                self.dictationPhase = .idle
                self.dictationStartDate = nil
                self.voiceOverlay.present(.failed("遥控器麦克风未连接"))
                return
            }
            self.dictationPhase = .recording
            if !IsSecureEventInputEnabled(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid != getpid() {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let app = DictationTarget.prepareApplication(pid)
                    guard let rect = DictationTarget.overlayAvoidanceBounds(in: app) else { return }
                    DispatchQueue.main.async { [weak self, rect] in
                        guard let self, self.dictationGeneration == epoch, self.dictationPhase == .recording,
                              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                              let top = NSScreen.screens.first?.frame.maxY else { return }
                        self.voiceOverlay.avoidCaret(NSRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height))
                    }
                }
            }
            if self.voiceMonitor.hasReceivedAudio { self.voiceOverlay.showRecording() }
            self.dictationManager.warmUp()
            self.lastAudioAt = Date()
            self.viewModel.lastSignalSummary = self.voiceMonitor.hasReceivedAudio ? "遥控器麦克风 → 正在聆听..." : "正在等待遥控器音频"
            InkfallLogger.shared.log("开始遥控器麦克风听写")
            self.dictationTimeout.repeating(2) { [weak self] in
                if let self, Date().timeIntervalSince(self.lastAudioAt) >= 8 { self.stopRemoteDictation() }
            }
        }
    }

    private func stopRemoteDictation(interruption: String? = nil) {
        if dictationPhase == .authorizing { cancelCurrentRecording(); return }
        if let interruption {
            dictation.markInterrupted(interruption)
            destinations.removeValue(forKey: dictationGeneration)
        }
        guard dictationPhase == .recording else { return }
        dictationPhase = .draining
        lastDictationStop = Date()
        if interruption == nil { destinations[dictationGeneration] = DictationTarget.Destination.capture() }
        dictationStartDate = nil
        dictationTimeout.cancel()
        voiceOverlay.showFinalizing()
        dictation.prepareToFinish()
        voiceMonitor.stopMicrophone { [weak self] in self?.didDrainMicrophone(commit: true) }
    }

    private func didDrainMicrophone(commit: Bool) {
        guard dictationPhase == .draining else { return }
        dictationPhase = .idle
        if commit { dictation.finish() }
        if let press = queuedDictationPress {
            queuedDictationPress = nil
            startRemoteDictation(at: press.date)
            if press.released && dictationPhase == .recording {
                dictationStartDate = nil
                voiceOverlay.model.handsFree = true
            }
        }
    }

    private func cancelCurrentRecording() {
        let recording = dictationPhase == .recording
        guard recording || dictationPhase == .authorizing else { return }
        dictationGeneration += 1
        dictationPhase = recording ? .draining : .idle
        dictationStartDate = nil
        voiceOverlay.hideImmediately()
        viewModel.lastSignalSummary = "已取消这次听写"
        if recording {
            dictationTimeout.cancel()
            dictation.cancelCurrent()
            voiceMonitor.onAudioSamples = nil
            voiceMonitor.stopMicrophone { [weak self] in self?.didDrainMicrophone(commit: false) }
        }
        refreshStatusUI()
    }

    private func cancelDictation() {
        let closing = dictationPhase == .recording || dictationPhase == .draining
        dictationGeneration += 1; queuedDictationPress = nil; inputGeneration += 1
        pendingInput?.cancel(); pendingInput = nil; deliveringTurn = nil
        cancelRetry(); closeCorrection(); recent = nil; recovery = DictationRecovery()
        voiceOverlay.keepRecoveries([])
        destinations.removeAll()
        recoverDictationItem.isHidden = true; correctDictationItem.isHidden = true
        lastDictationStop = nil; dictationStartDate = nil; dictationTimeout.cancel()
        dictation.cancel(); dictationManager.cancel(); voiceMonitor.onAudioSamples = nil
        if closing {
            dictationPhase = .draining
            voiceMonitor.stopMicrophone { [weak self] in self?.didDrainMicrophone(commit: false) }
        } else { dictationPhase = .idle }
        voiceOverlay.hideImmediately()
    }

    private func completeRemoteDictation(_ output: SpeechOutput, segments: [DictationSegment], turn: Int, pause: TimeInterval?, style: DictationTextStyle, expansion: String? = nil) {
        let destination = destinations.removeValue(forKey: turn)
        dictation.clearIdlePreview()
        guard viewModel.isDictationEnabled else { return }
        let showStatus = dictationPhase == .idle && dictationGeneration == turn
        switch output {
        case .failed(let message, let recovered, let containsPreview, let hint):
            if let recovered {
                recovery.save(recovered, turn: turn, incomplete: true)
                if showStatus { voiceOverlay.showSpeechFailure(message, hint: hint, recoveredTurn: turn, containsPreview: containsPreview) }
                else { voiceOverlay.deferRecovery(turn) }
                queueDictationResult(turn) { controller, _ in
                    controller.recent = RecentDictation(turn: turn, segments: [], style: style, original: recovered, insertion: nil)
                    controller.viewModel.lastSignalSummary = "\(message)，可从菜单取回已识别内容"
                }
            } else {
                if showStatus { voiceOverlay.showSpeechFailure(message, hint: hint) }
                viewModel.lastSignalSummary = message
            }
        case .text(let text) where text.isEmpty:
            if showStatus { voiceOverlay.present(.failed("未识别到语音内容")) }
            viewModel.lastSignalSummary = "遥控器麦克风 → 未识别到内容"
        case .text(let transcript):
            let text = expansion ?? transcript
            if showStatus { voiceOverlay.showWriting(text) }
            queueDictationResult(turn) { controller, epoch in
                let previousTurn = controller.recent
                let joinClauses = expansion == nil && style == .chat && previousTurn?.style == .chat && previousTurn.map {
                    DictationPunctuation.follows(turn: turn, previous: $0.turn, pause: pause)
                } == true
                var receipt: DictationTarget.Insertion?
                let delivery = await SystemEventPoster.pasteText(text, to: destination, after: previousTurn?.insertion, joinClauses: joinClauses,
                                                                onConfirmed: { receipt = $0 }) { controller.inputGeneration == epoch }
                guard controller.inputGeneration == epoch else { return }
                controller.recent = RecentDictation(turn: turn, segments: expansion == nil ? segments : [], style: expansion == nil ? style : .original, original: text, insertion: receipt)
                let canRetry = controller.canRetryLastDictation
                if let reason = delivery.recoveryReason {
                    let remaining: String
                    if case .interrupted(let suffix) = delivery { remaining = suffix } else { remaining = text }
                    controller.recovery.save(remaining, turn: turn)
                    controller.viewModel.lastSignalSummary = "\(reason.rawValue)，可从菜单取回听写"
                } else {
                    controller.viewModel.lastSignalSummary = "落字 → 已输入 \(text.count) 个字符"
                }
                if controller.dictationPhase == .idle, controller.dictationGeneration == turn {
                    controller.voiceOverlay.showDelivery(delivery, turn: turn, canRetry: canRetry)
                } else if delivery.recoveryReason != nil {
                    controller.voiceOverlay.deferRecovery(turn)
                }
            }
        }
        InkfallLogger.shared.log("落字听写结束")
        refreshStatusUI()
    }

    private func queueDictationResult(_ turn: Int, apply: @escaping @MainActor (AppDelegate, Int) async -> Void) {
        let previous = pendingInput
        let epoch = inputGeneration
        deliveringTurn = turn
        pendingInput = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.inputGeneration == epoch else { return }
            self.expireDictation()
            self.cancelRetry()
            await apply(self, epoch)
            guard self.inputGeneration == epoch else { return }
            if self.deliveringTurn == turn {
                self.deliveringTurn = nil
                self.pendingInput = nil
            }
            self.refreshStatusUI()
        }
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    @objc private func sessionBecameInactive(_ note: Notification) {
        cancelDictation()
        refreshStatusUI()
    }

    private func closeCorrection() {
        correctionPanel?.close()
        correctionPanel = nil
    }

    private func expireDictation(at now: ContinuousClock.Instant = .now) {
        recovery.expire(at: now)
        voiceOverlay.keepRecoveries(recovery.entries.map(\.turn))
        if let last = recent, last.expires <= now {
            cancelRetry()
            recent = nil
            switch voiceOverlay.model.state {
            case .review, .retrying: voiceOverlay.hideImmediately()
            default: break
            }
        }
        if let turn = voiceOverlay.model.state.recoveryTurn, !recovery.entries.contains(where: { $0.turn == turn }) {
            voiceOverlay.dismissUnconfirmed()
        }
    }

    @objc private func editLastDictation() {
        if let correctionPanel, correctionPanel.contentView != nil {
            correctionPanel.makeKeyAndOrderFront(nil)
            return
        }
        expireDictation()
        guard !dictationBusy, let last = recent else { return }
        cancelRetry()
        closeCorrection()
        let turn = last.turn
        let panel = DictationCorrectionPanel(text: last.original, beforeCorrection: last.beforeCorrection, hasInsertion: last.insertion != nil, apply: { [weak self] text in
            self?.closeCorrection()
            Task { @MainActor in
                guard let self else { return }
                self.expireDictation()
                if self.recent?.turn == turn, self.retryTask == nil, !self.dictationBusy {
                    if text != self.recent?.original { self.recovery.save(text, turn: turn) }
                    self.applyCorrection(text, turn: turn)
                }
                else {
                    self.recovery.save(text, turn: turn)
                    self.voiceOverlay.showRecovery(turn: turn, reason: .unconfirmed)
                    self.refreshStatusUI()
                }
            }
        }, copy: { [weak self] text in
            guard let self else { return }
            self.expireDictation()
            guard self.copyDictation(text) else { return }
            self.recovery.remove(turn: turn)
            self.closeCorrection()
            self.voiceOverlay.present(.notice("已复制修订"))
            self.refreshStatusUI()
        }, cancel: { [weak self] in self?.closeCorrection() })
        correctionPanel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func retryLastDictation() {
        expireDictation()
        guard retryTask == nil, !dictationBusy, let last = recent, !last.segments.isEmpty else { return }
        let words = vocabulary
        guard let prompt = words.prompt else { voiceOverlay.present(.notice("请先设置听写常用词")); return }
        if last.lastPrompt == prompt, last.candidate != nil { showCandidate(); return }
        voiceOverlay.present(.retrying)
        retryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await DictationPipeline.retry(last.segments, vocabulary: words, style: last.style, decode: self.dictationManager.retry)
            self.expireDictation()
            guard !Task.isCancelled, self.recent?.turn == last.turn else { return }
            self.retryTask = nil
            switch result {
            case .failed(let message, _, _, let hint): self.voiceOverlay.showSpeechFailure(message, hint: hint)
            case .text(let text):
                self.recent?.candidate = text
                self.recent?.lastPrompt = prompt
                self.showCandidate()
            }
        }
    }

    private func showCandidate(note: String? = nil) {
        guard let last = recent, let candidate = last.candidate else { return }
        guard candidate != last.original else { voiceOverlay.present(.notice("重识别结果与原句一致")); return }
        let canReplace = last.insertion?.canReplace == true
        voiceOverlay.present(.review(original: last.original, candidate: candidate, canReplace: canReplace,
                                note: note ?? (canReplace ? nil : "原输入位置未确认，可复制新结果。")))
    }

    private func updateRecent(text: String, insertion: DictationTarget.Insertion?) {
        if let original = recent?.original, original != text { recent?.beforeCorrection = original }
        recent?.original = text
        recent?.insertion = insertion
        recent?.candidate = nil
        recent?.lastPrompt = nil
    }

    private func applyCorrection(_ text: String, turn: Int) {
        expireDictation()
        guard retryTask == nil, !dictationBusy,
              let last = recent, last.turn == turn, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let insertion = last.insertion, insertion.canReplace else { keepCorrection(text, turn: turn); return }
        if text == last.original { voiceOverlay.present(.notice("文字未改动")); return }
        voiceOverlay.present(.notice("正在替换原句…"))
        retryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var receipt: DictationTarget.Insertion?
            let replaced = await SystemEventPoster.pasteText(text, replacing: insertion, onConfirmed: { receipt = $0 }) {
                !Task.isCancelled && self.recent?.turn == last.turn
            }
            self.expireDictation()
            guard !Task.isCancelled, self.recent?.turn == last.turn else { return }
            self.retryTask = nil
            if let reason = replaced.recoveryReason {
                self.keepCorrection(text, turn: turn, reason: reason)
            } else {
                self.updateRecent(text: text, insertion: receipt)
                self.recovery.remove(turn: turn)
                self.voiceOverlay.present(.notice("已替换原句"))
            }
            self.refreshStatusUI()
        }
    }

    private func keepCorrection(_ text: String, turn: Int, reason: DictationRecovery.Reason = .unconfirmed) {
        updateRecent(text: text, insertion: nil)
        recovery.save(text, turn: turn)
        voiceOverlay.showRecovery(turn: turn, reason: reason, canRetry: canRetryLastDictation)
        refreshStatusUI()
    }

    @objc private func copyUnconfirmedDictation() {
        expireDictation()
        guard !recovery.entries.isEmpty else { return }
        if copyDictation(recovery.entries.map(\.text).joined(separator: "\n")) {
            recovery = DictationRecovery()
            refreshStatusUI()
            voiceOverlay.dismissUnconfirmed()
        }
    }

    private func copyDictation(_ text: String) -> Bool {
        DictationPasteboard.copy(text, to: .general)
    }

    private func persistenceFailed(_ error: Error) {
        viewModel.lastSignalSummary = "设置未保存 · " + error.localizedDescription
        voiceOverlay.present(.failed(viewModel.lastSignalSummary))
        refreshStatusUI()
    }

    private func refreshStatusUI() {
        expireDictation()
        let trusted = SystemEventPoster.isAccessibilityTrusted(prompt: false)
        if let prev = lastTrustedState, prev != trusted {
            InkfallLogger.shared.log("辅助功能权限变更: \(trusted ? "已授权" : "未授权")")
        }
        lastTrustedState = trusted

        let pauseText = viewModel.isDictationEnabled ? "" : " · 已暂停"
        let axText = trusted ? "" : " · 需授权"
        statusMenuItem.title = "\(viewModel.connectionText)\(pauseText)\(axText)"
        accessibilityMenuItem.isHidden = trusted
        correctDictationItem.isHidden = correctionPanel?.contentView == nil && (recent == nil || dictationBusy)
        recoverDictationItem.isHidden = recovery.entries.isEmpty
        let pending = recovery.entries.count
        let badge = pending == 0 ? "" : " \(pending)"
        if let button = statusItem?.button, button.title != badge {
            button.imagePosition = pending == 0 ? .imageOnly : .imageLeading
            button.title = badge
        }
        recoverDictationItem.title = "复制待取回的听写（\(pending) 条" + (recovery.entries.contains(where: \.incomplete) ? "，含部分识别结果）" : "）")
        retryDictationItem.isHidden = !canRetryLastDictation || dictationBusy

        if viewModel.isAccessibilityTrusted != trusted { viewModel.isAccessibilityTrusted = trusted }
    }

    @objc private func openSettingsWindow() {
        voiceMonitor.refreshDevices()
        refreshStatusUI()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow.makeKeyAndOrderFront(nil)
    }

    @objc fileprivate func toggleEnabled() {
        viewModel.isDictationEnabled.toggle()
        enabledMenuItem.state = viewModel.isDictationEnabled ? .on : .off
        if !viewModel.isDictationEnabled { cancelDictation() }
        else if viewModel.voiceConnected { dictationManager.preflight() }
        viewModel.lastSignalSummary = ""
        refreshStatusUI()
    }

    private func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc fileprivate func requestAccessibility() {
        _ = SystemEventPoster.isAccessibilityTrusted(prompt: true)
        openPrivacyPane("Privacy_Accessibility")
        refreshStatusUI()
    }

    @objc fileprivate func requestInputMonitoring() {
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        openPrivacyPane("Privacy_ListenEvent")
    }

    @objc private func openLogFile() { NSWorkspace.shared.open(AppPaths.logURL) }
    @objc private func quitApp() { NSApp.terminate(nil) }

    @objc private func toggleLaunchAtLogin() {
        let agentURL = AppPaths.launchAgentURL
        do {
            if try AppPaths.hasLoginItem(at: agentURL) {
                try FileManager.default.removeItem(at: agentURL)
                launchAtLoginMenuItem.state = .off
                InkfallLogger.shared.log("已关闭开机自动启动")
            } else {
                try AppPaths.updateLoginItem(at: agentURL, executable: AppPaths.loginExecutable())
                launchAtLoginMenuItem.state = .on
                InkfallLogger.shared.log("已开启开机自动启动")
            }
        } catch {
            launchAtLoginMenuItem.state = (try? AppPaths.hasLoginItem(at: agentURL)) == true ? .on : .off
            persistenceFailed(error)
        }
    }
}

// MARK: - Entry Point

let terminationSources = [SIGINT, SIGTERM].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { NSApp.terminate(nil) }
    source.activate()
    return source
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
withExtendedLifetime(terminationSources) { app.run() }

/* 旧版遥控功能已移除，原注释集中保留，避免与当前听写逻辑混淆。
// MARK: - Keymap Configuration & Presets
// "key" | "media" | "mode_toggle" | "none"
// 若 0x0189 仍为旧默认「上一曲」，自动升级为「切换鼠标模式（飞鼠）」
// NX_KEYTYPE_SOUND_UP
// NX_KEYTYPE_SOUND_DOWN
// NX_KEYTYPE_MUTE
// NX_KEYTYPE_PLAY
// NX_KEYTYPE_NEXT
// NX_KEYTYPE_PREVIOUS
// MARK: - Mouse Mode Controller (60fps Smooth Cursor & Clicks)
// 短按立即微移 16pt，方便精确点按图标/按钮
// 任何时候按下绑定为「切换鼠标模式」的按键
// 鼠标模式下接管方向键、OK、返回键
// 60fps 平滑移指针由 MouseModeController 自行驱动
// MARK: - Mode Switch HUD Overlay
*/
