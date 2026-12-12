import AppKit
import ApplicationServices
import Carbon

enum DictationPasteboard {
    // A pasteboard item can lose its lazy representations as soon as another owner takes over.
    @discardableResult static func copy(_ text: String, to board: NSPasteboard) -> Bool {
        if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny { return false }
        board.prepareForNewContents(with: .currentHostOnly)
        return board.setString(text, forType: .string)
    }
}

private extension AXUIElement {
    func attr(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(self, name as CFString, &value) == .success ? value : nil
    }
    func string(_ name: String) -> String? { attr(name) as? String }
    func bool(_ name: String) -> Bool? { attr(name) as? Bool }
    func element(_ name: String) -> AXUIElement? {
        guard let value = attr(name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    func param(_ name: String, _ parameter: CFTypeRef) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(self, name as CFString, parameter, &value) == .success ? value : nil
    }

    var advertisesEditableAncestor: Bool? {
        var names: CFArray?
        guard AXUIElementCopyAttributeNames(self, &names) == .success else { return nil }
        return (names as? [String])?.contains(kAXEditableAncestorAttribute)
    }
}

struct DictationRecovery {
    static let lifetime: Duration = .seconds(600)
    enum Reason: String {
        case unconfirmed = "未确认写入", dispatched = "请核对输入框", chooseCaret = "请确认光标", incomplete = "听写中断", preview = "含未定稿预览"
        case remaining = "写入中断"
    }
    struct Entry {
        let turn: Int, text: String, incomplete: Bool, expires: ContinuousClock.Instant
    }
    private(set) var entries: [Entry] = []

    mutating func expire(at now: ContinuousClock.Instant = .now) { entries.removeAll { $0.expires <= now } }
    mutating func remove(turn: Int) { entries.removeAll { $0.turn == turn } }

    mutating func save(_ text: String, turn: Int, incomplete: Bool = false, at now: ContinuousClock.Instant = .now) {
        expire(at: now)
        remove(turn: turn)
        let index = entries.firstIndex { $0.turn > turn } ?? entries.endIndex
        entries.insert(Entry(turn: turn, text: text, incomplete: incomplete, expires: now + Self.lifetime), at: index)
        // 单篇长稿须完整取回，小段也不能无限挤占内存。
        while entries.count > 1 && (entries.count > 8 || entries.reduce(0, { $0 + $1.text.utf8.count }) > 256 * 1024) {
            entries.removeFirst()
        }
    }
}

struct DictationTarget {
    private static let valueReadLimit = 16_384
    let pid: pid_t
    private let window: AXUIElement?
    private let responder: AXUIElement?
    private let editor: AXUIElement?
    private let document: String?
    private let title: String?
    private let frontmostPID: () -> pid_t?
    let activity: () -> UInt64

    @discardableResult static func prepareApplication(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        // Chromium 可能在辅助功能客户端首次请求时才创建编辑器节点。
        // 只查询焦点不会启动网页辅助功能树，读取应用角色才会。
        _ = app.attr(kAXRoleAttribute)
        return app
    }

