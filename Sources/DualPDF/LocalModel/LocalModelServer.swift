import Darwin
import Foundation

/// Runs the bundled llama.cpp server (`llama-server`) with the chosen model on
/// 127.0.0.1. Started on demand, stopped when the app quits or after a while
/// without translation requests, so the model's memory is given back.
@MainActor
final class LocalModelServer: ObservableObject {
    static let shared = LocalModelServer()

    enum Status: Equatable {
        case stopped
        case starting(String)
        case running(String)
        case failed(String)
    }

    @Published private(set) var status: Status = .stopped
    private(set) var loadedModelID: String?

    private var process: Process?
    private var port = 0
    private var lastUse = Date()
    private var idleTimer: Timer?
    private var starting: (id: String, task: Task<URL, Error>)?
    /// processes that were told to stop
    private var stopping = Set<ObjectIdentifier>()
    /// when it quit by itself lately
    private var crashes: [Date] = []
    /// tokens of the requests that are running, of all windows together
    private var busy = 0
    private var warming = false
    private var quitting = false
    private let log = RingLog(limit: 48 * 1024)

    /// free the model's memory after this long without requests
    static let idleTimeout: TimeInterval = 10 * 60
    /// Paragraphs translated at the same time. Measured on an M4 with the 7B
    /// model: 8 give 45% more text per second than 4, with the same memory.
    nonisolated static let parallel = 8
    /// tokens for all of them together (prompts + translations)
    nonisolated static let context = 16384

    private static var pidFile: URL { EngineManager.appSupport.appendingPathComponent("llama-server.pid") }

    nonisolated static var binaryURL: URL? {
        // packaged app: Contents/MacOS/llama-server, next to our own executable
        if let exe = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("llama-server"),
           FileManager.default.isExecutableFile(atPath: exe.path) {
            return exe
        }
        // `swift run` during development: vendor/bin/llama-server
        var dir = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { dir.deleteLastPathComponent() }
        let dev = dir.appendingPathComponent("vendor/bin/llama-server")
        return FileManager.default.isExecutableFile(atPath: dev.path) ? dev : nil
    }

    var isRunning: Bool { process?.isRunning == true && loadedModelID != nil }

    /// Base URL of a server running `spec`, starting (or restarting) it if needed.
    /// A caller that is cancelled does not wait for the start; the model goes on
    /// loading for the next one.
    func baseURL(for spec: LocalModelSpec) async throws -> URL {
        touch()
        while true {
            if let process, process.isRunning, loadedModelID == spec.id, case .running = status {
                return Self.url(port)
            }
            if let starting {
                if starting.id == spec.id { return try await starting.task.valueUnlessCancelled() }
                _ = try? await starting.task.valueUnlessCancelled()     // another model is being loaded
                try Task.checkCancellation()
                continue
            }
            crashes.removeAll { Date().timeIntervalSince($0) > 180 }
            if crashes.count >= 3 {
                throw LocalModelError("本地模型连续异常退出 \(crashes.count) 次，可能是内存不足。请关掉一些应用，或在“设置 → 翻译服务”里换用较小的模型，过几分钟再试。")
            }
            let task = Task { try await self.launch(spec) }
            starting = (spec.id, task)
            Task {
                _ = try? await task.value
                if self.starting?.task == task { self.starting = nil }
            }
            return try await task.valueUnlessCancelled()
        }
    }

    func touch() { lastUse = Date() }

    /// Waits until the model has room for a request of `cost` tokens. One
    /// document keeps to that by itself, but two can be translated at once.
    func enter(_ cost: Int) async throws {
        while busy > 0, busy + cost > Self.context - 1024 { try await Task.sleep(nanoseconds: 60_000_000) }
        busy += cost
    }

    func leave(_ cost: Int) { busy -= cost }

    /// The last lines the server wrote.
    var recentOutput: String { log.tail(lines: 40) }

    func stop() {
        idleTimer?.invalidate()
        idleTimer = nil
        if let process, process.isRunning {
            Log.info("model", "stopped")
            stopping.insert(ObjectIdentifier(process))
            process.terminate()
        }
        process = nil
        loadedModelID = nil
        status = .stopped
        try? FileManager.default.removeItem(at: Self.pidFile)
    }

