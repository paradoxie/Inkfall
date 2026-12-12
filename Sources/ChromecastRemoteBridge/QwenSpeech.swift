import Combine
import CryptoKit
import Darwin
import Foundation

enum QwenModel: String {
    case fast, accurate

    static let preferenceKey = "dictationModelQuality"
    static var recommended: Self { ProcessInfo.processInfo.physicalMemory >= 16 * 1024 * 1024 * 1024 ? .accurate : .fast }
    static var preferred: Self { UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? recommended }
    var other: Self { self == .accurate ? .fast : .accurate }

    private struct Spec {
        let title, folder, repo, domestic, upstream: String
        let config, weights: QwenModelDownload.File
    }

    private var spec: Spec {
        switch self {
        case .fast:
            Spec(title: "快速 · 0.6B", folder: "Qwen3-ASR-0.6B-5eb1441", repo: "Qwen/Qwen3-ASR-0.6B",
                 domestic: "4ce9cc728b473a5aedbe7b6e1ea45646316824dc", upstream: "5eb144179a02acc5e5ba31e748d22b0cf3e303b0",
                 config: ("config.json", 6193, "76d3ae4601ce939830b2517f4a6cadb86cc51316c3900af6b020b051c21a478c"),
                 weights: ("model.safetensors", 1876091704, "79d6cbd4c98c7bbffe9db2edac07f56cd6637d0d5944b27f6c2b8353840323ea"))
        case .accurate:
            Spec(title: "准确 · 1.7B", folder: "Qwen3-ASR-1.7B-4bit-78a389c", repo: "mlx-community/Qwen3-ASR-1.7B-4bit",
                 domestic: "8b78681d8e7ca07a7ef7c87e053dfa2476d37b6b", upstream: "78a389c776a5483b2d0d4ea5494e11012e0d6159",
                 config: ("config.json", 7188, "539c6c9d482349066e2e740241e39896f3bf4de0866c245f6539c85dbb19d93c"),
                 weights: ("model.safetensors", 1603081617, "9848eaf7a5c1589c671b35035ac27b72e248dd0c604eacae547e7e403d29db45"))
        }
    }

    private static let tokenizer: [QwenModelDownload.File] = [
        ("merges.txt", 1671853, "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
        ("vocab.json", 2776833, "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910")
    ]

    var title: String { spec.title }
    var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChromecastRemoteBridge/Models/\(spec.folder)")
    }
    var files: [QwenModelDownload.File] { Self.tokenizer + [spec.config, spec.weights] }
    var sources: [URL] {
        [URL(string: "https://www.modelscope.cn/models/\(spec.repo)/resolve/\(spec.domestic)")!,
         URL(string: "https://huggingface.co/\(spec.repo)/resolve/\(spec.upstream)")!]
    }
    var installed: Bool { QwenModelStore.hasFiles(in: directory, files: files) }
    func available(where ready: (Self) -> Bool = { $0.installed }) -> Self? { [self, other].first(where: ready) }
}

@MainActor final class QwenModelStore: ObservableObject {
    static let fast = QwenModelStore(.fast)
    static let accurate = QwenModelStore(.accurate)
    nonisolated static let libraryURL = Bundle.main.privateFrameworksURL?.appendingPathComponent("libQwenASR.dylib")
    nonisolated static var hasRuntime: Bool { libraryURL.map { FileManager.default.fileExists(atPath: $0.path) } == true }
    nonisolated static let repairMarker = ".needs-repair"

    nonisolated let directory: URL
    let transfer: QwenModelDownload
    @Published private var lastAvailability: Bool
    @Published private(set) var phase: ModelDownloadPhase = .idle
    @Published private(set) var received = 0
    @Published private(set) var bytesPerSecond: Double?
    private var download: Task<Void, Never>?
    private var generation = 0
    private var speedSample: (time: TimeInterval, bytes: Int)?

