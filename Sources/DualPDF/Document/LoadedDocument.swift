import Foundation
import NaturalLanguage
import PDFKit

/// A place in a document: how far down a page the top of the window is.
struct ReadingPlace: Codable, Equatable {
    var page = 0
    /// 0 = the top of the page, 1 = its bottom
    var offset = 0.0

    /// Whether going from one to the other would hardly move the page.
    func isNear(_ other: ReadingPlace) -> Bool {
        abs(Double(page) + offset - Double(other.page) - other.offset) < 0.04
    }
}

/// What the reader chose or the engine guessed about a document.
struct DocumentInfo: Codable {
    var type: DocumentType
    var detected: DocumentType?
}

/// A PDF with all that has to be read before it can be shown. Made in the
/// background, then used by the main thread only.
struct LoadedDocument: @unchecked Sendable {
    let url: URL
    let original: PDFDocument
    let storageDir: URL
    let stamp: FileStamp?
    let info: DocumentInfo?
    let translated: (document: PDFDocument, lang: String)?
    let links: ParagraphLinks?
    /// "英语", "日语"…: the language set in the settings, or a guess from the first pages
    let language: String?
    /// Some pages are pictures of text.
    let isScanned: Bool
    let originalBorders: LinkBorders.Hidden
    let translatedBorders: LinkBorders.Hidden

    static func translatedURL(in folder: URL, lang: String) -> URL { folder.appendingPathComponent("translated-\(lang).pdf") }
    static func infoURL(in folder: URL) -> URL { folder.appendingPathComponent("document.json") }

    init(url: URL, library: URL, page: Int, settings: TranslationSettings) throws {
        guard let doc = PDFDocument(url: url) else {
            throw EngineError(message: "无法打开这个文件，它可能不是有效的 PDF。")
        }
        if doc.isLocked && !doc.unlock(withPassword: "") {
            throw EngineError(message: "这个 PDF 已加密，请先用“预览”解锁后再打开。")
        }
        self.url = url
        original = doc
        let count = doc.pageCount
        let texts = (0..<min(count, 4)).map { doc.page(at: $0)?.string ?? "" }

        storageDir = library.appendingPathComponent(Self.key(doc, texts: texts, url: url), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        } catch {
            Log.error("document", "no folder for translations: \(error.localizedDescription)")
        }
        stamp = FileStamp(url)
        info = (try? Data(contentsOf: Self.infoURL(in: storageDir))).flatMap { try? JSONDecoder().decode(DocumentInfo.self, from: $0) }
        translated = Self.translation(in: storageDir, preferring: settings.targetLang, pages: count)
        links = translated.map { [storageDir] in ParagraphLinks.load(from: storageDir, lang: $0.lang) }

        if settings.sourceLang != "auto" {
            language = Languages.name(settings.sourceLang)
        } else {
            let sample = texts.prefix(3).joined(separator: "\n")
            language = sample.count > 40
                ? NLLanguageRecognizer.dominantLanguage(for: String(sample.prefix(4000)))
                    .flatMap { Locale(identifier: "zh-Hans").localizedString(forLanguageCode: $0.rawValue) }
                : nil
        }
        // a few pages from all over the document: a scan often has a cover with text
        let probes = Set((1...4).map { $0 * count / 5 } + [page]).filter { $0 >= 4 && $0 < count }
        isScanned = texts.contains(where: \.isEmpty) || probes.contains { (doc.page(at: $0)?.numberOfCharacters ?? 0) == 0 }

        let near = max(0, page - 3)..<max(1, page + 4)
        originalBorders = LinkBorders.hide(in: doc, pages: near)
        translatedBorders = translated.map { LinkBorders.hide(in: $0.document, pages: near) } ?? .init()
    }

    /// Identifies the document by its content rather than its bytes, so saving
    /// annotations into the file keeps the link to its translation.
    private static func key(_ doc: PDFDocument, texts: [String], url: URL) -> String {
        var s = "\(doc.pageCount)"
        var hasText = false
        for (i, text) in texts.enumerated() {
            guard let page = doc.page(at: i) else { continue }
            hasText = hasText || !text.isEmpty
            s += "|\(page.bounds(for: .mediaBox))|\(text.prefix(4000))"
        }
        if !hasText { s += "|" + url.path }
        return StableHash.hex(s, length: 24)
    }

    private static func translation(in folder: URL, preferring lang: String, pages: Int) -> (document: PDFDocument, lang: String)? {
        var candidates = [lang]
        if let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path) {
            candidates += files.filter { $0.hasPrefix("translated-") && $0.hasSuffix(".pdf") }
                .map { String($0.dropFirst("translated-".count).dropLast(4)) }
        }
        for l in candidates {
            let file = translatedURL(in: folder, lang: l)
            if FileManager.default.fileExists(atPath: file.path), let d = PDFDocument(url: file), d.pageCount == pages { return (d, l) }
        }
        return nil
    }
}
