import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct DualPDFApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        AppDefaults.register()
        // build helper: `DualPDF --render-icon <dir>` writes the iconset PNGs
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--render-icon"), i + 1 < args.count {
            IconRenderer.render(to: URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup(for: URL.self) { $url in
            RootView(url: $url)
                .frame(minWidth: 900, minHeight: 560)
        }
        .defaultSize(width: 1440, height: 920)
        // "Open file" events (Finder, `open`) are handled only by AppDelegate →
        // OpenCenter, which opens one window per file with openWindow(value:).
        // When SwiftUI also made a window for the event and the file was handed
        // to it, that window never got its toolbar, title or menu commands.
        .handlesExternalEvents(matching: [])
        .commands { AppCommands() }

        Settings {
            SettingsView()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // needed when launched as a bare executable (swift run)
        NSApp.setActivationPolicy(.regular)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        LastSession.begin()
        Log.info("app", "DualPDF \(AppInfo.version) (\(AppInfo.build)), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        MainActor.assumeIsolated {
            HangWatch.start()
            TitleBarClicks.start()
        }
        NSApp.activate(ignoringOtherApps: true)
        Task { @MainActor in
            LocalModelServer.shared.cleanUpStale()
            await EngineManager.shared.check()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            for doc in ReaderDocument.open where !doc.settleNotes(canCancel: true) { return .terminateCancel }
            return .terminateNow
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            ReaderDocument.open.forEach { $0.notePlace() }
            Recents.shared.save()
            LocalModelServer.shared.shutDown()
        }
        ProcessRunner.cancelAll()
        TranslationCache.waitUntilSaved()
        LastSession.end()
        Log.info("app", "quit")
        Log.flush()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in urls.forEach { OpenCenter.shared.open($0) } }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// Routes "open this PDF" requests (menu, Finder, drag & drop) to windows.
@MainActor
final class OpenCenter {
    static let shared = OpenCenter()
    private var openWindow: OpenWindowAction?
    private var pending: [URL] = []
    private var emptyWindows: [(id: UUID, box: WindowBox, claim: (URL) -> Void)] = []
    /// one window per file: file → (window id, window)
    private var documents: [URL: (id: UUID, box: WindowBox)] = [:]

    private static func key(_ url: URL) -> URL { url.standardizedFileURL.resolvingSymlinksInPath() }

    /// Records that `windowID` shows `url`. Returns false when another window already does.
    func claimDocument(_ url: URL, windowID: UUID, box: WindowBox) -> Bool {
        let k = Self.key(url)
        if let existing = documents[k], existing.id != windowID { return false }
        releaseDocuments(of: windowID)   // a window shows one file at a time
        documents[k] = (windowID, box)
        return true
    }

    func releaseDocuments(of windowID: UUID) {
        documents = documents.filter { $0.value.id != windowID }
    }

    @discardableResult
    func focusDocument(_ url: URL) -> Bool {
        guard let existing = documents[Self.key(url)] else { return false }
        if let w = existing.box.window {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
        }
        return true
    }

    /// From the menu commands, which exist before any window (launching with a
    /// file) and after the last one closed.
    func setFallbackOpenWindow(_ action: OpenWindowAction) {
        guard openWindow == nil else { return }
        setOpenWindow(action)
    }

    func setOpenWindow(_ action: OpenWindowAction) {
        openWindow = action
        let queued = pending
        pending = []
        queued.forEach(open)
    }

    func registerEmptyWindow(_ id: UUID, box: WindowBox, claim: @escaping (URL) -> Void) {
        emptyWindows.removeAll { $0.id == id }
        emptyWindows.append((id, box, claim))
    }

    func unregisterEmptyWindow(_ id: UUID) {
        emptyWindows.removeAll { $0.id == id }
    }

    /// Restored windows can include leftover welcome windows; once a document
    /// window is in front they are just clutter.
    private func closeEmptyWindows() {
        let empties = emptyWindows
        emptyWindows.removeAll()
        for e in empties { e.box.close() }
    }

    func open(_ url: URL) {
        guard url.pathExtension.lowercased() == "pdf" || (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .pdf)) == true else { return }
        if focusDocument(url) {
            closeEmptyWindows()
            return
        }
        if let first = emptyWindows.first {
            emptyWindows.removeAll { $0.id == first.id }
            first.claim(url)
        } else if let openWindow {
            openWindow(value: url)
        } else {
            pending.append(url)
        }
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "选择要阅读的 PDF"
        guard panel.runModal() == .OK else { return }
        panel.urls.forEach(open)
    }
}

struct RootView: View {
    @Binding var url: URL?
    @Environment(\.openWindow) private var openWindow
    @ViewState private var doc: ReaderDocument?
    @ViewState private var opening: URL?
    @ViewState private var gone = false
    @ViewState private var error: String?
    @ViewState private var windowID = UUID()
    @ViewState private var box = WindowBox()
    @AppStorage(SettingsKey.readingTheme) private var theme = ReadingTheme.paper
    @ObservedObject private var system = SystemAppearance.shared

