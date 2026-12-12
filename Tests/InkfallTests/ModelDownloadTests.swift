import CryptoKit
import XCTest
@testable import Inkfall

private struct DownloadReply {
    var status: Int = 200
    var headers: [String: String] = [:]
    var body = Data()
    var hold = false
    var error: URLError.Code?
    var systemError: POSIXErrorCode?
}

private final class ModelURLProtocol: URLProtocol {
    typealias Route = (URLRequest) -> DownloadReply
    static let lock = NSLock()
    static var routes: [String: Route] = [:]

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".download.test") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let route = Self.lock.withLock({ Self.routes[url.host!] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return
        }
        let reply = route(request)
        if let error = reply.systemError { client?.urlProtocol(self, didFailWithError: POSIXError(error)); return }
        if let error = reply.error, reply.body.isEmpty {
            client?.urlProtocol(self, didFailWithError: URLError(error)); return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty { client?.urlProtocol(self, didLoad: reply.body) }
        if let error = reply.error { client?.urlProtocol(self, didFailWithError: URLError(error)) }
        else if !reply.hold { client?.urlProtocolDidFinishLoading(self) }
    }
    override func stopLoading() {}
}

private final class ModelFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let config = Data("fixture".utf8)
    let weight = Data((0..<262_144).map { UInt8(truncatingIfNeeded: $0 / 5) })
    var worker: QwenModelDownload
    private let recordLock = NSLock()
    private var log: [(Int, String, String?)] = []
    var requests: [(Int, String, String?)] { recordLock.withLock { log } }

    init(mirrors: Int = 2) {
        let hosts = (0..<mirrors).map { URL(string: "https://\($0)-\(UUID().uuidString).download.test/")! }
        worker = QwenModelDownload(directory: root.appendingPathComponent("Model"))
        worker.files = [("config.json", config), ("model.safetensors", weight)].map { name, data in
            (name, data.count, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
        worker.sources = hosts
        worker.configuration.protocolClasses = [ModelURLProtocol.self]
        for index in hosts.indices { route(index) { [unowned self] in self.valid($0) } }
    }

    func route(_ index: Int, _ body: @escaping ModelURLProtocol.Route) {
        ModelURLProtocol.lock.withLock {
            ModelURLProtocol.routes[worker.sources[index].host!] = { [unowned self] request in
                self.recordLock.withLock { self.log.append((index, request.url!.lastPathComponent, request.value(forHTTPHeaderField: "Range"))) }
                return body(request)
            }
        }
    }

    func valid(_ request: URLRequest) -> DownloadReply {
        let data = request.url?.lastPathComponent == "config.json" ? config : weight
        if let range = request.value(forHTTPHeaderField: "Range"),
           let start = Int(range.dropFirst(6).dropLast()), start < data.count {
            return DownloadReply(status: 206, headers: ["Content-Range": "bytes \(start)-\(data.count - 1)/\(data.count)",
                                                       "Content-Length": "\(data.count - start)"], body: data.subdata(in: start..<data.count))
        }
        return DownloadReply(headers: ["Content-Length": "\(data.count)"], body: data)
    }

    func seed(_ bytes: Data, automatic: Bool = false) throws {
        try FileManager.default.createDirectory(at: worker.payload, withIntermediateDirectories: true)
        try config.write(to: worker.payload.appendingPathComponent("config.json"))
        try bytes.write(to: worker.payload.appendingPathComponent("model.safetensors"))
        if automatic { try Data().write(to: worker.automatic) }
    }

    func clean() {
        ModelURLProtocol.lock.withLock { for u in worker.sources { ModelURLProtocol.routes.removeValue(forKey: u.host!) } }
        try? FileManager.default.removeItem(at: root)
    }

    func assertInstalled(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try Data(contentsOf: worker.directory.appendingPathComponent("model.safetensors")), weight, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: worker.directory.appendingPathComponent("config.json")), config, file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: worker.work.path), file: file, line: line)
    }
}

