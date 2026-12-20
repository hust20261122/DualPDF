import AppKit
import UniformTypeIdentifiers

enum AppInfo {
    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "开发版" }
    static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0" }
}

/// One text file with all that is needed to find out what went wrong. It can be
/// read before it is sent: no document text, no file names, no API keys.
@MainActor
enum Diagnostics {
    static func export() {
        let panel = NSSavePanel()
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        panel.nameFieldStringValue = "DualPDF 诊断 \(day.string(from: Date())).txt"
        panel.allowedContentTypes = [.plainText]
        panel.message = "包含版本、设置、引擎状态和运行日志；不含文档内容、文件名和 API Key。"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try report().write(to: dest, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([dest])
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    static func showLogs() {
        Log.flush()
        if FileManager.default.fileExists(atPath: Log.file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([Log.file])
        } else {
            NSWorkspace.shared.open(Log.folder.deletingLastPathComponent())
        }
    }

    static func report() -> String {
        let s = TranslationSettings.current(), info = ProcessInfo.processInfo
        let size = { (url: URL) in ByteCountFormatter.string(fromByteCount: bytes(in: url), countStyle: .file) }
        let home = EngineManager.appSupport
        let free = (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
        let documents = (try? FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("Library").path).count) ?? 0
        var engine = "\(EngineManager.shared.status)"
        if !(UserDefaults.standard.string(forKey: SettingsKey.pythonPath) ?? "").isEmpty { engine += "（自定义 Python）" }
        let model: String
        switch s.provider {
        case .local: model = "\(s.localModel)，已下载：\(LocalModelManager.shared.installed.sorted().joined(separator: "、"))，状态：\(LocalModelServer.shared.status)"
        case .claude: model = s.claudeModel
        case .openAI: model = "\(s.openAIModel) @ \(URL(string: s.openAIBaseURL)?.host ?? "?")"
        case .apple: model = "系统"
        }
        Log.flush()
        func tail(_ url: URL, _ lines: Int) -> String {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "（没有）" }
            return text.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines).joined(separator: "\n")
        }
        let crashes = LastSession.crashReports(since: Date().addingTimeInterval(-30 * 86400)).prefix(5).map(\.lastPathComponent)
        return Log.scrub("""
        DualPDF \(AppInfo.version) (\(AppInfo.build))
        \(Date().formatted(.iso8601))

        == 系统 ==
        macOS \(info.operatingSystemVersionString)
        \(sysctl("hw.model")) · \(sysctl("machdep.cpu.brand_string")) · 内存 \(info.physicalMemory >> 30) GB · 磁盘可用 \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file))
        低电量模式：\(info.isLowPowerModeEnabled ? "开" : "关")，温度状态：\(info.thermalState.rawValue)，已运行 \(Int(info.systemUptime / 3600)) 小时

        == 设置 ==
        翻译服务：\(s.provider.rawValue)
        模型：\(model)
        语言：\(s.sourceLang) > \(s.targetLang)，同时请求 \(s.requests)，参考文献保留原文：\(s.skipReferences)
        术语表 \(s.glossary.split(whereSeparator: \.isNewline).count) 行，额外要求\(s.extraPrompt.isEmpty ? "无" : "有")

        == 排版引擎 ==
        \(engine)

        == 数据 ==
        文档 \(documents) 个，\(size(home.appendingPathComponent("Library")))；模型 \(size(home.appendingPathComponent("models")))；引擎 \(size(home.appendingPathComponent("engine-venv")))；字体 \(size(home.appendingPathComponent("fonts")))
        最近 30 天的崩溃报告：\(crashes.isEmpty ? "没有" : crashes.joined(separator: "、") + "（在 ~/Library/Logs/DiagnosticReports）")

        == 本地模型的输出 ==
        \(LocalModelServer.shared.recentOutput)

        == 日志 ==
        \(tail(Log.earlierFile, 200))
        ----
        \(tail(Log.file, 1500))
        """)
    }

    private static func sysctl(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "?" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname(name, &buffer, &size, nil, 0)
        return String(cString: buffer)
    }

    private static func bytes(in folder: URL) -> Int64 {
        var sum: Int64 = 0
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
        while let f = files?.nextObject() as? URL {
            sum += Int64((try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return sum
    }
}