    /// For the quitting app: a request that is tried again must not start it once more.
    func shutDown() {
        quitting = true
        stop()
    }

    /// When the app crashes or is killed, nothing stops the server, and the model
    /// would keep its gigabytes. A shell waits for that and stops it then.
    private static func stopWithApp(_ server: pid_t) {
        let guardian = Process()
        guardian.executableURL = URL(fileURLWithPath: "/bin/sh")
        guardian.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do kill -0 "$0" 2>/dev/null || { kill "$1"; exit; }; sleep 3; done"#,
                              String(getpid()), String(server)]
        guardian.standardInput = FileHandle.nullDevice
        guardian.standardOutput = FileHandle.nullDevice
        guardian.standardError = FileHandle.nullDevice
        do { try guardian.run() } catch { Log.warning("model", "no guardian: \(error.localizedDescription)") }
    }

    /// Kills a server left behind by a previous run that did not quit cleanly.
    func cleanUpStale() {
        guard let text = try? String(contentsOf: Self.pidFile, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return }
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0,
           String(cString: buf).hasSuffix("/llama-server") {
            Log.warning("model", "stopping a server left over from the last session")
            kill(pid, SIGTERM)
        }
        try? FileManager.default.removeItem(at: Self.pidFile)
    }

    // MARK: - launching

    private func launch(_ spec: LocalModelSpec) async throws -> URL {
        guard !quitting else { throw CancellationError() }
        stop()
        guard let binary = Self.binaryURL else {
            throw LocalModelError("应用包里缺少 llama-server（内置推理引擎），请用 scripts/build_app.sh 重新打包。")
        }
        let model = LocalModelManager.fileURL(spec)
        guard FileManager.default.fileExists(atPath: model.path) else {
            throw LocalModelError("还没有下载翻译模型 \(spec.name)，请在“设置 → 翻译”中下载。")
        }
        let port = try Self.freePort()
        let p = Process()
        p.executableURL = binary
        p.arguments = [
            "--model", model.path,
            "--alias", spec.id,
            "--host", "127.0.0.1",
            "--port", String(port),
            "--ctx-size", String(Self.context),
            "--parallel", String(Self.parallel),
            "--kv-unified",            // a long paragraph may use what short ones leave
            "--n-gpu-layers", "999",   // everything on the GPU (Metal)
            "--cache-ram", "0",        // every paragraph is new: no prompt cache
            "--cache-type-k", "q8_0",  // 8-bit KV cache: ~1 GB less memory, same speed
            "--cache-type-v", "q8_0",
            "--reasoning", "off",
            "--no-webui",
        ]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        log.clear()
        let log = self.log
        pipe.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            if !data.isEmpty { log.append(data) }
        }
        p.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async { self?.exited(proc) }
        }
        status = .starting("正在加载 \(spec.name)…")
        let began = Date()
        do {
            try p.run()
        } catch {
            Log.error("model", "cannot start: \(error.localizedDescription)")
            status = .failed(error.localizedDescription)
            throw error
        }
        process = p
        Self.stopWithApp(p.processIdentifier)
        try? String(p.processIdentifier).write(to: Self.pidFile, atomically: true, encoding: .utf8)

        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            if Task.isCancelled {
                stop()
                throw CancellationError()
            }
            guard p.isRunning else {
                let message = "本地模型启动失败：\(log.tail(lines: 3))"
                status = .failed(message)
                process = nil
                throw LocalModelError(message)
            }
            if await Self.isHealthy(port) {
                self.port = port
                loadedModelID = spec.id
                status = .running("\(spec.name) 运行中")
                Log.info("model", String(format: "%@ ready after %.1f s", spec.id, Date().timeIntervalSince(began)))
                touch()
                scheduleIdleCheck()
                return Self.url(port)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        Log.error("model", "not ready after 3 minutes\n\(log.tail(lines: 20))")
        stop()
        status = .failed("本地模型启动超时")
        throw LocalModelError("本地模型启动超时（3 分钟）。\(log.tail(lines: 4))")
    }

    private func exited(_ proc: Process) {
        // how it ends doesn't tell: it answers SIGTERM by finishing with status 0
        let asked = stopping.remove(ObjectIdentifier(proc)) != nil
        if !asked {
            crashes.append(Date())
            let how = proc.terminationReason == .uncaughtSignal ? "signal" : "status"
            Log.error("model", "quit by itself, \(how) \(proc.terminationStatus)\n\(log.tail(lines: 25))")
        }
        guard proc === process else { return }
        process = nil
        loadedModelID = nil
        idleTimer?.invalidate()
        status = .failed("本地模型意外退出（代码 \(proc.terminationStatus)）：\(log.tail(lines: 4))")
        try? FileManager.default.removeItem(at: Self.pidFile)
    }

    private func scheduleIdleCheck() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                if self.busy == 0, Date().timeIntervalSince(self.lastUse) > Self.idleTimeout { self.stop() }
            }
        }
    }

    /// Reads the model file into the system's file cache, so that the first
    /// translation does not wait for the disk (about 9 s for the 7B model). It
    /// is cache, not memory of this app: the system drops it when it needs room.
    func prepare(_ spec: LocalModelSpec) {
        guard !isRunning, starting == nil, !warming, !ProcessInfo.processInfo.isLowPowerModeEnabled,
              LocalModelManager.shared.isInstalled(spec) else { return }
        warming = true
        let path = LocalModelManager.fileURL(spec).path
        DispatchQueue.global(qos: .utility).async {
            FileWarmer.read(path) { DispatchQueue.main.sync { LocalModelServer.shared.starting != nil } }
            DispatchQueue.main.async { self.warming = false }
        }
    }

    private static func url(_ port: Int) -> URL { URL(string: "http://127.0.0.1:\(port)")! }

    private static func isHealthy(_ port: Int) async -> Bool {
        var request = URLRequest(url: url(port).appendingPathComponent("health"))
        request.timeoutInterval = 2
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// Asks the kernel for an unused TCP port on the loopback interface.
    private static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalModelError("无法分配端口") }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, len) == 0 && getsockname(fd, sa, &len) == 0
            }
        }
        guard ok else { throw LocalModelError("无法分配端口") }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}

