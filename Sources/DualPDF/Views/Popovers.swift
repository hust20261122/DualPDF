import AppKit
import PDFKit
import SwiftUI

// MARK: - Annotation editor (notes, text boxes, comments on highlights)

@MainActor
final class AnnotationEditorModel: ObservableObject {
    let annotation: PDFAnnotation
    let page: PDFPage
    @Published var text: String {
        didSet {
            guard text != oldValue else { return }
            annotation.contents = text
            onChange?()
        }
    }
    @Published var fontSize: Double {
        didSet {
            guard annotation.type == "FreeText", fontSize != oldValue else { return }
            annotation.font = NSFont.systemFont(ofSize: fontSize)
            onChange?()
        }
    }
    var onChange: (() -> Void)?
    var onDelete: (() -> Void)?
    var onRecolor: ((AnnotationColor) -> Void)?

    init(annotation: PDFAnnotation, page: PDFPage) {
        self.annotation = annotation
        self.page = page
        self.text = annotation.contents ?? ""
        self.fontSize = Double(annotation.font?.pointSize ?? 12)
    }

    var title: String {
        switch annotation.type ?? "" {
        case "Text": return "便签"
        case "FreeText": return "文本框"
        default: return "\(AnnotationKind.displayName(annotation))备注"
        }
    }

    var quote: String { AnnotationKind.markedText(annotation, on: page) }
}

struct AnnotationEditorView: View {
    @ObservedObject var model: AnnotationEditorModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(model.title, systemImage: AnnotationKind.symbol(model.annotation))
                    .font(.headline)
                Spacer()
                if let name = model.annotation.userName, !name.isEmpty {
                    Text(name).font(.caption).foregroundStyle(.secondary)
                }
            }
            if !model.quote.isEmpty {
                Text("“\(model.quote)”")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .padding(.leading, 8)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Color(nsColor: model.annotation.color)).frame(width: 3)
                    }
            }
            TextEditor(text: $model.text)
                .font(.body)
                .focused($focused)
                .frame(width: 300, height: 120)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
            HStack(spacing: 6) {
                ForEach(AnnotationColor.allCases) { c in
                    Button { model.onRecolor?(c) } label: {
                        Circle().fill(model.annotation.type == "FreeText" ? c.strokeSwatch : c.swatch)
                            .frame(width: 16, height: 16)
                            .overlay(Circle().stroke(Color.primary.opacity(0.25)))
                    }
                    .buttonStyle(.plain)
                    .help(c.title)
                }
                if model.annotation.type == "FreeText" {
                    Divider().frame(height: 16)
                    Stepper("字号 \(Int(model.fontSize))", value: $model.fontSize, in: 6...48)
                        .font(.caption)
                }
                Spacer()
                Button(role: .destructive) { model.onDelete?() } label: {
                    Image(systemName: "trash")
                }
                .help("删除批注")
            }
        }
        .padding(14)
        .onAppear { focused = true }
    }
}

// MARK: - Quick translation popover

struct QuickTranslateView: View {
    let text: String
    @ViewState private var result: String?
    @ViewState private var resultHeight: CGFloat = 0
    @ViewState private var error: String?

    private var cleaned: String {
        var s = text.replacingOccurrences(of: "-\n", with: "")
        s = s.replacingOccurrences(of: "\n", with: " ")
        return s.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(cleaned)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(5)
                .textSelection(.enabled)
            Divider()
            if let result {
                ScrollView {
                    Text(result)
                        .font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { resultHeight = $0 }
                }
                // a scroll view has no height of its own: the popover would squeeze it to nothing
                .frame(height: min(max(resultHeight, 20), 260))
                HStack {
                    Spacer()
                    Button("复制译文") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result, forType: .string)
                    }
                }
            } else if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("翻译中…").foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(width: 380)
        .task { await run() }
    }

    private func run() async {
        do {
            let settings = TranslationSettings.current()
            let translator = try await TranslatorFactory.make(settings)
            let out = try await translator.translate([cleaned], context: TranslatorFactory.context(for: settings))
            if let first = out.first, let first { result = first } else { error = "没有得到译文" }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