    var body: some View {
        Group {
            if let doc {
                ReaderView(doc: doc)
            } else if let error {
                ContentUnavailableView {
                    Label("无法打开", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("打开其他文件…") { url = nil; self.error = nil; OpenCenter.shared.presentOpenPanel() }
                }
            } else if url != nil {
                OpeningView()
            } else {
                WelcomeView()
            }
        }
        .tint(theme.accent)
        .environment(\.readingTheme, theme)
        .preferredColorScheme(theme.colorScheme(system: system.scheme))
        .background(WindowAccessor(box: box))
        // A title from the very first frame, before the reader view (which brings
        // the toolbar) is loaded. Without it, windows SwiftUI makes for "open file"
        // events while the app is running never got their toolbar, title or menu
        // commands once the document appeared.
        .navigationTitle(doc?.title ?? url?.deletingPathExtension().lastPathComponent ?? "DualPDF")
        .onAppear {
            // claim our own (possibly restored) document before queued "open" requests run
            load()
            if url == nil {
                OpenCenter.shared.registerEmptyWindow(windowID, box: box) { url = $0 }
            }
            OpenCenter.shared.setOpenWindow(openWindow)
        }
        .onChange(of: url) { load() }
        .onDisappear {
            gone = true
            OpenCenter.shared.unregisterEmptyWindow(windowID)
            OpenCenter.shared.releaseDocuments(of: windowID)
        }
    }

    private func load() {
        guard let url, doc?.url != url, opening != url else { return }
        OpenCenter.shared.unregisterEmptyWindow(windowID)
        guard OpenCenter.shared.claimDocument(url, windowID: windowID, box: box) else {
            // already open in another window (e.g. restored window + Finder open): use that one
            OpenCenter.shared.focusDocument(url)
            box.close()
            return
        }
        opening = url
        Task {
            do {
                let opened = try await ReaderDocument.open(url)
                // the window closed or went on to another file meanwhile
                guard opening == url, !gone else { return opened.close() }
                doc = opened
                error = nil
            } catch {
                guard opening == url else { return }
                self.error = error.localizedDescription
            }
            opening = nil
        }
    }
}

/// The empty desk while a file is read. Usually that takes a tenth of a second:
/// a spinner would only flicker, so it comes later.
private struct OpeningView: View {
    @ViewState private var isSlow = false
    @Environment(\.readingTheme) private var theme

    var body: some View {
        theme.canvas
            .ignoresSafeArea()
            .overlay { if isSlow { ProgressView().controlSize(.small) } }
            .task {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if !Task.isCancelled { isSlow = true }
            }
    }
}

/// Weak handle on the NSWindow hosting a SwiftUI view.
final class WindowBox {
    weak var window: NSWindow? {
        didSet { if closeRequested, let window { DispatchQueue.main.async { window.close() } } }
    }
    private var closeRequested = false

    /// Closes the window now, or as soon as SwiftUI has attached it.
    func close() {
        closeRequested = true
        if let window { DispatchQueue.main.async { window.close() } }
    }
}

struct WindowAccessor: NSViewRepresentable {
    let box: WindowBox

    func makeNSView(context: Context) -> NSView {
        let v = AccessorView()
        v.box = box
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    final class AccessorView: NSView {
        var box: WindowBox?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { box?.window = window }
        }
    }
}

// MARK: - Menus

/// The document of the window in front, for the menus.
private struct ReaderKey: FocusedValueKey {
    typealias Value = ReaderDocument
}

extension FocusedValues {
    var reader: ReaderDocument? {
        get { self[ReaderKey.self] }
        set { self[ReaderKey.self] = newValue }
    }
}

struct AppCommands: Commands {
    @FocusedValue(\.reader) private var doc
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @AppStorage(SettingsKey.syncScroll) private var syncScroll = true
    @AppStorage(SettingsKey.linkParagraphs) private var linkParagraphs = true
    @AppStorage(SettingsKey.readingTheme) private var theme = ReadingTheme.paper
    @AppStorage(SettingsKey.autoHideDock) private var autoHideDock = true

