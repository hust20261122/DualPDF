import AppKit
import Observation
import os
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

enum ViewMode: String, CaseIterable, Identifiable {
    case original, dual, translation
    var id: String { rawValue }
    var title: String {
        switch self {
        case .original: return "原文"
        case .dual: return "双栏对照"
        case .translation: return "译文"
        }
    }
    /// for the switch in the toolbar
    var shortTitle: String { self == .dual ? "对照" : title }
    var symbol: String {
        switch self {
        case .original: return "doc.text"
        case .dual: return "rectangle.split.2x1"
        case .translation: return "character.book.closed"
        }
    }
}

enum SidebarTab: String, CaseIterable, Identifiable {
    case thumbnails, outline, annotations, search
    var id: String { rawValue }
    var title: String {
        switch self {
        case .thumbnails: return "缩略图"
        case .outline: return "目录"
        case .annotations: return "批注"
        case .search: return "搜索"
        }
    }
    var symbol: String {
        switch self {
        case .thumbnails: return "square.grid.2x2"
        case .outline: return "list.bullet.indent"
        case .annotations: return "highlighter"
        case .search: return "magnifyingglass"
        }
    }
}

enum TranslationPhase: Equatable {
    case idle
    case running(stage: String, fraction: Double?)
    case failed(String)

    var isRunning: Bool { if case .running = self { return true } else { return false } }
}

/// The stages of a translation, as the reader sees them.
enum TranslationStep: Int, CaseIterable {
    case prepare, analyze, translate, typeset

    var title: String {
        switch self {
        case .prepare: return "准备模型"
        case .analyze: return "分析版面"
        case .translate: return "逐段翻译"
        case .typeset: return "按原样排版"
        }
    }
}

enum TranslationScope {
    case all
    case pages(Set<Int>)
}

struct SearchHit: Identifiable {
    let id: Int
    let pane: Pane
    let pageIndex: Int
    /// in the text of the page
    let range: NSRange
    let before: String
    let match: String
    let after: String
}

struct AnnotationItem: Identifiable {
    let annotation: PDFAnnotation
    let page: PDFPage
    let pageIndex: Int
    let pane: Pane
    var id: ObjectIdentifier { ObjectIdentifier(annotation) }
    var quote: String { AnnotationKind.markedText(annotation, on: page) }
    var comment: String { annotation.contents ?? "" }
}

/// Tells whether a file is still the one that was read.
struct FileStamp: Equatable, Sendable {
    let modified: Date
    let size: Int

    init?(_ url: URL) {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path),
              let modified = a[.modificationDate] as? Date, let size = a[.size] as? Int else { return nil }
        self.modified = modified
        self.size = size
    }
}

/// One open PDF and everything that belongs to its window.
///
/// Views are redrawn only for the properties they read. What no view shows is
/// marked as ignored.
@MainActor
@Observable
final class ReaderDocument: AnnotatingPDFViewDelegate {
    let url: URL
    private(set) var original: PDFDocument
    private(set) var translated: PDFDocument?
    private(set) var translatedLang: String?
    /// Where paragraphs are whose translation is still to come, by page (points,
    /// origin at the top left); shown faintly on the translated side.
    private(set) var pending: [Int: [CGRect]] = [:]
    /// pages with the first translated paragraphs on screen
    private(set) var startedPages: Set<Int> = []
    @ObservationIgnored private var run: Run?
    @ObservationIgnored private var live: LiveTranslation?
    @ObservationIgnored private(set) var closed = false

    var viewMode: ViewMode = .dual {
        willSet { if newValue != viewMode { place = primaryView?.place ?? place } }
        didSet { if viewMode != oldValue { rewire() } }
    }
    var tool: AnnotationTool = .select
    var color: AnnotationColor = .yellow
    var sidebarTab: SidebarTab = .thumbnails { didSet { UserDefaults.standard.set(sidebarTab.rawValue, forKey: SettingsKey.sidebarTab) } }
    var currentPageIndex = 0 {
        didSet {
            guard currentPageIndex != oldValue, !closed else { return }
            prepareToDraw(currentPageIndex)
            markResults()
            Recents.shared.note(url) { $0.page = self.currentPageIndex }
            if run != nil { followReader() }
        }
    }
    /// zoom of the main view (1 = 100%)
    private(set) var scale: CGFloat = 1
    private(set) var annotationRevision = 0
    var phase: TranslationPhase = .idle { didSet { if phase.isRunning != isTranslating { isTranslating = phase.isRunning } } }
    /// for views that don't show the progress, which changes all the time
    private(set) var isTranslating = false
    private(set) var step: TranslationStep = .prepare
    /// "约剩 3 分钟", once there is enough to go by
    private(set) var timeLeft: String?
    let dock = DockPresence()
    /// the reader's choice for this document (.auto = use the engine's guess)
    private(set) var documentType: DocumentType = .auto
    /// what the engine guessed the last time it analysed the document
    private(set) var detectedType: DocumentType?
    var notice: String?

    var searchText = ""
    private(set) var searchResults: [SearchHit] = []
    /// the result the reader is at
    private(set) var currentHit: Int?
    /// what `searchResults` are the results of
    private(set) var searched = ""
    var focusSearch = false
    /// The page number in the dock is to be typed.
    var focusPage = false

    /// Where the reader was before following links and the like.
    private(set) var pastPlaces: [ReadingPlace] = []
    private(set) var nextPlaces: [ReadingPlace] = []
    /// where the last jump ended
    @ObservationIgnored private var landing: ReadingPlace?
    /// where a view that appears starts
    @ObservationIgnored private(set) var place = ReadingPlace()

    @ObservationIgnored private(set) weak var originalView: AnnotatingPDFView?
    @ObservationIgnored private(set) weak var translatedView: AnnotatingPDFView?
    /// The views stay while the other side is read alone: showing them again needs no drawing.
    @ObservationIgnored private var views: [Pane: AnnotatingPDFView] = [:]
    @ObservationIgnored private(set) var activePane: Pane = .original
    @ObservationIgnored let sync = PDFScrollSync()
    @ObservationIgnored private let originalBorders: LinkBorders
    @ObservationIgnored private var translatedBorders: LinkBorders

    let storageDir: URL
    @ObservationIgnored private var dirtyOriginal = false
    @ObservationIgnored private var dirtyTranslated = false
    /// the file as it was when it was read or written here the last time
    @ObservationIgnored private var knownFile: FileStamp?
    /// The window is closing or the app quits: nothing can wait for later.
    @ObservationIgnored private var closing = false
    /// The reader was told that the notes can't go into the file: not again after every note.
    @ObservationIgnored private var toldAboutFile = false
    /// the documents of all windows
    private static let all = NSHashTable<ReaderDocument>.weakObjects()
    static var open: [ReaderDocument] { all.allObjects.filter { !$0.closed } }
    /// The complete translation is being written: notes are saved with it.
    @ObservationIgnored private var isRendering = false
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var markTask: Task<Void, Never>?
    /// which of `searchResults` are on a page, and the pages where they are marked
    @ObservationIgnored private var hitsOnPage: [Int: Range<Int>] = [:]
    @ObservationIgnored private var markedPages = 0..<0
    @ObservationIgnored private var texts: [Pane: (document: PDFDocument, pages: [SearchablePage])] = [:]
    @ObservationIgnored private var autosaveTimer: Timer?
    @ObservationIgnored private var pageObserver: NSObjectProtocol?
    @ObservationIgnored private var scaleObserver: NSObjectProtocol?

