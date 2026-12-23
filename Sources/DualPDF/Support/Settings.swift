import AppKit
import Foundation

enum ProviderKind: String, CaseIterable, Identifiable {
    case local, claude, openAI, apple
    var id: String { rawValue }
    var title: String {
        switch self {
        case .local: return "内置本地模型（免费、离线，不花 token）"
        case .claude: return "Claude（Anthropic）"
        case .openAI: return "OpenAI 兼容接口（DeepSeek / 通义 / Ollama…）"
        case .apple: return "Apple 离线翻译（免费，无需密钥）"
        }
    }

    var shortTitle: String {
        switch self {
        case .local: return "内置本地模型"
        case .claude: return "Claude"
        case .openAI: return "OpenAI 兼容接口"
        case .apple: return "Apple 翻译"
        }
    }

    var summary: String {
        switch self {
        case .local: return "免费、完全离线，不花 token"
        case .claude: return "Anthropic 的云端模型，需要 API Key"
        case .openAI: return "DeepSeek、通义、Kimi、智谱，或本机的 Ollama"
        case .apple: return "系统自带，免费、离线，需要 macOS 26"
        }
    }

    var symbol: String {
        switch self {
        case .local: return "cpu"
        case .claude: return "sparkles"
        case .openAI: return "network"
        case .apple: return "apple.logo"
        }
    }
}

struct LanguageOption: Identifiable, Hashable {
    let code: String
    let name: String
    let english: String
    var id: String { code }
}

enum Languages {
    static let targets: [LanguageOption] = [
        .init(code: "zh-Hans", name: "简体中文", english: "Simplified Chinese"),
        .init(code: "zh-Hant", name: "繁體中文", english: "Traditional Chinese"),
        .init(code: "en", name: "English", english: "English"),
        .init(code: "ja", name: "日本語", english: "Japanese"),
        .init(code: "ko", name: "한국어", english: "Korean"),
        .init(code: "fr", name: "Français", english: "French"),
        .init(code: "de", name: "Deutsch", english: "German"),
        .init(code: "es", name: "Español", english: "Spanish"),
        .init(code: "ru", name: "Русский", english: "Russian"),
    ]
    static let sources: [LanguageOption] = [.init(code: "auto", name: "自动检测", english: "the source language")] + targets

    static func name(_ code: String) -> String {
        sources.first { $0.code == code }?.name ?? code
    }

    static func english(_ code: String) -> String {
        sources.first { $0.code == code }?.english ?? code
    }
}

struct OpenAIPreset: Identifiable {
    let name: String
    let baseURL: String
    let model: String
    var id: String { name }

