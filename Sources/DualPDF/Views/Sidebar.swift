import PDFKit
import SwiftUI

struct SidebarView: View {
    let doc: ReaderDocument
    @Environment(\.readingTheme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(SidebarTab.allCases) { tab in
                    SidebarTabButton(tab: tab, selected: doc.sidebarTab == tab) { doc.sidebarTab = tab }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 10)
            switch doc.sidebarTab {
            case .thumbnails: ThumbnailSidebar(doc: doc)
            case .outline: OutlineSidebar(doc: doc)
            case .annotations: AnnotationSidebar(doc: doc)
            case .search: SearchSidebar(doc: doc)
            }
        }
        .frame(minWidth: 200, maxHeight: .infinity, alignment: .top)
        .background(theme.sidebar.ignoresSafeArea())
    }
}

private struct SidebarTabButton: View {
    let tab: SidebarTab
    let selected: Bool
    let pick: () -> Void
    @ViewState private var hovering = false
    @Environment(\.readingTheme) private var theme

    var body: some View {
        Button(action: pick) {
            VStack(spacing: 3) {
                Image(systemName: tab.symbol).font(.system(size: 14, weight: .medium)).symbolRenderingMode(.hierarchical).frame(height: 17)
                Text(tab.title).font(.system(size: 10, weight: selected ? .semibold : .regular))
            }
            .foregroundStyle(selected ? theme.accent : Color.primary.opacity(0.62))
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .background(selected ? theme.accent.opacity(0.13) : Color.primary.opacity(hovering ? 0.05 : 0),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// An empty list: what will be here, and how to get it there.
private struct SidebarNote: View {
    let symbol: String
    let title: String
    let text: String

    var body: some View {
        VStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 26, weight: .light)).foregroundStyle(.tertiary).padding(.bottom, 4)
            Text(title).font(.system(size: 13, weight: .semibold))
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 60)
    }
}

/// Rows that light up under the pointer.
private struct RowBackground: ViewModifier {
    var selected = false
    @ViewState private var hovering = false
    @Environment(\.readingTheme) private var theme

    func body(content: Content) -> some View {
        content
            .background(selected ? theme.accent.opacity(0.13) : Color.primary.opacity(hovering ? 0.05 : 0),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

// MARK: - Thumbnails

/// Small pages in the colors of the reading theme, drawn as they are needed.
@MainActor
final class ThumbnailStore {
    private let cache = { let c = NSCache<NSString, NSImage>(); c.totalCostLimit = 48 << 20; return c }()
    private static let queue = DispatchQueue(label: "dualpdf.thumbnails", qos: .userInitiated)

    func image(of page: PDFPage, key: String, theme: ReadingTheme) async -> NSImage? {
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let image: NSImage? = await withCheckedContinuation { done in
            Self.queue.async { done.resume(returning: Self.draw(page, theme: theme)) }
        }
        if let image, let pixels = image.representations.first {
            cache.setObject(image, forKey: key as NSString, cost: pixels.pixelsWide * pixels.pixelsHigh * 4)
        }
        return image
    }

    private nonisolated static func draw(_ page: PDFPage, theme: ReadingTheme) -> NSImage? {
        let plain = page.thumbnail(of: CGSize(width: 300, height: 400), for: .cropBox)
        guard theme != .paper, let cg = plain.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let context = CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return plain }
        let area = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
        theme.draw(in: context) { $0.draw(cg, in: area) }
        return context.makeImage().map { NSImage(cgImage: $0, size: plain.size) } ?? plain
    }
}

struct ThumbnailSidebar: View {
    let doc: ReaderDocument
    @ViewState private var store = ThumbnailStore()

    private var shown: PDFDocument { doc.viewMode == .translation ? (doc.translated ?? doc.original) : doc.original }

    var body: some View {
        let pages = shown
        ScrollViewReader { reader in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 132, maximum: 190), spacing: 14)], spacing: 16) {
                    ForEach(0..<pages.pageCount, id: \.self) { i in
                        if let page = pages.page(at: i) { Thumbnail(doc: doc, page: page, index: i, store: store).id(i) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .background(Follower(doc: doc, reader: reader))
        }
    }

    /// Keeps the current page in view. A view of its own, so that turning a page
    /// does not lay out the grid again.
    private struct Follower: View {
        let doc: ReaderDocument
        let reader: ScrollViewProxy

        var body: some View {
            Color.clear
                .onAppear { reader.scrollTo(doc.currentPageIndex, anchor: .center) }
                .onChange(of: doc.currentPageIndex) {
                    withAnimation(.easeOut(duration: 0.2)) { reader.scrollTo(doc.currentPageIndex) }
                }
        }
    }
}

private struct Thumbnail: View {
    let doc: ReaderDocument
    let page: PDFPage
    let index: Int
    let store: ThumbnailStore
    @ViewState private var image: NSImage?
    @ViewState private var hovering = false
    @Environment(\.readingTheme) private var theme