    /// Notices shown as a short message above the dock instead of an alert.
    static let quietNotices: Set<String> = ["翻译完成", "批注已保存", "已复制"]
    /// which paragraph on one side belongs to which on the other; read when first needed
    @ObservationIgnored private var links: ParagraphLinks?

    /// Some pages are pictures of text: only then PDFKit has to look for text in them.
    let isScanned: Bool
    /// "英语", "日语"…: the language set in the settings, or a guess from the first pages
    let sourceLanguageName: String?
    @ObservationIgnored private(set) lazy var outline: [OutlineNode] = original.outlineRoot.map { OutlineNode.flatten($0, in: original) } ?? []

    var title: String { url.deletingPathExtension().lastPathComponent }
    var pageCount: Int { original.pageCount }
    var hasUnsavedChanges: Bool { dirtyOriginal || dirtyTranslated }

    var primaryView: AnnotatingPDFView? {
        viewMode == .translation ? (translatedView ?? originalView) : (originalView ?? translatedView)
    }

    var activeView: AnnotatingPDFView? {
        (activePane == .translated ? translatedView : originalView) ?? primaryView
    }

    // MARK: - Init

    /// Reads the file in the background: the window stays alive meanwhile.
    static func open(_ url: URL) async throws -> ReaderDocument {
        let library = EngineManager.appSupport.appendingPathComponent("Library", isDirectory: true)
        let page = Recents.shared.record(url)?.page ?? 0
        let settings = TranslationSettings.current()
        let loaded = try await Task.detached(priority: .userInitiated) {
            try LoadedDocument(url: url, library: library, page: page, settings: settings)
        }.value
        return ReaderDocument(loaded)
    }

    private init(_ loaded: LoadedDocument) {
        url = loaded.url
        original = loaded.original
        storageDir = loaded.storageDir
        translated = loaded.translated?.document
        translatedLang = loaded.translated?.lang
        documentType = loaded.info?.type ?? .auto
        detectedType = loaded.info?.detected
        isScanned = loaded.isScanned
        sourceLanguageName = loaded.language
        originalBorders = LinkBorders(loaded.originalBorders)
        translatedBorders = LinkBorders(loaded.translatedBorders)
        knownFile = loaded.stamp
        links = loaded.links
        if let tab = UserDefaults.standard.string(forKey: SettingsKey.sidebarTab).flatMap(SidebarTab.init) { sidebarTab = tab }
        Self.all.add(self)
        Log.info("document", "\(logName) opened, \(pageCount) pages\(isScanned ? ", scanned" : ""), \((knownFile?.size ?? 0) >> 10) KB")
        Recents.shared.add(url)
        if let record = Recents.shared.record(url), record.page < pageCount {
            currentPageIndex = record.page
            place = record.place.flatMap { abs($0.page - record.page) <= 1 ? $0 : nil } ?? ReadingPlace(page: record.page)
            if let mode = record.mode.flatMap(ViewMode.init) { viewMode = mode }
        }
        Recents.shared.note(url) { $0.pages = self.pageCount; $0.translated = self.translatedLang }
        if let cover = original.page(at: 0) { CoverStore.shared.keep(cover, for: url) }
        let settings = TranslationSettings.current()
        if translated == nil, settings.provider == .local { LocalModelServer.shared.prepare(.resolve(settings.localModel)) }
    }

    /// Names the document in the log without giving away its title.
    private var logName: String { String(storageDir.lastPathComponent.prefix(8)) }

    func translatedURL(for lang: String) -> URL {
        LoadedDocument.translatedURL(in: storageDir, lang: lang)
    }

    /// Keeps where the reader is, for the next time.
    func notePlace() {
        guard !closed, let view = primaryView, let place = view.place else { return }
        let zoom = view.autoScales ? nil : Double(view.scaleFactor)
        Recents.shared.note(url) {
            $0.page = self.currentPageIndex
            $0.place = place
            $0.zoom = zoom
            $0.mode = self.viewMode.rawValue
        }
    }