    // The groups that depend on the document are views of their own: only what
    // changed is built again, not the whole menu bar with every page.
    var body: some Commands {
        // read here and not only in the closures below, which run later: SwiftUI
        // would not notice that the menus depend on it
        let doc = doc
        let action = openWindow
        let _ = DispatchQueue.main.async { OpenCenter.shared.setFallbackOpenWindow(action) }
        CommandGroup(replacing: .newItem) {
            Button("打开…") { OpenCenter.shared.presentOpenPanel() }
                .keyboardShortcut("o")
            RecentMenu()
        }
        CommandGroup(replacing: .saveItem) { FileCommands(doc: doc) }
        CommandGroup(after: .textEditing) { FindCommands(doc: doc) }
        CommandGroup(after: .toolbar) {
            ForEach(Array(ViewMode.allCases.enumerated()), id: \.element) { i, m in
                Button(m.title) { doc?.viewMode = m }
                    .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")))
                    .disabled(doc == nil)
            }
            Toggle("同步滚动两侧", isOn: $syncScroll)
            Toggle("标出另一侧对应的段落", isOn: $linkParagraphs)
            Toggle("自动隐藏底部工具条", isOn: $autoHideDock)
            Picker("阅读主题", selection: $theme) {
                ForEach(ReadingTheme.allCases) { t in Text(t.longTitle).tag(t) }
            }
            Divider()
            Button("放大") { doc?.zoomIn() }.keyboardShortcut("+")
            Button("缩小") { doc?.zoomOut() }.keyboardShortcut("-")
            Button("实际大小") { doc?.zoomActual() }.keyboardShortcut("0")
            Button("适合宽度") { doc?.zoomToFit() }.keyboardShortcut("9")
            Divider()
        }
        CommandMenu("前往") { GoCommands(doc: doc) }
        CommandMenu("翻译") { TranslateCommands(doc: doc) }
        CommandGroup(replacing: .help) {
            Button("快捷键") {
                UserDefaults.standard.set(SettingsPage.shortcuts.rawValue, forKey: "settingsPage")
                openSettings()
            }
            Divider()
            Button("导出诊断信息…") { Diagnostics.export() }
            Button("在 Finder 中显示日志") { Diagnostics.showLogs() }
        }
        CommandMenu("批注") {
            ForEach(AnnotationTool.allCases) { t in
                Button(t.title) { doc?.tool = t }
                    .keyboardShortcut(t.key, modifiers: [.control, .command])
                    .disabled(doc == nil)
            }
            Divider()
            Menu("颜色") {
                ForEach(AnnotationColor.allCases) { c in
                    Button(c.title) { doc?.color = c }
                }
            }
        }
    }
}

private struct RecentMenu: View {
    private let recents = Recents.shared

    var body: some View {
        Menu("最近打开") {
            ForEach(recents.urls, id: \.self) { u in
                Button(u.lastPathComponent) { OpenCenter.shared.open(u) }
            }
            Divider()
            Button("清除菜单") { recents.clear() }
        }
    }
}

private struct FileCommands: View {
    let doc: ReaderDocument?

    var body: some View {
        Button("保存批注") { doc?.save() }
            .keyboardShortcut("s")
            .disabled(doc == nil)
        Divider()
        Button("导出译文 PDF…") { doc?.exportTranslated() }
            .disabled(doc?.translated == nil)
        Button("导出双语对照 PDF…") { doc?.exportBilingual(alternate: false) }
            .disabled(doc?.translated == nil)
        Button("导出批注为 Markdown…") { doc?.exportAnnotationsMarkdown() }
            .disabled(doc == nil)
        Button("导出带批注的原文…") { doc?.saveCopy() }
            .disabled(doc == nil)
    }
}

private struct FindCommands: View {
    let doc: ReaderDocument?

    var body: some View {
        Button("查找…") { doc?.beginSearch() }
            .keyboardShortcut("f")
            .disabled(doc == nil)
        Button("查找下一个") { doc?.findNext() }
            .keyboardShortcut("g")
            .disabled(doc?.searchResults.isEmpty != false)
        Button("查找上一个") { doc?.findNext(-1) }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(doc?.searchResults.isEmpty != false)
    }
}

private struct GoCommands: View {
    let doc: ReaderDocument?

    var body: some View {
        Button("返回") { doc?.goBack() }
            .keyboardShortcut("[")
            .disabled(doc?.pastPlaces.isEmpty != false)
        Button("前进") { doc?.goForward() }
            .keyboardShortcut("]")
            .disabled(doc?.nextPlaces.isEmpty != false)
        Divider()
        Button("第一页") { doc?.go(toPage: 0) }.disabled(doc == nil)
        Button("最后一页") { doc.map { $0.go(toPage: $0.pageCount - 1) } }.disabled(doc == nil)
        Button("跳转到页面…") { doc?.focusPage = true }
            .keyboardShortcut("g", modifiers: [.command, .option])
            .disabled(doc == nil)
    }
}

private struct TranslateCommands: View {
    let doc: ReaderDocument?

    var body: some View {
        let busy = doc?.isTranslating ?? true
        Button("翻译全文") { doc?.translate() }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(busy)
        Button("只翻译当前页") { doc?.translateCurrentPage() }
            .keyboardShortcut("t", modifiers: [.command, .option])
            .disabled(busy)
        Button("重新翻译（忽略缓存）") { doc?.translate(ignoreCache: true) }
            .disabled(busy)
        Button("停止翻译") { doc?.cancelTranslation() }
            .keyboardShortcut(".", modifiers: [.command])
            .disabled(doc?.isTranslating != true)
        Divider()
        if let doc { DocumentTypePicker(doc: doc) }
        Divider()
        Button("翻译所选文字") { doc?.activeView?.translateSelection() }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(doc == nil)
    }
}
