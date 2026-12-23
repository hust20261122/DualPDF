import AppKit
import SwiftUI

/// When the dock shows. It stays out of the way while reading: it comes with the
/// pointer at the bottom edge, stays while it is used, and leaves when the
/// page scrolls or the pointer rests.
@MainActor
@Observable
final class DockPresence {
    private(set) var visible = true
    /// the pointer is on the dock itself
    @ObservationIgnored var hovered = false { didSet { if hovered != oldValue { refresh() } } }
    /// a tool is in use, the page number is being typed, or hiding is off
    @ObservationIgnored var held = false { didSet { if held != oldValue { refresh() } } }
    @ObservationIgnored private var hide: Task<Void, Never>?
    @ObservationIgnored private var greeting = Date.distantPast

    /// Shown for a moment when a document opens, so the reader knows it is there.
    func greet() {
        greeting = Date().addingTimeInterval(3)
        visible = true
        hideLater(3)
    }

    func pointerMovedNearby() {
        visible = true
        hideLater(1.8)
    }

    func pointerLeft() { hideLater(0.5) }

    func scrolled() {
        guard visible, !held, !hovered, Date() > greeting else { return }
        hide?.cancel()
        visible = false
    }

    private func refresh() {
        if held || hovered {
            hide?.cancel()
            visible = true
        } else {
            hideLater(0.8)
        }
    }

    private func hideLater(_ seconds: Double) {
        hide?.cancel()
        guard !held, !hovered else { return }
        hide = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.held, !self.hovered else { return }
            self.visible = false
        }
    }
}

/// Reports the pointer over an area without taking clicks from what is below.
struct PointerZone: NSViewRepresentable {
    let moved: () -> Void
    let left: () -> Void

    func makeNSView(context: Context) -> Zone { Zone() }

    func updateNSView(_ v: Zone, context: Context) {
        v.moved = moved
        v.left = left
    }

    final class Zone: NSView {
        var moved: () -> Void = {}
        var left: () -> Void = {}

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { moved() }
        override func mouseMoved(with event: NSEvent) { moved() }
        override func mouseExited(with event: NSEvent) { left() }
    }
}

/// The dock with everything that decides when it shows.
struct DockArea: View {
    let doc: ReaderDocument
    let dock: DockPresence
    @AppStorage(SettingsKey.autoHideDock) private var autoHide = true
    @ViewState private var editingPage = false

    var body: some View {
        ZStack(alignment: .bottom) {
            PointerZone(moved: dock.pointerMovedNearby, left: dock.pointerLeft)
                .frame(maxWidth: 760)
                .frame(height: 84)
            // what is left of the dock while it is away
            Capsule()
                .fill(Color.primary.opacity(0.22))
                .frame(width: 40, height: 4)
                .padding(.bottom, 6)
                .opacity(dock.visible ? 0 : 1)
                .allowsHitTesting(false)
            VStack(spacing: 8) {
                DockMessage(doc: doc)
                ReaderDock(doc: doc, editingPage: $editingPage)
                    .onHover { dock.hovered = $0 }
                    .opacity(dock.visible ? 1 : 0)
                    .offset(y: dock.visible ? 0 : 14)
                    .allowsHitTesting(dock.visible)
            }
            .padding(.bottom, 16)
        }
        .animation(.easeOut(duration: dock.visible ? 0.16 : 0.28), value: dock.visible)
        .onAppear { hold(); dock.greet() }
        .onChange(of: doc.tool) { hold() }
        .onChange(of: editingPage) { hold() }
        .onChange(of: autoHide) { hold() }
    }

    private func hold() { dock.held = !autoHide || doc.tool != .select || editingPage }
}

/// The floating bar at the bottom of the reader: annotation tools, zoom, page.
struct ReaderDock: View {
    @Bindable var doc: ReaderDocument
    @Binding var editingPage: Bool
    @Environment(\.readingTheme) private var theme
    @ViewState private var pageText = ""
    @FocusState private var pageFocused: Bool

