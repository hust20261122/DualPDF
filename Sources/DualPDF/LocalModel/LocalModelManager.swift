import CryptoKit
import Foundation

/// A translation model the app can download and run itself (GGUF for llama.cpp).
struct LocalModelSpec: Identifiable, Hashable {
    let id: String
    let name: String
    let file: String
    let bytes: Int64
    let sha256: String
    let huggingFaceRepo: String
    let modelScopeRepo: String
    /// rough memory use while translating (weights + KV cache for 4 parallel slots)
    let memoryGB: Double
    let summary: String

    /// Tencent Hy-MT3 (Apache-2.0): dedicated translation models, 102 languages.
    static let all: [LocalModelSpec] = [
        LocalModelSpec(
            id: "hy-mt3-7b", name: "Hy-MT3 7B", file: "Hy-MT3-7B-Q4_K_M.gguf", bytes: 5_145_531_232,
            sha256: "e08a5098918c6615e1a84fbe714637237bfdc832e17761bdde4bb65878eb17c9",
            huggingFaceRepo: "tencent/Hy-MT3-7B-GGUF", modelScopeRepo: "Tencent-Hunyuan/Hy-MT3-7B-GGUF",
            memoryGB: 6, summary: "翻译质量最好。推荐 16 GB 及以上内存"),
        LocalModelSpec(
            id: "hy-mt3-1.8b", name: "Hy-MT3 1.8B", file: "Hy-MT3-1.8B-Q4_K_M.gguf", bytes: 1_348_432_160,
            sha256: "bae6e591103654ff43ef0de7d1492f6e6df1f955505f6bb2cc52e86fc399a942",
            huggingFaceRepo: "tencent/Hy-MT3-1.8B-GGUF", modelScopeRepo: "Tencent-Hunyuan/Hy-MT3-1.8B-GGUF",
            memoryGB: 2, summary: "速度约快 3 倍，质量略低。8 GB 内存也能用"),
    ]

    static var recommended: LocalModelSpec {
        ProcessInfo.processInfo.physicalMemory >= 15 * (1 << 30) ? all[0] : all[1]
    }

    static func resolve(_ id: String) -> LocalModelSpec {
        all.first { $0.id == id } ?? recommended
    }

    var sizeText: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

enum ModelSource: String, CaseIterable, Identifiable {
    case huggingFace, modelScope
    var id: String { rawValue }

    var title: String {
        switch self {
        case .huggingFace: return "Hugging Face"
        case .modelScope: return "ModelScope 魔搭（国内更快）"
        }
    }

    static var preferred: ModelSource {
        Locale.current.region?.identifier == "CN" ? .modelScope : .huggingFace
    }

    static var current: ModelSource {
        ModelSource(rawValue: UserDefaults.standard.string(forKey: SettingsKey.modelSource) ?? "") ?? preferred
    }

    func url(for spec: LocalModelSpec) -> URL {
        switch self {
        case .huggingFace:
            return URL(string: "https://huggingface.co/\(spec.huggingFaceRepo)/resolve/main/\(spec.file)")!
        case .modelScope:
            return URL(string: "https://modelscope.cn/models/\(spec.modelScopeRepo)/resolve/master/\(spec.file)")!
        }
    }
}

/// Downloads, verifies and deletes the built-in translation models.
@MainActor
final class LocalModelManager: ObservableObject {
    static let shared = LocalModelManager()

    struct Progress: Equatable {
        var received: Int64
        var total: Int64
        var bytesPerSecond: Double
        var verifying = false

        var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }

        var text: String {
            if verifying { return "正在校验文件…" }
            let r = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            let t = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            var s = "\(Int(fraction * 100))%（\(r) / \(t)）"
            if bytesPerSecond > 0 {
                s += " · \(ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file))/s"
                let left = Double(total - received) / bytesPerSecond
                if left > 1 { s += " · 剩余约 \(Self.duration(left))" }
            }
            return s
        }

        static func duration(_ s: Double) -> String {
            s < 60 ? "\(Int(s)) 秒" : s < 3600 ? "\(Int(s / 60)) 分钟" : String(format: "%.1f 小时", s / 3600)
        }
    }

    @Published private(set) var progress: [String: Progress] = [:]
    @Published private(set) var errors: [String: String] = [:]
    @Published private(set) var installed: Set<String> = []
    private var downloads: [String: ModelDownload] = [:]