enum FileWarmer {
    /// Reads the parts of a file that are not in the file cache yet.
    static func read(_ path: String, until stop: () -> Bool) {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0, roomForCache() > Int(info.st_size) + (2 << 30) else { return }
        let size = Int(info.st_size), chunk = 32 << 20, page = Int(getpagesize())
        guard let map = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED else { return }
        defer { munmap(map, size) }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: page)
        defer { buffer.deallocate() }
        var resident = [CChar](repeating: 0, count: chunk / page)
        var offset = 0
        while offset < size, !stop() {
            let n = min(chunk, size - offset)
            let pages = (n + page - 1) / page
            let known = mincore(map + offset, n, &resident) == 0
            if !known || resident[..<pages].contains(where: { $0 & CChar(MINCORE_INCORE) == 0 }) {
                guard pread(fd, buffer, n, off_t(offset)) > 0 else { return }
            }
            offset += n
        }
    }

    /// Free memory and file cache, which the system gives up without swapping.
    private static func roomForCache() -> Int {
        var s = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &s) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        return ok == KERN_SUCCESS ? (Int(s.free_count) + Int(s.external_page_count) + Int(s.purgeable_count)) * Int(getpagesize()) : 0
    }
}

struct LocalModelError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Keeps the last few KB of the server's log for error messages.
final class RingLog: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        if data.count > limit { data.removeFirst(data.count - limit) }
        lock.unlock()
    }

    func clear() {
        lock.lock(); data.removeAll(); lock.unlock()
    }

    func tail(lines: Int) -> String {
        lock.lock(); defer { lock.unlock() }
        let text = String(decoding: data, as: UTF8.self)
        let meaningful = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return meaningful.suffix(lines).joined(separator: "\n")
    }
}
