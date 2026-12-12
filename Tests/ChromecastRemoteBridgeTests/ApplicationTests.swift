import Foundation
import XCTest
@testable import ChromecastRemoteBridge

final class ApplicationTests: XCTestCase {
    func testOnlyOneProcessCanOwnForwarding() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        func childCanAcquire() throws -> Bool {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            child.arguments = ["-MFcntl=:flock", "-e", "open my $fd, '+<', $ARGV[0] or die; exit(flock($fd, LOCK_EX | LOCK_NB) ? 0 : 1);", file.path]
            try child.run()
            child.waitUntilExit()
            return child.terminationStatus == 0
        }
        let first = try AppPaths.acquireForwardingLock(at: file)
        XCTAssertFalse(try childCanAcquire())
        XCTAssertThrowsError(try AppPaths.acquireForwardingLock(at: file))
        try first.close()
        XCTAssertTrue(try childCanAcquire())
        try AppPaths.acquireForwardingLock(at: file).close()
    }

    func testLoginItemUsesTheActualRenamedApplication() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("我的遥控器.app")
        let executable = app.appendingPathComponent("Contents/MacOS/Bridge")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: executable)
        let plist = ["CFBundleIdentifier": "local.bridge.renamed", "CFBundlePackageType": "APPL", "CFBundleExecutable": "Bridge"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: app))
        XCTAssertEqual(try AppPaths.loginExecutable(in: bundle).path, executable.resolvingSymlinksInPath().path)
    }
}