    var installed: Bool { Self.hasFiles(in: directory, files: transfer.files) }
    var total: Int { transfer.total }
    var active: Bool { download != nil }
    var hasSavedDownload: Bool { FileManager.default.fileExists(atPath: transfer.work.path) }
    var needsRepair: Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent(Self.repairMarker).path) }
    var dictationActionTitle: String {
        active ? "查看下载进度" : installed ? "完成" : hasSavedDownload ? "继续下载" : (needsRepair ? "修复本地模型" : "下载本地模型")
    }

    static func store(for model: QwenModel) -> QwenModelStore { model == .accurate ? accurate : fast }

    static func suggestedDownload(preferred: QwenModel, store: @MainActor (QwenModel) -> QwenModelStore) -> QwenModel? {
        let models = [preferred, preferred.other]
        guard !models.contains(where: { store($0).installed }) else { return nil }
        return models.first { store($0).active } ?? models.first { store($0).hasSavedDownload || store($0).needsRepair } ?? preferred
    }

    convenience init(_ model: QwenModel) {
        self.init(transfer: QwenModelDownload(directory: model.directory, files: model.files, sources: model.sources))
    }

    init(transfer: QwenModelDownload) {
        self.transfer = transfer
        directory = transfer.directory
        lastAvailability = Self.hasFiles(in: directory, files: transfer.files)
        if hasSavedDownload {
            received = transfer.saved
            phase = .paused
            if FileManager.default.fileExists(atPath: transfer.automatic.path) { install() }
        }
    }

    func refreshAvailability() {
        let ready = installed
        if lastAvailability != ready { lastAvailability = ready }
    }

    func downloadForDictation() { if !active && !installed { install() } }

    nonisolated static func hasFiles(in directory: URL, files: [QwenModelDownload.File]) -> Bool {
        !FileManager.default.fileExists(atPath: directory.appendingPathComponent(repairMarker).path)
            && files.allSatisfy { QwenModelDownload.size(directory.appendingPathComponent($0.name)) == $0.size }
    }

    nonisolated static func digest(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        // 大文件逐块复用缓冲区，避免 Foundation 在同一任务里保留整份模型的临时数据。
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        try buffer.withUnsafeMutableBytes { bytes in
            while true {
                try Task.checkCancellation()
                let count = Darwin.read(handle.fileDescriptor, bytes.baseAddress, bytes.count)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: bytes.baseAddress, count: count))
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func install() {
        guard download == nil else { return }
        do {
            let lock = try transfer.lock()
            try FileManager.default.createDirectory(at: transfer.work, withIntermediateDirectories: true)
            try Data().write(to: transfer.automatic, options: .atomic)
            generation += 1
            let ticket = generation, worker = transfer
            received = worker.saved; phase = .preparing; speedSample = nil; bytesPerSecond = nil
            download = Task.detached(priority: .utility) { [self] in
                var failure: Error?
                do {
                    try await worker.run { phase, count in DispatchQueue.main.async { self.update(phase, count, ticket: ticket) } }
                } catch { failure = error }
                await finish(failure, lock: lock)
            }
        } catch { phase = .failed(Self.message(for: error)) }
    }

    private func update(_ next: ModelDownloadPhase, _ count: Int, ticket: Int) {
        guard generation == ticket, download != nil, phase != .pausing else { return }
        if case .transferring = next {
            let now = ProcessInfo.processInfo.systemUptime
            if let sample = speedSample, next == phase, count >= sample.bytes {
                let elapsed = now - sample.time
                if elapsed >= 1 {
                    let rate = Double(count - sample.bytes) / elapsed
                    bytesPerSecond = bytesPerSecond.map { $0 * 0.5 + rate * 0.5 } ?? rate
                    speedSample = (now, count)
                }
            } else { speedSample = (now, count); bytesPerSecond = nil }
        } else { speedSample = nil; bytesPerSecond = nil }
        if next != phase { phase = next }
        if count != received { received = count }
    }

    private func finish(_ error: Error?, lock: FileHandle) {
        defer { try? lock.close() }
        let fm = FileManager.default
        refreshAvailability(); bytesPerSecond = nil; speedSample = nil; download = nil
        if let error {
            if !QwenModelDownload.isTransientNetworkError(error) { try? fm.removeItem(at: transfer.automatic) }
            received = transfer.saved
            phase = phase == .pausing || error is CancellationError ? .paused : .failed(Self.message(for: error))
        } else {
            try? fm.removeItem(at: transfer.automatic)
            try? fm.removeItem(at: transfer.work)
            received = 0; phase = .idle
        }
    }

    func pause() {
        guard let download, phase != .installing, phase != .pausing else { return }
        do {
            try FileManager.default.removeItem(at: transfer.automatic)
            phase = .pausing
            download.cancel()
        } catch { phase = .failed(Self.message(for: error)) }
    }

    func discard() {
        guard download == nil else { return }
        do {
            let lock = try transfer.lock()
            defer { try? lock.close() }
            if hasSavedDownload { try FileManager.default.removeItem(at: transfer.work) }
            received = 0; phase = .idle
        } catch { phase = .failed(Self.message(for: error)) }
    }

    private static func message(for error: Error) -> String {
        if let error = error as? TransferError { return error.localizedDescription }
        let e = error as NSError, cause = (e.userInfo[NSUnderlyingErrorKey] as? NSError) ?? e
        if (e.domain == NSCocoaErrorDomain && e.code == NSFileWriteOutOfSpaceError) ||
            (cause.domain == NSPOSIXErrorDomain && [Int(ENOSPC), Int(EDQUOT)].contains(cause.code)) {
            return "磁盘已满，释放空间后可继续"
        }
        return QwenModelDownload.isDiskError(error) ? "无法读写模型文件，请检查磁盘和文件夹权限" : "网络连接失败，检查网络后可继续下载"
    }
}

