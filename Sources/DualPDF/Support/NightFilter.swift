import CoreGraphics

/// Turns a page into its night version: brightness upside down, hues kept, soft
/// white on dark gray instead of white on black. The page is drawn once into a
/// bitmap and its pixels are converted; blending it with an inverted copy of
/// itself looked the same but meant drawing it twice, and took several times longer.
enum NightFilter {
    private static let light: Float = 0.86
    private static let dark: (r: Float, g: Float, b: Float) = (0.145, 0.145, 0.160)

    /// The night color of a page color. This is CoreGraphics' "luminosity" blend
    /// of the inverted page onto the page, then multiply and screen.
    private static func convert(_ r: Float, _ g: Float, _ b: Float) -> (Float, Float, Float) {
        let l = 0.3 * r + 0.59 * g + 0.11 * b, target = 1 - l, d = target - l
        var r = r + d, g = g + d, b = b + d
        let low = min(r, g, b), high = max(r, g, b)
        if low < 0 {
            let k = target / (target - low)
            r = target + (r - target) * k; g = target + (g - target) * k; b = target + (b - target) * k
        }
        if high > 1 {
            let k = (1 - target) / (high - target)
            r = target + (r - target) * k; g = target + (g - target) * k; b = target + (b - target) * k
        }
        func soften(_ v: Float, _ s: Float) -> Float { 1 - (1 - v * light) * (1 - s) }
        return (soften(r, dark.r), soften(g, dark.g), soften(b, dark.b))
    }

    /// 0xAARRGGBB, as in a little-endian bitmap
    private static func convert(_ p: UInt32) -> UInt32 {
        let (r, g, b) = convert(Float((p >> 16) & 255) / 255, Float((p >> 8) & 255) / 255, Float(p & 255) / 255)
        func byte(_ v: Float) -> UInt32 { UInt32(max(0, min(255, (v * 255).rounded()))) }
        return 0xFF00_0000 | byte(r) << 16 | byte(g) << 8 | byte(b)
    }

    private static let grays: [UInt32] = (0..<256).map { convert(UInt32($0) * 0x010101) }

    /// Draws what `drawPage` draws in `context`, in night colors. Returns false
    /// when the context gives no pixels to work with; nothing is drawn then.
    static func draw(in context: CGContext, area: CGRect, page drawPage: (CGContext) -> Void) -> Bool {
        // device space can be upside down: letters drawn that way and turned back
        // have slightly different edges
        var toDevice = context.userSpaceToDeviceSpaceTransform
        let here = context.ctm
        if (toDevice.a * toDevice.d - toDevice.b * toDevice.c) * (here.a * here.d - here.b * here.c) < 0 {
            toDevice = toDevice.concatenating(CGAffineTransform(scaleX: 1, y: -1))
        }
        let box = area.applying(toDevice).insetBy(dx: 0.01, dy: 0.01).integral
        guard box.width >= 1, box.height >= 1, box.width * box.height < 100_000_000,
              let space = context.colorSpace.flatMap({ $0.model == .rgb ? $0 : nil }) ?? CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: Int(box.width), height: Int(box.height), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let data = bitmap.data else { return false }
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.fill(CGRect(origin: .zero, size: box.size))
        bitmap.translateBy(x: -box.minX, y: -box.minY)
        bitmap.concatenate(toDevice)
        drawPage(bitmap)

        let width = bitmap.width
        grays.withUnsafeBufferPointer { grays in
            for y in 0..<bitmap.height {
                let row = (data + y * bitmap.bytesPerRow).assumingMemoryBound(to: UInt32.self)
                // neighbours mostly have the same color
                var last: UInt32 = 0xFFFFFF, night = grays[255]
                for x in 0..<width {
                    let p = row[x] & 0xFFFFFF
                    if p != last {
                        last = p
                        let blue = p & 255
                        night = p == blue &* 0x010101 ? grays[Int(blue)] : convert(p)
                    }
                    row[x] = night
                }
            }
        }
        guard let image = bitmap.makeImage() else { return false }
        context.saveGState()
        context.concatenate(toDevice.inverted())
        context.setBlendMode(.normal)
        context.interpolationQuality = .none
        context.draw(image, in: box)
        context.restoreGState()
        return true
    }
}
