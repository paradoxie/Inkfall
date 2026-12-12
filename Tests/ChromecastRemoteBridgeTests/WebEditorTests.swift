import AppKit
import Carbon
import XCTest
@testable import ChromecastRemoteBridge

final class WebEditorTests: XCTestCase {
    @MainActor func testGeneratedPlaceholderAndRealDraftInABackgroundBrowser() async throws {
        let chrome = URL(fileURLWithPath: "/Applications/Google Chrome.app")
        try XCTSkipUnless(Bundle(url: chrome)?.executableURL != nil && AXIsProcessTrusted(), "需要 Chrome 和本机辅助功能权限")
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let page = root.appendingPathComponent("editor.html")
        try """
        <!doctype html><meta charset="utf-8">
        <style>.hint::before { content: attr(data-hint); float: left; height: 0; pointer-events: none }</style>
        <div id="history" style="max-height:100px;overflow:auto"></div>
        <div id="bridge-editor" contenteditable="true" role="textbox"><p class="hint" data-hint="这是测试提示"><br></p></div>
        <script>
        document.getElementById("history").innerHTML = "<p>历史消息</p>".repeat(500);
        const field = document.getElementById("bridge-editor");
        function caret() {
            field.focus();
            getSelection().collapse(field.firstElementChild, 0);
        }
        function draft() {
            field.innerHTML = "<p>这是测试提示<br></p>";
            caret();
        }
        field.addEventListener("input", () => field.firstElementChild.classList.remove("hint"));
        caret();
        </script>
        """.write(to: page, atomically: true, encoding: .utf8)

        let child = Process()
        child.executableURL = try XCTUnwrap(Bundle(url: chrome)?.executableURL)
        child.arguments = ["--user-data-dir=" + root.path, "--no-startup-window", "--remote-debugging-port=0",
                           "--remote-debugging-address=127.0.0.1", "--no-first-run", "--no-default-browser-check",
                           "--disable-sync", "--disable-extensions", "--disable-background-networking", "--disable-component-update",
                           "--use-mock-keychain", "--password-store=basic"]
        child.standardError = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        func checkBackground() throws {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier != child.processIdentifier else {
                throw CocoaError(.userCancelled)
            }
        }
        let portFile = root.appendingPathComponent("DevToolsActivePort")
        let deadline = ContinuousClock.now + .seconds(10)
        var endpoint: [Substring] = []
        while child.isRunning, endpoint.count != 2, .now < deadline {
            endpoint = (try? String(contentsOf: portFile, encoding: .utf8))?.split(separator: "\n") ?? []
            if endpoint.count != 2 { try await Task.sleep(for: .milliseconds(30)) }
        }
        guard endpoint.count == 2, let port = UInt16(endpoint[0]), endpoint[1].hasPrefix("/devtools/browser/") else {
            return XCTFail("独立浏览器未就绪")
        }
        let session = URLSession(configuration: .ephemeral)
        let url = try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)\(endpoint[1])"))
        let socket = session.webSocketTask(with: URLRequest(url: url, timeoutInterval: 5))
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
        var sequence = 0, tabSession: String?
        @discardableResult func command(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
            try checkBackground()
            sequence += 1
            var message: [String: Any] = ["id": sequence, "method": method, "params": params]
            message["sessionId"] = tabSession
            let bytes = try JSONSerialization.data(withJSONObject: message)
            try await socket.send(.string(String(decoding: bytes, as: UTF8.self)))
            while case .string(let reply) = try await socket.receive() {
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
                if object["id"] as? Int == sequence { return try XCTUnwrap(object["result"] as? [String: Any], method) }
            }
            throw CocoaError(.fileReadUnknown)
        }
        let created = try await command("Target.createTarget", ["url": page.absoluteString, "newWindow": true, "background": true,
                                                                  "focus": false, "left": -10_000, "top": -10_000, "width": 500, "height": 260])
        let id = try XCTUnwrap(created["targetId"] as? String)
        let attached = try await command("Target.attachToTarget", ["targetId": id, "flatten": true])
        tabSession = try XCTUnwrap(attached["sessionId"] as? String)

