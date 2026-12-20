import AppKit
import PDFKit
import SwiftUI

enum AnnotationTool: String, CaseIterable, Identifiable {
    case select, highlight, underline, strikeout, note, text, ink, rectangle, eraser
    var id: String { rawValue }

    var title: String {
        switch self {
        case .select: return "选择"
        case .highlight: return "高亮"
        case .underline: return "下划线"
        case .strikeout: return "删除线"
        case .note: return "便签"
        case .text: return "文本框"
        case .ink: return "画笔"
        case .rectangle: return "矩形框"
        case .eraser: return "橡皮擦"
        }
    }

    var symbol: String {
        switch self {
        case .select: return "cursorarrow"
        case .highlight: return "highlighter"
        case .underline: return "underline"
        case .strikeout: return "strikethrough"
        case .note: return "note.text"
        case .text: return "character.textbox"
        case .ink: return "pencil.tip"
        case .rectangle: return "rectangle"
        case .eraser: return "eraser"
        }
    }

    /// Used with ⌃⌘.
    var key: KeyEquivalent {
        switch self {
        case .select: return "a"
        case .highlight: return "h"
        case .underline: return "u"
        case .strikeout: return "x"
        case .note: return "n"
        case .text: return "t"
        case .ink: return "d"
        case .rectangle: return "r"
        case .eraser: return "e"
        }
    }

    var hint: String {
        switch self {
        case .select: return "选择文字后右键可高亮、批注或翻译；点击便签/文本框可编辑"
        case .highlight: return "高亮模式：拖选文字即可高亮　Esc 退出"
        case .underline: return "下划线模式：拖选文字即可添加下划线　Esc 退出"
        case .strikeout: return "删除线模式：拖选文字即可添加删除线　Esc 退出"
        case .note: return "便签模式：点击页面放置便签　Esc 退出"
        case .text: return "文本框模式：点击页面添加文字　Esc 退出"
        case .ink: return "画笔模式：按住拖动自由书写　Esc 退出"
        case .rectangle: return "矩形框模式：拖动框选区域　Esc 退出"
        case .eraser: return "橡皮擦：点击或划过批注即可删除　Esc 退出"
        }
    }

    var markupSubtype: PDFAnnotationSubtype? {
        switch self {
        case .highlight: return .highlight
        case .underline: return .underline
        case .strikeout: return .strikeOut
        default: return nil
        }
    }

    var usesColor: Bool { self != .select && self != .eraser }

    var usesCrosshair: Bool { [.note, .text, .ink, .rectangle].contains(self) }
}

enum AnnotationColor: String, CaseIterable, Identifiable {
    case yellow, green, blue, pink, purple, red
    var id: String { rawValue }

    var title: String {
        switch self {
        case .yellow: return "黄色"
        case .green: return "绿色"
        case .blue: return "蓝色"
        case .pink: return "粉色"
        case .purple: return "紫色"
        case .red: return "红色"
        }
    }

    /// Soft colour for highlights (PDF viewers multiply it over the text).
    var highlight: NSColor {
        switch self {
        case .yellow: return NSColor(srgbRed: 1.00, green: 0.89, blue: 0.30, alpha: 1)
        case .green: return NSColor(srgbRed: 0.62, green: 0.90, blue: 0.52, alpha: 1)
        case .blue: return NSColor(srgbRed: 0.60, green: 0.80, blue: 1.00, alpha: 1)
        case .pink: return NSColor(srgbRed: 1.00, green: 0.66, blue: 0.80, alpha: 1)
        case .purple: return NSColor(srgbRed: 0.80, green: 0.70, blue: 1.00, alpha: 1)
        case .red: return NSColor(srgbRed: 1.00, green: 0.55, blue: 0.52, alpha: 1)
        }
    }

    /// Strong colour for lines, ink, shapes and text.
    var stroke: NSColor {
        switch self {
        case .yellow: return NSColor(srgbRed: 0.93, green: 0.65, blue: 0.00, alpha: 1)
        case .green: return NSColor(srgbRed: 0.13, green: 0.62, blue: 0.25, alpha: 1)
        case .blue: return NSColor(srgbRed: 0.10, green: 0.45, blue: 0.95, alpha: 1)
        case .pink: return NSColor(srgbRed: 0.90, green: 0.25, blue: 0.55, alpha: 1)
        case .purple: return NSColor(srgbRed: 0.50, green: 0.30, blue: 0.90, alpha: 1)
        case .red: return NSColor(srgbRed: 0.88, green: 0.15, blue: 0.15, alpha: 1)
        }
    }

    var swatch: Color { Color(nsColor: highlight) }
    var strokeSwatch: Color { Color(nsColor: stroke) }

    func color(for subtype: PDFAnnotationSubtype) -> NSColor {
        subtype == .highlight ? highlight : stroke
    }
}

enum AnnotationKind {
    static func isUserAnnotation(_ a: PDFAnnotation) -> Bool {
        guard let t = a.type else { return false }
        return !["Link", "Widget", "Popup"].contains(t)
    }

    static func displayName(_ a: PDFAnnotation) -> String {
        switch a.type ?? "" {
        case "Highlight": return "高亮"
        case "Underline": return "下划线"
        case "StrikeOut": return "删除线"
        case "Text": return "便签"
        case "FreeText": return "文本框"
        case "Ink": return "手写"
        case "Square": return "矩形框"
        case "Circle": return "圆形"
        default: return a.type ?? "批注"
        }
    }

    static func symbol(_ a: PDFAnnotation) -> String {
        switch a.type ?? "" {
        case "Highlight": return "highlighter"
        case "Underline": return "underline"
        case "StrikeOut": return "strikethrough"
        case "Text": return "note.text"
        case "FreeText": return "character.textbox"
        case "Ink": return "pencil.tip"
        case "Square": return "rectangle"
        case "Circle": return "circle"
        default: return "bookmark"
        }
    }

    static func isMarkup(_ a: PDFAnnotation) -> Bool {
        ["Highlight", "Underline", "StrikeOut"].contains(a.type ?? "")
    }

    /// Rectangles (page space) covered by a markup annotation's quad points.
    static func markupRects(_ a: PDFAnnotation) -> [CGRect] {
        guard let quads = a.quadrilateralPoints, quads.count >= 4 else { return [a.bounds] }
        var rects: [CGRect] = []
        let o = a.bounds.origin
        var i = 0
        while i + 3 < quads.count {
            let pts = quads[i..<(i + 4)].map { $0.pointValue }
            let xs = pts.map(\.x), ys = pts.map(\.y)
            rects.append(CGRect(x: o.x + xs.min()!, y: o.y + ys.min()!,
                                width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!))
            i += 4
        }
        return rects
    }

    /// The document text under a markup annotation.
    static func markedText(_ a: PDFAnnotation, on page: PDFPage) -> String {
        guard isMarkup(a) else { return "" }
        let parts = markupRects(a).compactMap { page.selection(for: $0.insetBy(dx: 0.5, dy: 1))?.string }
        return parts.joined(separator: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
