import AppKit
import Foundation
import os

struct EngineError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Runs the bundled Python layout engine (PyMuPDF) and manages its private venv.
@MainActor
final class EngineManager: ObservableObject {
    static let shared = EngineManager()

    enum Status: Equatable {
        case unknown
        case checking
        case ready(String)
        case missing(String)
        case installing
    }

    @Published private(set) var status: Status = .unknown
    @Published private(set) var log = ""

    nonisolated static var appSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("DualPDF", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var venvDir: URL { Self.appSupport.appendingPathComponent("engine-venv", isDirectory: true) }
    var fontCacheDir: URL { Self.appSupport.appendingPathComponent("fonts", isDirectory: true) }

    /// pdf_engine.py inside the .app bundle, or next to the sources during development.
    var scriptURL: URL? {
        if let url = Bundle.main.url(forResource: "pdf_engine", withExtension: "py", subdirectory: "engine") {
            return url
        }
        let dev = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("engine/pdf_engine.py")
        return FileManager.default.fileExists(atPath: dev.path) ? dev : nil
    }

    var pythonURL: URL? {
        let custom = (UserDefaults.standard.string(forKey: SettingsKey.pythonPath) ?? "").trimmingCharacters(in: .whitespaces)
        if !custom.isEmpty, FileManager.default.isExecutableFile(atPath: custom) {
            return URL(fileURLWithPath: custom)
        }
        let venvPython = venvDir.appendingPathComponent("bin/python3")
        return FileManager.default.isExecutableFile(atPath: venvPython.path) ? venvPython : nil
    }

    var isReady: Bool {
        if case .ready = status { return true }
        return false
    }

    // MARK: status

    private var checking: Task<Bool, Never>?
    private var installing: Task<Void, Never>?

    /// The windows and the settings share one check. It does not end when the
    /// translation that asked for it is stopped.
    @discardableResult
    func check() async -> Bool {
        if let checking { return await checking.value }
        guard status != .installing else { return false }
        let task = Task { await self.look() }
        checking = task
        defer { checking = nil }
        return await task.value
    }

    private func look() async -> Bool {
        guard let script = scriptURL else {
            status = .missing("找不到 pdf_engine.py（应用包不完整）")
            return false
        }
        guard let python = pythonURL else {
            status = .missing("尚未安装排版引擎")
            return false
        }
        status = .checking
        do {
            let done = try await Self.run(python: python, script: script, args: ["check"])
            if done["ok"] as? Bool == true {
                var info = "PyMuPDF \(done["pymupdf"] as? String ?? "?") · Python \(done["python"] as? String ?? "?")"
                if done["fonttools"] as? Bool != true { info += " · 缺少 fonttools（将使用内置字体）" }
                status = .ready(info)
                return true
            }
            status = .missing(done["message"] as? String ?? "引擎不可用")
        } catch {
            status = .missing(error.localizedDescription)
        }
        if case .missing(let why) = status { Log.error("engine", "not usable: \(why)") }
        return false
    }

    /// Makes sure the engine works. With `installIfNeeded`, a missing engine is
    /// installed on the spot (first translation) instead of failing.
    func ensureReady(installIfNeeded: Bool = false) async throws {
        if let installing { try await installing.valueUnlessCancelled() }
        if isReady { return }
        let look: Task<Bool, Never> = Task { await self.check() }
        if try await look.valueUnlessCancelled() { return }
        let custom = (UserDefaults.standard.string(forKey: SettingsKey.pythonPath) ?? "").trimmingCharacters(in: .whitespaces)
        // missing, or broken (an update of the system's Python can do that)
        if installIfNeeded, pythonURL == nil || custom.isEmpty, scriptURL != nil {
            // goes on when the translation is stopped, and is ready for the next one
            let work: Task<Void, Never> = Task { await self.install() }
            try await work.valueUnlessCancelled()
            if isReady { return }
        }
        if case .missing(let why) = status {
            throw EngineError(message: "排版引擎不可用：\(why)。请在“设置 → 排版引擎”中点击“安装引擎”。")
        }
        throw EngineError(message: "排版引擎不可用")
    }

    // MARK: install

    private var basePython: URL? {
        for p in ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
        where FileManager.default.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        return nil
    }

    /// The versions this app was tested with.
    static let packages = ["pymupdf==1.26.5", "fonttools==4.60.2"]

    func install() async {
        if let installing { return await installing.value }
        let task = Task { await self.replaceEngine() }
        installing = task
        defer { installing = nil }
        await task.value
    }

    private func replaceEngine() async {
        _ = await checking?.value
        status = .installing
        log = ""
        let files = FileManager.default
        let previous = venvDir.appendingPathExtension("previous")   // comes back if this fails
        let began = Date()
        func say(_ s: String) { log += s.hasSuffix("\n") ? s : s + "\n" }
        do {
            guard let base = basePython else {
                throw EngineError(message: "没有找到 Python 3。请先运行 `xcode-select --install` 安装命令行工具，或用 Homebrew 安装 Python。")
            }
            say("使用 \(base.path) 创建独立环境：\(venvDir.path)")
            if files.fileExists(atPath: venvDir.path) {
                try? files.removeItem(at: previous)
                try files.moveItem(at: venvDir, to: previous)
            }
            try await Self.runTool(base, ["-m", "venv", venvDir.path]) { say($0) }
            let py = venvDir.appendingPathComponent("bin/python3")
            say("升级 pip…")
            try await Self.runTool(py, ["-m", "pip", "install", "--upgrade", "--disable-pip-version-check", "pip"]) { say($0) }
            say("安装 PyMuPDF 和 fontTools（约 30 MB）…")
            try await Self.runTool(py, ["-m", "pip", "install", "--disable-pip-version-check", "--upgrade"] + Self.packages) { say($0) }
            guard await look() else { throw EngineError(message: "安装完成但检测失败") }
            say("✅ 排版引擎已就绪")
            try? files.removeItem(at: previous)
            Log.info("engine", String(format: "installed in %.0f s", Date().timeIntervalSince(began)))
        } catch {
            say("❌ \(error.localizedDescription)")
            Log.error("engine", "installation failed: \(error.localizedDescription)\n\(log.split(separator: "\n").suffix(12).joined(separator: "\n"))")
            let why = "安装失败：\(error.localizedDescription)"
            if files.fileExists(atPath: previous.path) {
                try? files.removeItem(at: venvDir)
                try? files.moveItem(at: previous, to: venvDir)
                if await look() { say("已恢复原来的引擎，可以继续使用。"); return }
            }
            status = .missing(why)
        }
    }

    // MARK: running

    /// Runs one engine command; streams progress events and returns the final "done" event.
    func run(_ args: [String], progress: ((String, Int, Int) -> Void)? = nil) async throws -> [String: Any] {
        try await ensureReady()
        guard let python = pythonURL, let script = scriptURL else { throw EngineError(message: "排版引擎不可用") }
        return try await Self.run(python: python, script: script, args: args, progress: progress)
    }

    private static func run(python: URL, script: URL, args: [String],
                            progress: ((String, Int, Int) -> Void)? = nil) async throws -> [String: Any] {
        var done: [String: Any]?
        var errorMessage: String?
        let command = args.first ?? "", began = Date()
        let (status, stderr) = try await ProcessRunner.run(executable: python, arguments: [script.path] + args) { line in
            guard let data = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let event = obj["event"] as? String else { return }
            switch event {
            case "progress":
                progress?(obj["stage"] as? String ?? "", obj["current"] as? Int ?? 0, obj["total"] as? Int ?? 0)
            case "done": done = obj
            case "error": errorMessage = obj["message"] as? String
            default: break
            }
        }
        // fontTools comments on every table it leaves out
        let remarks = stderr.split(separator: "\n").filter { !$0.contains("NOT subset") && !$0.contains("keys were ignored") }
        let time = String(format: "%.2f s", Date().timeIntervalSince(began))
        if let done, status == 0 {
            let pages = args.contains("--pages")
            let facts = done.filter { !["event", "output", "ok"].contains($0.key) && ($0.value as? [Any])?.isEmpty != true }.sorted { $0.key < $1.key }
                .map { "\($0.key)=\(($0.value as? [Any]).map { $0.map { "\($0)" }.joined(separator: ",") } ?? "\($0.value)")" }.joined(separator: " ")
            if remarks.isEmpty {
                if !pages { Log.info("engine", "\(command): \(time), \(facts)") }
            } else {
                Log.warning("engine", "\(command): \(time), \(facts)\n\(remarks.suffix(40).joined(separator: "\n"))")
            }
            return done
        }
        Log.error("engine", "\(command) failed after \(time), status \(status): \(errorMessage ?? "-")\n\(remarks.suffix(40).joined(separator: "\n"))")
        let tail = remarks.suffix(3).joined(separator: "\n")
        throw EngineError(message: errorMessage ?? (status == 137 ? "排版引擎被系统终止，可能是内存不足" : tail.isEmpty ? "排版引擎异常退出（\(status)）" : tail))
    }

    private static func runTool(_ exe: URL, _ args: [String], output: @escaping (String) -> Void) async throws {
        let (status, stderr) = try await ProcessRunner.run(executable: exe, arguments: args) { line in
            Task { @MainActor in output(line) }
        }
        if !stderr.isEmpty { await MainActor.run { output(stderr) } }
        if status != 0 { throw EngineError(message: "命令失败（\(status)）：\(exe.lastPathComponent) \(args.joined(separator: " "))") }
    }
}

/// Minimal async wrapper around Process with line-by-line stdout and cancellation.
enum ProcessRunner {
    /// Returns the exit status (128 + n when signal n ended the process) and what it wrote to stderr.
    static func run(executable: URL, arguments: [String], environment extra: [String: String] = [:],
                    onLine: @escaping (String) -> Void) async throws -> (Int32, String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["PYTHONIOENCODING"] = "utf-8"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        for (k, v) in extra { env[k] = v }
        process.environment = env
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        let child = Child(process)
        let errors = LockedData()
        running.withLock { $0[ObjectIdentifier(child)] = child }
        defer { running.withLock { $0[ObjectIdentifier(child)] = nil } }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Int32, String), Error>) in
                // done when the process has ended and both pipes are read to their end
                let all = DispatchGroup()
                all.enter()
                process.terminationHandler = { _ in all.leave() }
                do {
                    try child.start()
                } catch {
                    process.terminationHandler = nil
                    all.leave()
                    cont.resume(throwing: error)
                    return
                }
                let reading = DispatchQueue(label: "dualpdf.process", qos: .userInitiated, attributes: .concurrent)
                reading.async(group: all) {
                    var buffer = Data()
                    while true {
                        let chunk = out.fileHandleForReading.availableData
                        if chunk.isEmpty { break }
                        buffer.append(chunk)
                        while let end = buffer.firstIndex(of: 0x0A) {
                            let line = String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self)
                            buffer.removeSubrange(buffer.startIndex...end)
                            DispatchQueue.main.async { onLine(line) }
                        }
                    }
                    if !buffer.isEmpty {
                        let line = String(decoding: buffer, as: UTF8.self)
                        DispatchQueue.main.async { onLine(line) }
                    }
                }
                reading.async(group: all) {
                    while true {
                        let chunk = err.fileHandleForReading.availableData
                        if chunk.isEmpty { break }
                        errors.append(chunk)
                    }
                }
                // on the main queue after all the lines
                all.notify(queue: .main) {
                    if child.isCancelled {
                        cont.resume(throwing: CancellationError())
                    } else {
                        let signalled = process.terminationReason == .uncaughtSignal
                        cont.resume(returning: ((signalled ? 128 : 0) + process.terminationStatus, errors.string))
                    }
                }
            }
        } onCancel: {
            child.cancel()
        }
    }

    private static let running = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: Child]())

    /// When the app quits: a render that goes on would replace files that were just saved.
    static func cancelAll() { running.withLock { Array($0.values) }.forEach { $0.cancel() } }

    /// Starting and cancelling can happen at the same time, on different threads.
    private final class Child: @unchecked Sendable {
        private let process: Process
        private let lock = NSLock()
        private var started = false
        private var cancelled = false

        init(_ process: Process) { self.process = process }

        var isCancelled: Bool { lock.withLock { cancelled } }

        func start() throws {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { throw CancellationError() }
            try process.run()
            started = true
        }

        func cancel() {
            lock.lock()
            defer { lock.unlock() }
            cancelled = true
            guard started, process.isRunning else { return }
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { [process] in
                if process.isRunning { kill(pid, SIGKILL) }     // busy in a page it cannot leave
            }
        }
    }
}

/// Thread-safe byte buffer for a child process's stderr.
final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock(); data.append(chunk); lock.unlock()
    }

    var string: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}
