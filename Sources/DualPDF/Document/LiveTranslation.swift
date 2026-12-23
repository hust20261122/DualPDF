import Foundation
import PDFKit

/// A translation that can be read while it is still being made. The page being
/// read is typeset again whenever more of its paragraphs are translated, the
/// others once they are complete; they take the place of the original pages.
/// The complete document replaces this one at the end.
@MainActor
final class LiveTranslation {
    /// What the reader sees: the pages of the original, then more and more translated ones.
    let document: PDFDocument
    /// Whether `document` started as a copy of the original (and not as an earlier translation).
    let isNew: Bool
    /// Typesets pages into a file that has only these pages, with where the
    /// paragraphs went; returns the paragraphs it had translations for.
    typealias Typeset = (_ pages: [Int], _ output: URL, _ layout: URL) async throws -> Set<String>
    typealias Show = (_ pages: [Int], _ layout: URL, _ translated: Set<String>) -> Void
    private let typeset: Typeset
    private let show: Show
    private let readingPage: () -> Int

    private var ready: Set<Int> = []
    /// pages with new paragraphs that are not complete
    private var partly: Set<Int> = []
    private var worker: Task<Void, Never>?
    private var stopped = false
    /// translated pages on screen so far
    private(set) var shown = 0
    /// PDFKit pages read from their file when they are drawn
    private var files: [PDFDocument] = []
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dualpdf-live-" + UUID().uuidString, isDirectory: true)

    /// Folders from a time the app quit while translating.
    private static let removeLeftovers: Void = {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)) ?? [] where f.lastPathComponent.hasPrefix("dualpdf-live-") {
            try? fm.removeItem(at: f)
        }
    }()

    /// A document on its way from the background to the main thread, used by one of them at a time.
    struct Copy: @unchecked Sendable {
        let document: PDFDocument
    }

    /// The original to start from. Reading the links of all pages takes a while in a long paper.
    nonisolated static func copy(of original: URL) async -> Copy? {
        guard let copy = PDFDocument(url: original), !copy.isLocked || copy.unlock(withPassword: "") else { return nil }
        for i in 0..<copy.pageCount {
            guard let page = copy.page(at: i) else { continue }
            // notes belong to the side they were made on
            page.annotations.filter { AnnotationKind.isUserAnnotation($0) || $0.type == "Popup" }.forEach(page.removeAnnotation)
            LinkBorders.hide(on: page)
        }
        return Copy(document: copy)
    }

    /// Starts from an earlier translation or from a copy of the original.
    init(_ document: PDFDocument, isNew: Bool, readingPage: @escaping () -> Int,
         typeset: @escaping Typeset, show: @escaping Show) {
        self.document = document
        self.isNew = isNew
        self.readingPage = readingPage
        self.typeset = typeset
        self.show = show
        Self.removeLeftovers
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// Paragraphs of `page` were translated; `complete` are the pages that have all of theirs now.
    func add(_ touched: [Int] = [], complete: [Int]) {
        guard !stopped else { return }
        ready.formUnion(complete)
        partly.formUnion(touched)
        partly.subtract(ready)
        if worker == nil, !ready.isEmpty || partly.contains(readingPage()) { worker = Task { await self.work() } }
    }

    /// The reader went to another page: it may have paragraphs that were not worth showing before.
    func moved() { add(complete: []) }

    private func work() async {
        while !stopped {
            let here = readingPage()
            var next = ready.sorted { (abs($0 - here), $0) < (abs($1 - here), $1) }.prefix(6).sorted()
            if partly.contains(here), !next.contains(here) { next = [here] }
            guard !next.isEmpty else { break }
            ready.subtract(next)
            partly.subtract(next)
            let name = "p\(next[0])-\(files.count)"
            let output = folder.appendingPathComponent(name + ".pdf"), layout = folder.appendingPathComponent(name + ".json")
            // a page that fails here is still in the complete document at the end
            guard let translated = try? await typeset(next, output, layout), !stopped, let file = PDFDocument(url: output), file.pageCount == next.count else { continue }
            files.append(file)
            for (k, i) in next.enumerated() {
                guard let page = file.page(at: k)?.copy() as? PDFPage, let old = document.page(at: i) else { continue }
                AnnotationCarrier.carry(from: old, to: page)
                LinkBorders.hide(on: page)
                // this order keeps the scroll position
                document.insert(page, at: i + 1)
                document.removePage(at: i)
            }
            shown += next.count
            show(next, layout, translated)
            // calm enough to read while paragraphs keep coming
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        worker = nil
    }

    /// No more pages from here on.
    func stop() {
        stopped = true
        worker?.cancel()
        // pages may still be drawn from these files until the next document is in place
        let folder = folder
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { try? FileManager.default.removeItem(at: folder) }
    }
}