        let app = AXUIElementCreateApplication(child.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.2)
        func attr(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success ? value : nil
        }
        func editor() -> AXUIElement? {
            var queue = [app], seen = Set<AXUIElement>()
            while let node = queue.popLast(), seen.count < 600 {
                guard seen.insert(node).inserted else { continue }
                if attr(node, "AXDOMIdentifier") as? String == "bridge-editor" { return node }
                queue += attr(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
            }
            return nil
        }
        _ = DictationTarget.Destination.capture(frontmostPID: { child.processIdentifier })
        var found: AXUIElement?
        while found == nil, child.isRunning, .now < deadline {
            try checkBackground()
            found = editor()
            if found == nil { try await Task.sleep(for: .milliseconds(40)) }
        }
        let field = try XCTUnwrap(found)
        func waitForValue(_ text: String) async throws {
            let limit = ContinuousClock.now + .seconds(3)
            repeat {
                try checkBackground()
                if attr(field, kAXValueAttribute) as? String == text { return }
                try await Task.sleep(for: .milliseconds(20))
            } while .now < limit
            XCTFail("独立输入框未显示完整预期文字")
        }
        let phrase = "测试一下语音输入"
        try await waitForValue("这是测试提示\n")
        let window = try XCTUnwrap(attr(field, kAXWindowAttribute))
        guard CFGetTypeID(window) == AXUIElementGetTypeID() else { return XCTFail("编辑器缺少所属窗口") }
        XCTAssertEqual(DictationTarget.focusedDescendant(in: window as! AXUIElement), field)
        XCTAssertNil(attr(field, kAXPlaceholderValueAttribute))
        let before = try XCTUnwrap(DictationTarget.position(in: field, checkPlaceholder: true))
        XCTAssertTrue(before.emptyParagraph)
        let readback = DictationTarget.valueReadback(for: phrase, in: field, from: before)
        XCTAssertEqual(readback?(), false)
        XCTAssertFalse(DictationTarget.containsInsertedText("这是测试提示", in: field, from: before, changedDuringInput: false))
        try await command("Input.insertText", ["text": phrase])
        try await waitForValue(phrase)
        XCTAssertTrue(DictationTarget.containsInsertedText(phrase, in: field, from: before, changedDuringInput: false))
        XCTAssertEqual(readback?(), true)
        let next = try XCTUnwrap(DictationTarget.position(in: field))
        XCTAssertEqual(next.location, phrase.utf16.count)
        let continuation = "，继续听写"
        try await command("Input.insertText", ["text": continuation])
        try await waitForValue(phrase + continuation)
        XCTAssertTrue(DictationTarget.containsInsertedText(continuation, in: field, from: next, changedDuringInput: false))
        XCTAssertTrue(DictationTarget.containsInsertedText(phrase + continuation, in: field, from: before, changedDuringInput: false))

        try await command("Runtime.evaluate", ["expression": "draft()"])
        try await waitForValue("这是测试提示\n")
        XCTAssertFalse(DictationTarget.containsInsertedText(phrase, in: field, from: before, changedDuringInput: false))
        XCTAssertEqual(readback?(), false)
        let existing = try XCTUnwrap(DictationTarget.position(in: field, checkPlaceholder: true))
        XCTAssertFalse(existing.emptyParagraph)
        let draftReadback = DictationTarget.valueReadback(for: phrase, in: field, from: existing)
        try await command("Input.insertText", ["text": phrase])
        try await waitForValue(phrase + "这是测试提示\n")
        XCTAssertTrue(DictationTarget.containsInsertedText(phrase, in: field, from: existing, changedDuringInput: false))
        try await command("Runtime.evaluate", ["expression": "field.firstElementChild.textContent = '测试一下语音输入'"])
        try await waitForValue(phrase)
        XCTAssertFalse(DictationTarget.containsInsertedText(phrase, in: field, from: existing, changedDuringInput: false))
        XCTAssertEqual(draftReadback?(), false)

        try await command("Runtime.evaluate", ["expression": "field.innerHTML = '<p><br></p>'; caret()"])
        try await waitForValue("\n")
        let emptyLine = try XCTUnwrap(DictationTarget.position(in: field, checkPlaceholder: true))
        XCTAssertTrue(emptyLine.emptyParagraph)
        try await command("Input.insertText", ["text": phrase])
        try await waitForValue(phrase)
        XCTAssertTrue(DictationTarget.containsInsertedText(phrase, in: field, from: emptyLine, changedDuringInput: false))
        XCTAssertNotEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, child.processIdentifier)
    }

    @MainActor func testMultilineCorrectionContinuationAndCaretChangeInAnIsolatedWebEditor() async throws {
        // --app 会自行激活窗口，即使 Launch Services 要求后台启动，实体键盘仍可能写入测试页。
        try XCTSkipUnless(getenv("CI").map { String(cString: $0) } == "true" || getenv("BRIDGE_CHROME_UI_TEST").map { String(cString: $0) } == "1",
                          "Chrome 需要专用图形会话；可在该会话用 BRIDGE_CHROME_UI_TEST=1 运行")
        let chrome = URL(fileURLWithPath: "/Applications/Google Chrome.app")
        let fm = FileManager.default
        try XCTSkipUnless(fm.fileExists(atPath: chrome.path) && SystemEventPoster.isAccessibilityTrusted() && !IsSecureEventInputEnabled(),
                          "需要 Chrome 和本机辅助功能权限")
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let page = root.appendingPathComponent("editor.html")
        try """
        <!doctype html><meta charset="utf-8"><title>编辑器</title>
        <div id="editor" role="textbox" contenteditable="true">前旧稿后</div>
        <script>
        const field = document.getElementById("editor");
        let ready = false;
        function selectRange(start, end) {
            const range = document.createRange();
            range.setStart(field.firstChild, start);
            range.setEnd(field.firstChild, end);
            const selection = getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
        }
        addEventListener("load", () => { field.focus(); selectRange(1, 3); document.title = field.id + "/" + getSelection().toString(); });
        field.addEventListener("beforeinput", event => {
            if (event.data === "验") {
                event.preventDefault();
                if (ready) return;
                ready = true;
                selectRange(1, 3);
                document.title = "试输就绪";
            }
        });
        field.addEventListener("input", () => {
            document.title = encodeURIComponent(field.innerText);
            if (field.innerText.includes("边")) selectRange(1, 3);
        });
        </script>
        """.write(to: page, atomically: true, encoding: .utf8)
        let prior = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").map(\.processIdentifier)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--user-data-dir=" + root.appendingPathComponent("profile").path, "--app=" + page.absoluteString,
                                   "--no-first-run", "--no-default-browser-check", "--disable-sync", "--disable-extensions",
                                   "--disable-background-networking", "--disable-component-update", "--use-mock-keychain",
                                   "--password-store=basic", "--window-position=-10000,-10000", "--window-size=400,200"]
        let app = try await NSWorkspace.shared.openApplication(at: chrome, configuration: configuration)
        try XCTSkipIf(prior.contains(app.processIdentifier), "浏览器未提供独立实例")
        addTeardownBlock { @MainActor in
            _ = app.terminate()
            let deadline = ContinuousClock.now + .seconds(3)
            while !app.isTerminated && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            if !app.isTerminated { _ = app.forceTerminate() }
        }
        func capture() -> DictationTarget.Destination? {
            DictationTarget.Destination.capture(activity: { 0 }, frontmostPID: { app.processIdentifier })
        }
        func documentText() throws -> String? {
            let application = AXUIElementCreateApplication(app.processIdentifier)
            var window: CFTypeRef?, title: CFTypeRef?
            guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &window) == .success,
                  let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { throw CocoaError(.fileReadUnknown) }
            _ = AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title)
            return (title as? String)?.removingPercentEncoding
        }
        let deadline = ContinuousClock.now + .seconds(8)
        let probe = try XCTUnwrap(SystemEventPoster.unicodeEvents(for: "验"))
        while ContinuousClock.now < deadline {
            if (try? documentText()) == "试输就绪" { break }
            if app.isFinishedLaunching, let field = capture()?.target.focusedField(), DictationTarget.position(in: field)?.length == 2 {
                for event in probe { event.postToPid(app.processIdentifier) }
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        guard try documentText() == "试输就绪" else { return XCTFail("独立浏览器未接收测试按键") }
        let original = String(repeating: "段", count: 17) + "\n" + String(repeating: "行", count: 22) + "\n第三行"
        var inserted: DictationTarget.Insertion?, corrected: DictationTarget.Insertion?
        let first = await SystemEventPoster.pasteText(original, to: capture(), onConfirmed: { inserted = $0 }) { true }
        XCTAssertEqual(first, .confirmed)
        XCTAssertEqual(try documentText(), "前" + original + "后")
        let receipt = try XCTUnwrap(inserted)
        let replacement = await SystemEventPoster.pasteText("你先走", replacing: receipt, onConfirmed: { corrected = $0 }) { true }
        XCTAssertEqual(replacement, .confirmed)
        let continuation = await SystemEventPoster.pasteText("我马上到", to: capture(), after: corrected, joinClauses: true) { true }
        XCTAssertEqual(continuation, .confirmed)
        XCTAssertEqual(try documentText(), "前你先走，我马上到后")
        let phrase = "测试一下语音效果"
        let destination = DictationTarget.Destination.capture(frontmostPID: { app.processIdentifier })
        let dictated = await SystemEventPoster.pasteText(phrase, to: destination) { true }
        XCTAssertEqual(try documentText(), "前你先走，我马上到" + phrase + "后")
        XCTAssertEqual(dictated, .confirmed)
        let long = String(repeating: "边", count: 72)
        let stopped = await SystemEventPoster.pasteText(long, to: capture()) { true }
        guard case .interrupted(let remaining) = stopped else { return XCTFail("选区改变后应停止输入") }
        XCTAssertTrue((1..<long.count).contains(remaining.count))
        XCTAssertEqual(try documentText(), "前你先走，我马上到" + phrase + long.dropLast(remaining.count) + "后")
    }
}
