import CoreGraphics
import Foundation

/// What to translate next. The page being read comes first, then the pages
/// after it, then the ones before it; asked again for every request, so the
/// translation follows the reader through the document.
struct TranslationQueue {
    struct Paragraph {
        let id: String
        let page: Int
        let text: String
        /// page points, origin at the top left
        var box = CGRect.zero
    }

    /// last one first
    private(set) var waiting: [Int: [Paragraph]] = [:]
    /// paragraphs of each page without a result yet, waiting or on their way
    private(set) var open: [Int: Int] = [:]
    private var running = 0
    private var runningCost = 0

    /// Paragraphs per request, and characters.
    let maxItems: Int
    let maxChars: Int
    /// Tokens the running requests may need together (the model's memory).
    let budget: Int

    init(_ paragraphs: [Paragraph], maxItems: Int, maxChars: Int, budget: Int = .max) {
        self.maxItems = maxItems
        self.maxChars = maxChars
        self.budget = budget
        for p in paragraphs {
            waiting[p.page, default: []].append(p)
            open[p.page, default: 0] += 1
        }
        for page in waiting.keys { waiting[page]?.reverse() }
    }

    var isEmpty: Bool { waiting.isEmpty }

    /// Prompt and translation together, roughly; other scripts need more than one token a character.
    static func cost(_ text: String) -> Int {
        let ascii = text.utf8.reduce(0) { $0 + ($1 < 128 ? 1 : 0) }
        return 120 + ascii * 6 / 10 + (text.utf8.count - ascii) * 6 / 10
    }

    /// nil when there is nothing to do right now (or at all, see `isEmpty`).
    mutating func next(reading here: Int) -> [Paragraph]? {
        guard !waiting.isEmpty else { return nil }
        let pages = waiting.keys.sorted { a, b in
            (a < here ? 1 : 0, abs(a - here)) < (b < here ? 1 : 0, abs(b - here))
        }
        var batch: [Paragraph] = []
        var chars = 0, cost = 0
        filling: for page in pages {
            while let p = waiting[page]?.last {
                let c = Self.cost(p.text)
                if !batch.isEmpty, batch.count >= maxItems || chars + p.text.count > maxChars { break filling }
                if running > 0 || !batch.isEmpty, runningCost + cost + c > budget { break filling }
                batch.append(p)
                chars += p.text.count
                cost += c
                waiting[page]?.removeLast()
                if waiting[page]?.isEmpty == true { waiting[page] = nil }
            }
        }
        guard !batch.isEmpty else { return nil }
        running += 1
        runningCost += cost
        return batch
    }

    /// The request was given up: its paragraphs are the next ones of their pages.
    mutating func putBack(_ batch: [Paragraph]) {
        running -= 1
        runningCost -= batch.reduce(0) { $0 + Self.cost($1.text) }
        for p in batch.reversed() { waiting[p.page, default: []].append(p) }
    }

    /// Returns the pages that are complete now.
    mutating func finished(_ batch: [Paragraph]) -> [Int] {
        running -= 1
        runningCost -= batch.reduce(0) { $0 + Self.cost($1.text) }
        var complete: [Int] = []
        for p in batch {
            open[p.page, default: 1] -= 1
            if open[p.page] == 0 { open[p.page] = nil; complete.append(p.page) }
        }
        return complete
    }
}
