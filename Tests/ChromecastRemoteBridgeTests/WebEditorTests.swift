import AppKit
import Carbon
import XCTest
@testable import ChromecastRemoteBridge

final class WebEditorTests: XCTestCase {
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
                                   "--password-store=basic", "--force-renderer-accessibility=complete", "--window-position=-10000,-10000", "--window-size=400,200"]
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
