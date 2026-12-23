import AppKit
import PDFKit

/// Keeps the original and translated views at the same position and zoom.
/// The translated PDF has identical page geometry, so mirroring the scroll
/// offset gives a line-accurate match.
@MainActor
final class PDFScrollSync {
    private weak var left: PDFView?
    private weak var right: PDFView?
    private var observers: [NSObjectProtocol] = []
    private var syncing = false
    /// The side that was there first. A view that has just appeared scrolls about
    /// while it lays out its pages: until it is calm it follows and does not lead.
    private weak var leader: PDFView?
    private var calmAt: CFTimeInterval = 0
    private var isSettling: Bool { CACurrentMediaTime() < calmAt }

    var enabled: Bool { UserDefaults.standard.bool(forKey: SettingsKey.syncScroll) }

    func attach(_ a: PDFView?, _ b: PDFView?) {
        detach()
        let isNewLeft = a == nil || a !== left, isNewRight = b == nil || b !== right
        left = a
        right = b
        leader = isNewLeft && !isNewRight ? b : a
        guard let a, let b else { return }
        calmAt = CACurrentMediaTime() + 0.6
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak a, weak b] in
            if let self, self.enabled, self.left === a, self.right === b { self.realign() }
        }
        for view in [a, b] {
            if let clip = view.documentView?.enclosingScrollView?.contentView {
                clip.postsBoundsChangedNotifications = true
                observers.append(NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
                ) { [weak self, weak view] _ in
                    MainActor.assumeIsolated { self?.scrolled(view) }
                })
            }
            observers.append(NotificationCenter.default.addObserver(
                forName: .PDFViewScaleChanged, object: view, queue: .main
            ) { [weak self, weak view] _ in
                MainActor.assumeIsolated { self?.scaled(view) }
            })
        }
        realign()
    }

    func detach() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    /// Bring the side that has just appeared, or else the translation, to where the other one is.
    func realign() {
        guard let a = leader ?? left, let b = other(a) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, a.document != nil, b.document != nil else { return }
            self.syncing = true
            if abs(b.scaleFactor - a.scaleFactor) > 0.001 { b.scaleFactor = a.scaleFactor }
            self.syncing = false
            DispatchQueue.main.async { self.mirror(from: a, to: b) }
        }
    }

    private func other(_ v: PDFView) -> PDFView? {
        if v === left { return right }
        if v === right { return left }
        return nil
    }

    private func scrolled(_ src: PDFView?) {
        guard enabled, !syncing, let src, let dst = other(src) else { return }
        if (src as? AnnotatingPDFView)?.isReplacing == true { return }
        if isSettling, src !== leader { return realign() }
        mirror(from: src, to: dst)
    }

    private func scaled(_ src: PDFView?) {
        guard enabled, !syncing, let src, let dst = other(src), dst.document != nil else { return }
        if (src as? AnnotatingPDFView)?.isReplacing == true { return }
        if isSettling, src !== leader { return realign() }
        syncing = true
        dst.scaleFactor = src.scaleFactor
        syncing = false
        DispatchQueue.main.async { [weak self] in self?.mirror(from: src, to: dst) }
    }

    private func mirror(from src: PDFView, to dst: PDFView) {
        guard !syncing,
              let sClip = src.documentView?.enclosingScrollView?.contentView,
              let dClip = dst.documentView?.enclosingScrollView?.contentView,
              let sDoc = src.documentView, let dDoc = dst.documentView else { return }
        syncing = true
        defer { syncing = false }
        if abs(sDoc.frame.height - dDoc.frame.height) < 2 {
            var origin = dClip.bounds.origin
            origin.y = sClip.bounds.origin.y
            // How far the pages reach beyond each side. A side with room to spare
            // centres them itself, by a negative offset that is only right for its own width.
            let hidden = sDoc.frame.width - sClip.bounds.width, room = dDoc.frame.width - dClip.bounds.width
            if room <= 0 {
                origin.x = room / 2
            } else if hidden > 0 {
                origin.x = min(max(sClip.bounds.origin.x / hidden, 0), 1) * room
            }
            dClip.scroll(to: origin)
            dClip.enclosingScrollView?.reflectScrolledClipView(dClip)
        } else {
            // geometry differs (e.g. still loading): align by page and point instead
            let probe = NSPoint(x: src.bounds.midX, y: src.bounds.maxY - 2)
            guard let page = src.page(for: probe, nearest: true),
                  let sdoc = src.document, let ddoc = dst.document,
                  let dpage = ddoc.page(at: sdoc.index(for: page)) else { return }
            let point = src.convert(probe, to: page)
            dst.go(to: PDFDestination(page: dpage, at: point))
        }
    }
}