    nonisolated static var modelsDir: URL {
        let dir = EngineManager.appSupport.appendingPathComponent("models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static func fileURL(_ spec: LocalModelSpec) -> URL {
        modelsDir.appendingPathComponent(spec.file)
    }

    private init() { refresh() }

    func refresh() {
        installed = Set(LocalModelSpec.all.filter { spec in
            let size = (try? FileManager.default.attributesOfItem(atPath: Self.fileURL(spec).path)[.size] as? Int64) ?? -1
            return size == spec.bytes
        }.map(\.id))
    }

    func isInstalled(_ spec: LocalModelSpec) -> Bool { installed.contains(spec.id) }

    /// bytes already fetched by an interrupted download (resumable)
    nonisolated static func partialBytes(_ spec: LocalModelSpec) -> Int64 {
        let part = ModelDownload.partURL(for: fileURL(spec))
        return (try? FileManager.default.attributesOfItem(atPath: part.path)[.size] as? Int64) ?? 0
    }
    func isDownloading(_ spec: LocalModelSpec) -> Bool { downloads[spec.id] != nil }

    func download(_ spec: LocalModelSpec) {
        guard !isInstalled(spec), downloads[spec.id] == nil else { return }
        errors[spec.id] = nil
        let free = (try? Self.modelsDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? .max
        if free < spec.bytes - Self.partialBytes(spec) + 500_000_000 {
            errors[spec.id] = "磁盘空间不足：需要约 \(spec.sizeText)"
            return
        }
        let task = ModelDownload(spec: spec, url: ModelSource.current.url(for: spec),
                                 destination: Self.fileURL(spec))
        task.onProgress = { [weak self] p in self?.progress[spec.id] = p }
        task.onFinish = { [weak self] error in
            guard let self else { return }
            self.downloads[spec.id] = nil
            self.progress[spec.id] = nil
            if let error, !(error is CancellationError) {
                self.errors[spec.id] = error.localizedDescription
            }
            self.refresh()
        }
        downloads[spec.id] = task
        progress[spec.id] = Progress(received: task.alreadyDownloaded, total: spec.bytes, bytesPerSecond: 0)
        task.start()
    }

    /// Stops a download; the partial file is kept so it can resume later.
    func cancel(_ spec: LocalModelSpec) {
        downloads[spec.id]?.cancel()
    }

    func delete(_ spec: LocalModelSpec) {
        cancel(spec)
        if LocalModelServer.shared.loadedModelID == spec.id { ReaderDocument.releaseModel() }
        try? FileManager.default.removeItem(at: Self.fileURL(spec))
        try? FileManager.default.removeItem(at: ModelDownload.partURL(for: Self.fileURL(spec)))
        errors[spec.id] = nil
        refresh()
    }

    /// Downloads the model if needed and waits for it (used when translation starts).
    /// Cancelling the calling task pauses the download.
    func ensureInstalled(_ spec: LocalModelSpec, onProgress: (Progress) -> Void) async throws {
        if isInstalled(spec) { return }
        download(spec)
        while true {
            if isInstalled(spec) { return }
            if downloads[spec.id] == nil {
                throw TranslationError.unsupported("下载翻译模型失败：\(errors[spec.id] ?? "未知错误")。可以在“设置 → 翻译”里换个下载源再试。")
            }
            if let p = progress[spec.id] { onProgress(p) }
            do {
                try await Task.sleep(nanoseconds: 400_000_000)
            } catch {
                cancel(spec)
                throw error
            }
        }
    }
}

/// One resumable model download: streams into `<file>.part` (resuming with an
/// HTTP Range request), checks size and SHA-256, then moves the file in place.
final class ModelDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let spec: LocalModelSpec
    let url: URL
    let destination: URL
    let partURL: URL
    var onProgress: ((LocalModelManager.Progress) -> Void)?
    var onFinish: ((Error?) -> Void)?

    private var session: URLSession?
    private var handle: FileHandle?
    private var received: Int64 = 0
    private var lastReport = Date.distantPast
    private var speedSample: (time: Date, bytes: Int64) = (Date(), 0)
    private var speed: Double = 0
    private var failure: Error?
    private var cancelled = false
    private var alreadyComplete = false
    /// automatic resumes after network hiccups (a 5 GB download takes a while)
    private var retries = 0
    private static let maxRetries = 6
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.name = "dualpdf.model-download"
        return q
    }()

    static func partURL(for destination: URL) -> URL {
        destination.appendingPathExtension("part")
    }

    init(spec: LocalModelSpec, url: URL, destination: URL) {
        self.spec = spec
        self.url = url
        self.destination = destination
        self.partURL = Self.partURL(for: destination)
    }

    var alreadyDownloaded: Int64 {
        (try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? Int64) ?? 0
    }