struct QwenVerifiedFiles {
    private struct Stamp: Equatable {
        let dev: dev_t, ino: ino_t, size: off_t, mSec: time_t, mNSec: Int, cSec: time_t, cNSec: Int, hash: String
        init(_ url: URL, hash: String) throws {
            var s = stat()
            guard stat(url.path, &s) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            (dev, ino, size, mSec, mNSec, cSec, cNSec, self.hash) = (s.st_dev, s.st_ino, s.st_size, s.st_mtimespec.tv_sec, s.st_mtimespec.tv_nsec, s.st_ctimespec.tv_sec, s.st_ctimespec.tv_nsec, hash)
        }
    }

    private var checked: [URL: Stamp] = [:]

    mutating func verify(_ files: [QwenModelDownload.File], in directory: URL,
                         digest: (URL) throws -> String = QwenModelStore.digest) throws {
        for file in files {
            let url = directory.appendingPathComponent(file.name)
            let before = try Stamp(url, hash: file.sha)
            guard before.size == file.size else { throw TransferError.integrity(file.name) }
            if checked[url] == before { continue }
            let actual = try digest(url)
            guard try Stamp(url, hash: file.sha) == before else { throw CocoaError(.fileReadUnknown) }
            guard actual == file.sha else { throw TransferError.integrity(file.name) }
            checked[url] = before
        }
    }
}

final class QwenSpeech {
    private typealias Load = @convention(c) (UnsafePointer<CChar>) -> OpaquePointer?
    private typealias Decode = @convention(c) (OpaquePointer, UnsafePointer<Float>, Int32) -> UnsafeMutablePointer<CChar>?
    private typealias DecodeWithVocabulary = @convention(c) (OpaquePointer, UnsafePointer<Float>, Int32, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    private typealias Release = @convention(c) (OpaquePointer) -> Void
    private typealias SetThreads = @convention(c) (Int32) -> Void
    private typealias SetPrompt = @convention(c) (OpaquePointer, UnsafePointer<CChar>?) -> Int32
    private typealias SetPreviewCheck = @convention(c) (OpaquePointer, (@convention(c) (UnsafeRawPointer) -> Int32)?, UnsafeRawPointer?) -> Void

    private static let accurateThreads: Int32 = {
        var cores: Int32 = 0, size = MemoryLayout.size(ofValue: cores)
        return sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nil, 0) == 0 && cores >= 6 ? 6 : 4
    }()
    // 原生库共用工作线程和计算缓冲区，模型切换、推理和释放必须依次执行。
    private static let queue = DispatchQueue(label: "ChromecastRemoteBridge.qwen", qos: .userInitiated)
    private let libraryURL: URL
    private let modelFiles: (QwenModel) -> (directory: URL, files: [QwenModelDownload.File])
    private var currentModel: QwenModel?
    private var library: UnsafeMutableRawPointer?
    private var context: OpaquePointer?
    private var idleRelease: DispatchSourceTimer?
    private let pressureSource: DispatchSourceMemoryPressure
    private var lastUse = DispatchTime.now()
    private var normalRetention: TimeInterval = 10
    private var pressureLimit: TimeInterval = .infinity
    private var previousPress: DispatchTime?
    private var verifiedFiles = QwenVerifiedFiles()

