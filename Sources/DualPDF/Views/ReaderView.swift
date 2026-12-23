import PDFKit
import SwiftUI

struct ReaderView: View {
    @Bindable var doc: ReaderDocument
    @Environment(\.readingTheme) private var theme
    @ViewState private var columnVisibility: NavigationSplitViewVisibility =
        UserDefaults.standard.bool(forKey: SettingsKey.sidebarOpen) ? .all : .detailOnly

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(doc: doc)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 400)
        } detail: {
            DualPaneView(doc: doc)
        }
        .navigationTitle(doc.title)
        .navigationDocument(doc.url)
        .toolbar { toolbar }
        .toolbarBackground(theme.toolbar.map(AnyShapeStyle.init) ?? AnyShapeStyle(.bar), for: .windowToolbar)
        .toolbarBackground(theme.toolbar == nil ? .automatic : .visible, for: .windowToolbar)
        .focusedSceneValue(\.reader, doc)
        .onChange(of: doc.sidebarTab) { if columnVisibility == .detailOnly { columnVisibility = .all } }
        .onChange(of: doc.focusSearch) { if doc.focusSearch { columnVisibility = .all } }
        .onChange(of: columnVisibility) { UserDefaults.standard.set(columnVisibility != .detailOnly, forKey: SettingsKey.sidebarOpen) }
        .onDisappear { doc.close() }
        .alert("提示", isPresented: Binding(get: { doc.notice.map { !ReaderDocument.quietNotices.contains($0) } ?? false },
                                          set: { if !$0 { doc.notice = nil } })) {
            Button("好") { doc.notice = nil }
        } message: {
            Text(doc.notice ?? "")
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("视图", selection: $doc.viewMode) {
                ForEach(ViewMode.allCases) { m in
                    Text(m.shortTitle).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 190)
            .help("原文 ⌘1 · 双栏对照 ⌘2 · 译文 ⌘3")
        }
        ToolbarItem(placement: .primaryAction) {
            Button { doc.beginSearch() } label: { Label("搜索", systemImage: "magnifyingglass") }
                .help("在原文和译文中搜索 ⌘F")
        }
        ToolbarItem(placement: .primaryAction) {
            ThemeSwatches()
        }
        ToolbarItem(placement: .primaryAction) {
            TranslateButton(doc: doc)
        }
    }
}

/// The reading themes as three scraps of paper.
struct ThemeSwatches: View {
    @AppStorage(SettingsKey.readingTheme) private var theme = ReadingTheme.paper

    var body: some View {
        HStack(spacing: 5) {
            ForEach(ReadingTheme.allCases) { t in
                Button { theme = t } label: {
                    Circle()
                        .fill(t.sheet.gradient)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.75))
                        .overlay(Text("文").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(t.ink.opacity(0.72)))
                        .frame(width: 19, height: 19)
                        .padding(2.5)
                        .overlay(Circle().strokeBorder(theme == t ? theme.accent : .clear, lineWidth: 1.75))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("阅读主题：\(t.longTitle)")
                .accessibilityLabel("阅读主题：\(t.longTitle)")
                .accessibilityAddTraits(theme == t ? .isSelected : [])
            }
        }
        .padding(.horizontal, 6)
    }
}

struct ColorDots: View {
    @Binding var selection: AnnotationColor
    @Environment(\.readingTheme) private var theme

    var body: some View {
        HStack(spacing: 5) {
            ForEach(AnnotationColor.allCases) { c in
                Circle()
                    .fill(c.swatch)
                    .overlay(Circle().stroke(c.strokeSwatch.opacity(0.7), lineWidth: 1))
                    .frame(width: 15, height: 15)
                    .padding(2)
                    .overlay(Circle().stroke(selection == c ? theme.accent : .clear, lineWidth: 1.5))
                    .contentShape(Circle())
                    .onTapGesture { selection = c }
                    .help(c.title)
            }
        }
    }
}

struct TranslateButton: View {
    let doc: ReaderDocument
    @Environment(\.readingTheme) private var theme

    var body: some View {
        if case .running(_, let fraction) = doc.phase {
            // the button itself fills up
            Button { doc.cancelTranslation() } label: {
                HStack(spacing: 8) {
                    Text(fraction.map { "翻译中 \(Int($0 * 100))%" } ?? "准备中…").monospacedDigit()
                    Image(systemName: "stop.fill").font(.system(size: 9))
                }
                .padding(.horizontal, 12)
                .frame(minWidth: 112)
            }
            .buttonStyle(FilledSegmentStyle())
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .background {
                GeometryReader { geo in
                    theme.accentFill.opacity(0.55)
                    theme.accentFill.frame(width: geo.size.width * (fraction ?? 0))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .fixedSize()
            .help("停止翻译 ⌘.")
            .accessibilityLabel("停止翻译")
        } else {
            // drawn by hand: the toolbar ignores prominent styles on menu buttons
            HStack(spacing: 0) {
                Button { doc.translate() } label: {
                    Label("翻译", systemImage: "translate")
                        .labelStyle(.titleAndIcon)
                        .padding(.leading, 10).padding(.trailing, 8)
                }
                .help("翻译全文（⇧⌘T）；已翻译过的段落会直接用缓存")
                Rectangle().fill(.white.opacity(0.28)).frame(width: 1, height: 14)
                Menu {
                    Button("翻译全文") { doc.translate() }
                    Button("只翻译当前页") { doc.translateCurrentPage() }
                    Button("重新翻译（忽略缓存）") { doc.translate(ignoreCache: true) }
                    DocumentTypePicker(doc: doc)
                    Divider()
                    Button("导出译文 PDF…") { doc.exportTranslated() }.disabled(doc.translated == nil)
                    Button("导出双语对照 PDF（左右并排）…") { doc.exportBilingual(alternate: false) }.disabled(doc.translated == nil)
                    Button("导出双语对照 PDF（逐页交替）…") { doc.exportBilingual(alternate: true) }.disabled(doc.translated == nil)
                    Divider()
                    Button("在 Finder 中显示译文") { doc.revealStorage() }.disabled(doc.translated == nil)
                } label: {
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).frame(width: 22)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .help("文档类型、只翻译当前页、导出")
                .accessibilityLabel("翻译和导出选项")
            }
            .buttonStyle(FilledSegmentStyle())
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .background(theme.accentFill.gradient)
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(
                LinearGradient(colors: [.white.opacity(0.3), .clear], startPoint: .top, endPoint: .center), lineWidth: 1).allowsHitTesting(false))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .fixedSize()
        }
    }
}

private struct FilledSegmentStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(height: 28)
            .background(Color.black.opacity(configuration.isPressed ? 0.18 : 0))
            .contentShape(Rectangle())
    }
}

/// "文档类型" submenu: the engine's guess or a fixed type, remembered per document.
struct DocumentTypePicker: View {
    let doc: ReaderDocument

    var body: some View {
        Picker("文档类型", selection: Binding(get: { doc.documentType }, set: { doc.setDocumentType($0) })) {
            ForEach(DocumentType.allCases) { t in
                Text(t == .auto ? doc.autoTypeTitle : t.title).tag(t)
            }
        }
        .help("影响翻译风格：论文重术语准确，人文社科和文学重行文自然并参考上文。改了之后点“翻译全文”生效")
    }
}
