import AppKit
import os
import PDFKit
import SwiftUI

enum Pane: String {
    case original, translated
    var title: String { self == .original ? "原文" : "译文" }
}

@MainActor
protocol AnnotatingPDFViewDelegate: AnyObject {
    var currentTool: AnnotationTool { get }
    var currentColor: AnnotationColor { get }
    func pdfViewAnnotationsDidChange(_ view: AnnotatingPDFView)
    func pdfViewDidBecomeActive(_ view: AnnotatingPDFView)
    /// The view came into a window or left it.
    func pdfViewDidMove(_ view: AnnotatingPDFView)
    /// The view beside this one, if it scrolls and zooms with it.
    func pdfViewOtherSide(of view: AnnotatingPDFView) -> AnnotatingPDFView?
    func pdfViewRequestsTool(_ tool: AnnotationTool)
    /// The reader highlighted with this color: make it the current one.
    func pdfViewPickedColor(_ color: AnnotationColor)
    func pdfViewCopiedText(_ view: AnnotatingPDFView)
    func pdfViewDidScroll(_ view: AnnotatingPDFView)
    /// The reader clicked a link that leads to another place in the document.
    func pdfView(_ view: AnnotatingPDFView, followedLinkFrom place: ReadingPlace)
    func goBack()
    func goForward()
    /// The paragraph at a point of a page (origin top left), if it has a counterpart.
    func pdfView(_ view: AnnotatingPDFView, paragraphAt point: CGPoint, page: Int) -> LinkedParagraph?
    func pdfView(_ view: AnnotatingPDFView, pointsAt paragraph: LinkedParagraph?)
}

/// PDFView with Preview-style annotation tools.
final class AnnotatingPDFView: PDFView, NSPopoverDelegate {
    weak var annotationDelegate: AnnotatingPDFViewDelegate?
    var pane: Pane = .original

    private var tool: AnnotationTool { annotationDelegate?.currentTool ?? .select }
    private var color: AnnotationColor { annotationDelegate?.currentColor ?? .yellow }
    private var author: String {
        let name = UserDefaults.standard.string(forKey: SettingsKey.authorName) ?? ""
        return name.isEmpty ? NSFullUserName() : name
    }
    private var inkWidth: CGFloat {
        let w = UserDefaults.standard.double(forKey: SettingsKey.inkWidth)
        return w > 0 ? CGFloat(w) : 2
    }

    // drawing state
    private var livePage: PDFPage?
    private var liveAnnotation: PDFAnnotation?
    private var livePoints: [NSPoint] = []
    private var dragStart: NSPoint?
    private var markupPending = false
    private var contextTarget: (PDFAnnotation, PDFPage)?
    private var popover: NSPopover?
    /// What each open editor is editing. By popover, because one can finish
    /// closing after the next has opened.
    private var edited: [ObjectIdentifier: (PDFAnnotation, PDFPage, Bool)] = [:]

