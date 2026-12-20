import Foundation
import Translation

struct TranslationContext {
    var sourceLang: String
    var targetLang: String
    var documentTitle: String = ""
    var glossary: String = ""
    var extraPrompt: String = ""
    /// never .auto here: the document's detected or chosen type
    var documentType: DocumentType = .paper
    /// source paragraph -> the paragraph before it (only for types that want context)
    var previousText: [String: String] = [:]

    /// The paragraph before `text`, trimmed to its last few hundred characters.
    func previous(of text: String, limit: Int = 600) -> String? {
        guard documentType.wantsContext, let p = previousText[text], !p.isEmpty else { return nil }
        return p.count > limit ? "…" + String(p.suffix(limit)) : p
    }
}

enum TranslationError: LocalizedError {
    case missingKey(String)
    case http(Int, String)
    case badResponse(String)
    case refused(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .missingKey(let what): return "还没有设置 \(what) 的 API Key，请在“设置 → 翻译”中填写。"
        case .http(let code, let msg): return "翻译服务返回错误 \(code)：\(msg)"
        case .badResponse(let msg): return "无法解析翻译结果：\(msg)"
        case .refused(let msg): return "模型拒绝了这次请求：\(msg)"
        case .unsupported(let msg): return msg
        }
    }
}

/// A translation backend. `translate` gets several paragraphs at once and
/// returns one string per input; `nil` means that item came back unusable.
protocol Translator {
    var maxBatchChars: Int { get }
    var maxBatchItems: Int { get }
    func translate(_ texts: [String], context: TranslationContext) async throws -> [String?]
}

// MARK: - Prompting (shared by the LLM backends)

enum SegmentPrompt {
    static func system(_ ctx: TranslationContext) -> String {
        let src = ctx.sourceLang == "auto" ? "the source language" : Languages.english(ctx.sourceLang)
        let tgt = Languages.english(ctx.targetLang)
        var s = ctx.documentType.role(target: tgt) + """
         Translate the segments the user sends from \(src) into \(tgt).

        Rules:
        - Each segment is wrapped as <seg id="N">…</seg>. Reply with every segment, in the same order, \
        wrapped the same way with the same id, containing only its translation.
        - Placeholders such as {v1} or {v2} stand for formulas or symbols. Copy them unchanged into the \
        matching place of the translation.
        - Keep citations like [12] or (Smith et al., 2020), numbers, units, URLs, e-mail addresses, code \
        and variable names exactly as they are.
        - A <context> block, if present, is the text just before the first segment. Use it only to \
        understand the segments; never translate it or include it in the reply.
        - Segments come from one document in reading order. A segment can start or end mid-sentence \
        because of a page or column break: translate it as the fragment it is, do not complete it.
        - If a segment is already in \(tgt), or is a name or reference entry that should not be \
        translated, return it unchanged.
        - Write natural, fluent \(tgt). Do not add notes, explanations or anything outside the <seg> tags.
        """
        if let conventions = ctx.documentType.conventions(targetLang: ctx.targetLang) {
            s += "\n- " + conventions
        }
        let glossary = ctx.glossary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !glossary.isEmpty {
            s += "\n\nGlossary — always translate these terms this way (one per line, source = target):\n\(glossary)"
        }
        let extra = ctx.extraPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !extra.isEmpty {
            s += "\n\nAdditional instructions from the reader:\n\(extra)"
        }
        if !ctx.documentTitle.isEmpty {
            s += "\n\nThe document is titled: \(ctx.documentTitle)"
        }
        return s
    }

    static func user(_ texts: [String], context ctx: TranslationContext) -> String {
        let segs = texts.enumerated().map { i, t in
            "<seg id=\"\(i + 1)\">\(t.replacingOccurrences(of: "</seg>", with: "</ seg>"))</seg>"
        }.joined(separator: "\n")
        guard let first = texts.first, let previous = ctx.previous(of: first) else { return segs }
        return "<context>\(previous.replacingOccurrences(of: "</context>", with: "</ context>"))</context>\n" + segs
    }

