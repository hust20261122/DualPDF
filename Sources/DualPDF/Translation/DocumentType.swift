import Foundation

/// What kind of document is being translated. The engine guesses it when it
/// analyses the layout; the reader can override the guess per document.
enum DocumentType: String, CaseIterable, Identifiable, Codable {
    case auto, paper, humanities, literature, general

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "自动识别"
        case .paper: return "科技论文"
        case .humanities: return "人文社科"
        case .literature: return "文学"
        case .general: return "通用"
        }
    }

    /// Part of the translation cache key. Papers keep the old key, so
    /// translations made before document types existed stay valid.
    var cacheTag: String {
        switch self {
        case .auto, .paper: return ""
        default: return "|t:\(rawValue)"
        }
    }

    /// Prose where pronouns, tone and terms depend on what came before: the
    /// previous paragraph is sent along as context.
    var wantsContext: Bool { self == .humanities || self == .literature }

    // MARK: prompts

    /// Who the translator is and what matters most, for LLM system prompts.
    func role(target: String) -> String {
        switch self {
        case .auto, .paper:
            return """
            You are a professional translator of scientific and technical papers. Translate accurately \
            into precise, formal academic \(target). Use the established terminology of the field and keep \
            widely used acronyms (CNN, GPU, LLM…) and the names of methods, models and datasets in their \
            original form.
            """
        case .humanities:
            return """
            You are an experienced translator of books and essays in the humanities and social sciences \
            (history, philosophy, politics, art, sociology…). Translate faithfully but write natural, \
            idiomatic \(target): keep the author's voice, tone and line of argument, recast long sentences \
            and idioms instead of translating word for word, use the customary \(target) renderings of names \
            of people, places, works and concepts, and translate each key concept the same way throughout.
            """
        case .literature:
            return """
            You are a literary translator. Preserve the narrative voice, tone, rhythm and imagery of the \
            original; make dialogue sound natural and true to each character; keep names and forms of \
            address consistent; do not explain, soften or simplify anything.
            """
        case .general:
            return """
            You are a professional translator of documents such as manuals, reports and articles. Translate \
            accurately into clear, natural \(target). Keep product names, interface labels, code, numbers and \
            units exactly as they are.
            """
        }
    }

    /// Extra conventions for the target language (Chinese titles and quotes).
    func conventions(targetLang: String) -> String? {
        guard targetLang.hasPrefix("zh"), self == .humanities || self == .literature else { return nil }
        return "Use Chinese full-width punctuation: “” for quotations and dialogue, 《》 for titles of books, articles and works of art."
    }

    /// A short style constraint for the Hy-MT3 "style" instruction.
    func hyStyle(chinese: Bool) -> String? {
        switch self {
        case .humanities:
            return chinese
                ? "人文社科著作：忠实准确，行文流畅自然，保留作者的语气和论证，人名、地名、作品名使用通行译名"
                : "humanities book: faithful and accurate, fluent and natural, keeping the author's voice and argument, with customary renderings of names and titles"
        case .literature:
            return chinese
                ? "文学作品：保留原作的叙述语气、节奏和意象，对话自然口语化，人名前后一致"
                : "literary fiction: keep the narrative voice, rhythm and imagery, with natural dialogue and consistent names"
        default:
            return nil
        }
    }
}
