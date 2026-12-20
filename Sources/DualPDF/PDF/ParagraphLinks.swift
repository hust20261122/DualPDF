import AppKit
import PDFKit

/// A paragraph and its translation: where each is on the page.
struct LinkedParagraph: Equatable {
    let id: String
    let page: Int
    /// page points, origin at the top left (as the engine writes them)
    let original: CGRect
    let translated: CGRect

    func rect(in pane: Pane) -> CGRect { pane == .original ? original : translated }
}

/// All linked paragraphs of a translated document, by page.
struct ParagraphLinks {
    private var pages: [Int: [LinkedParagraph]] = [:]

    private struct Placement: Decodable {
        let id: String
        let page: Int
        let from: [CGFloat]
        let to: [CGFloat]
    }

    private struct Segments: Decodable {
        struct Segment: Decodable {
            let id: String
            let page: Int
            let bbox: [CGFloat]
        }
        let segments: [Segment]
    }

    /// Reads the layout file the engine wrote with the translation. Translations
    /// made before there was one use the place of the original for both sides.
    static func load(from folder: URL, lang: String) -> ParagraphLinks {
        func decode<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
            (try? Data(contentsOf: folder.appendingPathComponent(name))).flatMap { try? JSONDecoder().decode(type, from: $0) }
        }
        var links = ParagraphLinks()
        if let placements = decode([Placement].self, "layout-\(lang).json") {
            for p in placements { links.add(p.id, p.page, p.from, p.to) }
        } else if let file = decode(Segments.self, "segments-\(lang).json"),
                  let translations = decode([String: String].self, "translations-\(lang).json") {
            for s in file.segments where translations[s.id] != nil { links.add(s.id, s.page, s.bbox, s.bbox) }
        }
        return links
    }

    /// New places for the paragraphs of some pages.
    mutating func update(_ numbers: [Int], from file: URL) {
        guard let data = try? Data(contentsOf: file), let placements = try? JSONDecoder().decode([Placement].self, from: data) else { return }
        for n in numbers { pages[n] = nil }
        for p in placements { add(p.id, p.page, p.from, p.to) }
    }

    private mutating func add(_ id: String, _ page: Int, _ from: [CGFloat], _ to: [CGFloat]) {
        guard from.count == 4, to.count == 4 else { return }
        func rect(_ v: [CGFloat]) -> CGRect { CGRect(x: v[0], y: v[1], width: v[2] - v[0], height: v[3] - v[1]) }
        pages[page, default: []].append(LinkedParagraph(id: id, page: page, original: rect(from), translated: rect(to)))
    }

    /// The paragraph under a point (top-left page coordinates) on one side.
    func paragraph(at point: CGPoint, page: Int, pane: Pane) -> LinkedParagraph? {
        (pages[page] ?? [])
            .filter { $0.rect(in: pane).insetBy(dx: -3, dy: -2).contains(point) }
            .min { $0.rect(in: pane).height < $1.rect(in: pane).height }
    }
}

/// The tint over the paragraph the pointer is on, and over its counterpart.
final class LinkHighlightView: NSView {
    var color = NSColor.controlAccentColor { didSet { needsDisplay = true } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        color.withAlphaComponent(0.11).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }
}
