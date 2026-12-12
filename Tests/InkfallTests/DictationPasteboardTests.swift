import AppKit
import XCTest
@testable import Inkfall

final class DictationPasteboardTests: XCTestCase {
    private var board: NSPasteboard!

    override func setUp() {
        super.setUp()
        board = NSPasteboard.withUniqueName()
        board.clearContents()
    }

    override func tearDown() {
        board.releaseGlobally()
        super.tearDown()
    }

    func testExplicitCopyDoesNotMaterializeExistingRepresentations() {
        final class Provider: NSObject, NSPasteboardItemDataProvider {
            var reads = 0
            func pasteboard(_ pb: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                reads += 1
                item.setData(Data([42]), forType: type)
            }
        }
        let provider = Provider(), item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.png, .tiff])
        XCTAssertTrue(board.writeObjects([item]))
        XCTAssertTrue(DictationPasteboard.copy("甲🎙️\n乙", to: board))
        XCTAssertEqual(board.string(forType: .string), "甲🎙️\n乙")
        XCTAssertEqual(provider.reads, 0)
    }

}