    private var ratio: CGFloat {
        let b = page.bounds(for: .cropBox)
        let r = b.height > 0 ? b.width / b.height : 0.77
        return page.rotation % 180 == 0 ? r : 1 / r
    }

    /// Notes are made on the page being read: only that one is drawn again.
    private func key(_ current: Bool) -> String {
        "\(UInt(bitPattern: ObjectIdentifier(page).hashValue))-\(theme.rawValue)-\(current ? doc.annotationRevision : -1)"
    }

    var body: some View {
        let current = index == doc.currentPageIndex
        let key = key(current)
        Button { doc.go(toPage: index) } label: {
            VStack(spacing: 7) {
                ZStack {
                    theme.sheet
                    if let image { Image(nsImage: image).resizable().interpolation(.high) }
                }
                .aspectRatio(ratio, contentMode: .fit)
                .paperEdge(radius: 4, lift: 0.5)
                .padding(4)
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(current ? theme.accent : Color.primary.opacity(hovering ? 0.16 : 0), lineWidth: current ? 2.5 : 1.5))
                Text("\(index + 1)")
                    .font(.system(size: 11, weight: current ? .semibold : .regular)).monospacedDigit()
                    .foregroundStyle(current ? .white : .secondary)
                    .padding(.horizontal, 8).padding(.vertical, 1.5)
                    .background(current ? theme.accentFill : .clear, in: Capsule())
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .task(id: key) {
            doc.prepareToDraw(index, reach: 0)
            if let i = await store.image(of: page, key: key, theme: theme) { image = i }
        }
        .accessibilityLabel("第 \(index + 1) 页")
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

// MARK: - Outline

struct OutlineNode: Identifiable {
    let id: Int
    let outline: PDFOutline
    let title: String
    let page: Int?
    let level: Int
    let hasChildren: Bool

    /// The outline as a list in reading order.
    static func flatten(_ root: PDFOutline, in doc: PDFDocument) -> [OutlineNode] {
        var out: [OutlineNode] = []
        func walk(_ o: PDFOutline, _ level: Int) {
            for i in 0..<o.numberOfChildren {
                guard let c = o.child(at: i) else { continue }
                let target = c.destination?.page ?? (c.action as? PDFActionGoTo)?.destination.page
                out.append(OutlineNode(id: out.count, outline: c, title: c.label ?? "", page: target.map { doc.index(for: $0) },
                                       level: level, hasChildren: c.numberOfChildren > 0))
                walk(c, level + 1)
            }
        }
        walk(root, 0)
        return out
    }
}

struct OutlineSidebar: View {
    let doc: ReaderDocument
    private var nodes: [OutlineNode] { doc.outline }
    @ViewState private var closed: Set<Int> = []
    @Environment(\.readingTheme) private var theme

    /// Rows not inside a closed section.
    private var visible: [OutlineNode] {
        var out: [OutlineNode] = []
        var hiddenBelow: Int?
        for n in nodes {
            if let h = hiddenBelow { if n.level > h { continue } else { hiddenBelow = nil } }
            out.append(n)
            if closed.contains(n.id) { hiddenBelow = n.level }
        }
        return out
    }

    var body: some View {
        Group {
            if nodes.isEmpty {
                SidebarNote(symbol: "list.bullet.indent", title: "没有目录", text: "这个 PDF 没有内置的书签目录")
            } else {
                let rows = visible
                let current = rows.last { ($0.page ?? .max) <= doc.currentPageIndex }?.id
                ScrollView {
                    LazyVStack(spacing: 1) { ForEach(rows) { row($0, current: $0.id == current) } }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 16)
                }
            }
        }
        .onAppear {
            closed = nodes.count > 60 ? Set(nodes.filter { $0.level > 0 && $0.hasChildren }.map(\.id)) : []
        }
    }

    private func row(_ n: OutlineNode, current: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Button { if closed.contains(n.id) { closed.remove(n.id) } else { closed.insert(n.id) } } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(closed.contains(n.id) ? 0 : 90))
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(n.hasChildren ? 1 : 0)
            .disabled(!n.hasChildren)
            .accessibilityLabel(closed.contains(n.id) ? "展开" : "收起")
            Button { doc.go(to: n.outline) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(n.title)
                        .font(.system(size: n.level == 0 ? 12.5 : 12, weight: n.level == 0 ? .medium : .regular))
                        .foregroundStyle(current ? theme.accent : .primary.opacity(n.level == 0 ? 0.92 : 0.78))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 4)
                    if let p = n.page { Text("\(p + 1)").font(.system(size: 11)).monospacedDigit().foregroundStyle(.tertiary) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, CGFloat(n.level) * 13 + 2)
        .padding(.trailing, 9)
        .padding(.vertical, 5.5)
        .modifier(RowBackground(selected: current))
    }
}

// MARK: - Annotations

struct AnnotationSidebar: View {
    let doc: ReaderDocument
    @ViewState private var filter: Pane? = nil

