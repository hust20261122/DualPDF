import Foundation
import PDFKit

/// The text of one page, prepared for searching.
///
/// Letters lose case and accents, ligatures are taken apart, words divided at
/// the end of a line are joined, and a line break in Chinese text disappears:
/// what is one word to the reader is found, however the page was set.
struct SearchablePage: Sendable {
    let text: String
    private let units: [UInt16]
    /// where each unit comes from in `text` (UTF-16)
    private let origin: [Int32]

    init(_ text: String) {
        self.text = text
        (units, origin) = Self.normalize(text)
    }

    /// What to look for, prepared like the text. Empty when there is nothing to find.
    static func query(_ text: String) -> [UInt16] {
        normalize(text.trimmingCharacters(in: .whitespacesAndNewlines)).units
    }

    /// The places of a prepared query in `text`.
    func find(_ query: [UInt16]) -> [NSRange] {
        guard let first = query.first, units.count >= query.count else { return [] }
        var out: [NSRange] = []
        units.withUnsafeBufferPointer { u in
            query.withUnsafeBufferPointer { q in
                var i = 0
                let last = u.count - q.count
                while i <= last {
                    if u[i] == first, memcmp(u.baseAddress! + i, q.baseAddress!, q.count * 2) == 0 {
                        let from = Int(origin[i])
                        out.append(NSRange(location: from, length: Int(origin[i + q.count - 1]) + 1 - from))
                        i += q.count
                    } else {
                        i += 1
                    }
                }
            }
        }
        return out
    }

    private static func isLetter(_ c: UInt16) -> Bool {
        (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0xC0 && c <= 0x24F) || (c >= 0x370 && c <= 0x52F) || (c >= 0xFB00 && c <= 0xFB06)
    }
    private static func isSpace(_ c: UInt16) -> Bool { c == 0x20 || (c >= 0x09 && c <= 0x0D) || c == 0xA0 || c == 0x3000 || (c >= 0x2000 && c <= 0x200B) || c == 0x2028 || c == 0x2029 }
    /// Chinese and Japanese characters and punctuation: written without spaces.
    private static func isDense(_ c: UInt16) -> Bool { (c >= 0x3001 && c <= 0x30FF) || (c >= 0x3400 && c <= 0x9FFF) || (c >= 0xF900 && c <= 0xFAFF) || (c >= 0xFF01 && c <= 0xFF60) }

    private static func normalize(_ text: String) -> (units: [UInt16], origin: [Int32]) {
        let s = Array(text.utf16)
        var units: [UInt16] = [], origin: [Int32] = []
        units.reserveCapacity(s.count)
        origin.reserveCapacity(s.count)
        func add(_ c: UInt16, _ i: Int) { units.append(c); origin.append(Int32(i)) }
        var i = 0
        while i < s.count {
            let c = s[i]
            if c >= 0x61 && c <= 0x7A || c >= 0x30 && c <= 0x39 || c >= 0x4E00 && c <= 0x9FFF {
                add(c, i)
            } else if c >= 0x41 && c <= 0x5A {
                add(c + 32, i)
            } else if isSpace(c) {
                var end = i
                while end + 1 < s.count, isSpace(s[end + 1]) { end += 1 }
                let between = i > 0 && end + 1 < s.count
                if between, !(isDense(s[i - 1]) && isDense(s[end + 1])) { add(0x20, i) }
                i = end
            } else if c == 0x2D || c == 0x2010 || c == 0x2011 || c == 0xAD || c == 0x02 {
                // between letters, also across a line break, it does not count: "atten-tion", "self-attention"
                var next = i + 1
                while next < s.count, isSpace(s[next]) { next += 1 }
                if i > 0, next < s.count, isLetter(s[i - 1]), isLetter(s[next]), next == i + 1 || s[(i + 1)..<next].contains(where: { $0 == 0x0A || $0 == 0x0D }) {
                    i = next - 1
                } else {
                    add(c == 0x2D ? c : 0x2D, i)
                }
            } else if c < 0x80 {
                add(c, i)
            } else if c == 0x2018 || c == 0x2019 {
                add(0x27, i)
            } else if c == 0x201C || c == 0x201D {
                add(0x22, i)
            } else {
                // accents, ligatures, full-width and other letters
                var end = i
                if UTF16.isLeadSurrogate(c), i + 1 < s.count { end += 1 }
                let piece = String(decoding: s[i...end], as: UTF16.self)
                if c >= 0x300 && c <= 0x36F { i = end + 1; continue }     // a loose accent
                let plain = (c >= 0xFB00 && c <= 0xFB06 ? piece.precomposedStringWithCompatibilityMapping : piece)
                    .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                for u in plain.utf16 { add(u, i) }
                i = end
            }
            i += 1
        }
        return (units, origin)
    }

    /// The words around a place, for the list of results.
    func context(of range: NSRange, before: Int = 28, after: Int = 44) -> (before: String, match: String, after: String) {
        let s = text as NSString
        let from = max(0, range.location - before), to = min(s.length, NSMaxRange(range) + after)
        let full = s.rangeOfComposedCharacterSequences(for: NSRange(location: from, length: to - from))
        func flat(_ r: NSRange) -> String { s.substring(with: r).replacingOccurrences(of: "\n", with: " ") }
        var head = flat(NSRange(location: full.location, length: range.location - full.location))
        var tail = flat(NSRange(location: NSMaxRange(range), length: NSMaxRange(full) - NSMaxRange(range)))
        if full.location > 0 {
            // whole words, in scripts that have spaces
            if let sp = head.firstIndex(of: " "), sp != head.startIndex { head = String(head[head.index(after: sp)...]) }
            head = "…" + head
        }
        if NSMaxRange(full) < s.length {
            if let sp = tail.lastIndex(of: " "), sp != tail.startIndex { tail = String(tail[..<sp]) }
            tail += "…"
        }
        return (head, flat(range), tail)
    }
}