    static func parse(_ output: String, count: Int) -> [String?] {
        var text = output
        // reasoning models served through OpenAI-compatible APIs may include their thinking
        if let re = try? NSRegularExpression(pattern: "<think>.*?</think>", options: [.dotMatchesLineSeparators]) {
            text = re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        }
        var result = [String?](repeating: nil, count: count)
        guard let re = try? NSRegularExpression(pattern: "<seg\\s+id\\s*=\\s*\"?(\\d+)\"?\\s*>(.*?)</seg>",
                                                options: [.dotMatchesLineSeparators]) else { return result }
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let idR = Range(m.range(at: 1), in: text), let bodyR = Range(m.range(at: 2), in: text),
                  let id = Int(text[idR]), id >= 1, id <= count else { continue }
            let body = text[bodyR].trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { result[id - 1] = body }
        }
        // a single segment answered without tags
        if count == 1, result[0] == nil {
            let plain = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !plain.isEmpty, !plain.contains("<seg") { result[0] = plain }
        }
        return result
    }
}

// MARK: - HTTP helper with retries

enum HTTP {
    static func postJSON(_ url: URL, headers: [String: String], body: [String: Any], timeout: TimeInterval = 300,
                         attempts: Int = 4) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        var attempt = 0
        while true {
            try Task.checkCancellation()
            attempt += 1
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                if (200..<300).contains(status), let json { return json }
                let message = Self.errorMessage(json) ?? String(data: data.prefix(400), encoding: .utf8) ?? ""
                let retryable = status == 408 || status == 409 || status == 429 || status >= 500
                if retryable && attempt < max(attempts, 3) {
                    let retryAfter = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "retry-after").flatMap(Double.init)
                    try await Task.sleep(nanoseconds: UInt64((retryAfter ?? pow(2.0, Double(attempt))) * 1_000_000_000))
                    continue
                }
                throw TranslationError.http(status, message)
            } catch let error as URLError where attempt < min(attempts, 3) && error.code != .cancelled {
                try await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt)) * 1_000_000_000))
            }
        }
    }

    private static func errorMessage(_ json: [String: Any]?) -> String? {
        guard let json else { return nil }
        if let e = json["error"] as? [String: Any] { return e["message"] as? String ?? "\(e)" }
        if let e = json["error"] as? String { return e }
        return json["message"] as? String
    }
}

// MARK: - Claude (Anthropic Messages API over HTTPS; Swift has no official SDK)

struct ClaudeTranslator: Translator {
    let apiKey: String
    let model: String
    let effort: String
    var maxBatchChars: Int { 6000 }
    var maxBatchItems: Int { 40 }

    /// Models that accept server-side refusal fallbacks.
    private var supportsFallbacks: Bool {
        ["claude-opus-5", "claude-fable-5", "claude-mythos-5", "claude-sonnet-5-5"].contains { model.hasPrefix($0) }
    }

    func translate(_ texts: [String], context: TranslationContext) async throws -> [String?] {
        var headers = [
            "x-api-key": apiKey,
            "anthropic-version": "2026-10-21",
        ]
        var body: [String: Any] = [
            "model": model,
            "max_tokens": 16000,
            "system": SegmentPrompt.system(context),
            "messages": [["role": "user", "content": SegmentPrompt.user(texts, context: context)]],
        ]
        if !effort.isEmpty && effort != "default" {
            body["output_config"] = ["effort": effort]
        }
        if supportsFallbacks {
            headers["anthropic-beta"] = "server-side-fallback-2026-07-01"
            body["fallbacks"] = "default"
        }
        let json = try await HTTP.postJSON(URL(string: "https://api.anthropic.com/v1/messages")!, headers: headers, body: body)
        let stop = json["stop_reason"] as? String
        if stop == "refusal" {
            let details = (json["stop_details"] as? [String: Any])?["explanation"] as? String
            throw TranslationError.refused(details ?? "stop_reason = refusal")
        }
        let blocks = json["content"] as? [[String: Any]] ?? []
        let text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
        if text.isEmpty { throw TranslationError.badResponse("响应中没有文本内容（stop_reason: \(stop ?? "?")）") }
        return SegmentPrompt.parse(text, count: texts.count)
    }
}

// MARK: - OpenAI-compatible chat completions (DeepSeek, Qwen, Kimi, GLM, Ollama, LM Studio…)

struct OpenAICompatibleTranslator: Translator {
    let baseURL: String
    let apiKey: String?
    let model: String
    var maxBatchChars: Int { isLocal ? 2500 : 4500 }
    var maxBatchItems: Int { isLocal ? 12 : 30 }

    private var isLocal: Bool {
        let host = URL(string: baseURL)?.host ?? ""
        return host == "localhost" || host == "127.0.0.1" || host.hasSuffix(".local")
    }