    // 定位浮层只需要屏幕坐标，不读取输入内容，也不改变选区。
    static func overlayAvoidanceBounds(in app: AXUIElement) -> CGRect? {
        guard !IsSecureEventInputEnabled(),
              let focus = app.element(kAXFocusedUIElementAttribute), allowsPaste(in: focus),
              let field = editableField(focus), allowsPaste(in: field) else { return nil }
        if let range = field.attr(kAXSelectedTextRangeAttribute),
           let value = field.param(kAXBoundsForRangeParameterizedAttribute, range),
           CFGetTypeID(value) == AXValueGetTypeID() {
            var rect = CGRect.zero
            if AXValueGetValue(value as! AXValue, .cgRect, &rect), rect.height > 0, rect.height <= 120 {
                return rect
            }
        }
        var point = CGPoint.zero, size = CGSize.zero
        guard let position = field.attr(kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let dimensions = field.attr(kAXSizeAttribute), CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &point), AXValueGetValue(dimensions as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0, size.height <= 120 else { return nil }
        return CGRect(origin: point, size: size)
    }

    static func capture(activity: @escaping () -> UInt64 = { DictationTarget.interaction }, frontmostPID: @escaping () -> pid_t?) -> Self? {
        guard !IsSecureEventInputEnabled(), let pid = frontmostPID(), pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let app = prepareApplication(pid)
        let focus = app.element(kAXFocusedUIElementAttribute)
        guard allowsPaste(in: focus) else { return nil }
        let window = app.element(kAXFocusedWindowAttribute)
        var editor = editableField(focus)
        if editor == nil, let window, isContainer(focus), let marked = focusedDescendant(in: focus ?? window) {
            guard allowsPaste(in: marked), let field = editableField(marked) else { return nil }
            editor = field
        }
        return Self(pid: pid, window: window, responder: focus, editor: editor, document: documentID(of: window),
                    title: window?.string(kAXTitleAttribute), frontmostPID: frontmostPID, activity: activity)
    }

    private static func isContainer(_ element: AXUIElement?) -> Bool {
        guard let element else { return true }
        return [kAXWindowRole, kAXGroupRole, kAXScrollAreaRole, kAXSplitGroupRole, "AXWebArea"].contains(element.string(kAXRoleAttribute))
    }

    // 应用有时只报告窗口，实际编辑器仍标有键盘焦点。只读焦点标记，不按占位文字或位置猜测。
    static func focusedDescendant(in root: AXUIElement) -> AXUIElement? {
        let deadline = ContinuousClock.now + .milliseconds(60)
        var stack = [root], seen = Set<AXUIElement>()
        var match: AXUIElement?
        while let node = stack.popLast() {
            guard seen.insert(node).inserted else { continue }
            guard seen.count <= 256, .now < deadline else { return nil }
            if !CFEqual(node, root), node.bool(kAXFocusedAttribute) == true {
                guard match == nil else { return nil }
                match = node
                continue
            }
            // 找到焦点后只核对剩余同级节点，避免遍历对话历史。
            if match != nil { continue }
            var children: CFArray?
            if AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, 257, &children) == .success,
               let nodes = children as? [AXUIElement] {
                guard nodes.count + stack.count <= 256 else { continue }
                stack += nodes
            }
        }
        return match
    }

    private func currentApp() -> AXUIElement? {
        guard !IsSecureEventInputEnabled(), frontmostPID() == pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard Self.same(window, app.element(kAXFocusedWindowAttribute)), Self.documentID(of: window) == document else { return nil }
        return app
    }

    private static func documentID(of window: AXUIElement?) -> String? {
        guard let value = window?.attr(kAXDocumentAttribute) else { return nil }
        return (value as? URL)?.absoluteString ?? value as? String
    }

    private var currentTitle: String? { window?.string(kAXTitleAttribute) }

    private static func same(_ lhs: AXUIElement?, _ rhs: AXUIElement?) -> Bool {
        if let lhs, let rhs { return CFEqual(lhs, rhs) }
        return lhs == nil && rhs == nil
    }

    var acceptsKeyboardInput: Bool {
        if editor != nil { return focusedField() != nil }
        guard let app = currentApp() else { return false }
        let current = app.element(kAXFocusedUIElementAttribute)
        return Self.same(responder, current) && Self.allowsPaste(in: current)
    }

    var allowsExplicitTyping: Bool {
        guard acceptsKeyboardInput else { return false }
        if editor != nil { return true }
        guard let responder else { return window != nil }
        return [kAXWindowRole, kAXGroupRole, "AXWebArea"].contains(responder.string(kAXRoleAttribute) ?? "")
    }

    struct Destination {
        let target: DictationTarget
        fileprivate let field: AXUIElement?
        fileprivate let selection: Position?
        fileprivate let context: Context?
        fileprivate let interaction: UInt64
        fileprivate let capturedAt: ContinuousClock.Instant

