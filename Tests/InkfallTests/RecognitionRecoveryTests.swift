import Darwin
import XCTest
@testable import Inkfall

final class RecognitionRecoveryTests: XCTestCase {
    func testSystemDictationErrorsOfferTheRightRecovery() {
        let disabled = NSError(domain: "kLSRErrorDomain", code: 201)
        let wrapped = NSError(domain: "Speech", code: 1, userInfo: [NSUnderlyingErrorKey: disabled])
        XCTAssertEqual(RemoteVoiceDictationManager.appleFailure(wrapped, partial: "已经听到"),
                       .failed("系统听写未开启", recovered: "已经听到", containsPreview: true, hint: .setupRequired))
        for (domain, code, message) in [("kLSRErrorDomain", 102, "系统听写缺少语言资源"), ("kAFAssistantErrorDomain", 1700, "系统语音识别未获授权")] {
            XCTAssertEqual(RemoteVoiceDictationManager.appleFailure(NSError(domain: domain, code: code)), .failed(message, hint: .setupRequired))
        }
        XCTAssertEqual(RemoteVoiceDictationManager.appleFailure(NSError(domain: "kAFAssistantErrorDomain", code: 1110)), .failed("未识别到语音，请再说一次"))
        XCTAssertEqual(RemoteVoiceDictationManager.appleFailure(NSError(domain: "kLSRErrorDomain", code: 301)), .failed("听写已取消"))
        XCTAssertEqual(RemoteVoiceDictationManager.appleFailure(NSError(domain: "Other", code: 201)), .failed("系统听写暂时中断", hint: .offerLocalModel))
    }

    @MainActor func testFailedDecodeFallsBackAndCancelledRetryYieldsTheNativeQueue() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        for name in ["fast", "accurate"] {
            let dir = root.appendingPathComponent(name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: dir.appendingPathComponent("weights"))
        }
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/QwenFailure.c")
        let lib = root.appendingPathComponent("fixture.dylib")
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        build.arguments = ["-dynamiclib", src.path, "-o", lib.path]
        try build.run()
        build.waitUntilExit()
        XCTAssertEqual(build.terminationStatus, 0)
        let handle = try XCTUnwrap(dlopen(lib.path, RTLD_NOW))
        defer { dlclose(handle) }
        func state(_ name: String) throws -> Int32 {
            typealias GetState = @convention(c) () -> Int32
            return unsafeBitCast(try XCTUnwrap(dlsym(handle, name)), to: GetState.self)()
        }
        let engine = QwenSpeech(libraryURL: lib) { model in
            (root.appendingPathComponent(model.rawValue),
             [("weights", 1, "2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881")])
        }
        func recognize(_ model: QwenModel) async -> SpeechOutput {
            await withCheckedContinuation { completion in
                engine.transcribe([0.3], model: model) { completion.resume(returning: $0) }
            }
        }
        let fallback = await recognize(.accurate)
        XCTAssertEqual(fallback, .text("备用模型可用"))
        XCTAssertEqual(try state("test_fallback_count"), 1)
        let retry = Task { await engine.retry([0.3], model: .fast, prompt: "测试") }
        let deadline = ContinuousClock.now + .seconds(3)
        while try state("test_started") == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try state("test_started"), 1)
        retry.cancel()
        let next = await recognize(.fast)
        let cancelled = await retry.value
        XCTAssertEqual(try state("test_interrupted"), 1)
        XCTAssertEqual(cancelled, .failed("听写已取消"))
        XCTAssertEqual(next, .text("备用模型可用"))
    }
}