    init(libraryURL: URL, modelFiles: @escaping (QwenModel) -> (directory: URL, files: [QwenModelDownload.File]) = { ($0.directory, $0.files) }) {
        self.libraryURL = libraryURL
        self.modelFiles = modelFiles
        pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
        pressureSource.setEventHandler { [weak self] in if let self { self.handleMemoryPressure(self.pressureSource.data) } }
        pressureSource.activate()
    }

    deinit {
        pressureSource.cancel()
        idleRelease?.cancel()
        if let release = takeRelease() { Self.queue.async(execute: release) }
    }

    private func symbol<T>(_ name: String, as _: T.Type = T.self) -> T? {
        library.flatMap { dlsym($0, name) }.map { unsafeBitCast($0, to: T.self) }
    }

    func handleMemoryPressure(_ level: DispatchSource.MemoryPressureEvent) {
        Self.queue.async { [self] in
            pressureLimit = level.contains(.critical) ? 3 : level.contains(.warning) ? 6 : .infinity
            scheduleUnload()
        }
    }

    // 提前校验文件，不加载权重；正式加载仍会复核文件是否变化。
    func preflight(_ model: QwenModel) {
        Self.queue.async(qos: .utility) { [self] in
            let (directory, files) = modelFiles(model)
            try? verifiedFiles.verify(files, in: directory)
        }
    }

    func warmUp(_ model: QwenModel) {
        Self.queue.async { [self] in
            idleRelease?.cancel()
            let now = DispatchTime.now()
            normalRetention = context != nil && currentModel == model && previousPress != nil && now < lastUse + 10 ? 30 : 10
            previousPress = now
            _ = prepareContext(model)
            lastUse = .now()
            scheduleUnload()
        }
    }

