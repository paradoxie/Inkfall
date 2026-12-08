import AppKit

final class FixtureTextView: NSTextView {
    var rangeReadable = true
    var valueReadable = true
    var staleCaret = false
    var writableSelection = true

    @available(macOS, deprecated: 10.10)
    override func accessibilityIsAttributeSettable(_ attribute: NSAccessibility.Attribute) -> Bool {
        if !writableSelection, attribute == .selectedText { return false }
        return super.accessibilityIsAttributeSettable(attribute)
    }

    override func accessibilityValue() -> String? {
        valueReadable ? super.accessibilityValue() : nil
    }

    override func accessibilityNumberOfCharacters() -> Int {
        staleCaret ? 0 : super.accessibilityNumberOfCharacters()
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        staleCaret ? NSRange(location: 0, length: 0) : super.accessibilitySelectedTextRange()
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
    var focusMode = "field"
    override func accessibilityApplicationFocusedUIElement() -> Any? {
        if focusMode == "table" { return table }
        if focusMode == "opaque" { return window }
        return field
    }
    override func accessibilityFocusedWindow() -> Any? { window }
    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown else { super.sendEvent(event); return }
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
let directory = URL(fileURLWithPath: CommandLine.arguments[1]).deletingLastPathComponent()
let command = directory.appendingPathComponent("command")
let done = directory.appendingPathComponent("done")
_ = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
    guard let mode = try? String(contentsOf: command, encoding: .utf8) else { return }
    try? FileManager.default.removeItem(at: command)
    editor.focusMode = mode
    editor.field.writableSelection = mode != "typed"
    editor.field.staleCaret = mode == "staleCaret"
    editor.field.valueReadable = mode != "unreadable"
    editor.field.rangeReadable = !["valueOnly", "valueOnlySelection", "staleCaret", "unreadable"].contains(mode)
    if mode == "valueOnlySelection" {
        editor.field.string = "同句🎙️旧稿同句"
        editor.field.setSelectedRange((editor.field.string as NSString).range(of: "旧稿"))
    } else if !editor.field.rangeReadable {
        editor.field.string = ""
        editor.field.setSelectedRange(NSRange(location: 0, length: 0))
    }
    if mode == "甲" || mode == "乙" {
        editor.field.string = "前" + mode + "稿后"
        editor.field.setSelectedRange(NSRange(location: 1, length: 2))
    }
    try? Data().write(to: done, options: .atomic)
}
DispatchQueue.main.async {
    try! Data().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
}
editor.run()
