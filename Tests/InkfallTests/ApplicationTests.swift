import Foundation
import XCTest
@testable import Inkfall

final class ApplicationTests: XCTestCase {
    func testSupportDirectoryKeepsExistingModelsAndForwardingLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("ChromecastRemoteBridge", isDirectory: true)
        let current = root.appendingPathComponent("Inkfall", isDirectory: true)
        XCTAssertEqual(AppPaths.supportDirectory(in: root), current)
        try FileManager.default.createDirectory(at: legacy.appendingPathComponent("Models"), withIntermediateDirectories: true)
        XCTAssertEqual(AppPaths.supportDirectory(in: root), legacy)
        let lock = try AppPaths.acquireForwardingLock(at: legacy.appendingPathComponent("forward.lock"))
        defer { try? lock.close() }
        XCTAssertThrowsError(try AppPaths.acquireForwardingLock(at: AppPaths.supportDirectory(in: root).appendingPathComponent("forward.lock")))
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        XCTAssertEqual(AppPaths.supportDirectory(in: root), current)
    }

    func testLoginMigrationOnlyUpdatesTheOriginalEnabledItem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("test.plist")
        let old = URL(fileURLWithPath: "/Applications/ChromecastRemoteBridge.app/Contents/MacOS/ChromecastRemoteBridge")
        let new = URL(fileURLWithPath: "/Applications/Inkfall.app/Contents/MacOS/Inkfall")
        func migrate() throws { try AppPaths.updateLoginItem(at: file, executable: new, migrating: true) }
        try migrate()
        XCTAssertFalse(try AppPaths.hasLoginItem(at: file))
        try AppPaths.updateLoginItem(at: file, executable: root.appendingPathComponent("Other"))
        let unrelated = try Data(contentsOf: file)
        try migrate()
        XCTAssertEqual(try Data(contentsOf: file), unrelated)
        try AppPaths.updateLoginItem(at: file, executable: old)
        try migrate()
        let item = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any]
        XCTAssertEqual(item?["ProgramArguments"] as? [String], [new.path])
        XCTAssertEqual(item?["Label"] as? String, AppPaths.identifier)
    }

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
        let executable = app.appendingPathComponent("Contents/MacOS/Inkfall")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: executable)
        let plist = ["CFBundleIdentifier": "local.inkfall.renamed", "CFBundlePackageType": "APPL", "CFBundleExecutable": "Inkfall"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: app))
        XCTAssertEqual(try AppPaths.loginExecutable(in: bundle).path, executable.resolvingSymlinksInPath().path)
    }
}
