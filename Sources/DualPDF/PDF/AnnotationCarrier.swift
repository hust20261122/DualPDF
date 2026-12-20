import PDFKit

/// Takes the reader's notes to another version of a page.
///
/// `PDFAnnotation.copy()` shows up on the new page but is not written to the
/// file, and neither is an annotation moved there. New ones with the same
/// properties are.
enum AnnotationCarrier {
    @discardableResult
    static func carry(from old: PDFPage, to new: PDFPage) -> Int {
        let notes = old.annotations.filter { AnnotationKind.isUserAnnotation($0) }
        for a in notes { new.addAnnotation(duplicate(a, on: old)) }
        return notes.count
    }

    static func duplicate(_ a: PDFAnnotation, on page: PDFPage) -> PDFAnnotation {
        let type = a.type ?? "Highlight"
        let subtype = PDFAnnotationSubtype(rawValue: "/" + type)
        // `a.color` crashes when the file has no color for it
        let color = a.value(forAnnotationKey: .color) as? NSColor
        let n: PDFAnnotation
        switch type {
        case "Highlight", "Underline", "StrikeOut":
            n = PDFAnnotation(bounds: a.bounds, forType: subtype, withProperties: nil)
            n.quadrilateralPoints = a.quadrilateralPoints
        case "Text":
            n = PDFAnnotation(bounds: a.bounds, forType: subtype, withProperties: nil)
            n.iconType = a.iconType
        case "FreeText":
            n = PDFAnnotation(bounds: a.bounds, forType: subtype, withProperties: nil)
            let saved = savedStyle(of: a, on: page)
            n.font = saved?.font ?? a.font
            n.fontColor = saved?.color ?? a.fontColor
            n.alignment = a.alignment
            n.color = .clear
        case "Ink":
            n = PDFAnnotation(bounds: a.bounds, forType: subtype, withProperties: nil)
            for p in a.paths ?? [] { if let p = p.copy() as? NSBezierPath { n.add(p) } }
        case "Square", "Circle":
            n = PDFAnnotation(bounds: a.bounds, forType: subtype, withProperties: nil)
            n.interiorColor = a.interiorColor
        case "Line":
            n = PDFAnnotation(bounds: a.bounds, forType: subtype, withProperties: nil)
            n.startPoint = a.startPoint
            n.endPoint = a.endPoint
            n.startLineStyle = a.startLineStyle
            n.endLineStyle = a.endLineStyle
            n.interiorColor = a.interiorColor
        default:
            return PDFAnnotation(bounds: a.bounds, forType: subtype, withProperties: a.annotationKeyValues)
        }
        if let color { n.color = color }
        if let b = a.border {
            let border = PDFBorder()
            border.lineWidth = b.lineWidth
            border.style = b.style
            border.dashPattern = b.dashPattern
            n.border = border
        }
        n.contents = a.contents
        n.userName = a.userName
        n.modificationDate = a.modificationDate
        return n
    }

    /// PDFKit forgets the font and color of a text box it has read from a file;
    /// they are in its "default appearance", like "/Helvetica 12 Tf 0 0 1 rg".
    private static func savedStyle(of a: PDFAnnotation, on page: PDFPage) -> (font: NSFont?, color: NSColor?)? {
        guard let dictionary = page.pageRef?.dictionary else { return nil }
        var list: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, "Annots", &list), let list else { return nil }
        for i in 0..<CGPDFArrayGetCount(list) {
            var d: CGPDFDictionaryRef?, rect: CGPDFArrayRef?, x: CGPDFReal = 0, y: CGPDFReal = 0
            guard CGPDFArrayGetDictionary(list, i, &d), let d, CGPDFDictionaryGetArray(d, "Rect", &rect), let rect,
                  CGPDFArrayGetNumber(rect, 0, &x), CGPDFArrayGetNumber(rect, 1, &y),
                  abs(x - a.bounds.minX) < 0.1, abs(y - a.bounds.minY) < 0.1 else { continue }
            var string: CGPDFStringRef?, name: UnsafePointer<CChar>?
            let text: String
            if CGPDFDictionaryGetString(d, "DA", &string), let string, let s = CGPDFStringCopyTextString(string) {
                text = s as String
            } else if CGPDFDictionaryGetName(d, "DA", &name), let name {
                // PDFKit writes it as a name, with "#20" for the spaces
                let s = String(cString: name)
                text = s.replacingOccurrences(of: "#", with: "%").removingPercentEncoding ?? s
            } else { continue }
            let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
            var font: NSFont?, color: NSColor?   // PDFKit writes the numbers of the calibrated color
            if let k = words.firstIndex(of: "Tf"), k >= 2, let size = Double(words[k - 1]), size > 0 {
                let name = words[k - 2].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                font = name.hasPrefix(".") ? .systemFont(ofSize: size) : NSFont(name: name, size: size) ?? .systemFont(ofSize: size)
            }
            if let k = words.firstIndex(of: "rg"), k >= 3, let r = Double(words[k - 3]), let g = Double(words[k - 2]), let b = Double(words[k - 1]) {
                color = NSColor(calibratedRed: r, green: g, blue: b, alpha: 1)
            } else if let k = words.firstIndex(of: "g"), k >= 1, let gray = Double(words[k - 1]) {
                color = NSColor(calibratedRed: gray, green: gray, blue: gray, alpha: 1)
            }
            return (font, color)
        }
        return nil
    }
}
