import AppKit
import SwiftUI

/// The window without a document: what was read last, and the shelf.
struct WelcomeView: View {
    private let recents = Recents.shared
    @ViewState private var dropTargeted = false
    @Environment(\.readingTheme) private var theme

    var body: some View {
        Group {
            if let first = recents.urls.first {
                GeometryReader { geo in ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        // a short list sits a little above the middle, not at the edge
                        Spacer(minLength: 30)
                        header.padding(.bottom, 26)
                        ContinueCard(url: first, record: recents.record(first))
                        if recents.urls.count > 1 {
                            HStack(alignment: .firstTextBaseline) {
                                Text("最近打开").font(.system(size: 15, weight: .semibold))
                                Spacer()
                                Button("清除") { recents.clear() }.buttonStyle(QuietButtonStyle()).help("清空这个列表，不会删除 PDF 文件")
                            }
                            .padding(.top, 38).padding(.bottom, 14)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 190), spacing: 30, alignment: .top)],
                                      alignment: .leading, spacing: 30) {
                                ForEach(recents.urls.dropFirst(), id: \.self) { u in
                                    ShelfItem(url: u, record: recents.record(u))
                                }
                            }
                        }
                        Spacer(minLength: 24)
                        Spacer(minLength: 24)
                    }
                    .padding(.horizontal, 52)
                    .frame(maxWidth: 1120, minHeight: geo.size.height)
                    .frame(maxWidth: .infinity)
                } }
            } else {
                empty
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.canvas.ignoresSafeArea())
        .toolbarBackground(.hidden, for: .windowToolbar)
        .overlay { if dropTargeted { dropHint } }
        .animation(.easeOut(duration: 0.15), value: dropTargeted)
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in OpenCenter.shared.open(url) } }
                }
            }
            return true
        }
    }

    private var header: some View {
        HStack(spacing: 13) {
            AppIconView().frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 1) {
                Text("DualPDF").font(.system(size: 20, weight: .bold))
                Text("双栏对照阅读").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            openButton
        }
    }

    private var openButton: some View {
        Button { OpenCenter.shared.presentOpenPanel() } label: { Label("打开 PDF", systemImage: "plus") }
            .buttonStyle(FilledButtonStyle())
            .help("打开 PDF（⌘O），也可以把文件拖进窗口")
    }

    private var empty: some View {
        VStack(spacing: 0) {
            AppIconView().frame(width: 128, height: 128)
            Text("把论文拖到这里").font(.system(size: 24, weight: .bold)).padding(.top, 24)
            Text("原文和译文左右对照，版式完全一致。翻译在你的 Mac 上完成，离线、免费。")
                .font(.system(size: 13.5)).foregroundStyle(.secondary)
                .padding(.top, 8).padding(.bottom, 26)
            openButton
        }
        .padding(40)
    }

    private var dropHint: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(theme.accent.opacity(0.08))
            .strokeBorder(theme.accent, style: StrokeStyle(lineWidth: 2, dash: [9, 6]))
            .overlay(Label("松开打开", systemImage: "arrow.down.doc").font(.system(size: 15, weight: .semibold)).foregroundStyle(theme.accent)
                .padding(.horizontal, 18).padding(.vertical, 10).floatingSurface(radius: 12))
            .padding(14)
            .allowsHitTesting(false)
    }
}

/// "2017 - Attention Is All You Need (Transformer).pdf" → year and title.
struct DocumentName {
    let title: String
    let year: String?

    init(_ url: URL) {
        let name = url.deletingPathExtension().lastPathComponent
        if let m = name.firstMatch(of: #/^((?:19|20)\d\d)\s*[-–—_]\s*(.+)$/#) {
            year = String(m.1)
            title = String(m.2)
        } else {
            year = nil
            title = name
        }
    }
}

private extension ReadingRecord {
    var placeText: String { pages > 0 ? "第 \(page + 1) 页，共 \(pages) 页" : "" }

