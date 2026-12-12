import XCTest
@testable import Inkfall

final class DictationShortcutTests: XCTestCase {
    let reply = DictationShortcut(name: "交付说明", text: "周五不要付款。\n\n金额为 1,280 元。👩‍💻")

    func testOnlyStandaloneFinalCommandsExpand() {
        for command in ["插入交付说明", " 插入 交付说明。\n"] {
            XCTAssertEqual(DictationShortcut.expansion(for: command, in: [reply]), reply.text)
        }
        for ordinary in ["请插入交付说明", "他说「插入交付说明」", "插入交付说明？", "插入交付说明，然后提交",
                         "插入交付说明书", "插入\n交付说明", "插入未配置"] {
            XCTAssertNil(DictationShortcut.expansion(for: ordinary, in: [reply]))
        }
        XCTAssertNil(DictationShortcut.expansion(for: "插入交付说明", in: []))
    }

    func testSavedShortcutsRoundTripAndRejectAmbiguity() throws {
        let item = DictationShortcut(name: "ＡＰＰ 交付", text: "a\nb")
        let entries = [item, reply]
        XCTAssertEqual(DictationShortcut.saved(try JSONEncoder().encode(entries)), entries)
        XCTAssertEqual(DictationShortcut.expansion(for: "插入app  交付", in: entries), item.text)
        XCTAssertNotNil(DictationShortcut.validationError(entries + [DictationShortcut(name: "App 交付", text:"重复")]))
        XCTAssertNotNil(DictationShortcut.validationError([DictationShortcut(name: "内容", text: String(repeating: "字", count: 3000))]))
        XCTAssertNotNil(DictationShortcut.validationError([DictationShortcut(name: "空正文", text: " \n ")]))
        XCTAssertTrue(DictationShortcut.saved(Data("broken".utf8)).isEmpty)
    }

    func testFormattingAndPreviewsCannotCreateACommand() {
        var decode: ((SpeechOutput) -> Void)?
        let pipe = DictationPipeline { _, _, _, callback in decode = callback }
        var originals: [String] = []
        var final: SpeechOutput?
        pipe.begin(keepingAudio: false, style: .document, onRawFinal: { originals.append($0) }) { out, _ in final = out }
        pipe.append(Array(repeating: 0.1, count: 10000))
        decode?(.text("插入交付说明"))
        XCTAssertTrue(originals.isEmpty)
        pipe.append([0.2])
        pipe.finish()
        decode?(.text("呃，插入交付说明。"))
        XCTAssertEqual(final, .text("插入交付说明。"))
        XCTAssertEqual(originals, ["呃，插入交付说明。"])
        XCTAssertNil(DictationShortcut.expansion(for: originals[0], in: [reply]))
    }
}