    func start() {
        received = alreadyDownloaded
        if received >= spec.bytes {
            // complete from an earlier run, only verification is left
            queue.addOperation { self.finish(nil) }
            return
        }
        var request = URLRequest(url: url)
        request.setValue("DualPDF", forHTTPHeaderField: "User-Agent")
        if received > 0 { request.setValue("bytes=\(received)-", forHTTPHeaderField: "Range") }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 24 * 3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        self.session = session
        speedSample = (Date(), received)
        session.dataTask(with: request).resume()
    }

    func cancel() {
        queue.addOperation {
            self.cancelled = true
            self.session?.invalidateAndCancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = URLError(.badServerResponse)
            completionHandler(.cancel)
            return
        }
        do {
            switch http.statusCode {
            case 206:
                if !FileManager.default.fileExists(atPath: partURL.path) {
                    FileManager.default.createFile(atPath: partURL.path, contents: nil)
                }
                let h = try FileHandle(forWritingTo: partURL)
                try h.seekToEnd()
                handle = h
            case 200:
                // server ignored the Range header: start over
                FileManager.default.createFile(atPath: partURL.path, contents: nil)
                handle = try FileHandle(forWritingTo: partURL)
                received = 0
                speedSample = (Date(), 0)
            case 416:
                // nothing left to fetch
                alreadyComplete = true
                completionHandler(.cancel)
                return
            case 500...599:
                failure = DownloadError("服务器返回 HTTP \(http.statusCode)", retryable: true)
                completionHandler(.cancel)
                return
            default:
                failure = DownloadError("服务器返回 HTTP \(http.statusCode)")
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try handle?.write(contentsOf: data)
        } catch {
            failure = error
            dataTask.cancel()
            return
        }
        received += Int64(data.count)
        let now = Date()
        if now.timeIntervalSince(speedSample.time) >= 2 {
            let current = Double(received - speedSample.bytes) / now.timeIntervalSince(speedSample.time)
            speed = speed == 0 ? current : speed * 0.6 + current * 0.4
            speedSample = (now, received)
        }
        if now.timeIntervalSince(lastReport) >= 0.25 {
            lastReport = now
            report(LocalModelManager.Progress(received: received, total: spec.bytes, bytesPerSecond: speed))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        session.finishTasksAndInvalidate()
        if cancelled {
            done(CancellationError())
        } else if alreadyComplete {
            finish(nil)
        } else if let error = failure ?? error {
            if retries < Self.maxRetries, Self.isTransient(error) {
                // resume from where it stopped after a short pause
                retries += 1
                failure = nil
                report(LocalModelManager.Progress(received: received, total: spec.bytes, bytesPerSecond: 0))
                let delay = Double(retries) * 3
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                    self.queue.addOperation {
                        if self.cancelled { self.done(CancellationError()) } else { self.start() }
                    }
                }
            } else {
                done(error)
            }
        } else {
            finish(nil)
        }
    }

    private static func isTransient(_ error: Error) -> Bool {
        if let e = error as? DownloadError { return e.retryable }
        guard let e = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
                .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .resourceUnavailable,
                .badServerResponse].contains(e.code)
    }

    /// Runs on the delegate queue: size + checksum, then move into place.
    private func finish(_ error: Error?) {
        let size = alreadyDownloaded
        guard size == spec.bytes else {
            if size > spec.bytes { try? FileManager.default.removeItem(at: partURL) }
            done(DownloadError("文件大小不对（\(size) / \(spec.bytes) 字节），请重试"))
            return
        }
        report(LocalModelManager.Progress(received: size, total: spec.bytes, bytesPerSecond: 0, verifying: true))
        do {
            guard try Self.sha256(of: partURL) == spec.sha256 else {
                try? FileManager.default.removeItem(at: partURL)
                done(DownloadError("文件校验失败（SHA-256 不一致），已删除，请重新下载"))
                return
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: partURL, to: destination)
            done(nil)
        } catch {
            done(error)
        }
    }

    private func report(_ p: LocalModelManager.Progress) {
        DispatchQueue.main.async { self.onProgress?(p) }
    }

    private func done(_ error: Error?) {
        DispatchQueue.main.async { self.onFinish?(error) }
    }

    static func sha256(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while true {
            let chunk = try autoreleasepool { try h.read(upToCount: 8 << 20) } ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct DownloadError: LocalizedError {
    let message: String
    var retryable = false
    init(_ message: String, retryable: Bool = false) {
        self.message = message
        self.retryable = retryable
    }
    var errorDescription: String? { message }
}
