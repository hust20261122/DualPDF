import Foundation

/// Translates with the built-in Hy-MT3 model through llama-server's
/// OpenAI-compatible endpoint. Dedicated MT models work best on one paragraph
/// at a time, so each paragraph is its own request; llama-server runs several
/// of them in parallel on the GPU.
struct LocalModelTranslator: Translator {
    let spec: LocalModelSpec
    var maxBatchChars: Int { 1_000_000 }
    var maxBatchItems: Int { 1 }

    func translate(_ texts: [String], context: TranslationContext) async throws -> [String?] {
        try await withThrowingTaskGroup(of: (Int, String?).self) { group in
            for (i, text) in texts.enumerated() {
                group.addTask { (i, try await self.translateOne(text, context: context)) }
            }
            var out = [String?](repeating: nil, count: texts.count)
            for try await (i, t) in group { out[i] = t }
            return out
        }
    }

    private func translateOne(_ text: String, context: TranslationContext) async throws -> String? {
        let server = await LocalModelServer.shared, cost = TranslationQueue.cost(text)
        try await server.enter(cost)
        defer { Task { @MainActor in server.leave(cost) } }
        // sampling settings recommended by the Hy-MT3 model card
        let body: [String: Any] = [
            "model": spec.id,
            "stream": false,
            "messages": [["role": "user", "content": HyMTPrompt.make(text, context: context)]],
            "temperature": 0.7,
            "top_p": 0.6,
            "top_k": 20,
            "repeat_penalty": 1.05,
            "max_tokens": min(3000, text.count + 256),
        ]
        var json: [String: Any] = [:]
        for attempt in 1... {
            let base = try await server.baseURL(for: spec)
            do {
                json = try await HTTP.postJSON(base.appendingPathComponent("v1/chat/completions"),
                                               headers: [:], body: body, timeout: 600, attempts: 1)
                break
            } catch let error as URLError where error.code != .cancelled && attempt < 3 {
                // the server quit, or hangs: baseURL(for:) starts a new one
                Log.warning("model", "no answer (\(error.code.rawValue)), attempt \(attempt)")
                if error.code == .timedOut { await server.stop() }
                try await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        await server.touch()
        guard let choice = (json["choices"] as? [[String: Any]])?.first,
              let message = choice["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw TranslationError.badResponse("本地模型没有返回译文")
        }
        if choice["finish_reason"] as? String == "length" { return nil }  // cut off: retried later
        return HyMTPrompt.clean(content, source: text)
    }
}

/// Prompt templates from the Hy-MT3 model card (Chinese prompts when Chinese is
/// involved, English prompts otherwise; no system prompt).
enum HyMTPrompt {
    static func make(_ text: String, context ctx: TranslationContext) -> String {
        let zh = ctx.targetLang.hasPrefix("zh") || ctx.sourceLang.hasPrefix("zh")
        let target = zh ? chineseName(ctx.targetLang) : Languages.english(ctx.targetLang)
        let terms = glossary(ctx.glossary).filter { text.range(of: $0.source, options: [.caseInsensitive]) != nil }
        let hasPlaceholders = text.range(of: #"\{v\d+\}"#, options: .regularExpression) != nil
        let extra = ctx.extraPrompt.trimmingCharacters(in: .whitespacesAndNewlines)

        if let style = ctx.documentType.hyStyle(chinese: zh) {
            return bookPrompt(text, target: target, style: style, previous: ctx.previous(of: text),
                              terms: terms, placeholders: hasPlaceholders, extra: extra, zh: zh)
        }

        if !hasPlaceholders && extra.isEmpty {
            // default / terminology templates
            var s = ""
            if !terms.isEmpty {
                s += zh ? "参考下面的翻译：\n" : "Reference the following translations:\n"
                s += terms.map { zh ? "\($0.source) 翻译成 \($0.target)" : "\($0.source) translates to \($0.target)" }
                    .joined(separator: "\n")
                s += zh ? "\n" : "\n\n"
            }
            s += zh
                ? "将以下文本翻译为\(target)，注意只需要输出翻译后的结果，不要额外解释：\n\n\(text)"
                : "Translate the following text into \(target). Note that you should only output the translated result without any additional explanation:\n\n\(text)"
            return s
        }

        // personalization template: numbered constraints, then the task
        var tasks: [String] = []
        if hasPlaceholders {
            tasks.append(zh
                ? "原文中形如 {v1}、{v2} 的占位符代表公式或符号，必须原样保留在译文中相应的位置，不要翻译或改动"
                : "Placeholders such as {v1} or {v2} stand for formulas or symbols: keep them unchanged at the matching place in the translation")
        }
        for t in terms {
            tasks.append(zh ? "“\(t.source)”翻译成“\(t.target)”" : "Translate “\(t.source)” as “\(t.target)”")
        }
        if !extra.isEmpty { tasks.append(extra) }
        tasks.append(zh
            ? "将【待翻译文本】翻译为\(target)，只输出译文，不要额外解释。"
            : "Translate the [Source Text] into \(target). Only output the translation, without any explanation.")
        let numbered = tasks.enumerated().map { zh ? "\($0.offset + 1)、\($0.element)" : "\($0.offset + 1). \($0.element)" }
            .joined(separator: "\n")
        return zh
            ? "【待翻译文本】\n\(text)\n\n【翻译任务】\n\(numbered)"
            : "[Source Text]\n\(text)\n\n[Translation Tasks]\n\(numbered)"
    }

    /// Books and fiction: the model card's personalization template with the
    /// style constraint, plus the previous paragraph as background information.
    private static func bookPrompt(_ text: String, target: String, style: String, previous: String?,
                                   terms: [(source: String, target: String)], placeholders: Bool,
                                   extra: String, zh: Bool) -> String {
        var tasks: [String] = [zh ? "译文风格要严格符合【\(style)】" : "The translation style must strictly conform to [\(style)]"]
        if previous != nil {
            tasks.append(zh ? "【背景信息】是上文，仅用于理解，不要翻译" : "The [Background Information] is the preceding text, for understanding only: do not translate it")
        }
        if placeholders {
            tasks.append(zh
                ? "原文中形如 {v1}、{v2} 的占位符代表公式或符号，必须原样保留在译文中相应的位置，不要翻译或改动"
                : "Placeholders such as {v1} or {v2} stand for formulas or symbols: keep them unchanged at the matching place in the translation")
        }
        for t in terms {
            tasks.append(zh ? "“\(t.source)”翻译成“\(t.target)”" : "Translate “\(t.source)” as “\(t.target)”")
        }
        if !extra.isEmpty { tasks.append(extra) }
        tasks.append(zh
            ? "将【待翻译文本】翻译为\(target)，只输出译文，不要额外解释。"
            : "Translate the [Source Text] into \(target). Only output the translation, without any explanation.")
        let numbered = tasks.enumerated().map { zh ? "\($0.offset + 1)、\($0.element)" : "\($0.offset + 1). \($0.element)" }
            .joined(separator: "\n")
        var s = ""
        if let previous {
            s += zh ? "【背景信息】\n\(previous)\n\n" : "[Background Information]\n\(previous)\n\n"
        }
        s += zh ? "【待翻译文本】\n\(text)\n\n【翻译任务】\n\(numbered)" : "[Source Text]\n\(text)\n\n[Translation Tasks]\n\(numbered)"
        return s
    }

    /// Removes wrappers a model sometimes adds; rejects runaway output.
    static func clean(_ output: String, source: String) -> String? {
        var s = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if let re = try? NSRegularExpression(pattern: "<think>.*?</think>", options: [.dotMatchesLineSeparators]) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        }
        if s.hasPrefix("<target>") && s.hasSuffix("</target>") {
            s = String(s.dropFirst(8).dropLast(9))
        }
        for prefix in ["译文：", "译文:", "翻译：", "Translation:"] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count))
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // repetition loops produce far more text than the source
        if s.isEmpty || s.count > source.count * 4 + 200 { return nil }
        return s
    }

    static func glossary(_ text: String) -> [(source: String, target: String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            for sep in ["=", "→", "->", "：", ":"] {
                let parts = line.components(separatedBy: sep)
                if parts.count >= 2 {
                    let a = parts[0].trimmingCharacters(in: .whitespaces)
                    let b = parts.dropFirst().joined(separator: sep).trimmingCharacters(in: .whitespaces)
                    if !a.isEmpty, !b.isEmpty { return (a, b) }
                }
            }
            return nil
        }
    }

    static func chineseName(_ code: String) -> String {
        switch code {
        case "zh-Hans": return "中文"
        case "zh-Hant": return "繁体中文"
        case "en": return "英语"
        case "ja": return "日语"
        case "ko": return "韩语"
        case "fr": return "法语"
        case "de": return "德语"
        case "es": return "西班牙语"
        case "ru": return "俄语"
        default: return Languages.name(code)
        }
    }
}