        static func capture(activity: @escaping () -> UInt64 = { DictationTarget.interaction },
                            frontmostPID: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }) -> Self? {
            let interaction = activity()
            guard let target = DictationTarget.capture(activity: activity, frontmostPID: frontmostPID), target.responder != nil || target.window != nil else { return nil }
            let field = target.focusedField()
            let selection = field.flatMap { DictationTarget.position(in: $0, checkPlaceholder: true) }
            return Self(target: target, field: field, selection: selection,
                        context: field.flatMap { f in selection.map { Context(f, $0) } },
                        interaction: interaction, capturedAt: .now)
        }

        @MainActor func resolvingFocus(while isCurrent: () -> Bool) async -> Self {
            // 松键时只有窗口的情况下，等渲染进程公布焦点。已取得的编辑器和光标不能被替换。
            guard target.editor == nil, target.window != nil, DictationTarget.isContainer(target.responder) else { return self }
            let deadline = ContinuousClock.now + .milliseconds(450)
            repeat {
                guard isCurrent(), !Task.isCancelled, interaction == target.activity(), target.frontmostPID() == target.pid,
                      let next = Self.capture(activity: target.activity, frontmostPID: target.frontmostPID),
                      next.interaction == interaction, next.target.pid == target.pid, DictationTarget.same(next.target.window, target.window),
                      next.target.document == target.document, next.target.title == target.title else { break }
                if next.field != nil { return next }
                guard next.target.editor == nil, DictationTarget.isContainer(next.target.responder) else { break }
                try? await Task.sleep(for: .milliseconds(30))
            } while .now < deadline
            return self
        }

        var canTypeWithoutReadback: Bool {
            guard interaction == target.activity(), target.currentTitle == target.title, target.allowsExplicitTyping else { return false }
            guard let selection, let field, let context else { return true }
            return (!context.isReadable(at: selection) || !DictationTarget.supportsRangeReadback(field, count: selection.count)) && target.hasFocus(field)
                && DictationTarget.position(in: field, checkPlaceholder: selection.emptyParagraph) == selection && Context(field, selection) == context
        }

        func isCurrent(after preceding: Insertion?) -> Bool {
            guard interaction == target.activity(), let field, let selection, let context, target.hasFocus(field),
                  let now = DictationTarget.position(in: field, checkPlaceholder: selection.emptyParagraph) else { return false }
            if now == selection, target.currentTitle == target.title {
                return (now.emptyParagraph || context.isReadable(at: now)) && Context(field, now) == context
            }
            // 排队期间，前一句经核实的写入也会移动光标。
            guard let preceding, preceding.confirmedAt >= capturedAt else { return false }
            return preceding.ends(in: field, at: now)
        }
    }

    // Only activity counters are retained; keyboard contents never leave the target.
    static var interaction: UInt64 {
        [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown].reduce(0) {
            $0 &+ UInt64(CGEventSource.counterForEventType(.hidSystemState, eventType: $1))
        }
    }

    struct Context: Equatable {
        let left: String?, right: String?, selected: String?

        init(_ field: AXUIElement, _ position: Position) {
            let start = position.location, end = start + position.length
            let leftSize = min(24, start), rightSize = min(24, position.count.map { max(0, $0 - end) } ?? 24)
            func sample(_ location: Int, _ length: Int) -> String? {
                length > 0 ? DictationTarget.text(in: field, range: CFRange(location: location, length: length), count: position.count) : ""
            }
            left = sample(start - leftSize, leftSize)
            var length = rightSize, next = sample(end, length)
            if next == nil, DictationTarget.supportsRangeReadback(field, count: position.count) {
                while next == nil && length > 1 { length /= 2; next = sample(end, length) }
                if next == nil, (position.count ?? end) <= DictationTarget.valueReadLimit,
                   let value = field.string(kAXValueAttribute), value.utf16.count == (position.count ?? end),
                   let prefix = sample(0, end), prefix == value.replacingOccurrences(of: "\n", with: "") { next = "" }
            }
            right = next
            selected = position.length <= DictationTarget.valueReadLimit ? sample(start, position.length) : nil
        }

        func isReadable(at position: Position) -> Bool {
            left != nil && selected != nil && (right != nil || position.count == nil && position.location + position.length > 0)
        }

        func changed(from earlier: Context) -> Bool {
            [(left, earlier.left), (right, earlier.right), (selected, earlier.selected)].contains { a, b in
                if let a, let b { return a != b }
                return false
            }
        }
    }

