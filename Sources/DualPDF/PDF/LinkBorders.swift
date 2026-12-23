import PDFKit

/// Papers made with LaTeX have colored boxes around every citation and link.
/// They are hidden on screen; the file keeps them, also when annotations are
/// saved into it.
@MainActor
final class LinkBorders {
    /// Boxes that were hidden, and the pages they are on.
    struct Hidden: @unchecked Sendable {
        fileprivate var borders: [(border: PDFBorder, width: CGFloat)] = []
        fileprivate var pages = IndexSet()
    }

    private var hidden: Hidden

    init(_ hidden: Hidden = Hidden()) { self.hidden = hidden }

    // Only the width of the existing border changes: giving a link another
    // border, even the old one again, makes PDFKit write it differently.
    nonisolated private static func clear(_ page: PDFPage) -> [(border: PDFBorder, width: CGFloat)] {
        page.annotations.compactMap { a in
            guard a.type == "Link", let b = a.border, b.lineWidth > 0 else { return nil }
            let width = b.lineWidth
            b.lineWidth = 0
            return (b, width)
        }
    }

    /// For a page that is only drawn, never saved.
    nonisolated static func hide(on page: PDFPage) { _ = clear(page) }

    /// For a document that is not on screen yet, so any thread will do.
    nonisolated static func hide(in doc: PDFDocument, pages: Range<Int>) -> Hidden {
        var out = Hidden()
        for i in pages.clamped(to: 0..<doc.pageCount) {
            out.pages.insert(i)
            if let page = doc.page(at: i) { out.borders += clear(page) }
        }
        return out
    }

    /// The pages that are about to be drawn. Not all of them at once: a long
    /// book has thousands of links, which would then stay in memory.
    func hide(in doc: PDFDocument, around index: Int, reach: Int = 3) {
        for i in max(0, index - reach)..<min(doc.pageCount, index + reach + 1) where !hidden.pages.contains(i) {
            hidden.pages.insert(i)
            if let page = doc.page(at: i) { hidden.borders += Self.clear(page) }
        }
    }

    /// Runs `write` with the boxes as they are in the file.
    func restored<T>(_ write: () -> T) -> T {
        for h in hidden.borders { h.border.lineWidth = h.width }
        defer { for h in hidden.borders { h.border.lineWidth = 0 } }
        return write()
    }
}