    func retry(_ samples: [Float], model: QwenModel, prompt: String) async -> SpeechOutput {
        let progress = Progress(totalUnitCount: 1)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                transcribe(samples, model: model, prompt: prompt, preview: progress) { continuation.resume(returning: $0) }
            }
        } onCancel: { progress.cancel() }
    }

    func transcribe(_ samples: [Float], model: QwenModel, terms: [String] = [], prompt: String? = nil, preview: Progress? = nil, completion: @escaping (SpeechOutput) -> Void) {
        Self.queue.async { [self] in
            idleRelease?.cancel()
            var result: SpeechOutput = .failed("听写已取消")
            for candidate in [model, model.other] {
                if preview?.isCancelled == true { result = .failed("听写已取消"); break }
                if candidate != model {
                    let files = modelFiles(candidate)
                    guard QwenModelStore.hasFiles(in: files.directory, files: files.files) else { break }
                }
                result = prepareContext(candidate).map { .failed($0) } ?? decode(samples, terms: terms, prompt: prompt, preview: preview)
                if preview?.isCancelled == true { result = .failed("听写已取消"); break }
                if case .text = result { break }
                unload()
            }
            lastUse = .now()
            scheduleUnload()
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func scheduleUnload() {
        // 听写间隔较长时让出统一内存。连续发言复用已经加载的权重。
        idleRelease?.cancel(); idleRelease = nil
        guard context != nil else { return }
        let deadline = lastUse + min(normalRetention, pressureLimit)
        if deadline <= .now() { unload(); return }
        let idle = DispatchSource.makeTimerSource(flags: .strict, queue: Self.queue)
        idle.setEventHandler { [weak self] in self?.scheduleUnload() }
        idleRelease = idle
        idle.schedule(deadline: deadline, leeway: .milliseconds(30))
        idle.activate()
    }

    private func prepareContext(_ model: QwenModel) -> String? {
        if currentModel != model { unload(); currentModel = model }
        if context != nil { return nil }
        let (directory, files) = modelFiles(model)
        if library == nil { library = dlopen(libraryURL.path, RTLD_NOW | RTLD_LOCAL) }
        guard let load = symbol("qwen_load", as: Load.self), let threads = symbol("qwen_set_threads", as: SetThreads.self),
              symbol("qwen_transcribe_audio", as: Decode.self) != nil, symbol("qwen_free", as: Release.self) != nil else {
            return "增强识别引擎无法加载"
        }
        do { try verifiedFiles.verify(files, in: directory) }
        catch TransferError.integrity {
            try? Data().write(to: directory.appendingPathComponent(QwenModelStore.repairMarker), options: .atomic)
            return "增强模型校验失败，请在偏好设置中修复"
        } catch { return "暂时无法读取增强模型，请重试" }
        threads(model == .accurate ? Self.accurateThreads : 4)
        context = directory.path.withCString(load)
        return context == nil ? "增强模型无法读取，请重新下载" : nil
    }

    private func decode(_ samples: [Float], terms: [String], prompt: String?, preview: Progress?) -> SpeechOutput {
        guard let context, let decode = symbol("qwen_transcribe_audio", as: Decode.self) else { return .failed("增强识别引擎无法加载") }
        guard !samples.isEmpty else { return .text("") }
        var clearPrompt: SetPrompt?
        if let prompt {
            guard let set = symbol("qwen_set_prompt", as: SetPrompt.self) else { return .failed("增强识别引擎不支持常用词") }
            guard prompt.withCString({ set(context, $0) }) == 0 else { return .failed("常用词加载失败") }
            clearPrompt = set
        }
        // 同一上下文还会接收普通听写；离开专名重识别后立即清除提示。
        defer { if let clearPrompt, clearPrompt(context, nil) != 0 { unload() } }
        var clearPreview: SetPreviewCheck?
        if let preview, let check = symbol("bridge_set_preview_check", as: SetPreviewCheck.self) {
            check(context, { Unmanaged<Progress>.fromOpaque($0).takeUnretainedValue().isCancelled ? 1 : 0 }, Unmanaged.passUnretained(preview).toOpaque())
            clearPreview = check
        }
        defer { withExtendedLifetime(preview) { clearPreview?(context, nil, nil) } }
        let audio = samples.count < 8000 ? samples + Array(repeating: 0, count: 8000 - samples.count) : samples
        let result = audio.withUnsafeBufferPointer { buffer in
            let ptr = buffer.baseAddress!, count = Int32(buffer.count)
            if prompt == nil, !terms.isEmpty, let vocab = symbol("bridge_transcribe_with_vocabulary", as: DecodeWithVocabulary.self) {
                return terms.joined(separator: "\n").withCString { vocab(context, ptr, count, $0) }
            }
            return decode(context, ptr, count)
        }
        guard let result else { return .failed("增强识别未完成") }
        defer { free(result) }
        guard let text = String(validatingUTF8: result) else { return .failed("增强识别返回无效文字") }
        return .text(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func unload() { takeRelease()?.perform() }

    func discardContext() {
        Self.queue.async { [self] in
            idleRelease?.cancel(); idleRelease = nil; previousPress = nil; normalRetention = 10; unload()
        }
    }

    private func takeRelease() -> DispatchWorkItem? {
        guard let context, let release = symbol("qwen_free", as: Release.self) else { return nil }
        self.context = nil
        return DispatchWorkItem { release(context) }
    }
}
