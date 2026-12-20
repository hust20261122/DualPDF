import AppKit
import PDFKit
import SwiftUI

/// Measures shared by the reader's views.
enum Theme {
    /// Room around each page, in page points (it scales with the page).
    static let pageMargins = NSEdgeInsets(top: 4, left: 16, bottom: 18, right: 16)

    /// Space the floating dock needs below the last page.
    static let dockClearance: CGFloat = 64
}

/// How pages and the window around them are colored: white paper (follows the
/// system's light or dark appearance), warm paper, or night.
enum ReadingTheme: String, CaseIterable, Identifiable {
    case paper, warm, night

    var id: String { rawValue }

    static var current: ReadingTheme {
        UserDefaults.standard.string(forKey: SettingsKey.readingTheme).flatMap(ReadingTheme.init(rawValue:)) ?? .paper
    }

    var title: String {
        switch self {
        case .paper: return "白"
        case .warm: return "暖"
        case .night: return "夜"
        }
    }

    var longTitle: String {
        switch self {
        case .paper: return "白色纸张"
        case .warm: return "暖色纸张"
        case .night: return "夜间"
        }
    }

    /// Always a definite scheme: going back to nil ("as the system") leaves
    /// a window in the scheme it had.
    func colorScheme(system: ColorScheme) -> ColorScheme {
        switch self {
        case .paper: return system
        case .warm: return .light
        case .night: return .dark
        }
    }

    // MARK: window colors

    /// The active tool, the selection, links to the matching paragraph.
    var accentColor: NSColor {
        self == .warm ? Self.rgb(0.522, 0.310, 0.043)
            : Self.dynamic(light: (0.325, 0.290, 0.718), dark: (0.600, 0.570, 0.950))
    }
    var accent: Color { Color(nsColor: accentColor) }

    /// The accent as a fill under white text.
    var accentFill: Color {
        self == .warm ? accent : Color(nsColor: Self.dynamic(light: (0.325, 0.290, 0.718), dark: (0.400, 0.365, 0.800)))
    }

    /// The desk the pages lie on: darker than the toolbar, so pages stand out.
    var canvasColor: NSColor {
        self == .warm ? Self.rgb(0.906, 0.863, 0.784)
            : Self.dynamic(light: (0.910, 0.910, 0.922), dark: (0.094, 0.094, 0.102))
    }
    var canvas: Color { Color(nsColor: canvasColor) }

    /// nil = the system's own toolbar
    var toolbar: Color? {
        switch self {
        case .paper: return nil
        case .warm: return Color(nsColor: Self.rgb(0.965, 0.937, 0.886))
        case .night: return Color(nsColor: Self.rgb(0.157, 0.157, 0.169))
        }
    }

    /// Floating bars. Opaque: they lie half on white paper and half on the desk,
    /// and text showing through made them hard to read.
    var floating: Color {
        Color(nsColor: self == .warm ? Self.rgb(0.988, 0.969, 0.929)
            : Self.dynamic(light: (0.984, 0.984, 0.988), dark: (0.196, 0.196, 0.212)))
    }

    /// The sidebar, between the toolbar and the desk.
    var sidebar: Color {
        Color(nsColor: self == .warm ? Self.rgb(0.945, 0.914, 0.855)
            : Self.dynamic(light: (0.957, 0.957, 0.965), dark: (0.129, 0.129, 0.141)))
    }

    /// Cards lying on the desk.
    var card: Color {
        Color(nsColor: self == .warm ? Self.rgb(0.984, 0.961, 0.914)
            : Self.dynamic(light: (0.992, 0.992, 0.996), dark: (0.161, 0.161, 0.176)))
    }

    /// An empty page, as `draw(in:page:)` would show it.
    var sheet: Color {
        switch self {
        case .paper: return .white
        case .warm: return Color(nsColor: Self.rgb(0.984, 0.957, 0.902))
        case .night: return Color(nsColor: Self.rgb(0.145, 0.145, 0.160))
        }
    }

    /// Lines and text on `sheet`.
    var ink: Color { self == .night ? .white : .black }

    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    private static func dynamic(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> NSColor {
        NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return rgb(c.0, c.1, c.2)
        }
    }

    // MARK: pages

    /// Draws a page in this theme. Only what is on screen changes; files,
    /// exports and prints keep the original colors.
    func draw(in context: CGContext, page drawPage: (CGContext) -> Void) {
        let area = context.boundingBoxOfClipPath
        if self == .night, !area.isNull, !area.isInfinite, NightFilter.draw(in: context, area: area, page: drawPage) { return }
        drawPage(context)
        guard self == .warm, !area.isNull, !area.isInfinite else { return }
        context.saveGState()
        context.setBlendMode(.multiply)
        context.setFillColor(CGColor(srgbRed: 0.984, green: 0.957, blue: 0.902, alpha: 1))
        context.fill(area)
        context.restoreGState()
    }
}

/// The system's light or dark setting, whatever a window's own scheme is.
@MainActor
final class SystemAppearance: ObservableObject {
    static let shared = SystemAppearance()
    @Published private(set) var scheme: ColorScheme
    private var observation: NSKeyValueObservation?

    private init() {
        scheme = Self.read()
        observation = NSApplication.shared.observe(\.effectiveAppearance) { _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let now = Self.read()
                    if SystemAppearance.shared.scheme != now { SystemAppearance.shared.scheme = now }
                }
            }
        }
    }

    private static func read() -> ColorScheme {
        NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }
}

/// The look of everything that floats over the pages: the dock, the selection
/// bar, messages and cards. A lit edge and two shadows, one tight and one wide.
struct FloatingSurface: ViewModifier {
    var radius: CGFloat
    var lift: CGFloat = 1
    @Environment(\.readingTheme) private var theme
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(theme.floating, in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(scheme == .dark ? 0.14 : 0.09), lineWidth: 0.5))
            .overlay(shape.inset(by: 0.5).strokeBorder(
                LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.13 : 0.9), .white.opacity(0)], startPoint: .top, endPoint: .center),
                lineWidth: 1).allowsHitTesting(false))
            .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.10), radius: 1.5 * lift, y: 1 * lift)
            .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.13), radius: 14 * lift, y: 7 * lift)
    }
}

extension View {
    func floatingSurface(radius: CGFloat, lift: CGFloat = 1) -> some View { modifier(FloatingSurface(radius: radius, lift: lift)) }

    /// A page of paper: its edge and the shadow it throws on the desk.
    func paperEdge(radius: CGFloat = 3, lift: CGFloat = 1) -> some View {
        clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(.black.opacity(0.10), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.14), radius: 1 * lift, y: 0.5 * lift)
            .shadow(color: .black.opacity(0.13), radius: 9 * lift, y: 5 * lift)
    }
}

private struct ReadingThemeKey: EnvironmentKey {
    static let defaultValue = ReadingTheme.paper
}

extension EnvironmentValues {
    var readingTheme: ReadingTheme {
        get { self[ReadingThemeKey.self] }
        set { self[ReadingThemeKey.self] = newValue }
    }
}