@MainActor final class ModelDownloadTests: XCTestCase {
    func testDictationOfferResumesTheExistingModelOnceAndDisappearsWhenReady() async throws {
        let fast = ModelFixture(), accurate = ModelFixture()
        defer { fast.clean(); accurate.clean() }
        let a = QwenModelStore(transfer: accurate.worker), f = QwenModelStore(transfer: fast.worker)
        func suggested() -> QwenModel? {
            QwenModelStore.suggestedDownload(preferred: .accurate) { $0 == .accurate ? a : f }
        }
        XCTAssertEqual(suggested(), .accurate)
        XCTAssertEqual(a.dictationActionTitle, "下载本地模型")
        try fast.seed(fast.weight.prefix(120))
        XCTAssertEqual(suggested(), .fast)
        XCTAssertEqual(f.dictationActionTitle, "继续下载")
        XCTAssertTrue(fast.requests.isEmpty)
        XCTAssertTrue(accurate.requests.isEmpty)
        f.downloadForDictation()
        XCTAssertEqual(suggested(), .fast)
        XCTAssertEqual(f.dictationActionTitle, "查看下载进度")
        f.downloadForDictation()
        try await until { !f.active }
        try fast.assertInstalled()
        XCTAssertNil(suggested())
        f.downloadForDictation()
        XCTAssertFalse(f.active)
        XCTAssertEqual(fast.requests.map { $0.2 }, ["bytes=120-"])
        XCTAssertTrue(accurate.requests.isEmpty)
    }

    func testPreferredModelFallsBackDuringDownloadAndRepair() throws {
        let fast = ModelFixture(), accurate = ModelFixture()
        defer { fast.clean(); accurate.clean() }
        func installed(_ model: QwenModel) -> Bool {
            let worker = model == .accurate ? accurate.worker : fast.worker
            return QwenModelStore.hasFiles(in: worker.directory, files: worker.files)
        }
        func publish(_ f: ModelFixture) throws {
            try FileManager.default.createDirectory(at: f.worker.directory, withIntermediateDirectories: true)
            try f.config.write(to: f.worker.directory.appendingPathComponent("config.json"))
            try f.weight.write(to: f.worker.directory.appendingPathComponent("model.safetensors"))
        }
        XCTAssertNil(QwenModel.accurate.available(where: installed))
        try publish(fast)
        try FileManager.default.createDirectory(at: accurate.worker.payload, withIntermediateDirectories: true)
        try accurate.weight.prefix(64).write(to: accurate.worker.payload.appendingPathComponent("model.safetensors"))
        XCTAssertEqual(QwenModel.accurate.available(where: installed), .fast)
        try publish(accurate)
        XCTAssertEqual(QwenModel.accurate.available(where: installed), .accurate)
        XCTAssertEqual(QwenModel.fast.available(where: installed), .fast)
        try Data().write(to: accurate.worker.directory.appendingPathComponent(QwenModelStore.repairMarker))
        XCTAssertEqual(QwenModel.accurate.available(where: installed), .fast)
    }

    private func until(_ condition: () -> Bool, timeout: Duration = .seconds(10)) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    func testPausePersistsAcrossRelaunchAndSwitchesMirrorsFromTheSameByte() async throws {
        let f = ModelFixture(); defer { f.clean() }
        let cut = 64 * 1024
        f.route(0) { request in
            if request.url!.lastPathComponent == "config.json" { return f.valid(request) }
            return DownloadReply(headers: ["Content-Length": "\(f.weight.count)"], body: f.weight.prefix(cut), hold: true)
        }
        let first = QwenModelStore(transfer: f.worker)
        first.install()
        try await until { f.worker.saved == cut + f.config.count }
        first.pause()
        try await until({ first.phase == .paused }, timeout: .seconds(2))
        XCTAssertEqual(first.received, cut + f.config.count)
        let count = f.requests.count
        let relaunched = QwenModelStore(transfer: f.worker)
        XCTAssertEqual(relaunched.phase, .paused)
        XCTAssertEqual(f.requests.count, count)
        f.route(0) { _ in DownloadReply(status: 503) }
        relaunched.install()
        try await until { !relaunched.active }
        try f.assertInstalled()
        XCTAssertEqual(f.requests.filter { $0.1 == "config.json" }.count, 1)
        XCTAssertEqual(f.requests.suffix(2).map { $0.2 }, ["bytes=\(cut)-", "bytes=\(cut)-"])
    }