    func close() {
        guard !closed else { return }
        settleNotes(canCancel: false)
        notePlace()
        closed = true
        job?.cancel()
        live?.stop()
        searchTask?.cancel()
        markTask?.cancel()
        Recents.shared.save()
        sync.detach()
        // SwiftUI can keep the views of a closed window for a long time, and they
        // keep the pages they have drawn
        views.values.forEach { $0.release() }
        views = [:]
        texts = [:]
        searchResults = []
        translated = nil
        translatedBorders = LinkBorders()
        original = PDFDocument()        // SwiftUI holds on to this object, too
        if let pageObserver { NotificationCenter.default.removeObserver(pageObserver) }
        if let scaleObserver { NotificationCenter.default.removeObserver(scaleObserver) }
        // malloc keeps what a long document gave back (hundreds of MB): hand it to the system
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) { malloc_zone_pressure_relief(nil, 0) }
    }

    // MARK: - Views

    /// Pages around this one are about to be shown.
    func prepareToDraw(_ index: Int, reach: Int = 3) {
        originalBorders.hide(in: original, around: index, reach: reach)
        if let translated { translatedBorders.hide(in: translated, around: index, reach: reach) }
    }

    /// The view of one side, the same one every time that side is shown.
    func view(for pane: Pane) -> AnnotatingPDFView {
        let known = views[pane]
        let view = known ?? AnnotatingPDFView(frame: .zero)
        if known == nil {
            view.pane = pane
            view.annotationDelegate = self
            view.recognizesText = isScanned
            view.keepsPreviews = pageCount <= 400
            view.startScale = Recents.shared.record(url)?.zoom.map { CGFloat($0) }
            views[pane] = view
        }
        // where the other side is, or else where the reader was
        let other = pane == .original ? translatedView : originalView
        view.start = (other?.window == nil ? nil : other?.place) ?? place
        switch pane {
        case .original: originalView = view
        case .translated: translatedView = view
        }
        return view
    }

    func rewire() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sync.attach(self.originalView?.window != nil ? self.originalView : nil,
                             self.translatedView?.window != nil ? self.translatedView : nil)
            if let pageObserver = self.pageObserver { NotificationCenter.default.removeObserver(pageObserver) }
            if let scaleObserver = self.scaleObserver { NotificationCenter.default.removeObserver(scaleObserver) }
            if let v = self.primaryView {
                self.scale = v.scaleFactor
                self.scaleObserver = NotificationCenter.default.addObserver(forName: .PDFViewScaleChanged, object: v, queue: .main) { [weak self, weak v] _ in
                    MainActor.assumeIsolated {
                        guard let self, let v, abs(v.scaleFactor - self.scale) > 0.001 else { return }
                        self.scale = v.scaleFactor
                    }
                }
                self.pageObserver = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: v, queue: .main) { [weak self, weak v] _ in
                    MainActor.assumeIsolated {
                        guard let self, let v, let page = v.currentPage, let doc = v.document else { return }
                        let idx = doc.index(for: page)
                        if idx != self.currentPageIndex { self.currentPageIndex = idx }
                    }
                }
            }
        }
    }

    // MARK: - AnnotatingPDFViewDelegate

    var currentTool: AnnotationTool { tool }
    var currentColor: AnnotationColor { color }

    func pdfViewAnnotationsDidChange(_ view: AnnotatingPDFView) {
        if view.pane == .original { dirtyOriginal = true } else { dirtyTranslated = true }
        annotationRevision += 1
        scheduleAutosave()
    }

    func pdfViewDidBecomeActive(_ view: AnnotatingPDFView) {
        activePane = view.pane
    }

    func pdfViewDidMove(_ view: AnnotatingPDFView) {
        if !closed { rewire() }
    }

    func pdfViewOtherSide(of view: AnnotatingPDFView) -> AnnotatingPDFView? {
        guard viewMode == .dual, sync.enabled, let other = view.pane == .original ? translatedView : originalView,
              other.window != nil, other.document != nil else { return nil }
        return other
    }

    func pdfViewRequestsTool(_ tool: AnnotationTool) {
        self.tool = tool
    }

    func pdfViewPickedColor(_ color: AnnotationColor) {
        self.color = color
    }

    func pdfViewCopiedText(_ view: AnnotatingPDFView) {
        notice = "已复制"
    }

    func pdfViewDidScroll(_ view: AnnotatingPDFView) { dock.scrolled() }

    func pdfView(_ view: AnnotatingPDFView, paragraphAt point: CGPoint, page: Int) -> LinkedParagraph? {
        guard viewMode == .dual, translated != nil, let lang = translatedLang,
              UserDefaults.standard.bool(forKey: SettingsKey.linkParagraphs) else { return nil }
        let links = self.links ?? ParagraphLinks.load(from: storageDir, lang: lang)
        self.links = links
        return links.paragraph(at: point, page: page, pane: view.pane)
    }

    func pdfView(_ view: AnnotatingPDFView, pointsAt paragraph: LinkedParagraph?) {
        originalView?.show(paragraph)
        translatedView?.show(paragraph)
    }

    // MARK: - Navigation & zoom

    func go(toPage index: Int) {
        let index = max(0, min(pageCount - 1, index))
        prepareToDraw(index)
        jump { [self] in
            if let v = primaryView, let p = v.document?.page(at: index) { v.go(to: p) }
            currentPageIndex = index
        }
    }

    func go(to outline: PDFOutline) {
        jump { [self] in
            guard let v = originalView ?? primaryView else { return }
            guard let dest = outline.destination ?? (outline.action as? PDFActionGoTo)?.destination, let page = dest.page else { return }
            prepareToDraw(original.index(for: page))
            if v === originalView {
                v.go(to: dest)
            } else if let p = v.document?.page(at: original.index(for: page)) {
                v.go(to: PDFDestination(page: p, at: dest.point))
            }
        }
    }

    func reveal(_ item: AnnotationItem) {
        prepareToDraw(item.pageIndex)
        show(item.pane) { [self] view in
            jump { view.go(to: item.annotation.bounds.insetBy(dx: -40, dy: -80), on: item.page) }
        }
    }

    /// Runs `action` with the view of one side, which may have to appear first.
    private func show(_ pane: Pane, _ action: @escaping (AnnotatingPDFView) -> Void) {
        if pane == .translated && viewMode == .original || pane == .original && viewMode == .translation {
            viewMode = .dual
            // the page has to be laid out before it can be scrolled
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                if let v = self?.views[pane], v.window != nil { action(v) }
            }
        } else if let v = views[pane] {
            action(v)
        }
    }

    // MARK: - Going back

    /// Runs `move` and remembers where the reader came from.
    private func jump(_ move: () -> Void) {
        let before = primaryView?.place
        move()
        guard let before else { return }
        // PDFKit scrolls a moment after it was told to
        DispatchQueue.main.async { [weak self] in self?.left(before) }
    }

    /// The page moved to another place by itself. Places where the reader only
    /// passed by, like the results of a search on the way to the right one, are
    /// not worth going back to.
    private func left(_ before: ReadingPlace) {
        guard let now = primaryView?.place, !now.isNear(before) else { return }
        if landing.map({ !$0.isNear(before) }) ?? true, pastPlaces.last?.isNear(before) != true {
            pastPlaces.append(before)
            if pastPlaces.count > 50 { pastPlaces.removeFirst() }
        }
        nextPlaces = []
        landing = now
    }

    func goBack() { travel(from: &pastPlaces, to: &nextPlaces) }
    func goForward() { travel(from: &nextPlaces, to: &pastPlaces) }

    private func travel(from: inout [ReadingPlace], to: inout [ReadingPlace]) {
        guard let v = primaryView, let target = from.popLast() else { return }
        if let here = v.place { to.append(here) }
        prepareToDraw(target.page)
        v.go(to: target)
        landing = v.place
        currentPageIndex = target.page
    }

    func pdfView(_ view: AnnotatingPDFView, followedLinkFrom place: ReadingPlace) {
        DispatchQueue.main.async { [weak self] in self?.left(place) }
    }

    func zoomIn() { primaryView?.zoomIn(nil) }
    func zoomOut() { primaryView?.zoomOut(nil) }
    func zoomActual() { zoom(to: 1) }
    func zoom(to scale: CGFloat) { primaryView?.scaleFactor = scale }
    func zoomToFit() { primaryView?.autoScales = true }

    // MARK: - Saving

    private func scheduleAutosave() {
        guard UserDefaults.standard.bool(forKey: SettingsKey.autosave) else { return }
        autosaveTimer?.invalidate()
        autosaveTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.save(silently: true) }
        }
    }

    /// Why the notes can't simply go into the file of the original.
    private enum FileProblem {
        case changed, missing, failed
        var text: String {
            switch self {
            case .changed: return "这个 PDF 打开之后被其他程序修改过"
            case .missing: return "这个 PDF 已经不在原来的位置"
            case .failed: return "这个 PDF 不能写入，可能是只读的，或磁盘空间不足"
            }
        }
    }

    private func saveOriginal(overwrite: Bool) -> FileProblem? {
        guard dirtyOriginal else { return nil }
        if !overwrite, let known = knownFile {
            guard let now = FileStamp(url) else { return .missing }
            if now != known { return .changed }
        }
        // replacing a protected file would work, but it is protected for a reason
        if FileManager.default.fileExists(atPath: url.path), !FileManager.default.isWritableFile(atPath: url.path) { return .failed }
        guard originalBorders.restored({ Self.writeAtomically(original, to: url) }) else { return .failed }
        dirtyOriginal = false
        toldAboutFile = false
        knownFile = FileStamp(url)
        return nil
    }

    func save(silently: Bool = false) {
        autosaveTimer?.invalidate()
        var saved = true
        if dirtyTranslated, !isRendering || closing, let translated, let lang = translatedLang {
            if translatedBorders.restored({ Self.writeAtomically(translated, to: translatedURL(for: lang)) }) {
                dirtyTranslated = false
            } else {
                saved = false
                notice = "译文侧的批注保存失败，磁盘空间可能不足。"
            }
        }
        if let problem = saveOriginal(overwrite: false) {
            saved = false
            Log.warning("document", "\(logName) notes not saved: \(problem)")
            if !silently {
                _ = askAboutNotes(problem, canCancel: true)
            } else if !toldAboutFile {
                toldAboutFile = true
                notice = problem.text + "，批注还没有写进去。按 ⌘S 可以选择怎么保存。"
            }
        }
        if saved, !silently { notice = "批注已保存" }
    }

    /// Before the window closes or the app quits: no note is lost without asking.
    /// Returns false when the reader wants to stay.
    @discardableResult
    func settleNotes(canCancel: Bool) -> Bool {
        guard !closed else { return true }
        closing = true
        defer { closing = false }
        originalView?.closeEditor()
        translatedView?.closeEditor()
        autosaveTimer?.invalidate()
        run?.cache.save()
        guard hasUnsavedChanges else { return true }
        if UserDefaults.standard.bool(forKey: SettingsKey.autosave) {
            save(silently: true)
            guard let problem = saveOriginal(overwrite: false) else { return true }
            return askAboutNotes(problem, canCancel: canCancel)
        }
        return askAboutNotes(nil, canCancel: canCancel)
    }

    /// Returns false for "cancel".
    private func askAboutNotes(_ problem: FileProblem?, canCancel: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = "要保存在“\(title)”上做的批注吗？"
        alert.informativeText = problem.map { $0.text + "。可以另存一份带批注的副本" + ($0 == .changed ? "，或覆盖现在的文件。" : "。") }
            ?? "不保存的话，这次做的批注会丢失。"
        alert.addButton(withTitle: problem == nil ? "保存" : "另存副本…")
        if problem == .changed { alert.addButton(withTitle: "覆盖") }
        let discard = alert.addButton(withTitle: "不保存")
        discard.hasDestructiveAction = true
        if canCancel { alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}" }
        let choice = alert.runModal()
        switch alert.buttons[choice.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue].title {
        case "保存":
            save(silently: true)
            guard let problem = saveOriginal(overwrite: false) else { return true }
            return askAboutNotes(problem, canCancel: canCancel)
        case "覆盖":
            if saveOriginal(overwrite: true) != nil { return askAboutNotes(.failed, canCancel: canCancel) }
            return true
        case "另存副本…":
            return saveCopy() || askAboutNotes(problem, canCancel: canCancel)
        case "不保存":
            dirtyOriginal = false
            dirtyTranslated = false
            return true
        default:
            return false
        }
    }

    /// The original with its notes as a new file. Returns whether there is one.
    @discardableResult
    func saveCopy() -> Bool {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(title)（批注）.pdf"
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let dest = panel.url, allowsExport(to: dest) else { return false }
        guard originalBorders.restored({ Self.writeAtomically(original, to: dest) }) else {
            notice = "保存失败，磁盘空间可能不足，或这个位置不能写入。"
            return false
        }
        dirtyOriginal = false
        return true
    }

    /// Exports must not replace the files that are being read.
    private func allowsExport(to dest: URL) -> Bool {
        let same = { (a: URL, b: URL) in a.standardizedFileURL.resolvingSymlinksInPath() == b.standardizedFileURL.resolvingSymlinksInPath() }
        guard !Self.open.contains(where: { same($0.url, dest) }), !dest.path.hasPrefix(EngineManager.appSupport.path) else {
            notice = "这个文件正在阅读，不能覆盖。请换一个文件名。"
            return false
        }
        return true
    }

    private static func writeAtomically(_ doc: PDFDocument, to url: URL) -> Bool {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).dualpdf-saving")
        guard doc.write(to: tmp) else {
            Log.error("document", "cannot write into the folder of the file")
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            return true
        } catch {
            Log.error("document", "cannot replace the file: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
    }

    // MARK: - Search

    func beginSearch() {
        sidebarTab = .search
        focusSearch = true
    }

    func search(_ text: String) {
        searchTask?.cancel()
        let query = SearchablePage.query(text)
        guard !query.isEmpty else {
            searchResults = []
            currentHit = nil
            searched = ""
            markTask?.cancel()
            views.values.forEach { $0.highlightedSelections = nil }
            return
        }
        searchTask = Task { [weak self] in
            var pages: [(Pane, [SearchablePage])] = []
            for pane in [Pane.original, .translated] {
                guard let text = await self?.searchableText(of: pane) else { continue }
                pages.append((pane, text))
            }
            let found = await Task.detached(priority: .userInitiated) { [pages] in Self.find(query, in: pages) }.value
            guard !Task.isCancelled, let self else { return }
            self.searchResults = found
            self.searched = text
            self.currentHit = nil
            self.hitsOnPage = [:]
            for hit in found { self.hitsOnPage[hit.pageIndex, default: hit.id..<hit.id] = (self.hitsOnPage[hit.pageIndex]?.lowerBound ?? hit.id)..<(hit.id + 1) }
            self.markResults(again: true)
        }
    }

    /// The text of all pages is a second of work in a long book. Copies of the
    /// document read it in the background and are gone afterwards; the one on
    /// screen would keep it all in memory.
    private func searchableText(of pane: Pane) async -> [SearchablePage]? {
        guard let doc = pane == .original ? original : translated else { return nil }
        if let known = texts[pane], known.document === doc { return known.pages }
        let count = doc.pageCount
        var file: URL?
        if pane == .original {
            if let knownFile, FileStamp(url) == knownFile { file = url }
        } else if live == nil, !isRendering, let translatedLang {
            file = translatedURL(for: translatedLang)
        }
        if let file, let pages = await Self.readText(of: file, pages: count) {
            texts[pane] = (doc, pages)
            return pages
        }
        // a translation in progress, or a file that is no longer the one that was opened
        var raw: [String] = []
        var began = CACurrentMediaTime()
        for i in 0..<count {
            if Task.isCancelled { return nil }
            raw.append(doc.page(at: i)?.string ?? "")
            if CACurrentMediaTime() - began > 0.005 {
                try? await Task.sleep(nanoseconds: 1_000_000)
                began = CACurrentMediaTime()
            }
        }
        return await Task.detached(priority: .userInitiated) { [raw] in raw.map { SearchablePage($0) } }.value
    }

    /// Forty pages at a time from a fresh copy: a copy remembers what it has read.
    private nonisolated static func readText(of file: URL, pages count: Int) async -> [SearchablePage]? {
        let starts = Array(stride(from: 0, to: count, by: 40))
        let next = OSAllocatedUnfairLock(initialState: 0)
        return await withTaskGroup(of: [Int: [SearchablePage]]?.self) { group in
            for _ in 0..<min(4, starts.count) {
                group.addTask(priority: .userInitiated) {
                    var out: [Int: [SearchablePage]] = [:]
                    while true {
                        let k = next.withLock { n in n += 1; return n - 1 }
                        guard k < starts.count else { return out }
                        if Task.isCancelled { return nil }
                        let pages: [SearchablePage]? = autoreleasepool {
                            guard let doc = PDFDocument(url: file), !doc.isLocked || doc.unlock(withPassword: ""), doc.pageCount == count else { return nil }
                            return (starts[k]..<min(count, starts[k] + 40)).map { SearchablePage(doc.page(at: $0)?.string ?? "") }
                        }
                        guard let pages else { return nil }
                        out[k] = pages
                    }
                }
            }
            var done: [Int: [SearchablePage]] = [:]
            for await some in group {
                guard let some else { group.cancelAll(); return nil }
                done.merge(some) { a, _ in a }
            }
            return starts.indices.flatMap { done[$0] ?? [] }
        }
    }

    /// All places in reading order: page by page, the original before the translation.
    private nonisolated static func find(_ query: [UInt16], in sides: [(Pane, [SearchablePage])]) -> [SearchHit] {
        var hits: [SearchHit] = []
        for i in 0..<(sides.map(\.1.count).max() ?? 0) {
            for (pane, pages) in sides where i < pages.count {
                for range in pages[i].find(query) {
                    let words = pages[i].context(of: range)
                    hits.append(SearchHit(id: hits.count, pane: pane, pageIndex: i, range: range, before: words.before, match: words.match, after: words.after))
                }
            }
        }
        return hits
    }

    private func selection(of hit: SearchHit) -> PDFSelection? {
        (hit.pane == .original ? original : translated)?.page(at: hit.pageIndex)?.selection(for: hit.range)
    }

    /// Marks the results on the pages around the one being read.
    private func markResults(again: Bool = false) {
        guard !searchResults.isEmpty else {
            if again { views.values.forEach { $0.highlightedSelections = nil } }
            return
        }
        let here = currentPageIndex
        if !again, markedPages.contains(max(0, here - 2)), markedPages.contains(min(pageCount - 1, here + 2)) { return }
        markedPages = max(0, here - 6)..<min(pageCount, here + 7)
        markTask?.cancel()
        markTask = Task { [weak self, pages = markedPages] in
            var marks: [Pane: [PDFSelection]] = [.original: [], .translated: []]
            var began = CACurrentMediaTime()
            for i in pages.sorted(by: { abs($0 - here) < abs($1 - here) }) {
                for k in self?.hitsOnPage[i] ?? 0..<0 {
                    guard let self, k < self.searchResults.count else { return }
                    let hit = self.searchResults[k]
                    if let s = self.selection(of: hit) {
                        s.color = NSColor.systemYellow.withAlphaComponent(0.6)
                        marks[hit.pane]?.append(s)
                    }
                    if CACurrentMediaTime() - began > 0.005 {
                        try? await Task.sleep(nanoseconds: 1_000_000)
                        if Task.isCancelled { return }
                        began = CACurrentMediaTime()
                    }
                }
            }
            guard let self else { return }
            for (pane, list) in marks { self.views[pane]?.highlightedSelections = list.isEmpty ? nil : list }
        }
    }

    func show(_ hit: SearchHit) {
        currentHit = hit.id
        prepareToDraw(hit.pageIndex)
        show(hit.pane) { [self] view in
            guard let s = selection(of: hit) else { return }
            s.color = NSColor.systemOrange.withAlphaComponent(0.8)
            jump {
                view.setCurrentSelection(s, animate: true)
                view.go(to: s)
            }
        }
    }

    /// The next result, or the one before; the first time the next one from the page being read.
    func findNext(_ step: Int = 1) {
        guard !searchResults.isEmpty else { return beginSearch() }
        let n = searchResults.count
        if let currentHit {
            show(searchResults[(currentHit + step + n) % n])
        } else if step > 0 {
            show(searchResults.first { $0.pageIndex >= currentPageIndex } ?? searchResults[0])
        } else {
            show(searchResults.last { $0.pageIndex <= currentPageIndex } ?? searchResults[n - 1])
        }
    }

    // MARK: - Annotation list

    func annotationItems() -> [AnnotationItem] {
        var items: [AnnotationItem] = []
        for (doc, pane) in [(original, Pane.original), (translated, Pane.translated)] {
            guard let doc else { continue }
            for i in 0..<doc.pageCount {
                guard let page = doc.page(at: i) else { continue }
                for a in page.annotations where AnnotationKind.isUserAnnotation(a) && a.type != "Popup" {
                    items.append(AnnotationItem(annotation: a, page: page, pageIndex: i, pane: pane))
                }
            }
        }
        // reading order: page, then top-to-bottom, then left-to-right; original before translation
        return items.sorted { a, b in
            if a.pageIndex != b.pageIndex { return a.pageIndex < b.pageIndex }
            let ay = a.annotation.bounds.maxY, by = b.annotation.bounds.maxY
            if abs(ay - by) > 2 { return ay > by }
            if a.pane != b.pane { return a.pane == .original }
            return a.annotation.bounds.minX < b.annotation.bounds.minX
        }
    }

    func delete(_ item: AnnotationItem) {
        let v = item.pane == .original ? originalView : translatedView
        if let v {
            v.removeAnnotation(item.annotation, from: item.page)
        } else {
            item.page.removeAnnotation(item.annotation)
            if item.pane == .original { dirtyOriginal = true } else { dirtyTranslated = true }
            annotationRevision += 1
            scheduleAutosave()
        }
    }

    func exportAnnotationsMarkdown() {
        let items = annotationItems()
        guard !items.isEmpty else { notice = "还没有批注"; return }
        var md = "# \(title) — 批注\n\n"
        for pane in [Pane.original, .translated] {
            let list = items.filter { $0.pane == pane }
            guard !list.isEmpty else { continue }
            md += "## \(pane.title)\n\n"
            for item in list {
                var line = "- **第 \(item.pageIndex + 1) 页 · \(AnnotationKind.displayName(item.annotation))**"
                if !item.quote.isEmpty { line += "\n  > \(item.quote)" }
                if !item.comment.isEmpty { line += "\n  \(item.comment.replacingOccurrences(of: "\n", with: "\n  "))" }
                md += line + "\n"
            }
            md += "\n"
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(title) 批注.md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try md.write(to: dest, atomically: true, encoding: .utf8)
            notice = "已导出 \(items.count) 条批注"
        } catch {
            notice = "导出失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Translation

    func translate(scope: TranslationScope = .all, ignoreCache: Bool = false) {
        guard !phase.isRunning else { return }
        if viewMode == .original { viewMode = .dual }
        step = .prepare
        timeLeft = nil
        phase = .running(stage: "准备中…", fraction: nil)      // now, not when the task starts: one at a time
        job = Task { [weak self] in
            await self?.runTranslation(scope: scope, ignoreCache: ignoreCache)
        }
    }

    // MARK: - Document type

    /// The type used for translating: the reader's choice, else the guess.
    var effectiveType: DocumentType {
        documentType == .auto ? (detectedType ?? .paper) : documentType
    }

    /// Menu label for the automatic choice, e.g. "自动识别（科技论文）".
    var autoTypeTitle: String {
        detectedType.map { "自动识别（\($0.title)）" } ?? "自动识别"
    }

    func setDocumentType(_ type: DocumentType) {
        guard type != documentType else { return }
        documentType = type
        saveDocumentType()
    }

    private func saveDocumentType() {
        let info = DocumentInfo(type: documentType, detected: detectedType)
        try? JSONEncoder().encode(info).write(to: LoadedDocument.infoURL(in: storageDir), options: .atomic)
    }

    func translateCurrentPage() {
        translate(scope: .pages([currentPageIndex]))
    }

    func cancelTranslation() {
        job?.cancel()
    }

    /// Gives the memory of the local model back. Translations that use it stop too:
    /// they would start it again.
    static func releaseModel() {
        if TranslationSettings.current().provider == .local { open.forEach { $0.cancelTranslation() } }
        LocalModelServer.shared.stop()
    }

    private struct SegmentFile: Decodable {
        struct Segment: Decodable {
            let id: String
            let page: Int
            let text: String
            let skip: String?
            let bbox: [CGFloat]
            var box: CGRect {
                bbox.count == 4 ? CGRect(x: bbox[0], y: bbox[1], width: bbox[2] - bbox[0], height: bbox[3] - bbox[1]) : .zero
            }
        }
        let title: String?
        let segments: [Segment]
        let doc_type: String?
    }

    /// The state of one translation, shared by the requests that run side by side.
    @MainActor
    private final class Run {
        let lang: String
        let segmentsURL: URL
        let paragraphs: [TranslationQueue.Paragraph]
        var queue: TranslationQueue
        /// requests on their way, to give way to the page being read
        var requests: [UUID: Request] = [:]
        struct Request {
            let page: Int
            let began = Date()
            /// how long this one takes, roughly
            let expected: TimeInterval
            let cancel: () -> Void
        }
        var results: [String: String]
        let cache: TranslationCache
        let signature: String
        let total: Int
        let characters: Int
        var done = 0
        var doneCharacters = 0
        var succeeded = 0
        var failures = 0
        /// requests that failed one after the other
        var failuresInARow = 0
        var lastError: Error?
        let began = Date()

        init(lang: String, segmentsURL: URL, paragraphs: [TranslationQueue.Paragraph], queue: TranslationQueue, results: [String: String], cache: TranslationCache,
             signature: String) {
            self.lang = lang
            self.segmentsURL = segmentsURL
            self.paragraphs = paragraphs
            self.queue = queue
            self.results = results
            self.cache = cache
            self.signature = signature
            total = paragraphs.count
            characters = max(1, paragraphs.reduce(0) { $0 + $1.text.count })
        }
    }

    private func runTranslation(scope: TranslationScope, ignoreCache: Bool) async {
        let settings = TranslationSettings.current()
        let lang = settings.targetLang
        let engine = EngineManager.shared
        // the Mac stays awake until it is done
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "翻译文档")
        let began = Date()
        defer {
            run?.cache.save()
            run = nil
            ProcessInfo.processInfo.endActivity(activity)
            if !NSApp.isActive, !closed { NSApp.requestUserAttention(.informationalRequest) }
        }
        Log.info("translate", "\(logName) \(settings.provider.rawValue) \(settings.sourceLang)>\(lang)\(ignoreCache ? ", again" : "")")
        do {
            var modelName: String?
            if settings.provider == .local {
                let spec = LocalModelSpec.resolve(settings.localModel)
                let models = LocalModelManager.shared
                if !models.isInstalled(spec) {
                    try await models.ensureInstalled(spec) { [weak self] p in
                        self?.phase = .running(stage: "首次使用：下载翻译模型 \(spec.name) \(p.text)",
                                               fraction: p.verifying ? nil : p.fraction)
                    }
                }
                if !LocalModelServer.shared.isRunning { modelName = spec.name }
            }
            // the model loads while the pages are analysed
            async let loading = TranslatorFactory.make(settings)
            let hasEarlier = translated != nil && translatedLang == lang
            async let copy = hasEarlier ? nil : LiveTranslation.copy(of: url)
            if !engine.isReady {
                phase = .running(stage: "首次使用：正在安装排版引擎（约 1 分钟）…", fraction: nil)
            }
            try await engine.ensureReady(installIfNeeded: true)
            try Task.checkCancellation()

            // 1. find paragraphs
            if let modelName { phase = .running(stage: "正在启动本地翻译模型 \(modelName)…", fraction: nil) } else { step = .analyze }
            let segmentsURL = storageDir.appendingPathComponent("segments-\(lang).json")
            let earlier = hasEarlier ? await Self.earlierTranslations(in: storageDir, lang: lang) : [:]
            var extract = ["extract", "--input", url.path, "--output", segmentsURL.path, "--lang", lang]
            if !settings.skipReferences { extract.append("--translate-references") }
            _ = try await engine.run(extract) { [weak self] _, cur, total in
                guard let self, self.step == .analyze else { return }
                self.phase = .running(stage: "分析版面 \(cur)/\(total) 页", fraction: total > 0 ? Double(cur) / Double(total) * 0.1 : nil)
            }
            let file = try await Task.detached { try JSONDecoder().decode(SegmentFile.self, from: Data(contentsOf: segmentsURL)) }.value
            let pdfTitle = (original.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String) ?? file.title ?? ""
            if let guess = file.doc_type.flatMap(DocumentType.init(rawValue:)), guess != detectedType {
                detectedType = guess
                saveDocumentType()
            }
            let docType = effectiveType
            var context = TranslatorFactory.context(for: settings, title: pdfTitle.isEmpty ? title : pdfTitle)
            context.documentType = docType
            if docType.wantsContext {
                // each paragraph's predecessor in reading order, for coherent prose
                var previous: String?
                for s in file.segments where s.skip == nil {
                    if let previous, context.previousText[s.text] == nil { context.previousText[s.text] = previous }
                    previous = s.text
                }
            }
            if file.segments.isEmpty {
                throw TranslationError.unsupported("这个 PDF 没有可提取的文字层（可能是扫描件或图片）。请先做 OCR（例如用 Adobe Acrobat、PDF Expert 或 `ocrmypdf`）生成文字层，再来翻译。")
            }
            let translator = try await loading
            try Task.checkCancellation()

            // 2. reuse cached translations
            let cache = TranslationCache(url: storageDir.appendingPathComponent("cache.json"))
            let sig = settings.signature + docType.cacheTag
            var results: [String: String] = [:]
            let translatable = file.segments.filter { $0.skip == nil }
            let inScope: (Int) -> Bool = {
                if case .pages(let set) = scope { return set.contains($0) }
                return true
            }
            for s in translatable {
                let asked = inScope(s.page)
                if let t = ignoreCache && asked ? nil : cache.get(s.text, signature: sig) {
                    results[s.id] = t
                } else if !asked, let t = earlier[s.text] {
                    results[s.id] = t       // made with other settings: the other pages stay as they are
                }
            }
            let todo = translatable.filter { inScope($0.page) && results[$0.id] == nil }
                .map { TranslationQueue.Paragraph(id: $0.id, page: $0.page, text: $0.text, box: $0.box) }
            let queue = TranslationQueue(todo, maxItems: translator.maxBatchItems, maxChars: translator.maxBatchChars,
                                         budget: settings.provider == .local ? LocalModelServer.context - 1024 : .max)
            let current = Run(lang: lang, segmentsURL: segmentsURL, paragraphs: todo, queue: queue, results: results, cache: cache, signature: sig)
            run = current
            Log.info("translate", "\(logName) \(docType.rawValue), \(translatable.count) paragraphs, \(todo.count) to translate, \(current.characters) characters")

            // 3. translate, showing the page being read as it grows and the others when they are complete
            step = .translate
            updateProgress(current)
            if !todo.isEmpty {
                if hasEarlier, let translated { startLive(current, on: translated, isNew: false) }
                else if let copy = await copy { startLive(current, on: copy.document, isNew: true) }
                try Task.checkCancellation()
                live?.add(complete: Array(Set(translatable.map(\.page)).subtracting(todo.map(\.page))))
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for _ in 0..<settings.requests {
                        group.addTask { try await self.work(on: current, with: translator, context: context) }
                    }
                    try await group.waitForAll()
                }
            }

            // 4. typeset the complete document
            step = .typeset
            timeLeft = nil
            let translating = Date().timeIntervalSince(current.began)
            for p in todo where current.results[p.id] == nil { current.results[p.id] = earlier[p.text] }
            try await render(current)
            phase = .idle
            Log.info("translate", "\(logName) " + String(format: "done in %.0f s, translating %.0f s, %.0f characters/s, %d failed",
                                                         Date().timeIntervalSince(began), translating, Double(current.doneCharacters) / max(translating, 0.01), current.failures))
            if current.failures > 0 {
                notice = "有 \(current.failures) 段翻译失败，已保留原来的内容。" + (current.lastError.map { "（\($0.localizedDescription)）" } ?? "") + "再次点击翻译会只补译失败的部分。"
            } else {
                notice = "翻译完成"
            }
        } catch is CancellationError {
            let wasDownloading: Bool
            if case .running(let stage, _) = phase { wasDownloading = stage.contains("下载翻译模型") } else { wasDownloading = false }
            Log.info("translate", "\(logName) " + String(format: "stopped after %.0f s, %d of %d paragraphs", Date().timeIntervalSince(began), run?.done ?? 0, run?.total ?? 0))
            if let run { await settle(run) }
            endLive()
            phase = .idle
            notice = wasDownloading
                ? "已暂停下载翻译模型。下次点“翻译”会从断点继续下载。"
                : "已停止翻译（已完成的部分会保留在缓存中）"
        } catch {
            Log.error("translate", "\(logName) " + String(format: "failed after %.0f s, %d of %d paragraphs: ", Date().timeIntervalSince(began), run?.succeeded ?? 0, run?.total ?? 0)
                + error.localizedDescription)
            let kept = (run?.succeeded ?? 0) > 0
            if let run { await settle(run) }
            endLive()
            phase = .failed(error.localizedDescription + (kept ? "\n已翻译的部分保留着，再点“翻译”会接着翻。" : ""))
        }
    }

    /// The last translation as source paragraph -> translation.
    private nonisolated static func earlierTranslations(in folder: URL, lang: String) async -> [String: String] {
        func read<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
            (try? Data(contentsOf: folder.appendingPathComponent(name))).flatMap { try? JSONDecoder().decode(type, from: $0) }
        }
        guard let file = read(SegmentFile.self, "segments-\(lang).json"),
              let translations = read([String: String].self, "translations-\(lang).json") else { return [:] }
        var out: [String: String] = [:]
        for s in file.segments { if let t = translations[s.id] { out[s.text] = t } }
        return out
    }

    /// Stopped with translated pages on screen: makes them a proper document.
    private func settle(_ run: Run) async {
        guard let live, live.shown > 0, translated === live.document, !closed else { return }
        phase = .running(stage: "保存已翻译的部分…", fraction: nil)
        let before = (try? Data(contentsOf: storageDir.appendingPathComponent("translations-\(run.lang).json")))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        if live.isNew || before.keys.allSatisfy({ run.results[$0] != nil }) {
            await Task {       // this task is cancelled already, a new one is not
                do { try await self.render(run) } catch { Log.error("translate", "\(self.logName) the part that is done could not be saved: \(error.localizedDescription)") }
            }.value
        } else if let saved = PDFDocument(url: translatedURL(for: run.lang)), saved.pageCount == live.document.pageCount {
            // it was being translated again, and the earlier translation is more complete
            for i in 0..<saved.pageCount {
                guard let old = live.document.page(at: i), let new = saved.page(at: i) else { continue }
                new.annotations.filter { AnnotationKind.isUserAnnotation($0) }.forEach(new.removeAnnotation)
                AnnotationCarrier.carry(from: old, to: new)
            }
            endLive()
            forgetLinks()
            translated = saved
            translatedBorders = LinkBorders()
            prepareToDraw(currentPageIndex)
            rewire()
        }
    }

    /// One of the requests running side by side: takes the next paragraphs until there are none left.
    private func work(on run: Run, with translator: Translator, context: TranslationContext) async throws {
        while !run.queue.isEmpty {
            try Task.checkCancellation()
            guard let batch = run.queue.next(reading: currentPageIndex) else {
                try await Task.sleep(nanoseconds: 80_000_000)
                continue
            }
            let request = Task.detached {
                var out = try await translator.translate(batch.map(\.text), context: context)
                // retry items that came back empty, one by one
                for i in out.indices where out[i] == nil {
                    try Task.checkCancellation()
                    do {
                        out[i] = try await translator.translate([batch[i].text], context: context).first ?? nil
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        Log.warning("translate", "second try of \(batch[i].id): \(error.localizedDescription)")
                    }
                    if out[i] == nil { Log.warning("translate", "no usable translation of \(batch[i].id), \(batch[i].text.count) characters") }
                }
                return out
            }
            let id = UUID()
            run.requests[id] = .init(page: batch[0].page, expected: 0.5 + 0.03 * Double(batch.reduce(0) { $0 + $1.text.count })) { request.cancel() }
            defer { run.requests[id] = nil }
            do {
                let out = try await withTaskCancellationHandler { try await request.value } onCancel: { request.cancel() }
                for (p, t) in zip(batch, out) {
                    if let t, !t.isEmpty {
                        run.results[p.id] = t
                        run.succeeded += 1
                        run.cache.set(t, for: p.text, signature: run.signature)
                    } else {
                        run.failures += 1
                    }
                }
                run.cache.saveSometimes()
                run.failuresInARow = 0
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if request.isCancelled {   // made way for another page
                    run.queue.putBack(batch)
                    continue
                }
                run.failures += batch.count
                run.failuresInARow += 1
                run.lastError = error
                Log.warning("translate", "\(batch.count) paragraphs from \(batch[0].id): \(error.localizedDescription)")
                // stop early when nothing works at all (bad key, no network…), or not any more
                if run.succeeded == 0, run.failures >= min(run.total, batch.count * 2) { throw error }
                if run.failuresInARow >= 10 { throw error }
            }
            run.done += batch.count
            run.doneCharacters += batch.reduce(0) { $0 + $1.text.count }
            updateProgress(run)
            live?.add(batch.map(\.page), complete: run.queue.finished(batch))
        }
    }

    /// The reader is on another page. Its paragraphs are next in line; when all
    /// requests are busy with other pages, those that still need a while give way.
    private func followReader() {
        Task { [weak self] in
            guard let self else { return }
            let here = self.currentPageIndex
            try? await Task.sleep(nanoseconds: 500_000_000)   // not for pages that just scroll by
            guard here == self.currentPageIndex, let run = self.run else { return }
            self.live?.moved()
            guard run.queue.waiting[here] != nil, !run.requests.values.contains(where: { $0.page == here }) else { return }
            for r in run.requests.values where Date().timeIntervalSince(r.began) < 0.7 * r.expected { r.cancel() }
        }
    }

    private func updateProgress(_ run: Run) {
        let share = run.total == 0 ? 1 : Double(run.doneCharacters) / Double(run.characters)
        if run.done >= max(8, run.total / 25), run.done < run.total {
            timeLeft = Self.timeLeft(Date().timeIntervalSince(run.began) * (1 - share) / share)
        }
        phase = .running(stage: run.total == 0 ? "使用缓存的译文" : "翻译中 \(run.done)/\(run.total) 段", fraction: 0.1 + 0.8 * share)
    }

    // MARK: - Pages as they are ready

    private func startLive(_ run: Run, on document: PDFDocument, isNew: Bool) {
        live = LiveTranslation(document, isNew: isNew, readingPage: { [weak self] in self?.currentPageIndex ?? 0 },
            typeset: { [weak self] pages, output, layout in
                guard let self else { throw CancellationError() }
                let results = run.results
                let translations = output.deletingPathExtension().appendingPathExtension("texts.json")
                try await Task.detached { try JSONEncoder().encode(results).write(to: translations) }.value
                _ = try await EngineManager.shared.run(self.renderArguments(run, translations: translations, output: output, layout: layout)
                    + ["--pages", pages.map { String($0 + 1) }.joined(separator: ",")])
                // an open note must not lose its page
                while self.translatedView?.isEditing == true { try await Task.sleep(nanoseconds: 300_000_000) }
                return Set(results.keys)
            },
            show: { [weak self] pages, layout, translated in
                guard let self, let live = self.live else { return }
                let waiting = run.paragraphs.filter { !translated.contains($0.id) }
                if self.translated !== live.document {
                    self.forgetLinks()
                    self.links = ParagraphLinks()
                    self.pending = Dictionary(grouping: run.paragraphs.filter { !pages.contains($0.page) }, by: \.page).mapValues { $0.map(\.box) }
                    self.translated = live.document
                    self.translatedBorders = LinkBorders()
                    self.translatedLang = run.lang
                    self.rewire()
                }
                self.startedPages.formUnion(pages)
                if live.isNew {
                    for p in pages {
                        let boxes = waiting.filter { $0.page == p }.map(\.box)
                        self.pending[p] = boxes.isEmpty ? nil : boxes
                    }
                }
                var links = self.links ?? ParagraphLinks.load(from: self.storageDir, lang: run.lang)
                links.update(pages, from: layout)
                self.links = links
                if pages.contains(where: { live.document.page(at: $0)?.annotations.contains(where: AnnotationKind.isUserAnnotation) == true }) { self.forgetUndo() }
                self.annotationRevision += 1
            })
    }

    /// The notes on the translated side are new objects: steps from before can't be undone.
    private func forgetUndo() {
        if let view = translatedView { view.undoManager?.removeAllActions(withTarget: view) }
    }

    private func endLive() {
        live?.stop()
        live = nil
        startedPages = []
        if !pending.isEmpty { pending = [:] }
    }

    private static func timeLeft(_ seconds: Double) -> String {
        seconds < 60 ? "不到 1 分钟" : "约剩 \(Int((seconds / 60).rounded())) 分钟"
    }

    private func renderArguments(_ run: Run, translations: URL, output: URL, layout: URL) -> [String] {
        ["render", "--input", url.path, "--segments", run.segmentsURL.path,
         "--translations", translations.path, "--output", output.path, "--layout", layout.path,
         "--lang", run.lang, "--font-dir", EngineManager.shared.fontCacheDir.path, "--strip-annotations",
         "--doc-type", effectiveType.rawValue]
    }

    /// The complete translated document, which replaces the one made page by page.
    private func render(_ run: Run) async throws {
        isRendering = true
        defer {
            isRendering = false
            if dirtyTranslated, !closed { scheduleAutosave() }
        }
        let lang = run.lang
        let translationsURL = storageDir.appendingPathComponent("translations-\(lang).json")
        let results = run.results
        try await Task.detached { try JSONEncoder().encode(results).write(to: translationsURL, options: .atomic) }.value
        let out = translatedURL(for: lang)
        _ = try await EngineManager.shared.run(renderArguments(run, translations: translationsURL, output: out,
                                                              layout: storageDir.appendingPathComponent("layout-\(lang).json"))) { [weak self] stage, cur, total in
            let f = total > 0 ? Double(cur) / Double(total) : 0
            self?.phase = .running(stage: stage == "render" ? "排版译文 \(cur)/\(total) 页" : (stage == "fonts" ? "准备字体…" : "保存…"),
                                   fraction: 0.9 + 0.1 * f)
        }
        while translatedView?.isEditing == true { try await Task.sleep(nanoseconds: 300_000_000) }
        // reading the links of all pages takes a while in a long paper: not on the main thread
        let loaded = await Task.detached { () -> (LiveTranslation.Copy, LinkBorders.Hidden)? in
            guard let doc = PDFDocument(url: out) else { return nil }
            return (.init(document: doc), LinkBorders.hide(in: doc, pages: 0..<doc.pageCount))
        }.value
        guard let (copy, borders) = loaded, case let newDoc = copy.document else { throw EngineError(message: "生成的译文 PDF 无法打开") }
        // keep the reader's notes on the translated side across re-translations
        if let old = translated, translatedLang == lang {
            var carried = 0
            for i in 0..<min(old.pageCount, newDoc.pageCount) {
                guard let op = old.page(at: i), let np = newDoc.page(at: i) else { continue }
                carried += AnnotationCarrier.carry(from: op, to: np)
            }
            if carried > 0 {
                forgetUndo()
                dirtyTranslated = true
                annotationRevision += 1
            }
        }
        endLive()
        forgetLinks()
        translated = newDoc
        translatedBorders = LinkBorders(borders)
        translatedLang = lang
        isRendering = false
        Recents.shared.note(url) { $0.translated = lang }
        if dirtyTranslated { save(silently: true) }
        rewire()
        if !searched.isEmpty { search(searched) }
    }

    /// The paragraphs moved: forget where they were.
    private func forgetLinks() {
        links = nil
        originalView?.show(nil)
        translatedView?.show(nil)
    }

    // MARK: - Export

    func exportTranslated() {
        guard let translated, let lang = translatedLang else { notice = "还没有译文"; return }
        guard live == nil else { notice = "还在翻译，完成后再导出"; return }
        if dirtyTranslated { save(silently: true) }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(title)（\(Languages.name(lang))）.pdf"
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let dest = panel.url, allowsExport(to: dest) else { return }
        if translatedBorders.restored({ translated.write(to: dest) }) {
            NSWorkspace.shared.activateFileViewerSelecting([dest])
        } else {
            notice = "导出失败"
        }
    }

    func exportBilingual(alternate: Bool) {
        guard translated != nil, let lang = translatedLang else { notice = "还没有译文"; return }
        guard live == nil else { notice = "还在翻译，完成后再导出"; return }
        save(silently: true)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(title)（双语对照）.pdf"
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let dest = panel.url, allowsExport(to: dest) else { return }
        let right = translatedURL(for: lang)
        Task {
            phase = .running(stage: "生成双语 PDF…", fraction: nil)
            do {
                _ = try await EngineManager.shared.run([
                    "bilingual", "--left", url.path, "--right", right.path, "--output", dest.path,
                    "--mode", alternate ? "alternate" : "side",
                ])
                phase = .idle
                NSWorkspace.shared.activateFileViewerSelecting([dest])
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    func revealStorage() {
        NSWorkspace.shared.activateFileViewerSelecting([translatedLang.map { translatedURL(for: $0) } ?? storageDir])
    }
}