    private static let mainTools: [AnnotationTool] = [.select, .highlight, .note, .ink]
    private static let moreTools = AnnotationTool.allCases.filter { !mainTools.contains($0) }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Self.mainTools) { toolButton($0) }
            // a tool picked from the menu takes a place in the bar while it is in use
            if Self.moreTools.contains(doc.tool) { toolButton(doc.tool) }
            Menu {
                ForEach(Self.moreTools) { t in
                    Button { doc.tool = t } label: { Label(t.title, systemImage: t.symbol) }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .buttonStyle(DockButtonStyle())
            .menuIndicator(.hidden)
            .help("更多工具：下划线、删除线、文本框、矩形框、橡皮擦")
            .accessibilityLabel("更多工具")

            if doc.tool.usesColor {
                separator
                ColorDots(selection: $doc.color)
            }

            separator
            Button { doc.zoomOut() } label: { Image(systemName: "minus") }
                .buttonStyle(DockButtonStyle())
                .help("缩小 ⌘-")
                .accessibilityLabel("缩小")
            Menu {
                Button("适合宽度") { doc.zoomToFit() }
                Divider()
                ForEach([50, 75, 100, 125, 150, 200, 300], id: \.self) { p in
                    Button("\(p)%") { doc.zoom(to: CGFloat(p) / 100) }
                }
            } label: {
                Text("\(Int((doc.scale * 100).rounded()))%").monospacedDigit()
            }
            .menuStyle(.button)
            .buttonStyle(DockButtonStyle(width: 46))
            .menuIndicator(.hidden)
            .help("缩放比例")
            Button { doc.zoomIn() } label: { Image(systemName: "plus") }
                .buttonStyle(DockButtonStyle())
                .help("放大 ⌘+")
                .accessibilityLabel("放大")

            separator
            HStack(spacing: 3) {
                TextField("", text: $pageText)
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .frame(width: CGFloat(8 * String(doc.pageCount).count + 4))
                    .focused($pageFocused)
                    .onSubmit {
                        if let n = Int(pageText), (1...doc.pageCount).contains(n) { doc.go(toPage: n - 1) }
                        showPage()
                        pageFocused = false
                    }
                    .accessibilityLabel("页码")
                Text("/ \(doc.pageCount)").foregroundStyle(.secondary)
            }
            .monospacedDigit()
            .padding(.horizontal, 6)
            .help("输入页码后按回车跳转")
        }
        .font(.system(size: 12))
        .padding(5)
        .floatingSurface(radius: 15)
        // clicks between the buttons must not reach the page below
        .contentShape(shape)
        .onTapGesture {}
        .onAppear(perform: showPage)
        .onChange(of: doc.currentPageIndex) { if !pageFocused { showPage() } }
        .onChange(of: doc.focusPage) {
            guard doc.focusPage else { return }
            doc.focusPage = false
            editingPage = true      // the dock comes and stays
            pageFocused = true
        }
        .onChange(of: pageFocused) {
            editingPage = pageFocused
            if !pageFocused { showPage() }
        }
        .animation(.easeOut(duration: 0.16), value: doc.tool)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 15, style: .continuous) }

    private var separator: some View {
        Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1, height: 16).padding(.horizontal, 5)
    }

    private func showPage() { pageText = "\(doc.currentPageIndex + 1)" }

    private func toolButton(_ t: AnnotationTool) -> some View {
        Button { doc.tool = t } label: {
            Image(systemName: t.symbol)
                // the color it draws in, like a loaded pen
                .overlay(alignment: .bottom) {
                    if doc.tool == t, t.usesColor {
                        Capsule().fill(doc.color.strokeSwatch).frame(width: 14, height: 2.5).offset(y: 5)
                    }
                }
                .offset(y: doc.tool == t && t.usesColor ? -2 : 0)
        }
            .buttonStyle(DockButtonStyle(selected: doc.tool == t))
            .help("\(t.title)（⌃⌘\(t.key.character.uppercased())）")
            .accessibilityLabel(t.title)
            .accessibilityAddTraits(doc.tool == t ? .isSelected : [])
    }
}

struct DockButtonStyle: ButtonStyle {
    var selected = false
    var width: CGFloat = 34

    func makeBody(configuration: Configuration) -> some View {
        DockButton(configuration: configuration, selected: selected, width: width)
    }

    private struct DockButton: View {
        let configuration: Configuration
        let selected: Bool
        let width: CGFloat
        @ViewState private var hovering = false
        @Environment(\.readingTheme) private var theme

        var body: some View {
            configuration.label
                .font(.system(size: width > 40 ? 12 : 14.5, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(selected ? theme.accent : Color.primary.opacity(0.78))
                .frame(width: width, height: 30)
                .background(fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }

        private var fill: Color {
            if selected { return theme.accent.opacity(0.15) }
            return Color.primary.opacity(configuration.isPressed ? 0.14 : hovering ? 0.07 : 0)
        }
    }
}

/// Short messages just above the dock: how to use the tool just picked,
/// "saved", and what went wrong with a translation.
struct DockMessage: View {
    let doc: ReaderDocument
    @ViewState private var showHint = false

    var body: some View {
        ZStack {  // not a Group: the task below must run while there is nothing to show
            if case .failed(let message) = doc.phase, doc.translated != nil || doc.viewMode == .original {
                capsule {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(message).lineLimit(2).frame(maxWidth: 460, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("重试") { doc.translate() }.controlSize(.small)
                    Button { doc.phase = .idle } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("关闭")
                }
            } else if let notice = doc.notice, ReaderDocument.quietNotices.contains(notice) {
                capsule {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(notice)
                }
                .task {
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    if doc.notice == notice { doc.notice = nil }
                }
            } else if showHint, doc.tool != .select {
                capsule { Text(doc.tool.hint).foregroundStyle(.secondary) }
                    .allowsHitTesting(false)
            }
        }
        .task(id: doc.tool) {
            showHint = doc.tool != .select
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled { showHint = false }
        }
        .animation(.easeOut(duration: 0.16), value: showHint)
    }

    private func capsule<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8, content: content)
            .font(.system(size: 12))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .floatingSurface(radius: 11, lift: 0.6)
            .transition(.opacity)
    }
}
