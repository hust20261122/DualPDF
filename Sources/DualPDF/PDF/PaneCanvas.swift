import AppKit
import PDFKit

/// Holds a PDF view and keeps resizing smooth.
///
/// For every step of a resize PDFKit lays out the document and draws all
/// visible pages again. That is slow, and the pictures pile up to gigabytes.
/// So while the window, the sidebar or the handle between the sides moves, the
/// pages that are there are stretched; once the size stays, they are drawn
/// again, sharp.
final class PaneCanvas: NSView {
    let pdf: AnnotatingPDFView
    private var lastChange: CFTimeInterval = 0
    private var settle: Timer?
    /// how much the drawn pages are stretched
    private var ratio: CGFloat = 1

    /// The canvas a view is on already, or a new one.
    static func holding(_ pdf: AnnotatingPDFView) -> PaneCanvas {
        (pdf.superview as? PaneCanvas) ?? PaneCanvas(pdf)
    }

    private init(_ pdf: AnnotatingPDFView) {
        self.pdf = pdf
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        autoresizesSubviews = false
        addSubview(pdf)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The other side, when both have the same zoom.
    private var other: PaneCanvas? { pdf.annotationDelegate?.pdfViewOtherSide(of: pdf)?.superview as? PaneCanvas }

    override func setFrameSize(_ size: NSSize) {
        let old = frame.size
        super.setFrameSize(size)
        guard size != old || pdf.frame.size != size && ratio == 1 else { return }
        // one step alone (a pane that appears) is done right away
        let now = CACurrentMediaTime(), isMoving = inLiveResize || now - lastChange < 0.1
        lastChange = now
        guard pdf.document != nil, pdf.start == nil else { return fit() }
        if !pdf.autoScales {
            // a side that takes its zoom from the other one is stretched with it
            if let other, other.pdf.autoScales, other.ratio != 1 { show(at: other.ratio) } else { fit() }
            return
        }
        let wanted = pdf.frame.width > 50 ? size.width / pdf.frame.width : 0
        guard isMoving, wanted > 0.6, wanted < 1.6 else { return fit() }
        show(at: wanted)
        if let other, !other.pdf.autoScales { other.show(at: wanted) }
        settle?.invalidate()
        let timer = Timer(timeInterval: 0.12, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.fit() }
        }
        settle = timer
        RunLoop.main.add(timer, forMode: .common)   // also while the mouse is down
    }

    /// Stretches what is drawn. The view has the size at which nothing changes for it.
    private func show(at ratio: CGFloat) {
        self.ratio = ratio
        let size = NSSize(width: pdf.autoScales ? pdf.frame.width : (bounds.width / ratio).rounded(), height: (bounds.height / ratio).rounded())
        if pdf.frame.size != size { keepingPlace { pdf.frame = NSRect(origin: .zero, size: size) } }
        transform()
    }

    private func fit() {
        settle?.invalidate()
        settle = nil
        ratio = 1
        transform()
        if pdf.frame != bounds { keepingPlace { pdf.frame = bounds } }
        if let other, other.ratio != 1, !other.pdf.autoScales { other.fit() }
    }

    private func keepingPlace(_ change: () -> Void) {
        let place = pdf.start == nil && pdf.document != nil && pdf.frame.height > 50 ? pdf.place : nil
        change()
        if let place, let now = pdf.place, abs(Double(now.page) + now.offset - Double(place.page) - place.offset) > 0.0005 { pdf.go(to: place) }
    }

    private func transform() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.sublayerTransform = CATransform3DMakeScale(ratio, ratio, 1)
        CATransaction.commit()
    }
}