    func translate(_ texts: [String], context: TranslationContext) async throws -> [String?] {
        var base = baseURL
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + "/chat/completions") else {
            throw TranslationError.unsupported("接口地址无效：\(baseURL)")
        }
        var headers: [String: String] = [:]
        if let apiKey, !apiKey.isEmpty { headers["authorization"] = "Bearer \(apiKey)" }
        let body: [String: Any] = [
            "model": model,
            "stream": false,
            "messages": [
                ["role": "system", "content": SegmentPrompt.system(context)],
                ["role": "user", "content": SegmentPrompt.user(texts, context: context)],
            ],
        ]
        let json = try await HTTP.postJSON(url, headers: headers, body: body, timeout: isLocal ? 900 : 300)
        guard let choice = (json["choices"] as? [[String: Any]])?.first,
              let message = choice["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw TranslationError.badResponse("缺少 choices[0].message.content")
        }
        return SegmentPrompt.parse(content, count: texts.count)
    }
}

// MARK: - Apple on-device translation (macOS 26+)

@available(macOS 26.0, *)
struct AppleTranslator: Translator {
    let source: Locale.Language
    let target: Locale.Language
    var maxBatchChars: Int { 8000 }
    var maxBatchItems: Int { 30 }

    func translate(_ texts: [String], context: TranslationContext) async throws -> [String?] {
        let session = TranslationSession(installedSource: source, target: target)
        let requests = texts.enumerated().map { TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset)) }
        let responses = try await session.translations(from: requests)
        var out = [String?](repeating: nil, count: texts.count)
        for r in responses {
            if let id = r.clientIdentifier.flatMap(Int.init), id < out.count { out[id] = r.targetText }
        }
        return out
    }

    static func checkAvailability(source: Locale.Language, target: Locale.Language) async -> String? {
        let status = await LanguageAvailability().status(from: source, to: target)
        switch status {
        case .installed: return nil
        case .supported: return "Apple 离线翻译的语言包尚未下载。请在“设置 → 翻译”里点击“下载离线语言包”，或前往“系统设置 → 通用 → 语言与地区 → 翻译语言”下载。"
        case .unsupported: return "Apple 离线翻译不支持这个语言组合。"
        @unknown default: return nil
        }
    }
}

// MARK: - Factory

enum TranslatorFactory {
    static func make(_ s: TranslationSettings) async throws -> Translator {
        switch s.provider {
        case .local:
            let spec = LocalModelSpec.resolve(s.localModel)
            guard await LocalModelManager.shared.isInstalled(spec) else {
                throw TranslationError.unsupported("还没有下载翻译模型 \(spec.name)（\(spec.sizeText)）。请在“设置 → 翻译”中下载，或直接点“翻译全文”自动下载。")
            }
            _ = try await LocalModelServer.shared.baseURL(for: spec)
            return LocalModelTranslator(spec: spec)
        case .claude:
            guard let key = Keychain.get("claude"), !key.isEmpty else { throw TranslationError.missingKey("Claude") }
            return ClaudeTranslator(apiKey: key, model: s.claudeModel.isEmpty ? "claude-opus-5-5" : s.claudeModel, effort: s.claudeEffort)
        case .openAI:
            guard !s.openAIBaseURL.isEmpty, !s.openAIModel.isEmpty else {
                throw TranslationError.unsupported("请在“设置 → 翻译”中填写接口地址和模型名。")
            }
            let key = Keychain.get(s.openAIKeychainAccount)
            let isLocal = s.openAIBaseURL.contains("localhost") || s.openAIBaseURL.contains("127.0.0.1")
            if (key ?? "").isEmpty && !isLocal { throw TranslationError.missingKey(URL(string: s.openAIBaseURL)?.host ?? "该接口") }
            return OpenAICompatibleTranslator(baseURL: s.openAIBaseURL, apiKey: key, model: s.openAIModel)
        case .apple:
            guard #available(macOS 26.0, *) else {
                throw TranslationError.unsupported("Apple 离线翻译需要 macOS 26 或更新版本。")
            }
            let src = Locale.Language(identifier: s.sourceLang == "auto" ? "en" : s.sourceLang)
            let tgt = Locale.Language(identifier: s.targetLang)
            if let problem = await AppleTranslator.checkAvailability(source: src, target: tgt) {
                throw TranslationError.unsupported(problem)
            }
            return AppleTranslator(source: src, target: tgt)
        }
    }

    static func context(for s: TranslationSettings, title: String = "") -> TranslationContext {
        TranslationContext(sourceLang: s.sourceLang, targetLang: s.targetLang, documentTitle: title,
                           glossary: s.glossary, extraPrompt: s.extraPrompt)
    }
}
