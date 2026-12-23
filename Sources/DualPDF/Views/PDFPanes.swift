import PDFKit
import SwiftUI

/// One PDF view (original or translated).
struct PDFPane: NSViewRepresentable {
    let doc: ReaderDocument
    let pane: Pane
    let document: PDFDocument?
    var pending: [Int: [CGRect]] = [:]
    @Environment(\.readingTheme) private var theme

    func makeNSView(context: Context) -> PaneCanvas {
        let v = doc.view(for: pane)
        v.theme = theme
        v.setFaint(pending, in: document)
        if v.document !== document { v.document = document }
        return .holding(v)
    }

    func updateNSView(_ canvas: PaneCanvas, context: Context) {
        let v = canvas.pdf
        v.theme = theme
        guard !doc.closed else { return }
        v.setFaint(pending, in: document)
        if v.document !== document {
            v.show(document, page: doc.currentPageIndex)
            doc.rewire()
        }
    }
}

/// The line above a page that says which side this is.
struct PaneHeader<Trailing: View>: View {
    let title: String
    let language: String?
    @Environment(\.readingTheme) private var theme
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 7) {
            Text(title).fontWeight(.semibold).foregroundStyle(.primary.opacity(0.82))
            if let language { Text(language).foregroundStyle(.secondary) }
            Spacer()
            trailing().foregroundStyle(.secondary)
        }
        .font(.system(size: 12))
        .lineLimit(1)
        .padding(.horizontal, 22)
        .frame(height: 36)
        .background(theme.canvas)
    }
}

/// Two panes on one desk, or one of them alone. The gap between them is the
/// handle. A side that stays keeps its view when the other one comes or goes.
struct PaneSplit<Left: View, Right: View>: View {
    let mode: ViewMode
    @ViewBuilder let left: Left
    @ViewBuilder let right: Right
    @AppStorage("paneShare") private var share = 0.5
    @ViewState private var hovering = false
    private let gap: CGFloat = 12
    private let least: CGFloat = 240

    var body: some View {
        GeometryReader { geo in
            let room = max(1, geo.size.width - gap)
            let width = min(max(room * share, least), max(least, room - least))
            HStack(spacing: 0) {
                if mode != .translation { left.frame(width: mode == .dual ? width : geo.size.width) }
                if mode == .dual { handle(room) }
                if mode != .original { right.frame(maxWidth: .infinity) }
            }
            .coordinateSpace(.named("panes"))
        }
    }

    private func handle(_ room: CGFloat) -> some View {
        Color.clear
            .frame(width: gap)
            .overlay {
                Capsule().fill(Color.primary.opacity(hovering ? 0.35 : 0.12)).frame(width: 4, height: 40)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .pointerStyle(.columnResize)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("panes")).onChanged { g in
                share = min(0.8, max(0.2, (g.location.x - gap / 2) / room))
            })
            .onTapGesture(count: 2) { share = 0.5 }
            .help("拖动调整两侧宽度，双击恢复对半")
            .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

struct DualPaneView: View {
    let doc: ReaderDocument
    @Environment(\.readingTheme) private var theme

    var body: some View {
        PaneSplit(mode: doc.viewMode) {
            OriginalPane(doc: doc)
        } right: {
            TranslatedPane(doc: doc)
        }
        .background(theme.canvas)
        .overlay(alignment: .bottom) { DockArea(doc: doc, dock: doc.dock) }
    }
}

/// "3 / 15", and the way back after following a link.
private struct PageNumber: View {
    let doc: ReaderDocument

    var body: some View {
        HStack(spacing: 14) {
            if let past = doc.pastPlaces.last {
                Button { doc.goBack() } label: {
                    Label("返回第 \(past.page + 1) 页", systemImage: "arrow.uturn.backward")
                        .font(.system(size: 11.5, weight: .medium))
                        .imageScale(.small)
                }
                .buttonStyle(QuietButtonStyle())
                .help("回到跳转之前的位置 ⌘[")
                .transition(.opacity)
            }
            Text("\(doc.currentPageIndex + 1) / \(doc.pageCount)").monospacedDigit()
                .accessibilityLabel("第 \(doc.currentPageIndex + 1) 页，共 \(doc.pageCount) 页")
        }
        .animation(.easeOut(duration: 0.15), value: doc.pastPlaces.isEmpty)
    }
}

private struct OriginalPane: View {
    let doc: ReaderDocument

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(title: "原文", language: doc.sourceLanguageName) { PageNumber(doc: doc) }
            PDFPane(doc: doc, pane: .original, document: doc.original)
        }
    }
}

private struct TranslatedPane: View {
    let doc: ReaderDocument

    var body: some View {
        VStack(spacing: 0) {
            TranslatedHeader(doc: doc)
            if doc.translated != nil {
                PDFPane(doc: doc, pane: .translated, document: doc.translated, pending: doc.pending)
                    .overlay(alignment: .top) { WaitingHere(doc: doc) }
            } else {
                TranslatePlaceholder(doc: doc)
            }
        }
    }
}

private struct TranslatedHeader: View {
    let doc: ReaderDocument
    @AppStorage(SettingsKey.targetLang) private var targetLang = "zh-Hans"

    /// Translating again while the previous translation is being read.
    private var updating: (stage: String, fraction: Double?)? {
        if doc.translated != nil, case .running(let stage, let fraction) = doc.phase { return (stage, fraction) }
        return nil
    }

    var body: some View {
        PaneHeader(title: "译文", language: Languages.name(doc.translatedLang ?? targetLang)) {
            HStack(spacing: 14) {
                if let updating {
                    Text([updating.stage, doc.timeLeft].compactMap { $0 }.joined(separator: " · ")).monospacedDigit()
                } else {
                    Menu {
                        DocumentTypePicker(doc: doc).pickerStyle(.inline)
                    } label: {
                        Text(doc.documentType == .auto ? (doc.detectedType?.title ?? "自动识别类型") : doc.documentType.title)
                    }
                    .menuStyle(.borderlessButton)
                    .tint(.secondary)
                    .fixedSize()
                    .help("文档类型决定翻译风格，改了之后重新翻译生效")
                }
                if doc.viewMode == .translation { PageNumber(doc: doc) }
            }
        }
        // progress as a line: a banner would cover what is being read
        .overlay(alignment: .bottom) {
            if let updating { ProgressLine(fraction: updating.fraction) }
        }
    }
}

/// Nothing of the page being read is translated yet.
private struct WaitingHere: View {
    let doc: ReaderDocument

    var body: some View {
        let waiting = !doc.pending.isEmpty && doc.pending[doc.currentPageIndex] != nil && !doc.startedPages.contains(doc.currentPageIndex)
        ZStack {
            if waiting { PagePending().padding(.top, 14).transition(.opacity) }
        }
        .animation(.easeOut(duration: 0.2), value: waiting)
    }
}

/// Over a page whose translation is on its way.
private struct PagePending: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("正在翻译这一页").font(.system(size: 12.5, weight: .medium))
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
        .floatingSurface(radius: 17)
        .allowsHitTesting(false)
    }
}

struct ProgressLine: View {
    let fraction: Double?
    @Environment(\.readingTheme) private var theme

    var body: some View {
        GeometryReader { geo in
            Capsule().fill(theme.accent.opacity(0.18))
            Capsule().fill(theme.accent).frame(width: geo.size.width * max(0.02, fraction ?? 0.02))
        }
        .frame(height: 3)
        .padding(.horizontal, 22)
        .animation(.easeOut(duration: 0.3), value: fraction)
    }
}