    var body: some View {
        let _ = doc.annotationRevision
        let items = doc.annotationItems().filter { filter == nil || $0.pane == filter }
        let pages = Dictionary(grouping: items, by: \.pageIndex).sorted { $0.key < $1.key }
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: $filter) {
                    Text("全部").tag(Pane?.none)
                    Text("原文").tag(Pane?.some(.original))
                    Text("译文").tag(Pane?.some(.translated))
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Button { doc.exportAnnotationsMarkdown() } label: {
                    Image(systemName: "square.and.arrow.up").font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("导出批注为 Markdown")
                .accessibilityLabel("导出批注为 Markdown")
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
            if items.isEmpty {
                SidebarNote(symbol: "highlighter", title: "还没有批注", text: "选中文字就能高亮、写备注，都会列在这里")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(pages, id: \.key) { page, items in
                            Text("第 \(page + 1) 页")
                                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                                .padding(.leading, 4).padding(.top, 8)
                            ForEach(items) { item in
                                AnnotationCard(item: item)
                                    .onTapGesture { doc.reveal(item) }
                                    .contextMenu {
                                        if !item.quote.isEmpty {
                                            Button("复制标记的文字") {
                                                NSPasteboard.general.clearContents()
                                                NSPasteboard.general.setString(item.quote, forType: .string)
                                            }
                                        }
                                        Button("删除", role: .destructive) { doc.delete(item) }
                                    }
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 16)
                }
            }
        }
    }
}

private struct AnnotationCard: View {
    let item: AnnotationItem
    @ViewState private var hovering = false
    @Environment(\.readingTheme) private var theme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(alignment: .top, spacing: 10) {
            Capsule().fill(Color(nsColor: item.annotation.color.withAlphaComponent(1))).frame(width: 3.5)
            VStack(alignment: .leading, spacing: 6) {
                if !item.quote.isEmpty {
                    Text(item.quote).font(.system(size: 12.5)).lineSpacing(2).lineLimit(4)
                }
                if !item.comment.isEmpty {
                    Label { Text(item.comment).lineLimit(4) } icon: { Image(systemName: "text.bubble") }
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                HStack(spacing: 5) {
                    Image(systemName: AnnotationKind.symbol(item.annotation))
                    Text(AnnotationKind.displayName(item.annotation))
                    Text("· \(item.pane.title)")
                    Spacer(minLength: 0)
                    if let d = item.annotation.modificationDate { Text(d, format: .dateTime.month().day()) }
                }
                .font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 10).padding(.leading, 9).padding(.trailing, 11)
        .background(theme.card, in: shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(hovering ? 0.18 : 0.07), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.05), radius: 2, y: 1)
        .contentShape(shape)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Search

struct SearchSidebar: View {
    @Bindable var doc: ReaderDocument
    @FocusState private var focused: Bool
    @Environment(\.readingTheme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                TextField("搜索原文和译文", text: $doc.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($focused)
                    .onKeyPress(.return, phases: .down) { press in
                        if doc.searched == doc.searchText, !doc.searchResults.isEmpty {
                            doc.findNext(press.modifiers.contains(.shift) ? -1 : 1)
                        } else {
                            doc.search(doc.searchText)
                        }
                        return .handled
                    }
                if !doc.searchText.isEmpty {
                    Button { doc.searchText = ""; doc.search("") } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(theme.card, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(focused ? theme.accent.opacity(0.7) : Color.primary.opacity(0.1), lineWidth: focused ? 1.5 : 0.75))
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            if !doc.searchResults.isEmpty {
                counter
                SearchResults(doc: doc)
            } else if doc.searchText.isEmpty {
                SidebarNote(symbol: "magnifyingglass", title: "搜索", text: "同时在原文和译文里查找，\n换行断开的词也能找到")
            } else if doc.searched == doc.searchText {
                SidebarNote(symbol: "magnifyingglass", title: "没有找到", text: "原文和译文里都没有“\(doc.searchText)”")
            } else {
                Spacer()
            }
        }
        .onAppear { focus() }
        .onChange(of: doc.focusSearch) { focus() }
        .task(id: doc.searchText) {
            // a moment for the next letter
            try? await Task.sleep(nanoseconds: 180_000_000)
            if !Task.isCancelled, doc.searched != doc.searchText { doc.search(doc.searchText) }
        }
    }

    private func focus() {
        guard doc.focusSearch else { return }
        focused = true
        doc.focusSearch = false
    }

    private var counter: some View {
        HStack(spacing: 2) {
            Text(doc.currentHit.map { "\($0 + 1) / \(doc.searchResults.count)" } ?? "\(doc.searchResults.count) 个结果")
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            stepButton("chevron.up", "上一个 ⇧⌘G", -1)
            stepButton("chevron.down", "下一个 ⌘G", 1)
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.bottom, 4)
    }

    private func stepButton(_ symbol: String, _ help: String, _ step: Int) -> some View {
        Button { doc.findNext(step) } label: {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .frame(width: 24, height: 22)
                .modifier(RowBackground())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct SearchResults: View {
    let doc: ReaderDocument

    var body: some View {
        let hits = doc.searchResults
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(hits) { hit in
                        if hit.id == 0 || hits[hit.id - 1].pageIndex != hit.pageIndex {
                            Text("第 \(hit.pageIndex + 1) 页")
                                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                                .padding(.leading, 8).padding(.top, hit.id == 0 ? 4 : 10).padding(.bottom, 2)
                        }
                        SearchRow(doc: doc, hit: hit).id(hit.id)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 16)
            }
            .onChange(of: doc.currentHit) {
                if let hit = doc.currentHit { withAnimation(.easeOut(duration: 0.15)) { reader.scrollTo(hit, anchor: .center) } }
            }
        }
    }
}

private struct SearchRow: View {
    let doc: ReaderDocument
    let hit: SearchHit
    @Environment(\.readingTheme) private var theme

    var body: some View {
        let current = doc.currentHit == hit.id
        Button { doc.show(hit) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(hit.pane == .original ? "原" : "译")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 17, height: 17)
                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                (Text(hit.before) + Text(hit.match).foregroundStyle(theme.accent).fontWeight(.semibold) + Text(hit.after))
                    .font(.system(size: 12)).lineSpacing(1.5).lineLimit(3)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .modifier(RowBackground(selected: current))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}