    /// Model names change often; these are only starting points and stay editable.
    static let all: [OpenAIPreset] = [
        .init(name: "DeepSeek", baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat"),
        .init(name: "通义千问（阿里云百炼）", baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen-plus"),
        .init(name: "Kimi（Moonshot）", baseURL: "https://api.moonshot.cn/v1", model: "moonshot-v1-32k"),
        .init(name: "智谱 GLM", baseURL: "https://open.bigmodel.cn/api/paas/v4", model: "glm-4-flash"),
        .init(name: "OpenAI", baseURL: "https://api.openai.com/v1", model: "gpt-4o-mini"),
        .init(name: "Ollama（本地模型）", baseURL: "http://localhost:11434/v1", model: "qwen2.5:7b"),
        .init(name: "LM Studio（本地模型）", baseURL: "http://localhost:1234/v1", model: "local-model"),
    ]
}

enum SettingsKey {
    static let provider = "provider"
    static let claudeModel = "claudeModel"
    static let claudeEffort = "claudeEffort"
    static let openAIBaseURL = "openAIBaseURL"
    static let openAIModel = "openAIModel"
    static let sourceLang = "sourceLang"
    static let targetLang = "targetLang"
    static let concurrency = "concurrency"
    static let glossary = "glossary"
    static let extraPrompt = "extraPrompt"
    static let pythonPath = "pythonPath"
    static let autosave = "autosave"
    static let authorName = "authorName"
    static let inkWidth = "inkWidth"
    static let syncScroll = "syncScroll"
    static let linkParagraphs = "linkParagraphs"
    static let readingTheme = "readingTheme"
    static let autoHideDock = "autoHideDock"
    static let sidebarOpen = "sidebarOpen"
    static let sidebarTab = "sidebarTab"
    static let recentFiles = "recentFiles"
    static let readingRecords = "readingRecords"
    static let localModel = "localModel"
    static let modelSource = "modelSource"
    static let skipReferences = "skipReferences"
}

enum AppDefaults {
    static let claudeModels = ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"]

    static func register() {
        UserDefaults.standard.register(defaults: [
            SettingsKey.provider: ProviderKind.local.rawValue,
            SettingsKey.localModel: LocalModelSpec.recommended.id,
            SettingsKey.modelSource: ModelSource.preferred.rawValue,
            SettingsKey.claudeModel: "claude-opus-5-5",
            SettingsKey.claudeEffort: "low",
            SettingsKey.openAIBaseURL: "https://api.deepseek.com/v1",
            SettingsKey.openAIModel: "deepseek-chat",
            SettingsKey.sourceLang: "auto",
            SettingsKey.targetLang: "zh-Hans",
            SettingsKey.concurrency: 4,
            SettingsKey.skipReferences: true,
            SettingsKey.linkParagraphs: true,
            SettingsKey.readingTheme: ReadingTheme.paper.rawValue,
            SettingsKey.autoHideDock: true,
            SettingsKey.glossary: "",
            SettingsKey.extraPrompt: "",
            SettingsKey.pythonPath: "",
            SettingsKey.autosave: true,
            SettingsKey.authorName: NSFullUserName(),
            SettingsKey.inkWidth: 2.0,
            SettingsKey.syncScroll: true,
        ])
    }
}

/// Snapshot of the translation-related settings, taken when a job starts.
struct TranslationSettings {
    var provider: ProviderKind
    var localModel: String
    var claudeModel: String
    var claudeEffort: String
    var openAIBaseURL: String
    var openAIModel: String
    var sourceLang: String
    var targetLang: String
    var concurrency: Int
    var glossary: String
    var extraPrompt: String
    var skipReferences: Bool

    static func current() -> TranslationSettings {
        let d = UserDefaults.standard
        return TranslationSettings(
            provider: ProviderKind(rawValue: d.string(forKey: SettingsKey.provider) ?? "") ?? .local,
            localModel: d.string(forKey: SettingsKey.localModel) ?? LocalModelSpec.recommended.id,
            claudeModel: (d.string(forKey: SettingsKey.claudeModel) ?? "claude-opus-5-5").trimmingCharacters(in: .whitespaces),
            claudeEffort: d.string(forKey: SettingsKey.claudeEffort) ?? "low",
            openAIBaseURL: (d.string(forKey: SettingsKey.openAIBaseURL) ?? "").trimmingCharacters(in: .whitespaces),
            openAIModel: (d.string(forKey: SettingsKey.openAIModel) ?? "").trimmingCharacters(in: .whitespaces),
            sourceLang: d.string(forKey: SettingsKey.sourceLang) ?? "auto",
            targetLang: d.string(forKey: SettingsKey.targetLang) ?? "zh-Hans",
            concurrency: max(1, min(16, d.integer(forKey: SettingsKey.concurrency))),
            glossary: d.string(forKey: SettingsKey.glossary) ?? "",
            extraPrompt: d.string(forKey: SettingsKey.extraPrompt) ?? "",
            skipReferences: d.bool(forKey: SettingsKey.skipReferences)
        )
    }

    /// Requests at the same time. The built-in model has a best value of its own.
    var requests: Int { provider == .local ? LocalModelServer.parallel : concurrency }

    /// Identifies "who translated this" so cached translations are reused only
    /// for the same engine, model and languages.
    var signature: String {
        let engine: String
        switch provider {
        case .local: engine = "local:\(LocalModelSpec.resolve(localModel).id)"
        case .claude: engine = "claude:\(claudeModel)"
        case .openAI: engine = "openai:\(openAIBaseURL)|\(openAIModel)"
        case .apple: engine = "apple"
        }
        // String.hashValue is randomized per launch, so use a stable digest here
        let promptTag = (glossary + extraPrompt).isEmpty ? "" : "|p" + StableHash.hex(glossary + "\u{1}" + extraPrompt, length: 8)
        return "\(engine)|\(sourceLang)>\(targetLang)\(promptTag)"
    }

    var openAIKeychainAccount: String {
        "openai:" + (URL(string: openAIBaseURL)?.host ?? openAIBaseURL)
    }
}