    static func supportsRangeReadback(_ field: AXUIElement, count: Int?) -> Bool {
        var attributes: CFArray?
        if AXUIElementCopyParameterizedAttributeNames(field, &attributes) == .success, let names = attributes as? [String],
           names.contains(kAXStringForRangeParameterizedAttribute) || names.contains(kAXAttributedStringForRangeParameterizedAttribute) { return true }
        return boundedValue(in: field, count: count) != nil
    }

    private static func editableField(_ current: AXUIElement?) -> AXUIElement? {
        guard let current else { return nil }
        if current.bool(kAXIsEditableAttribute) == true || [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(current.string(kAXRoleAttribute)) {
            return current
        }
        // 旧版曾尝试替用户选中输入框：
        // Codex 有时把焦点留在页面本身。只接管当前页面唯一可见且明确为空的编辑器。
        // 现在只核对当前响应者及其可编辑祖先，由系统决定粘贴位置。
        guard let parent = current.element(kAXEditableAncestorAttribute), Self.allowsPaste(in: parent) else { return nil }
        return parent
    }

    func focusedField() -> AXUIElement? {
        guard let editor, let app = currentApp() else { return nil }
        let current = app.element(kAXFocusedUIElementAttribute)
        guard Self.allowsPaste(in: current) else { return nil }
        if let direct = Self.editableField(current) { return CFEqual(editor, direct) ? editor : nil }
        guard let window, Self.isContainer(current), Self.same(responder, current) || current == nil || Self.same(window, current),
              editor.bool(kAXFocusedAttribute) == true, Self.same(window, editor.element(kAXWindowAttribute)),
              Self.allowsPaste(in: editor) else { return nil }
        return editor
    }

    static func isWebEditor(_ field: AXUIElement) -> Bool {
        var node: AXUIElement? = field
        for _ in 0..<32 {
            guard let current = node else { return false }
            let role = current.string(kAXRoleAttribute)
            if role == "AXWebArea" { return true }
            if role == kAXWindowRole || role == kAXApplicationRole { return false }
            node = current.element(kAXParentAttribute)
        }
        return false
    }

    static func canReplaceSelection(in field: AXUIElement) -> Bool {
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &writable) == .success && writable.boolValue
    }

