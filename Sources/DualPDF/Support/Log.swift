import Foundation
import QuartzCore
import os

/// What the app did, for finding out why something went wrong: in
/// ~/Library/Logs/DualPDF and in the system log (Console). It never contains
/// the text of a document, file names, or API keys.
enum Log {
    enum Level: String { case info = "INFO ", warning = "WARN ", error = "ERROR" }

    static let folder = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/DualPDF", isDirectory: true)
    static var file: URL { folder.appendingPathComponent("DualPDF.log") }
    /// what was in `file` before it got too long
    static var earlierFile: URL { folder.appendingPathComponent("DualPDF.1.log") }
    private static let limit = 1 << 20

    private static let queue = DispatchQueue(label: "dualpdf.log", qos: .utility)
    private static let system = Logger(subsystem: "local.dualpdf.reader", category: "app")
    private static var handle: FileHandle?
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func info(_ area: String, _ message: @autoclosure () -> String) { write(.info, area, message()) }
    static func warning(_ area: String, _ message: @autoclosure () -> String) { write(.warning, area, message()) }
    static func error(_ area: String, _ message: @autoclosure () -> String) { write(.error, area, message()) }

    private static func write(_ level: Level, _ area: String, _ message: String) {
        let date = Date()
        queue.async {
            let text = scrub(message).replacingOccurrences(of: "\n", with: "\n    ")
            switch level {
            case .info: system.info("[\(area, privacy: .public)] \(text, privacy: .public)")
            case .warning: system.warning("[\(area, privacy: .public)] \(text, privacy: .public)")
            case .error: system.error("[\(area, privacy: .public)] \(text, privacy: .public)")
            }
            append(Data("\(stamp.string(from: date)) \(level.rawValue) [\(area)] \(text)\n".utf8))
        }
    }

    private static func append(_ data: Data) {
        if handle == nil {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
            handle = try? FileHandle(forWritingTo: file)
        }
        guard let handle, let end = try? handle.seekToEnd() else { return }
        try? handle.write(contentsOf: data)
        if end > limit {
            try? handle.close()
            self.handle = nil
            try? FileManager.default.removeItem(at: earlierFile)
            try? FileManager.default.moveItem(at: file, to: earlierFile)
        }
    }

    /// Everything logged so far is in the file.
    static func flush() { queue.sync { try? handle?.synchronize() } }

    /// Error messages of the system and of the layout engine can name files.
    static func scrub(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?:file://)?/[^\n"'“”‘’]*?\.(?:pdf|PDF)\b"#, with: "<PDF>", options: .regularExpression)
            .replacingOccurrences(of: #"[“"'‘][^\n"'“”‘’]*?\.(?:pdf|PDF)[”"'’]"#, with: "<PDF>", options: .regularExpression)
            .replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }
}

/// Notes when the window did not react for a while.
@MainActor
enum HangWatch {
    private static var observer: CFRunLoopObserver?
    private static var began = CACurrentMediaTime()
    static let limit = 0.7

    static func start() {
        guard observer == nil else { return }
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        let o = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            let now = CACurrentMediaTime()
            if activity == .beforeWaiting, now - began > limit {
                Log.warning("window", String(format: "did not react for %.1f s", now - began))
            }
            began = now
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), o, .commonModes)
        observer = o
    }
}

/// Whether the app ended properly the last time.
enum LastSession {
    private static var marker: URL { EngineManager.appSupport.appendingPathComponent("running") }

    static func begin() {
        if let text = try? String(contentsOf: marker, encoding: .utf8) {
            let parts = text.split(separator: " ")
            let pid = parts.first.flatMap { pid_t($0) } ?? 0
            if pid > 0, pid != getpid(), kill(pid, 0) == 0 { return }      // another copy of the app is open
            let started = parts.dropFirst().first.flatMap { Double($0) }.map(Date.init(timeIntervalSince1970:)) ?? .distantPast
            let report = crashReports(since: started).first?.lastPathComponent
            Log.error("app", "the last session ended unexpectedly" + (report.map { ", crash report: \($0)" } ?? ", no crash report"))
        }
        try? "\(getpid()) \(Date().timeIntervalSince1970)".write(to: marker, atomically: true, encoding: .utf8)
    }

    static func end() { try? FileManager.default.removeItem(at: marker) }

    /// The system's reports about this app, newest first.
    static func crashReports(since: Date) -> [URL] {
        let folder = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/DiagnosticReports")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        func date(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        return files.filter { $0.lastPathComponent.hasPrefix("DualPDF") && date($0) > since }.sorted { date($0) > date($1) }
    }
}