    // selection bar, linked paragraphs, theme
    private var selectionBar: NSHostingView<SelectionBar>?
    private var selectionPointer = NSPoint.zero
    private var linkView: LinkHighlightView?
    private var shownLink: LinkedParagraph?
    private var pointedLink: LinkedParagraph?
    private var clipObserver: NSObjectProtocol?
    private weak var watchedClip: NSClipView?
    private var selectionObserver: NSObjectProtocol?
    /// read by PDFKit's drawing threads
    private nonisolated(unsafe) var pageTheme = ReadingTheme.paper
    private nonisolated let faintPages = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: [CGRect]]())

    override init(frame: NSRect) {
        super.init(frame: frame)
        autoScales = true
        displayMode = .singlePageContinuous
        displayDirection = .vertical
        displaysPageBreaks = true
        pageBreakMargins = Theme.pageMargins
        recognizesText = false
        theme = .current
        backgroundColor = theme.canvasColor
        selectionObserver = NotificationCenter.default.addObserver(forName: .PDFViewSelectionChanged, object: self, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.selectedText == nil else { return }
                self.hideSelectionBar()
            }
        }
    }

    deinit {
        if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) }
        if let selectionObserver { NotificationCenter.default.removeObserver(selectionObserver) }
    }

    /// PDFKit runs image recognition on every page it shows, to find text in
    /// scans, tables and forms: a second of work and up to 1 GB of memory each
    /// time. Only scans need it. There is no public switch.
    var recognizesText = true { didSet { applySwitches() } }

    /// PDFKit draws a small picture of every page of the document, to have
    /// something to show when the reader scrolls fast. In a book of a thousand
    /// pages they take 300 MB, so there it has to do without.
    var keepsPreviews = true { didSet { applySwitches() } }

    // a new document sets them back
    override var document: PDFDocument? { didSet { applySwitches() } }

    private func applySwitches() {
        switchPDFKit("setDocumentAnalysisEnabled:", recognizesText)
        switchPDFKit("setFormDetectionEnabled:", recognizesText)
        switchPDFKit("enableBackgroundImages:", keepsPreviews)
    }

    /// Sets something PDFKit has no public name for; nothing happens in a version without it.
    private func switchPDFKit(_ name: String, _ on: Bool) {
        let selector = Selector((name))
        guard responds(to: selector), let method = class_getInstanceMethod(PDFView.self, selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(self, selector, on)
    }

    // MARK: - Place

    /// Where to be as soon as the view has a size.
    var start: ReadingPlace?
    /// The zoom to begin with, when the page should not fill the width.
    var startScale: CGFloat?

    /// What is at the top of the view.
    var place: ReadingPlace? {
        guard let document, bounds.height > 0 else { return nil }
        let top = NSPoint(x: bounds.midX, y: isFlipped ? bounds.minY : bounds.maxY)
        guard let page = page(for: top, nearest: true) else { return nil }
        let box = page.bounds(for: displayBox)
        guard box.height > 0, page.rotation % 360 == 0 else { return ReadingPlace(page: document.index(for: page)) }
        return ReadingPlace(page: document.index(for: page), offset: (box.maxY - convert(top, to: page).y) / box.height)
    }

    /// Unlike `go(to: PDFDestination)`, comes back to exactly the same line.
    func go(to place: ReadingPlace) {
        guard let page = document?.page(at: place.page) else { return }
        layoutDocumentView()
        guard page.rotation % 360 == 0, let canvas = documentView, let scroll = canvas.enclosingScrollView else { return go(to: page) }
        let box = page.bounds(for: displayBox), clip = scroll.contentView
        let line = canvas.convert(convert(NSPoint(x: box.midX, y: box.maxY - place.offset * box.height), from: page), from: self)
        var origin = clip.bounds.origin
        origin.y = canvas.isFlipped ? line.y : line.y - clip.bounds.height
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
    }

    // MARK: - Theme

    var theme: ReadingTheme {
        get { pageTheme }
        set {
            guard newValue != pageTheme else { return }
            pageTheme = newValue
            backgroundColor = newValue.canvasColor
            linkView?.color = newValue.accentColor
            if selectionBar != nil { showSelectionBar() }
            redrawPages()
        }
    }

    override func draw(_ page: PDFPage, to context: CGContext) {
        let theme = pageTheme
        // the theme changed while this was being drawn: it would stay in the old colors
        defer { if theme != pageTheme { DispatchQueue.main.async { [weak self] in self?.redrawPages() } } }
        let faint = faintPages.withLock { $0[ObjectIdentifier(page)] }
        theme.draw(in: context) { context in
            super.draw(page, to: context)
            if let faint {
                context.saveGState()
                page.transform(context, for: displayBox)
                context.setBlendMode(.normal)
                context.setFillColor(CGColor(gray: 1, alpha: 0.74))
                context.fill(faint)
                context.restoreGState()
            }
        }
        guard theme == .night else { return }
        // PDFKit multiplies highlights onto the page, which on a dark page only
        // colors the letters: put some of the color behind them as well
        context.saveGState()
        page.transform(context, for: displayBox)
        for a in page.annotations where a.type == "Highlight" {
            context.setFillColor((a.color.usingColorSpace(.sRGB) ?? a.color).withAlphaComponent(0.26).cgColor)
            AnnotationKind.markupRects(a).forEach { context.fill($0) }
        }
        context.restoreGState()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        annotationDelegate?.pdfViewDidMove(self)
    }

    /// The window is gone: gives back the drawn pages.
    func release() {
        closeEditor()
        hideSelectionBar()
        linkView?.isHidden = true
        document = nil
        keepsPreviews = false
    }

    /// PDFKit goes to the top for a moment when the document changes: not a move of the reader.
    private(set) var isReplacing = false

    /// An editor or note is open.
    var isEditing: Bool { popover?.isShown == true || liveAnnotation != nil }

    /// Paragraphs still to be translated look like a sketch of what comes.
    func setFaint(_ paragraphs: [Int: [CGRect]], in doc: PDFDocument?) {
        var faint: [ObjectIdentifier: [CGRect]] = [:]
        for (i, boxes) in paragraphs {
            guard let page = doc?.page(at: i) else { continue }
            let area = page.bounds(for: displayBox)
            faint[ObjectIdentifier(page)] = boxes.map {
                CGRect(x: area.minX + $0.minX, y: area.maxY - $0.maxY, width: $0.width, height: $0.height).insetBy(dx: -2, dy: -1.5)
            }
        }
        faintPages.withLock { [faint] in $0 = faint }
    }

    /// Shows another version of the same pages without moving: the complete
    /// translation after the one that came page by page.
    func show(_ new: PDFDocument?, page: Int) {
        isReplacing = true
        defer { isReplacing = false }
        let same = document != nil && document?.pageCount == new?.pageCount
        let place = documentView?.enclosingScrollView?.contentView.bounds.origin
        let height = documentView?.frame.height ?? 0, zoom = scaleFactor, fits = autoScales
        document = new
        if same, let place {
            if !fits { scaleFactor = zoom }
            layoutDocumentView()
            if let scroll = documentView?.enclosingScrollView, abs((documentView?.frame.height ?? 0) - height) < 2 {
                scroll.contentView.scroll(to: place)
                scroll.reflectScrolledClipView(scroll.contentView)
                return
            }
        }
        if let p = new?.page(at: page) { go(to: p) }
    }

    /// PDFKit keeps the pages it has rendered. Marking the PDF view itself makes
    /// it draw them again; marking the page views or their layers does nothing.
    private func redrawPages() { needsDisplay = true }

    /// Lets the end of the last page scroll clear of the floating dock.
    override func layout() {
        super.layout()
        watchScrolling()
        placeLink()
        if let scroll = documentView?.enclosingScrollView, scroll.contentInsets.bottom != Theme.dockClearance {
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: Theme.dockClearance, right: 0)
            scroll.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: -Theme.dockClearance, right: 0)
        }
        // before anything is drawn, so that the first page does not flash by
        if let place = start, document != nil, bounds.width > 50, bounds.height > 50 {
            start = nil
            if let startScale { scaleFactor = startScale }
            startScale = nil
            go(to: place)
        }
    }

    /// Something in the window (the floating dock) covers the page at the pointer.
    private func isCovered(at event: NSEvent) -> Bool {
        guard let content = window?.contentView else { return false }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        guard let hit = content.hitTest(point) else { return false }
        return !hit.isDescendant(of: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: - Linked paragraphs

    private func watchScrolling() {
        guard let clip = documentView?.enclosingScrollView?.contentView, clip !== watchedClip else { return }
        watchedClip = clip
        if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) }
        clip.postsBoundsChangedNotifications = true
        clipObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.placeSelectionBar()
                self.annotationDelegate?.pdfViewDidScroll(self)
                // the page moved under a resting pointer
                if self.pointedLink != nil, let window = self.window {
                    self.point(at: self.convert(window.mouseLocationOutsideOfEventStream, from: nil))
                }
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.userInfo?["dualpdf"] != nil }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: ["dualpdf": true]))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if event.trackingArea?.userInfo?["dualpdf"] != nil { report(nil) }
    }

    /// Tell the document which paragraph is under the pointer.
    private func point(at loc: NSPoint) {
        guard tool == .select, bounds.contains(loc), let page = page(for: loc, nearest: false), let document else { return report(nil) }
        let box = page.bounds(for: displayBox)
        let p = convert(loc, to: page)
        report(annotationDelegate?.pdfView(self, paragraphAt: CGPoint(x: p.x - box.minX, y: box.maxY - p.y), page: document.index(for: page)))
    }

    private func report(_ link: LinkedParagraph?) {
        guard link != pointedLink else { return }
        pointedLink = link
        annotationDelegate?.pdfView(self, pointsAt: link)
    }

    /// Tints this side of a linked paragraph (nil = none).
    func show(_ link: LinkedParagraph?) {
        shownLink = link
        placeLink()
    }

    private func placeLink() {
        guard let link = shownLink, let canvas = documentView, let page = document?.page(at: link.page) else {
            linkView?.isHidden = true
            return
        }
        let view = linkView ?? LinkHighlightView(frame: .zero)
        linkView = view
        view.color = theme.accentColor
        if view.superview !== canvas { canvas.addSubview(view) }
        let box = page.bounds(for: displayBox)
        let r = link.rect(in: pane).insetBy(dx: -5, dy: -3)
        let onPage = CGRect(x: box.minX + r.minX, y: box.maxY - r.maxY, width: r.width, height: r.height)
        let frame = canvas.convert(convert(onPage, from: page), from: self)
        if view.frame != frame { view.frame = frame }
        view.isHidden = false
    }

    // MARK: - Selection bar

    private var selectedText: String? {
        guard let text = currentSelection?.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// After the mouse made a selection with the plain pointer.
    private func selectionFinished(at loc: NSPoint) {
        guard tool == .select, selectedText != nil, popover?.isShown != true else { return hideSelectionBar() }
        selectionPointer = loc
        showSelectionBar()
    }

    private func showSelectionBar() {
        let root = SelectionBar(current: color, theme: theme) { [weak self] in self?.perform($0) }
        if let selectionBar {
            selectionBar.rootView = root
        } else {
            let bar = NSHostingView(rootView: root)
            addSubview(bar)
            selectionBar = bar
        }
        placeSelectionBar()
    }

    private func hideSelectionBar() {
        selectionBar?.removeFromSuperview()
        selectionBar = nil
    }

    /// Above the selection, or below it when there is no room; hidden while
    /// the selection is scrolled out of view.
    private func placeSelectionBar() {
        guard let bar = selectionBar, let sel = currentSelection else { return }
        let rects = sel.pages.map { convert(sel.bounds(for: $0), from: $0) }.filter { !$0.isEmpty }
        guard let first = rects.first else { return hideSelectionBar() }
        let area = rects.dropFirst().reduce(first) { $0.union($1) }
        let room = SelectionBar.shadowRoom
        let size = bar.fittingSize
        let gap: CGFloat = 8 - room
        let above = isFlipped ? area.minY - gap - size.height : area.maxY + gap
        let below = isFlipped ? area.maxY + gap : area.minY - gap - size.height
        func fits(_ y: CGFloat) -> Bool { y + room >= bounds.minY + 4 && y + size.height - room <= bounds.maxY - 4 }
        bar.isHidden = !area.intersects(bounds)
        let y = fits(above) ? above : fits(below) ? below : bounds.midY - size.height / 2
        let wanted = min(max(selectionPointer.x, area.minX), area.maxX) - size.width / 2
        let x = max(bounds.minX + 4 - room, min(wanted, bounds.maxX - 14 + room - size.width))
        bar.frame = NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    private func perform(_ action: SelectionBar.Action) {
        guard let sel = currentSelection else { return hideSelectionBar() }
        hideSelectionBar()
        switch action {
        case .highlight(let c):
            annotationDelegate?.pdfViewPickedColor(c)
            addMarkup(.highlight, color: c, selection: sel)
            clearSelection()
        case .underline:
            underlineSelection()
        case .note:
            highlightWithNote()
        case .translate:
            translateSelection()
        case .copy:
            copy(nil)
            annotationDelegate?.pdfViewCopiedText(self)
        }
    }

    // MARK: - Mouse

    /// Where the page was when the mouse went down on a link.
    private var linkStart: ReadingPlace?

    private func isLink(at loc: NSPoint) -> Bool {
        guard let page = page(for: loc, nearest: false), let a = page.annotation(at: convert(loc, to: page)), a.type == "Link" else { return false }
        return a.url == nil
    }

    private func linkFollowed() {
        guard let from = linkStart else { return }
        linkStart = nil
        annotationDelegate?.pdfView(self, followedLinkFrom: from)
    }

    /// The back and forward buttons some mice have.
    override func otherMouseDown(with event: NSEvent) {
        switch event.buttonNumber {
        case 3: annotationDelegate?.goBack()
        case 4: annotationDelegate?.goForward()
        default: super.otherMouseDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        hideSelectionBar()
        annotationDelegate?.pdfViewDidBecomeActive(self)
        window?.makeFirstResponder(self)
        let loc = convert(event.locationInWindow, from: nil)
        linkStart = tool == .select && isLink(at: loc) ? place : nil
        switch tool {
        case .select:
            if event.clickCount == 1, let (a, page) = userAnnotation(at: loc),
               a.type == "Text" || a.type == "FreeText" {
                showEditor(for: a, on: page, isNew: false)
                return
            }
            super.mouseDown(with: event)
            // as below: the mouse may already be up again
            if NSEvent.pressedMouseButtons & 1 == 0, let window {
                linkFollowed()
                selectionFinished(at: convert(window.mouseLocationOutsideOfEventStream, from: nil))
            }
        case .highlight, .underline, .strikeout:
            markupPending = true
            super.mouseDown(with: event)
            // PDFView may track the drag itself and swallow mouseUp
            if NSEvent.pressedMouseButtons & 1 == 0 { finishMarkup() }
        case .note:
            placeNote(at: loc)
        case .text:
            placeTextBox(at: loc)
        case .ink:
            beginInk(at: loc)
        case .rectangle:
            beginRect(at: loc)
        case .eraser:
            erase(at: loc)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        switch tool {
        case .ink: continueInk(at: loc)
        case .rectangle: continueRect(at: loc)
        case .eraser: erase(at: loc)
        case .note, .text: break
        default: super.mouseDragged(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        switch tool {
        case .ink: endInk()
        case .rectangle: endRect()
        case .eraser, .note, .text: break
        case .highlight, .underline, .strikeout:
            super.mouseUp(with: event)
            finishMarkup()
        case .select:
            super.mouseUp(with: event)
            linkFollowed()
            selectionFinished(at: convert(event.locationInWindow, from: nil))
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if isCovered(at: event) || selectionBar?.frame.insetBy(dx: SelectionBar.shadowRoom, dy: SelectionBar.shadowRoom).contains(loc) == true {
            report(nil)
            NSCursor.arrow.set()
            return
        }
        point(at: loc)
        if tool.usesCrosshair {
            NSCursor.crosshair.set()
        } else if tool == .eraser {
            (userAnnotation(at: loc) != nil ? NSCursor.pointingHand : NSCursor.crosshair).set()
        } else {
            super.mouseMoved(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            hideSelectionBar()
            clearSelection()
            annotationDelegate?.pdfViewRequestsTool(.select)
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - Annotation helpers (with undo)

    func addAnnotation(_ a: PDFAnnotation, to page: PDFPage, actionName: String = "添加批注") {
        page.addAnnotation(a)
        undoManager?.registerUndo(withTarget: self) { view in
            MainActor.assumeIsolated { view.removeAnnotation(a, from: page, actionName: actionName) }
        }
        undoManager?.setActionName(actionName)
        changed()
    }

    func removeAnnotation(_ a: PDFAnnotation, from page: PDFPage, actionName: String = "删除批注") {
        page.removeAnnotation(a)
        undoManager?.registerUndo(withTarget: self) { view in
            MainActor.assumeIsolated { view.addAnnotation(a, to: page, actionName: actionName) }
        }
        undoManager?.setActionName(actionName)
        changed()
    }

    func recolor(_ a: PDFAnnotation, on page: PDFPage, to c: AnnotationColor) {
        let old = a.color
        a.color = a.type == "Highlight" ? c.highlight : (a.type == "FreeText" ? a.color : c.stroke)
        if a.type == "FreeText" { a.fontColor = c.stroke }
        if a.type == "Text" { a.color = c.highlight }
        undoManager?.registerUndo(withTarget: self) { view in
            MainActor.assumeIsolated {
                a.color = old
                view.annotationsChanged(on: page)
                view.changed()
            }
        }
        annotationsChanged(on: page)
        changed()
    }

    private func changed() {
        if theme == .night { redrawPages() }
        annotationDelegate?.pdfViewAnnotationsDidChange(self)
    }

    private func stamp(_ a: PDFAnnotation) {
        a.userName = author
        a.modificationDate = Date()
    }

    func userAnnotation(at viewPoint: NSPoint) -> (PDFAnnotation, PDFPage)? {
        guard let page = page(for: viewPoint, nearest: false) else { return nil }
        let p = convert(viewPoint, to: page)
        for a in page.annotations.reversed() where AnnotationKind.isUserAnnotation(a) {
            let hit: Bool
            if AnnotationKind.isMarkup(a) {
                hit = AnnotationKind.markupRects(a).contains { $0.insetBy(dx: -1, dy: -1).contains(p) }
            } else if a.type == "Ink" {
                hit = a.bounds.insetBy(dx: -3, dy: -3).contains(p)
            } else {
                hit = a.bounds.contains(p)
            }
            if hit { return (a, page) }
        }
        return nil
    }

    // MARK: - Text markup

    private func finishMarkup() {
        guard markupPending else { return }
        markupPending = false
        guard let subtype = tool.markupSubtype, let sel = currentSelection,
              !(sel.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        addMarkup(subtype, color: color, selection: sel)
        clearSelection()
    }

    @discardableResult
    func addMarkup(_ subtype: PDFAnnotationSubtype, color: AnnotationColor, selection: PDFSelection, comment: String? = nil) -> [(PDFAnnotation, PDFPage)] {
        var rectsByPage: [(PDFPage, [CGRect])] = []
        for line in selection.selectionsByLine() {
            for page in line.pages {
                let r = line.bounds(for: page)
                guard r.width > 0.5, r.height > 0.5 else { continue }
                if let i = rectsByPage.firstIndex(where: { $0.0 === page }) {
                    rectsByPage[i].1.append(r)
                } else {
                    rectsByPage.append((page, [r]))
                }
            }
        }
        var created: [(PDFAnnotation, PDFPage)] = []
        undoManager?.beginUndoGrouping()
        for (page, rects) in rectsByPage {
            let union = rects.dropFirst().reduce(rects[0]) { $0.union($1) }
            let a = PDFAnnotation(bounds: union, forType: subtype, withProperties: nil)
            var quads: [NSValue] = []
            for r in rects {
                let x0 = r.minX - union.minX, x1 = r.maxX - union.minX
                let y0 = r.minY - union.minY, y1 = r.maxY - union.minY
                quads += [NSValue(point: NSPoint(x: x0, y: y1)), NSValue(point: NSPoint(x: x1, y: y1)),
                          NSValue(point: NSPoint(x: x0, y: y0)), NSValue(point: NSPoint(x: x1, y: y0))]
            }
            a.quadrilateralPoints = quads
            a.color = color.color(for: subtype)
            if let comment, !comment.isEmpty { a.contents = comment }
            stamp(a)
            addAnnotation(a, to: page, actionName: AnnotationKind.displayName(a))
            created.append((a, page))
        }
        undoManager?.endUndoGrouping()
        return created
    }

    // MARK: - Notes and text boxes

    private func placeNote(at loc: NSPoint) {
        guard let page = page(for: loc, nearest: true) else { return }
        let p = convert(loc, to: page)
        let a = PDFAnnotation(bounds: CGRect(x: p.x - 10, y: p.y - 10, width: 20, height: 20), forType: .text, withProperties: nil)
        a.iconType = .comment
        a.color = color.highlight
        a.contents = ""
        stamp(a)
        addAnnotation(a, to: page, actionName: "添加便签")
        showEditor(for: a, on: page, isNew: true)
    }

    private func placeTextBox(at loc: NSPoint) {
        guard let page = page(for: loc, nearest: true) else { return }
        let p = convert(loc, to: page)
        let a = PDFAnnotation(bounds: CGRect(x: p.x, y: p.y - 36, width: 220, height: 36), forType: .freeText, withProperties: nil)
        a.font = NSFont.systemFont(ofSize: 12)
        a.fontColor = color.stroke
        a.color = .clear
        a.alignment = .left
        let border = PDFBorder()
        border.lineWidth = 0
        a.border = border
        a.contents = ""
        stamp(a)
        addAnnotation(a, to: page, actionName: "添加文本框")
        showEditor(for: a, on: page, isNew: true)
    }

    func showEditor(for a: PDFAnnotation, on page: PDFPage, isNew: Bool) {
        popover?.close()
        let model = AnnotationEditorModel(annotation: a, page: page)
        model.onChange = { [weak self] in
            guard let self else { return }
            a.modificationDate = Date()
            if a.type == "FreeText" { self.fitTextBox(a) }
            self.annotationsChanged(on: page)
            self.changed()
        }
        model.onDelete = { [weak self] in
            self?.popover?.close()
            self?.removeAnnotation(a, from: page)
        }
        model.onRecolor = { [weak self] c in self?.recolor(a, on: page, to: c) }
        let pop = NSPopover()
        pop.behavior = .transient
        pop.delegate = self
        let content = NSHostingController(rootView: AnnotationEditorView(model: model))
        content.sizingOptions = .preferredContentSize   // else the arrow ends up away from the note
        pop.contentViewController = content
        popover = pop
        edited[ObjectIdentifier(pop)] = (a, page, isNew)
        let rect = convert(a.bounds, from: page)
        pop.show(relativeTo: rect, of: self, preferredEdge: .maxY)
    }

    nonisolated func popoverDidClose(_ notification: Notification) {
        let closed = notification.object as? NSPopover
        MainActor.assumeIsolated {
            // drop notes / text boxes that were created but left empty
            if let closed { finished(closed) }
            if closed === popover { popover = nil }
        }
    }

    private func finished(_ editor: NSPopover) {
        guard let (a, page, isNew) = edited.removeValue(forKey: ObjectIdentifier(editor)), isNew,
              (a.contents ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              a.type == "Text" || a.type == "FreeText" else { return }
        page.removeAnnotation(a)
        undoManager?.removeAllActions(withTarget: self)
        changed()
    }

    /// Closes an open note at once, before the document is saved for the last time.
    func closeEditor() {
        guard let popover else { return }
        finished(popover)
        popover.close()
    }

    private func fitTextBox(_ a: PDFAnnotation) {
        let font = a.font ?? NSFont.systemFont(ofSize: 12)
        let text = (a.contents ?? "") as NSString
        let width = max(a.bounds.width, 60)
        let size = text.boundingRect(with: NSSize(width: width - 6, height: 10_000),
                                     options: [.usesLineFragmentOrigin], attributes: [.font: font]).size
        let h = max(ceil(size.height) + 8, font.pointSize + 10)
        var b = a.bounds
        b.origin.y = b.maxY - h
        b.size.height = h
        a.bounds = b
    }

    // MARK: - Ink

    private func beginInk(at loc: NSPoint) {
        guard let page = page(for: loc, nearest: true) else { return }
        livePage = page
        livePoints = [convert(loc, to: page)]
        let a = PDFAnnotation(bounds: page.bounds(for: displayBox), forType: .ink, withProperties: nil)
        a.color = color.stroke
        let border = PDFBorder()
        border.lineWidth = inkWidth
        a.border = border
        page.addAnnotation(a)
        liveAnnotation = a
    }

    private func continueInk(at loc: NSPoint) {
        guard let page = livePage, let a = liveAnnotation else { return }
        let p = convert(loc, to: page)
        if let last = livePoints.last, hypot(last.x - p.x, last.y - p.y) < 0.8 { return }
        livePoints.append(p)
        a.paths?.forEach { a.remove($0) }
        a.add(Self.smoothPath(livePoints, offset: a.bounds.origin))
        annotationsChanged(on: page)
    }

    private func endInk() {
        guard let page = livePage, let temp = liveAnnotation else { return }
        page.removeAnnotation(temp)
        defer { livePage = nil; liveAnnotation = nil; livePoints = [] }
        guard livePoints.count >= 2 else { annotationsChanged(on: page); return }
        let pad = inkWidth * 2
        let xs = livePoints.map(\.x), ys = livePoints.map(\.y)
        let bounds = CGRect(x: xs.min()! - pad, y: ys.min()! - pad,
                            width: xs.max()! - xs.min()! + 2 * pad, height: ys.max()! - ys.min()! + 2 * pad)
        let a = PDFAnnotation(bounds: bounds, forType: .ink, withProperties: nil)
        a.color = color.stroke
        let border = PDFBorder()
        border.lineWidth = inkWidth
        a.border = border
        a.add(Self.smoothPath(livePoints, offset: bounds.origin))
        stamp(a)
        addAnnotation(a, to: page, actionName: "手写")
    }

    /// Quadratic smoothing through midpoints; points are made relative to the annotation origin.
    static func smoothPath(_ points: [NSPoint], offset: NSPoint) -> NSBezierPath {
        let pts = points.map { NSPoint(x: $0.x - offset.x, y: $0.y - offset.y) }
        let path = NSBezierPath()
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        guard let first = pts.first else { return path }
        path.move(to: first)
        if pts.count < 3 {
            pts.dropFirst().forEach { path.line(to: $0) }
            return path
        }
        for i in 1..<(pts.count - 1) {
            let mid = NSPoint(x: (pts[i].x + pts[i + 1].x) / 2, y: (pts[i].y + pts[i + 1].y) / 2)
            path.curve(to: mid, controlPoint1: pts[i], controlPoint2: pts[i])
        }
        path.line(to: pts.last!)
        return path
    }

    // MARK: - Rectangle

    private func beginRect(at loc: NSPoint) {
        guard let page = page(for: loc, nearest: true) else { return }
        livePage = page
        let p = convert(loc, to: page)
        dragStart = p
        let a = PDFAnnotation(bounds: CGRect(origin: p, size: .zero), forType: .square, withProperties: nil)
        a.color = color.stroke
        let border = PDFBorder()
        border.lineWidth = 1.5
        a.border = border
        page.addAnnotation(a)
        liveAnnotation = a
    }

    private func continueRect(at loc: NSPoint) {
        guard let page = livePage, let a = liveAnnotation, let start = dragStart else { return }
        let p = convert(loc, to: page)
        a.bounds = CGRect(x: min(start.x, p.x), y: min(start.y, p.y), width: abs(p.x - start.x), height: abs(p.y - start.y))
        annotationsChanged(on: page)
    }

    private func endRect() {
        guard let page = livePage, let a = liveAnnotation else { return }
        page.removeAnnotation(a)
        defer { livePage = nil; liveAnnotation = nil; dragStart = nil }
        guard a.bounds.width > 4, a.bounds.height > 4 else { annotationsChanged(on: page); return }
        stamp(a)
        addAnnotation(a, to: page, actionName: "矩形框")
    }

    // MARK: - Eraser

    private func erase(at loc: NSPoint) {
        guard let (a, page) = userAnnotation(at: loc) else { return }
        removeAnnotation(a, from: page)
    }

    // MARK: - Context menu

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        let loc = convert(event.locationInWindow, from: nil)
        var items: [NSMenuItem] = []

        if let target = userAnnotation(at: loc) {
            contextTarget = target
            let (a, _) = target
            let header = NSMenuItem(title: AnnotationKind.displayName(a), action: nil, keyEquivalent: "")
            header.isEnabled = false
            items.append(header)
            items.append(item(a.type == "Text" || a.type == "FreeText" ? "编辑…" : "添加/编辑备注…", #selector(editContextAnnotation)))
            items.append(colorMenu("颜色", #selector(recolorContextAnnotation(_:))))
            if AnnotationKind.isMarkup(a) {
                items.append(item("复制标记的文字", #selector(copyContextAnnotationText)))
            }
            items.append(item("删除批注", #selector(deleteContextAnnotation)))
        } else if let sel = currentSelection, !(sel.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(item("翻译所选文字", #selector(translateSelection)))
            items.append(.separator())
            items.append(colorMenu("高亮", #selector(highlightSelection(_:))))
            items.append(item("下划线", #selector(underlineSelection)))
            items.append(item("删除线", #selector(strikeSelection)))
            items.append(item("高亮并写备注…", #selector(highlightWithNote)))
        }
        if !items.isEmpty {
            items.append(.separator())
            for (i, it) in items.enumerated() { menu.insertItem(it, at: i) }
        }
        return menu
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
        it.target = self
        return it
    }

    private func colorMenu(_ title: String, _ action: Selector) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for c in AnnotationColor.allCases {
            let it = NSMenuItem(title: c.title, action: action, keyEquivalent: "")
            it.target = self
            it.representedObject = c.rawValue
            it.image = Self.swatchImage(c.highlight)
            sub.addItem(it)
        }
        parent.submenu = sub
        return parent
    }

    private static func swatchImage(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { r in
            color.setFill()
            NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }

    @objc private func editContextAnnotation() {
        guard let (a, page) = contextTarget else { return }
        showEditor(for: a, on: page, isNew: false)
    }

    @objc private func recolorContextAnnotation(_ sender: NSMenuItem) {
        guard let (a, page) = contextTarget,
              let raw = sender.representedObject as? String, let c = AnnotationColor(rawValue: raw) else { return }
        recolor(a, on: page, to: c)
    }

    @objc private func copyContextAnnotationText() {
        guard let (a, page) = contextTarget else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(AnnotationKind.markedText(a, on: page), forType: .string)
    }

    @objc private func deleteContextAnnotation() {
        guard let (a, page) = contextTarget else { return }
        removeAnnotation(a, from: page)
    }

    @objc private func highlightSelection(_ sender: NSMenuItem) {
        guard let sel = currentSelection else { return }
        let c = (sender.representedObject as? String).flatMap(AnnotationColor.init(rawValue:)) ?? color
        addMarkup(.highlight, color: c, selection: sel)
        clearSelection()
    }

    @objc private func underlineSelection() {
        guard let sel = currentSelection else { return }
        addMarkup(.underline, color: color, selection: sel)
        clearSelection()
    }

    @objc private func strikeSelection() {
        guard let sel = currentSelection else { return }
        addMarkup(.strikeOut, color: color, selection: sel)
        clearSelection()
    }

    @objc private func highlightWithNote() {
        guard let sel = currentSelection else { return }
        let created = addMarkup(.highlight, color: color, selection: sel)
        clearSelection()
        if let (a, page) = created.first { showEditor(for: a, on: page, isNew: false) }
    }

    // MARK: - Quick translation of a selection

    @objc func translateSelection() {
        guard let sel = currentSelection, let text = sel.string,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let page = sel.pages.first else { return }
        popover?.close()
        let rect = convert(sel.bounds(for: page), from: page)
        let pop = NSPopover()
        pop.behavior = .transient
        let content = NSHostingController(rootView: QuickTranslateView(text: text))
        content.sizingOptions = .preferredContentSize   // grows when the translation arrives
        pop.contentViewController = content
        pop.delegate = self
        popover = pop
        pop.show(relativeTo: rect, of: self, preferredEdge: .maxY)
    }
}