    func testActiveIntentAutomaticallyRecoversAfterAnUnexpectedExit() async throws {
        let f = ModelFixture(); defer { f.clean() }
        try f.seed(f.weight.prefix(777), automatic: true)
        let relaunched = QwenModelStore(transfer: f.worker)
        try await until { !relaunched.active }
        try f.assertInstalled()
        XCTAssertEqual(f.requests.count, 1)
        XCTAssertEqual(f.requests.first?.2, "bytes=777-")
    }

    func testIgnoredRejectedAndMalformedRangesDoNotOverwriteProgress() async throws {
        for reply in [DownloadReply(status: 200), DownloadReply(status: 416),
                      DownloadReply(status: 206, headers: ["Content-Range": "bytes 0-1/262144"], body: Data([3, 4])),
                      DownloadReply(status: 206, headers: ["Content-Range": "bytes 81-82/900000"], body: Data([3, 4]))] {
            let f = ModelFixture(); defer { f.clean() }
            try f.seed(f.weight.prefix(81))
            f.route(0) { _ in reply }
            let store = QwenModelStore(transfer: f.worker)
            store.install()
            try await until { !store.active }
            try f.assertInstalled()
            XCTAssertEqual(f.requests.map { $0.2 }, ["bytes=81-", "bytes=81-"])
        }
    }

    func testServerWithoutRangesCanFinishUsingPlainGET() async throws {
        let f = ModelFixture(mirrors: 1); defer { f.clean() }
        try f.seed(f.weight.prefix(2000))
        f.route(0) { _ in DownloadReply(headers: ["Content-Length": "\(f.weight.count)"], body: f.weight) }
        let store = QwenModelStore(transfer: f.worker)
        store.install()
        try await until { !store.active }
        try f.assertInstalled()
        XCTAssertEqual(f.requests.map { $0.2 }, ["bytes=2000-", nil])
    }

    func testDamagedSavedPrefixIsRepairedEvenWithOnlyOneMirror() async throws {
        let f = ModelFixture(mirrors: 1); defer { f.clean() }
        try f.seed(Data(repeating: 255, count: 4096))
        let store = QwenModelStore(transfer: f.worker)
        store.install()
        try await until { !store.active }
        try f.assertInstalled()
        XCTAssertEqual(f.requests.map { $0.2 }, ["bytes=4096-", nil])
    }

    func testLowSpaceMakesNoRequestAndResumeUsesSavedBytes() async throws {
        let f = ModelFixture(); defer { f.clean() }
        try f.seed(f.weight.prefix(2048))
        f.worker.freeSpace = { _ in 0 }
        let store = QwenModelStore(transfer: f.worker)
        store.install()
        try await until { !store.active }
        guard case .failed(let message) = store.phase else { return XCTFail("Expected a storage error") }
        XCTAssertTrue(message.contains("空间不足"))
        XCTAssertTrue(f.requests.isEmpty)
        XCTAssertEqual(store.received, f.config.count + 2048)
        f.worker.freeSpace = { _ in Int.max }
        let resumed = QwenModelStore(transfer: f.worker)
        resumed.install()
        try await until { !resumed.active }
        try f.assertInstalled()
        XCTAssertEqual(f.requests.first?.2, "bytes=2048-")
    }

    func testNetworkReturnsWithoutAnotherClickAndPartialResponsesAdvanceByTheirRealLength() async throws {
        let f = ModelFixture(mirrors: 1); defer { f.clean() }
        try f.seed(f.weight.prefix(100))
        f.route(0) { request in
            switch f.requests.count {
            case 1: return DownloadReply(error: .notConnectedToInternet)
            case 2: return DownloadReply(status: 206, headers: ["Content-Range": "bytes 100-199/\(f.weight.count)"],
                                         body: f.weight.subdata(in: 100..<200))
            default: return f.valid(request)
            }
        }
        let store = QwenModelStore(transfer: f.worker)
        store.install()
        try await until { store.phase == .waiting("等待网络恢复") }
        try await until { !store.active }
        try f.assertInstalled()
        XCTAssertEqual(f.requests.map { $0.2 }, ["bytes=100-", "bytes=100-", "bytes=200-"])
    }

