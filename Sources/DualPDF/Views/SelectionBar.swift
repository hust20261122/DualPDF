import SwiftUI

/// The small bar next to selected text.
struct SelectionBar: View {
    enum Action {
        case highlight(AnnotationColor), underline, note, translate, copy
    }

    let current: AnnotationColor
    let theme: ReadingTheme
    let perform: (Action) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(AnnotationColor.allCases) { c in
                Button { perform(.highlight(c)) } label: {
                    Circle()
                        .fill(c.swatch)
                        .overlay(Circle().stroke(c.strokeSwatch.opacity(0.7), lineWidth: 1))
                        .frame(width: 15, height: 15)
                        .padding(2.5)
                        .overlay(Circle().stroke(current == c ? theme.accent : .clear, lineWidth: 1.5))
                        .padding(1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("用\(c.title)高亮")
                .accessibilityLabel("\(c.title)高亮")
            }
            Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1, height: 16).padding(.horizontal, 4)
            button("underline", "下划线", .underline)
            button("text.bubble", "高亮并写备注", .note)
            button("translate", "翻译所选文字", .translate)
            button("doc.on.doc", "复制", .copy)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .floatingSurface(radius: 12, lift: 0.75)
        .padding(Self.shadowRoom)
        .environment(\.readingTheme, theme)
        .fixedSize()
    }

    /// Transparent border that keeps the shadow from being clipped.
    static let shadowRoom: CGFloat = 16

    private func button(_ symbol: String, _ title: String, _ action: Action) -> some View {
        Button { perform(action) } label: { Image(systemName: symbol) }
            .buttonStyle(DockButtonStyle(width: 29))
            .help(title)
            .accessibilityLabel(title)
    }
}