    /// "刚刚", "20 分钟前", "昨天", "12 月 3 日"
    var openedText: String {
        let passed = Date().timeIntervalSince(opened), calendar = Calendar.current
        if passed < 60 { return "刚刚" }
        if passed < 3600 { return "\(Int(passed / 60)) 分钟前" }
        if calendar.isDateInToday(opened) { return "\(Int(passed / 3600)) 小时前" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: opened), to: calendar.startOfDay(for: Date())).day ?? 0
        if days <= 1 { return "昨天" }
        if days < 7 { return "\(days) 天前" }
        let d = calendar.dateComponents([.year, .month, .day], from: opened)
        let day = "\(d.month ?? 1) 月 \(d.day ?? 1) 日"
        return calendar.isDate(opened, equalTo: Date(), toGranularity: .year) ? day : "\(d.year ?? 0) 年 " + day
    }
}

/// A first page as a paper on the desk.
struct CoverView: View {
    let url: URL
    @ViewState private var image: NSImage?
    @Environment(\.readingTheme) private var theme

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high)
                    .aspectRatio(image.size.width / max(1, image.size.height), contentMode: .fit)
                    .overlay(Rectangle().fill(tone).blendMode(.multiply))
            } else {
                theme.sheet
                    .aspectRatio(0.77, contentMode: .fit)
                    .overlay(Image(systemName: "doc.text").font(.system(size: 26, weight: .light)).foregroundStyle(theme.ink.opacity(0.25)))
            }
        }
        .paperEdge(radius: 4)
        .task(id: url) { image = await CoverStore.shared.cover(for: url) }
        .accessibilityHidden(true)
    }

    /// keeps white covers from glaring in the warm and night themes
    private var tone: Color {
        switch theme {
        case .paper: return .white
        case .warm: return theme.sheet
        case .night: return Color(white: 0.80)
        }
    }
}

private struct ContinueCard: View {
    let url: URL
    let record: ReadingRecord?
    @ViewState private var hovering = false
    @Environment(\.readingTheme) private var theme

    var body: some View {
        let name = DocumentName(url)
        Button { OpenCenter.shared.open(url) } label: {
            HStack(alignment: .center, spacing: 32) {
                CoverView(url: url).frame(width: 158, height: 206)
                VStack(alignment: .leading, spacing: 0) {
                    Text("继续阅读").font(.system(size: 12, weight: .semibold)).foregroundStyle(theme.accent)
                    Text(name.title)
                        .font(.system(size: 23, weight: .bold))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .padding(.top, 7)
                    Text([name.year, record?.translated.map { "已译成\(Languages.name($0))" },
                          record.map(\.openedText)]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 12.5)).foregroundStyle(.secondary)
                        .padding(.top, 8)
                    if let record, record.pages > 0 {
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.09))
                            Capsule().fill(theme.accent).frame(width: max(5, 260 * record.progress))
                        }
                        .frame(width: 260, height: 5)
                        .padding(.top, 26)
                        Text(record.placeText).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(.secondary).padding(.top, 8)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.right")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(hovering ? .white : theme.accent)
                    .frame(width: 40, height: 40)
                    .background(hovering ? theme.accentFill : theme.accent.opacity(0.12), in: Circle())
                    .padding(.trailing, 8)
            }
            .padding(24)
            .background(theme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
            .shadow(color: .black.opacity(hovering ? 0.12 : 0.05), radius: hovering ? 16 : 8, y: hovering ? 7 : 3)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.18), value: hovering)
        .contextMenu { FileMenu(url: url) }
        .help(url.path)
        .accessibilityLabel("继续阅读：\(name.title)")
    }
}

private struct ShelfItem: View {
    let url: URL
    let record: ReadingRecord?
    @ViewState private var hovering = false

    var body: some View {
        let name = DocumentName(url)
        Button { OpenCenter.shared.open(url) } label: {
            VStack(alignment: .leading, spacing: 0) {
                CoverView(url: url)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 204, alignment: .bottomLeading)
                    .scaleEffect(hovering ? 1.025 : 1, anchor: .bottom)
                Text(name.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .padding(.top, 13)
                Text([name.year, record.flatMap { $0.pages > 0 ? "\($0.page + 1) / \($0.pages) 页" : nil }, record?.translated == nil ? nil : "已翻译"]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11)).monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.16), value: hovering)
        .contextMenu { FileMenu(url: url) }
        .help(url.path)
        .accessibilityLabel(name.title)
    }
}

private struct FileMenu: View {
    let url: URL

    var body: some View {
        Button("打开") { OpenCenter.shared.open(url) }
        Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        Divider()
        Button("从列表中移除") { Recents.shared.remove(url) }
    }
}