    static func replaceSelection(in field: AXUIElement, with text: String) -> AXError {
        AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString)
    }

    static func isMultiline(_ field: AXUIElement) -> Bool { field.string(kAXRoleAttribute) == kAXTextAreaRole }
    func hasFocus(_ field: AXUIElement) -> Bool { focusedField().map { CFEqual(field, $0) } == true }

    private static func allowsPaste(in focus: AXUIElement?) -> Bool {
        guard let focus else { return true }
        guard focus.string(kAXSubroleAttribute) != kAXSecureTextFieldSubrole, focus.bool(kAXEnabledAttribute) != false else { return false }
        let role = focus.string(kAXRoleAttribute)
        if [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role), focus.bool(kAXIsEditableAttribute) == false { return false }
        return ![kAXButtonRole, kAXCheckBoxRole, kAXMenuRole, kAXMenuItemRole, kAXMenuBarRole, kAXRadioButtonRole, kAXTableRole, kAXOutlineRole, kAXListRole].contains(role)
    }

    struct Position: Equatable {
        let location: Int, length: Int, count: Int?
        var emptyParagraph = false
    }

    struct Confirmation {
        private(set) var firstMatch: ContinuousClock.Instant?

        mutating func observe(_ matches: Bool, at now: ContinuousClock.Instant) -> Bool {
            guard matches else { firstMatch = nil; return false }
            guard let firstMatch else { firstMatch = now; return false }
            return now - firstMatch >= .milliseconds(220)
        }
    }

    struct Insertion {
        let target: DictationTarget, original: String, location: Int, length: Int
        let after: Position, context: Context, windowTitle: String?
        let confirmedAt = ContinuousClock.now
        private var range: CFRange { CFRange(location: location, length: length) }

        private func hasOriginal(in field: AXUIElement) -> Bool {
            DictationTarget.matches(original, in: field, range: range, count: after.count)
        }

        private func select(_ range: CFRange, in field: AXUIElement) -> Bool {
            var span = range
            guard let value = AXValueCreate(.cfRange, &span) else { return false }
            return AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value) == .success
        }

        var canReplace: Bool {
            guard let field = target.focusedField() else { return false }
            return ends(in: field, at: DictationTarget.position(in: field))
        }

        func ends(in field: AXUIElement?, at position: Position?) -> Bool {
            guard target.currentTitle == windowTitle, let field, position == after, target.hasFocus(field) else { return false }
            return Context(field, after) == context && hasOriginal(in: field)
        }

        func restoreCaretIfSelected(in field: AXUIElement) {
            guard target.hasFocus(field), let selection = DictationTarget.position(in: field), selection.count == after.count,
                  selection.location == location, selection.length == range.length, hasOriginal(in: field) else { return }
            _ = select(CFRange(location: after.location, length: after.length), in: field)
        }

        @MainActor func selectOriginal(in field: AXUIElement, while isCurrent: () -> Bool) async -> Bool {
            let span = range
            guard isCurrent(), !Task.isCancelled, target.hasFocus(field), canReplace, select(span, in: field) else { return false }
            // 浏览器在渲染进程应用选区后才更新辅助功能树，此前仍可能读到原光标。
            let deadline = ContinuousClock.now + .milliseconds(400)
            repeat {
                guard isCurrent(), !Task.isCancelled, target.hasFocus(field), let selection = DictationTarget.position(in: field) else { break }
                if selection.location == span.location, selection.length == span.length, hasOriginal(in: field) { return true }
                guard selection == after else { break }
                try? await Task.sleep(for: .milliseconds(15))
            } while ContinuousClock.now < deadline
            restoreCaretIfSelected(in: field)
            return false
        }
    }

    func insertion(of text: String, afterPrefixOfLength prefixLength: Int = 0, from before: Position, in field: AXUIElement) -> Insertion? {
        guard let after = Self.position(in: field), after.length == 0 else { return nil }
        let length = prefixLength + text.utf16.count
        let start = (before.emptyParagraph || before.count == before.length) && after.count == length ? 0 : before.location
        let span = after.location - start - prefixLength, units = text.utf16.count
        guard span == units || (text.contains("\n") && span == units - text.utf16.filter({ $0 == 10 }).count) else { return nil }
        // 段间逗号属于两段的边界，重识别替换只选中本次说出的文字。
        let insertion = Insertion(target: self, original: text, location: start + prefixLength, length: span, after: after, context: Context(field, after), windowTitle: currentTitle)
        return insertion.canReplace ? insertion : nil
    }

    private static func showsPlaceholder(_ field: AXUIElement, at position: Position) -> Bool {
        // 网页占位提示也会被计入字符数。只有编辑器明确标记为空时才能整段写入。
        guard position.length == 0, let count = position.count, count > 0 else { return false }
        func fillsField(_ hint: String) -> Bool {
            let units = hint.utf16.count
            guard units > 0, units == count || units == count - 1,
                  let value = field.string(kAXValueAttribute) else { return false }
            return units == count ? value == hint : value == hint + "\n"
        }
        if let hint = field.string(kAXPlaceholderValueAttribute), fillsField(hint) { return true }
        guard count <= valueReadLimit, position.location == 0 || position.location >= count - 1,
              field.advertisesEditableAncestor == true else { return false }

        // CSS 提示语在 macOS 上是静态装饰文字，普通草稿的文本节点则声明自己属于可编辑区域。
        var node = field
        for _ in 0..<6 {
            var values: CFArray?
            guard AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, 2, &values) == .success,
                  let children = values as? [AXUIElement], children.count == 1 else { return false }
            node = children[0]
            switch node.string(kAXRoleAttribute) {
            case kAXGroupRole: continue
            case kAXStaticTextRole:
                guard node.advertisesEditableAncestor == false, let hint = node.string(kAXValueAttribute) else { return false }
                return fillsField(hint) && isWebEditor(field)
            default: return false
            }
        }
        return false
    }

    static func position(in field: AXUIElement, checkPlaceholder: Bool = false) -> Position? {
        var selection = field.attr(kAXSelectedTextRangeAttribute)
        if selection == nil, let ranges = field.attr(kAXSelectedTextRangesAttribute) as? [AXValue], ranges.count == 1 { selection = ranges[0] }
        var range = CFRange()
        let size = field.attr(kAXNumberOfCharactersAttribute) as? Int
        guard let value = selection, CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range), range.location != NSNotFound else {
            // 空编辑器只有一个插入点，部分控件在首字输入后才提供选区。
            if size == nil || size == 0, field.string(kAXValueAttribute) == "" {
                return Position(location: 0, length: 0, count: 0)
            }
            let blank = Position(location: 0, length: 0, count: size, emptyParagraph: true)
            return showsPlaceholder(field, at: blank) ? blank : nil
        }
        guard range.location >= 0, range.length >= 0, range.length < Int.max - range.location else { return nil }
        let count = size.flatMap { $0 >= range.location + range.length && $0 != NSNotFound ? $0 : nil }
        if count == nil, range.location == 0, range.length == 0, field.string(kAXValueAttribute) == "" {
            return Position(location: 0, length: 0, count: 0)
        }
        var position = Position(location: range.location, length: range.length, count: count)
        if checkPlaceholder {
            // Chromium 的范围有时忽略占位符，此时字段中最多只有这一个字符。
            position.emptyParagraph = (position.count == 1 && range.length == 0 && field.string(kAXValueAttribute) == "\n"
                                        && (range.location == 1 || isWebEditor(field)))
                || showsPlaceholder(field, at: position)
        }
        return position
    }

    private static func boundedValue(in field: AXUIElement, count: Int?) -> NSString? {
        guard let count, (0...valueReadLimit).contains(count), let value = field.attr(kAXValueAttribute) as? NSString,
              value.length == count else { return nil }
        return value
    }

    static func canReadContent(in field: AXUIElement) -> Bool {
        guard let caret = position(in: field) else { return false }
        if boundedValue(in: field, count: caret.count) != nil { return true }
        guard caret.count != 0 else { return false }
        return text(in: field, range: CFRange(location: max(0, caret.location - 1), length: 1))?.isEmpty == false
    }

    static func valueReadback(for text: String, in field: AXUIElement, from before: Position) -> (() -> Bool)? {
        let units = text.utf16.count
        guard units <= valueReadLimit, let value = boundedValue(in: field, count: before.count) else { return nil }
        let range = before.emptyParagraph ? NSRange(location: 0, length: value.length) : NSRange(location: before.location, length: before.length)
        guard range.location >= 0, range.location <= value.length, range.length >= 0, range.length <= value.length - range.location,
              value.length - range.length <= valueReadLimit - units else { return nil }
        let expected = value.replacingCharacters(in: range, with: text)
        guard !value.isEqual(to: expected) else { return nil }
        // 光标可能滞后；只有原稿在原选区发生了预期的完整替换，整段读回才能作证。
        return { matchesValue(expected, in: field, checkPlaceholder: before.emptyParagraph) }
    }

    static func matchesValue(_ expected: String, in field: AXUIElement, checkPlaceholder: Bool) -> Bool {
        let count = expected.utf16.count
        guard boundedValue(in: field, count: count)?.isEqual(to: expected) == true else { return false }
        return !checkPlaceholder || !showsPlaceholder(field, at: Position(location: 0, length: 0, count: count))
    }

    static func text(in field: AXUIElement, range: CFRange, count: Int? = nil) -> String? {
        var span = range
        guard let value = AXValueCreate(.cfRange, &span) else { return nil }
        if let plain = field.param(kAXStringForRangeParameterizedAttribute, value) as? String { return plain }
        if let rich = field.param(kAXAttributedStringForRangeParameterizedAttribute, value) as? NSAttributedString { return rich.string }
        // 部分输入框只公开整段内容。仅从长度可核实的短文本中取原光标范围。
        guard let count, range.location >= 0, range.location <= count, range.length >= 0, range.length <= count - range.location,
              let contents = boundedValue(in: field, count: count) else { return nil }
        return contents.substring(with: NSRange(location: range.location, length: range.length))
    }

    private static func matches(_ expected: String, in field: AXUIElement, range: CFRange, count: Int?) -> Bool {
        guard let raw = text(in: field, range: range, count: count) else { return false }
        if raw == expected { return true }
        guard expected.contains("\n"), raw == expected.replacingOccurrences(of: "\n", with: ""),
              let count, count <= valueReadLimit, range.location <= count,
              let value = field.string(kAXValueAttribute), value.utf16.count == count,
              let prefix = range.location == 0 ? "" : text(in: field, range: CFRange(location: 0, length: range.location)) else { return false }
        // Chromium 的富文本范围忽略块间换行；同时核对原位置的前缀与含换行的实际值。
        var rest = value.utf16[...]
        for unit in prefix.utf16 where unit != 10 {
            while rest.first == 10 { rest = rest.dropFirst() }
            guard rest.first == unit else { return false }
            rest = rest.dropFirst()
        }
        let leading = expected.utf16.prefix { $0 == 10 }.count, available = rest.prefix { $0 == 10 }.count
        return available >= leading && rest.dropFirst(available).starts(with: expected.utf16.dropFirst(leading))
    }

    static func containsInsertedText(_ text: String, in field: AXUIElement, from before: Position, changedDuringInput: Bool, replacedLength: Int? = nil) -> Bool {
        guard let after = position(in: field) else { return false }
        if before.emptyParagraph, showsPlaceholder(field, at: after) { return false }
        let exact = confirms(text, before: before, after: after, changedDuringInput: changedDuringInput, replacedLength: replacedLength) { range in
            let raw = Self.text(in: field, range: range, count: after.count)
            guard raw != text, text.contains("\n") else { return raw }
            let compactLength = text.utf16.count - text.utf16.filter { $0 == 10 }.count
            if matches(text, in: field, range: CFRange(location: range.location, length: compactLength), count: after.count) { return text }
            // Chromium 可能从范围文本中省略段落分隔符；逐行核对可以保留输入框里已有的草稿。
            var offset = range.location
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                if index > 0 {
                    let separator = Self.text(in: field, range: CFRange(location: offset, length: 1))
                    if separator != "\n" {
                        guard separator == "",
                              let a = field.param(kAXLineForIndexParameterizedAttribute, NSNumber(value: offset)) as? Int,
                              let b = field.param(kAXLineForIndexParameterizedAttribute, NSNumber(value: offset + 1)) as? Int,
                              b == a + 1 else { return raw }
                    }
                    offset += 1
                }
                if !line.isEmpty, Self.text(in: field, range: CFRange(location: offset, length: line.utf16.count)) != line { return raw }
                offset += line.utf16.count
            }
            return text
        }
        if exact { return true }
        return text.contains(where: \.isNewline) && after != before && after.count == text.utf16.count
            && (before.emptyParagraph || before.count == before.length) && field.string(kAXValueAttribute) == text
    }

    static func confirms(_ text: String, before: Position, after: Position, changedDuringInput: Bool = false, replacedLength: Int? = nil, read: (CFRange) -> String?) -> Bool {
        guard after != before || before.emptyParagraph || changedDuringInput else { return false }
        let length = text.utf16.count
        guard before.location >= 0, before.location <= Int.max - length else { return false }
        // 空的网页段落可能有一个占位换行，第一次输入会把它替换掉。
        // Codex 也会把整段占位提示计入字符数。此时输入后整个字段应当恰好等于听写原文。
        if after.count == length, before.emptyParagraph || before.count == before.length {
            return read(CFRange(location: 0, length: length)) == text
        }
        if let count = before.count, let newCount = after.count {
            let removed = replacedLength ?? before.length
            guard removed >= 0, count >= removed, count - removed <= Int.max - length, newCount == count - removed + length else { return false }
        } else if !changedDuringInput { return false }
        if let count = after.count, before.location + length > count { return false }
        return read(CFRange(location: before.location, length: length)) == text
    }
}
