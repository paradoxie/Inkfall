import AppKit

final class FixtureTextView: NSTextView {
    var rangeReadable = true
    var valueReadable = true
    var staleCaret = false
    var writableSelection = true
    var reportsFocus = false
    var hidesSelection = false
    var hidesCount = false

    override func isAccessibilityFocused() -> Bool { reportsFocus }

    @available(macOS, deprecated: 10.10)
    override func accessibilityIsAttributeSettable(_ attribute: NSAccessibility.Attribute) -> Bool {
        if !writableSelection, attribute == .selectedText { return false }
        return super.accessibilityIsAttributeSettable(attribute)
    }

    override func accessibilityValue() -> String? {
        valueReadable ? super.accessibilityValue() : nil
    }

    override func accessibilityNumberOfCharacters() -> Int {
        if hidesCount { return -1 }
        return staleCaret ? 0 : super.accessibilityNumberOfCharacters()
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        if hidesSelection { return NSRange(location: NSNotFound, length: 0) }
        return staleCaret ? NSRange(location: 0, length: 0) : super.accessibilitySelectedTextRange()
    }

    override func accessibilitySelectedTextRanges() -> [NSValue]? {
        hidesSelection ? nil : super.accessibilitySelectedTextRanges()
    }

    override func accessibilityString(for range: NSRange) -> String? {
        rangeReadable ? super.accessibilityString(for: range) : nil
    }

    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        rangeReadable ? super.accessibilityAttributedString(for: range) : nil
    }
}

final class DictationEditor: NSApplication {
    lazy var field = FixtureTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 140))
    lazy var window = NSWindow(contentRect: NSRect(x: -90_000, y: 0, width: 300, height: 140),
                          styleMask: [.titled], backing: .buffered, defer: false)
    lazy var board = NSPasteboard(name: .init(CommandLine.arguments[2]))

    let table = NSTableView()
    lazy var secondWindow = NSWindow(contentRect: window.frame, styleMask: [.titled], backing: .buffered, defer: false)
    let other = FixtureTextView(frame: NSRect(x: 0, y: 145, width: 300, height: 30))
    var focusMode = "field"
    override func accessibilityApplicationFocusedUIElement() -> Any? {
        if focusMode == "table" { return table }
        if ["opaque", "marked", "conflict", "moved"].contains(focusMode) { return window }
        if focusMode == "indirect" { return nil }
        return field
    }
    override func accessibilityFocusedWindow() -> Any? { focusMode == "otherWindow" ? secondWindow : window }
    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown else { super.sendEvent(event); return }
        if focusMode.hasPrefix("dropLast"), event.characters == "后" { return }
        if event.keyCode == 9, event.modifierFlags.contains(.command) {
            if let text = board.string(forType: .string) { field.insertText(text, replacementRange: field.selectedRange()) }
        } else { field.keyDown(with: event) }
    }
}

let editor = DictationEditor.shared as! DictationEditor
editor.setActivationPolicy(.accessory)
editor.field.isRichText = false
editor.field.string = "前旧稿后"
editor.window.contentView?.addSubview(editor.field)
editor.window.makeFirstResponder(editor.field)
editor.field.setSelectedRange(NSRange(location: 1, length: 2))
editor.window.contentView?.addSubview(editor.table)
editor.window.contentView?.addSubview(editor.other)
let directory = URL(fileURLWithPath: CommandLine.arguments[1]).deletingLastPathComponent()
let command = directory.appendingPathComponent("command")
let done = directory.appendingPathComponent("done")
_ = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
    guard let mode = try? String(contentsOf: command, encoding: .utf8) else { return }
    try? FileManager.default.removeItem(at: command)
    editor.focusMode = mode
    editor.field.reportsFocus = ["marked", "indirect", "conflict"].contains(mode)
    editor.other.reportsFocus = ["conflict", "moved"].contains(mode)
    editor.field.hidesSelection = mode == "noSelection" || mode == "draftWithoutCaret"
    editor.field.hidesCount = ["dropLastUnknown", "unknownAtEnd"].contains(mode)
    editor.field.writableSelection = !["typed", "marked", "indirect", "noSelection", "unknownAtEnd"].contains(mode) && !mode.hasPrefix("dropLast")
    editor.field.staleCaret = mode == "staleCaret"
    editor.field.valueReadable = mode != "unreadable"
    editor.field.rangeReadable = !["valueOnly", "valueOnlySelection", "staleCaret", "unreadable"].contains(mode)
    if mode == "valueOnlySelection" {
        editor.field.string = "同句🎙️旧稿同句"
        editor.field.setSelectedRange((editor.field.string as NSString).range(of: "旧稿"))
    } else if !editor.field.rangeReadable || ["marked", "indirect", "noSelection"].contains(mode) {
        editor.field.string = ""
        editor.field.setSelectedRange(NSRange(location: 0, length: 0))
    }
    if mode == "unknownAtEnd" {
        editor.field.string = "前"
        editor.field.setSelectedRange(NSRange(location: 1, length: 0))
    } else if mode.hasPrefix("longSelection") {
        editor.field.string = "前" + String(repeating: "选", count: 24) + (mode == "longSelectionA" ? "旧稿" : "新稿") + "后"
        editor.field.setSelectedRange(NSRange(location: 1, length: 26))
    } else if mode.hasPrefix("dropLast") || mode == "draftWithoutCaret" {
        editor.field.string = "前旧稿后"
        editor.field.setSelectedRange(NSRange(location: 1, length: 2))
    } else if mode == "甲" || mode == "乙" {
        editor.field.string = "前" + mode + "稿后"
        editor.field.setSelectedRange(NSRange(location: 1, length: 2))
    }
    try? Data().write(to: done, options: .atomic)
}
DispatchQueue.main.async {
    try! Data().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
}
editor.run()
