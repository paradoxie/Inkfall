import Darwin
import Foundation

enum ModelDownloadPhase: Equatable {
    case idle, preparing, transferring(String), waiting(String), verifying(String), installing, pausing, paused, failed(String)
}

struct QwenModelDownload {
    typealias File = (name: String, size: Int, sha: String)
    typealias Report = (ModelDownloadPhase, Int) -> Void
    let directory: URL
    var files: [File] = QwenModel.fast.files
    var sources: [URL] = QwenModel.fast.sources
    var configuration: URLSessionConfiguration = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.urlCredentialStorage = nil; config.urlCache = nil
        config.waitsForConnectivity = true; config.timeoutIntervalForRequest = 30; config.timeoutIntervalForResource = 24 * 3600
        return config
    }()
    var freeSpace: (URL) throws -> Int? = { url in
        let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return values.volumeAvailableCapacityForImportantUsage.map(Int.init) ?? values.volumeAvailableCapacity
    }

    var total: Int { files.reduce(0) { $0 + $1.size } }
    var work: URL { directory.deletingLastPathComponent().appendingPathComponent(".\(directory.lastPathComponent).download") }
    var payload: URL { work.appendingPathComponent("files") }
    var automatic: URL { work.appendingPathComponent("automatic") }
    static func size(_ url: URL) -> Int {
        // URLResourceValues 会缓存第一次读取的长度，续传必须使用刚落盘的实际字节数。
        var info = stat()
        return stat(url.path, &info) == 0 ? Int(info.st_size) : 0
    }
    var saved: Int {
        files.reduce(0) { sum, file in let s = Self.size(payload.appendingPathComponent(file.name)); return sum + (s <= file.size ? s : 0) }
    }

    func lock() throws -> FileHandle {
        let parent = directory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let fd = Darwin.open(parent.appendingPathComponent(".\(directory.lastPathComponent).lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw TransferError.busy }
        return handle
    }

    func run(report: @escaping Report) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
        // A shared lock sequences space commitments for models stored on the same volume.
        let fd = Darwin.open(directory.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            report(.waiting("等待前一个模型下载完成"), saved)
            try await Task.sleep(for: .milliseconds(500))
        }
        try Task.checkCancellation()
        var missing: [File] = [], reused = 0
        for file in files {
            try Task.checkCancellation()
            let part = payload.appendingPathComponent(file.name), existing = directory.appendingPathComponent(file.name)
            if Self.size(part) >= file.size {
                report(.verifying(file.name), saved)
                if Self.size(part) == file.size, try QwenModelStore.digest(part) == file.sha { continue }
                try fm.removeItem(at: part)
            }
            if Self.size(existing) == file.size {
                report(.verifying(file.name), saved)
                if try QwenModelStore.digest(existing) == file.sha {
                    if fm.fileExists(atPath: part.path) { try fm.removeItem(at: part) }
                    // 已校验文件只读复用；新模型发布前，原来的听写引擎仍可使用旧目录。
                    do { try fm.linkItem(at: existing, to: part) }
                    catch { try checkSpace(); try fm.copyItem(at: existing, to: part) }
                    reused += 1; continue
                }
                try? Data().write(to: directory.appendingPathComponent(QwenModelStore.repairMarker), options: .atomic)
            }
            missing.append(file)
        }
        if reused == files.count, !fm.fileExists(atPath: directory.appendingPathComponent(QwenModelStore.repairMarker).path) { return }
        try checkSpace()
        for file in missing { try await fetch(file, report: report) }
        try Task.checkCancellation()
        report(.installing, total)
        // 交换目录后若进程退出，暂存目录里可能留下旧模型的修复标记和其他文件。
        let names = Set(files.map(\.name))
        for item in try fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil) where !names.contains(item.lastPathComponent) {
            try fm.removeItem(at: item)
        }
        if fm.fileExists(atPath: directory.path) {
            guard renameatx_np(AT_FDCWD, payload.path, AT_FDCWD, directory.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else { try fm.moveItem(at: payload, to: directory) }
    }

    private func checkSpace() throws {
        let needed = total - saved
        if let available = try freeSpace(payload), available < needed { throw TransferError.space(needed - available) }
    }

    private func fetch(_ file: File, report: @escaping Report) async throws {
        let part = payload.appendingPathComponent(file.name), base = saved - Self.size(part)
        var fullOnly = Set<Int>(), corrupt = Set<Int>(), cooldown: [Int: Date] = [:]
        var lastError: Error = URLError(.cannotConnectToHost), rounds = 0, checkpoint = Self.size(part)
        while rounds < 3 {
            try Task.checkCancellation()
            var offline = false, changedMode = false
            let eligible = sources.indices.filter { !corrupt.contains($0) }
            guard !eligible.isEmpty else { throw TransferError.integrity(file.name) }
            for i in eligible.filter({ !fullOnly.contains($0) }) + eligible.filter({ fullOnly.contains($0) })
                where (cooldown[i] ?? .distantPast) <= Date() {
                let label = i == 0 ? "主下载源" : "备用下载源"
                do {
                    var offset = Self.size(part)
                    let resumed = offset > 0
                    while offset < file.size {
                        try Task.checkCancellation()
                        let range = offset > 0 && !fullOnly.contains(i)
                        var request = URLRequest(url: sources[i].appendingPathComponent(file.name), cachePolicy: .reloadIgnoringLocalCacheData)
                        if range { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
                        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                        let sink = ModelHTTPTransfer(part: part, offset: offset, size: file.size, range: range) { phase, written in
                            report(phase.map(ModelDownloadPhase.waiting) ?? .transferring(label), base + written)
                        }
                        report(.waiting("正在连接\(label)"), base + offset)
                        try await sink.receive(request, configuration: configuration)
                        let next = Self.size(part)
                        guard next > offset else { throw URLError(.networkConnectionLost) }
                        offset = next
                    }
                    try Task.checkCancellation()
                    report(.verifying(file.name), base + offset)
                    if try QwenModelStore.digest(part) == file.sha { return }
                    try FileManager.default.removeItem(at: part)
                    // 旧断点也可能损坏，只有从零获取的文件才足以判定下载源返回了坏数据。
                    if resumed { changedMode = true } else { corrupt.insert(i) }
                    lastError = TransferError.integrity(file.name)
                    report(.waiting("校验未通过，正在重新获取该文件"), base)
                } catch {
                    try Task.checkCancellation()
                    if Self.isDiskError(error) { throw error }
                    lastError = error
                    if case TransferError.noRange = error { changedMode = fullOnly.insert(i).inserted || changedMode }
                    else if case TransferError.http(_, let retry?) = error, retry > 0 { cooldown[i] = Date().addingTimeInterval(retry) }
                    if Self.isTransientNetworkError(error) { offline = true }
                }
            }
            guard corrupt.count < sources.count else { throw lastError }
            let current = Self.size(part)
            if current - checkpoint >= 1024 * 1024 { rounds = 0; checkpoint = current }
            if !offline, !changedMode { rounds += 1 }
            guard rounds < 3 else { throw lastError }
            let earliest = eligible.filter { !corrupt.contains($0) }.map { cooldown[$0]?.timeIntervalSinceNow ?? 0 }.min() ?? 0
            if changedMode, earliest <= 0 { continue }
            report(.waiting(offline ? "等待网络恢复" : "下载暂时中断，稍后自动重试"), base + current)
            try await Task.sleep(for: .seconds(max(earliest, offline ? 3 : Double(rounds * 2))))
            try checkSpace()
        }
    }

    static func isTransientNetworkError(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == NSURLErrorDomain {
            return [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut,
                    NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed].contains(e.code)
        }
        return e.domain == NSPOSIXErrorDomain && [ETIMEDOUT, ECONNRESET, ECONNREFUSED, ENETDOWN, ENETUNREACH, EHOSTUNREACH, EPIPE].map(Int.init).contains(e.code)
    }

    static func isDiskError(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == NSCocoaErrorDomain { return (0..<1024).contains(e.code) }
        return e.domain == NSPOSIXErrorDomain && [ENOSPC, EDQUOT, EACCES, EPERM, EROFS, EIO, ENOENT, ENOTDIR, EISDIR, EMFILE, ENFILE, EFBIG, EBADF].map(Int.init).contains(e.code)
    }
}

enum TransferError: LocalizedError {
    case busy, noRange, invalidResponse, integrity(String), space(Int), http(Int, TimeInterval?)
    var errorDescription: String? {
        switch self {
        case .busy: "另一个 App 实例正在管理这个模型"
        case .noRange, .invalidResponse: "下载源返回的数据范围不正确"
        case .integrity(let file): "\(file) 校验未通过"
        case .space(let bytes): "磁盘空间不足，请再释放 \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .decimal))"
        case .http(let code, _): "下载源暂时不可用（HTTP \(code)）"
        }
    }
}

private final class ModelHTTPTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let part: URL, offset: Int, size: Int, range: Bool
    let progress: (String?, Int) -> Void
    private var handle: FileHandle?
    private var cursor = 0, end = 0
    private var lastReport: TimeInterval = 0
    private var failure: Error?
    private var completion: CheckedContinuation<Void, Error>?

    init(part: URL, offset: Int, size: Int, range: Bool, progress: @escaping (String?, Int) -> Void) {
        self.part = part; self.offset = offset; self.size = size; self.range = range; self.progress = progress
    }

    func receive(_ request: URLRequest, configuration: URLSessionConfiguration) async throws {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                let task = session.dataTask(with: request)
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: { session.getAllTasks { $0.forEach { $0.cancel() } } }
        try Task.checkCancellation()
    }

    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        progress("等待网络恢复，连网后会自动继续", offset)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse else { throw TransferError.invalidResponse }
            switch http.statusCode {
            case 206:
                let header = http.value(forHTTPHeaderField: "Content-Range")?.lowercased() ?? ""
                let fields = header.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
                let limits = fields.first?.split(separator: "-", omittingEmptySubsequences: false) ?? []
                guard header.hasPrefix("bytes "), fields.count == 2, Int(fields[1]) == size, limits.count == 2,
                      let start = Int(limits[0]), start == (range ? offset : 0),
                      let last = Int(limits[1]), last >= start, last < size else { throw TransferError.invalidResponse }
                (cursor, end) = (start, last + 1)
            case 200:
                if range { throw TransferError.noRange }
                (cursor, end) = (0, size)
            case 416 where range: throw TransferError.noRange
            default:
                let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap { value -> TimeInterval? in
                    if let seconds = Double(value), seconds.isFinite { return min(86_400, max(0, seconds)) }
                    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0)
                    f.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss zzz"
                    return f.date(from: value)?.timeIntervalSinceNow
                }
                throw TransferError.http(http.statusCode, retry)
            }
            let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
            guard encoding == "identity", http.expectedContentLength < 0 || http.expectedContentLength == end - cursor else {
                throw TransferError.invalidResponse
            }
            if !FileManager.default.fileExists(atPath: part.path) { try Data().write(to: part, options: .withoutOverwriting) }
            handle = try FileHandle(forWritingTo: part)
            guard try handle?.seekToEnd() == UInt64(offset) else { throw TransferError.invalidResponse }
            if cursor < offset { progress("下载源不支持续传，正在跳过已保存部分", offset) }
            completionHandler(.allow)
        } catch { failure = error; completionHandler(.cancel) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, let handle else { return }
        do {
            guard data.count <= end - cursor else { throw TransferError.invalidResponse }
            let skip = min(data.count, max(0, offset - cursor))
            if skip < data.count { try handle.write(contentsOf: data.dropFirst(skip)) }
            cursor += data.count
            let now = ProcessInfo.processInfo.systemUptime
            if cursor > offset, now - lastReport >= 0.25 || cursor == end { lastReport = now; progress(nil, cursor) }
        } catch { failure = error; dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do {
            try handle?.close()
            if let error = failure ?? error { throw error }
            guard cursor == end, cursor > offset else { throw URLError(.networkConnectionLost) }
            completion?.resume()
        } catch { completion?.resume(throwing: error) }
        completion = nil
    }
}