    func testTransientFailuresKeepTheirResumeIntentAndEventuallyResume() async throws {
        XCTAssertFalse(QwenModelDownload.isDiskError(POSIXError(.ETIMEDOUT)))
        XCTAssertTrue(QwenModelDownload.isDiskError(POSIXError(.ENOSPC)))
        let f = ModelFixture(); defer { f.clean() }
        f.worker.sources = [f.worker.sources[0]]
        f.route(0) { request in f.requests.count <= 3 ? DownloadReply(error: .networkConnectionLost) : f.valid(request) }
        let store = QwenModelStore(transfer: f.worker)
        store.install()
        try await until({ f.requests.count >= 3 }, timeout: .seconds(14))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.worker.automatic.path))
        try await until({ !store.active }, timeout: .seconds(12))
        try f.assertInstalled()
        try FileManager.default.removeItem(at: f.worker.directory.appendingPathComponent("config.json"))
        XCTAssertFalse(store.installed)
    }

    func testPOSIXTimeoutReachesTheAlternateDownloadSource() async throws {
        let f = ModelFixture()
        defer { f.clean() }
        f.route(0) { _ in DownloadReply(systemError: .ETIMEDOUT) }
        let store = QwenModelStore(transfer: f.worker)
        store.install()
        try await until { !store.active }
        XCTAssertTrue(f.requests.contains { $0.0 == 1 })
        try f.assertInstalled()
    }

    func testRateLimitedPrimarySwitchesImmediatelyAndPublishesOnlyValidatedFiles() async throws {
        let f = ModelFixture(); defer { f.clean() }
        try f.seed(f.weight.prefix(4000))
        f.route(0) { _ in DownloadReply(status: 429, headers: ["Retry-After": "120"]) }
        let store = QwenModelStore(transfer: f.worker)
        store.install()
        try await until({ !store.active }, timeout: .seconds(2))
        try f.assertInstalled()
        XCTAssertEqual(f.requests.map { $0.0 }, [0, 1])
    }

    func testOversizeCheckpointRestartsOnlyThatFile() async throws {
        let f = ModelFixture(); defer { f.clean() }
        try f.seed(f.weight + Data([0]))
        let store = QwenModelStore(transfer: f.worker)
        store.install()
        try await until { !store.active }
        try f.assertInstalled()
        XCTAssertEqual(f.requests.map { $0.1 }, ["model.safetensors"])
        XCTAssertNil(f.requests[0].2)
    }

    func testFailedRepairAndExplicitDiscardPreserveInstalledModel() async throws {
        let f = ModelFixture(); defer { f.clean() }
        try FileManager.default.createDirectory(at: f.worker.directory, withIntermediateDirectories: true)
        let old = Data(repeating: 52, count: f.weight.count)
        let weights = f.worker.directory.appendingPathComponent("model.safetensors")
        try old.write(to: weights)
        try f.config.write(to: f.worker.directory.appendingPathComponent("config.json"))
        for i in f.worker.sources.indices { f.route(i) { _ in DownloadReply(body: old) } }
        let store = QwenModelStore(transfer: f.worker)
        store.install()
        try await until { !store.active }
        guard case .failed(let message) = store.phase else { return XCTFail("Expected an integrity failure") }
        XCTAssertTrue(message.contains("校验"))
        XCTAssertFalse(store.installed)
        XCTAssertTrue(f.requests.allSatisfy { $0.1 == "model.safetensors" })
        XCTAssertEqual(try Data(contentsOf: weights), old)
        store.discard()
        XCTAssertEqual(store.phase, .idle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.worker.work.path))
        XCTAssertEqual(try Data(contentsOf: weights), old)
        f.route(0) { f.valid($0) }
        store.install()
        try await until { !store.active }
        try f.assertInstalled()
        let before = f.requests.count
        store.install()
        try await until { !store.active }
        XCTAssertEqual(f.requests.count, before)
    }

    func testTwoModelsRecheckSharedDiskSpaceBeforeStartingTheSecondTransfer() async throws {
        let first = ModelFixture(), second = ModelFixture()
        defer { first.clean(); second.clean() }
        first.route(0) { _ in DownloadReply(hold: true) }
        let a = QwenModelStore(transfer: first.worker)
        var next = QwenModelDownload(directory: first.root.appendingPathComponent("Other"),
                                     files: second.worker.files, sources: second.worker.sources)
        next.configuration = second.worker.configuration
        next.freeSpace = { _ in 0 }
        let b = QwenModelStore(transfer: next)
        a.install()
        try await until { !first.requests.isEmpty }
        b.install()
        try await until { b.phase == .waiting("等待前一个模型下载完成") }
        XCTAssertTrue(second.requests.isEmpty)
        a.pause()
        try await until { !a.active && !b.active }
        guard case .failed(let reason) = b.phase else { return XCTFail("磁盘空间不足应单独报告") }
        XCTAssertTrue(reason.contains("空间不足"))
        XCTAssertTrue(second.requests.isEmpty)
    }

    func testConcurrentInstanceCannotClearAnActiveDownload() async throws {
        let f = ModelFixture(); defer { f.clean() }
        try f.seed(f.weight.prefix(2048))
        f.route(0) { _ in DownloadReply(status: 206, headers: ["Content-Range": "bytes 2048-262143/262144"], hold: true) }
        let active = QwenModelStore(transfer: f.worker)
        active.install()
        try await until { !f.requests.isEmpty }
        let other = QwenModelStore(transfer: f.worker)
        other.discard()
        guard case .failed(let error) = other.phase else { return XCTFail("Expected a lock error") }
        XCTAssertTrue(error.contains("另一个"))
        XCTAssertEqual(f.worker.saved, f.config.count + 2048)
        active.pause()
        try await until { active.phase == .paused }
    }

    func testRestartAfterPublishingRepairDoesNotReinstallTheOldRepairMarker() async throws {
        let f = ModelFixture(); defer { f.clean() }
        try FileManager.default.createDirectory(at: f.worker.directory, withIntermediateDirectories: true)
        try f.config.write(to: f.worker.directory.appendingPathComponent("config.json"))
        try f.weight.write(to: f.worker.directory.appendingPathComponent("model.safetensors"))
        // 进程可能在交换新旧目录之后、清理旧模型之前退出。
        try f.seed(Data(repeating: 0, count: f.weight.count), automatic: true)
        try Data().write(to: f.worker.payload.appendingPathComponent(QwenModelStore.repairMarker))
        try Data([1]).write(to: f.worker.payload.appendingPathComponent("old.tmp"))

        let store = QwenModelStore(transfer: f.worker)
        try await until { !store.active }
        try f.assertInstalled()
        XCTAssertTrue(store.installed)
        XCTAssertFalse(store.needsRepair)
        XCTAssertTrue(f.requests.isEmpty)
        let published = try FileManager.default.contentsOfDirectory(atPath: f.worker.directory.path)
        XCTAssertEqual(Set(published), Set(f.worker.files.map(\.name)))
    }

    func testVerificationReusesUnchangedFilesAndDetectsSameSizeChangesAndReplacements() throws {
        let f = ModelFixture(); defer { f.clean() }
        try f.seed(f.weight)
        var verified = QwenVerifiedFiles(), reads: [String] = []
        func verify() throws {
            try verified.verify(f.worker.files, in: f.worker.payload) { url in
                reads.append(url.lastPathComponent)
                return try QwenModelStore.digest(url)
            }
        }
        try verify()
        try verify()
        XCTAssertEqual(reads, f.worker.files.map(\.name))
        let file = f.worker.payload.appendingPathComponent("model.safetensors")
        let date = try XCTUnwrap(file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try Data(repeating: 42, count: f.weight.count).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        XCTAssertThrowsError(try verify()) { guard case TransferError.integrity = $0 else { return XCTFail() } }
        try f.weight.write(to: file, options: .atomic)
        try verify()
        try verify()
        XCTAssertEqual(reads.filter { $0 == "model.safetensors" }.count, 3)
    }

    func testTemporaryReadFailureOrFileChangedDuringHashCanRetry() throws {
        let f = ModelFixture(); defer { f.clean() }
        try f.seed(f.weight)
        var verified = QwenVerifiedFiles()
        XCTAssertThrowsError(try verified.verify(f.worker.files, in: f.worker.payload) { _ in throw POSIXError(.EIO) }) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .EIO)
        }
        XCTAssertThrowsError(try verified.verify(f.worker.files, in: f.worker.payload) { url in
            let data = try Data(contentsOf: url)
            try data.write(to: url, options: .atomic)
            return "stale"
        }) { XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadUnknown) }
        try verified.verify(f.worker.files, in: f.worker.payload)
    }
}
