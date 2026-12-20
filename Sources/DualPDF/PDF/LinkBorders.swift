import PDFKit

/// Papers made with LaTeX have red and green boxes around every citation and
/// link. They are hidden on screen; the file keeps them, also when annotations
/// are saved into it.
@MainActor
final class LinkBorders {
    private var hidden: [(border: PDFBorder, width: CGFloat)] = []
    private var done = IndexSet()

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

    /// The pages around `index` at once, the others bit by bit.
    func hide(in doc: PDFDocument, around index: Int) {
        for i in max(0, index - 3)..<min(doc.pageCount, index + 4) { hide(doc, i) }
        Task { [weak self] in
            for i in 0..<doc.pageCount {
                guard let self else { return }
                self.hide(doc, i)
                if i % 8 == 7 { try? await Task.sleep(nanoseconds: 15_000_000) }
            }
        }
    }

    private func hide(_ doc: PDFDocument, _ i: Int) {
        guard !done.contains(i), let page = doc.page(at: i) else { return }
        done.insert(i)
        hidden += Self.clear(page)
    }

    /// Runs `write` with the boxes as they are in the file.
    func restored<T>(_ write: () -> T) -> T {
        for h in hidden { h.border.lineWidth = h.width }
        defer { for h in hidden { h.border.lineWidth = 0 } }
        return write()
    }
}
