import SwiftUI

/// The app icon: two sheets, the same line marked on both. Used on the welcome
/// page and rendered into the .icns by the build script.
struct AppIconView: View {
    private static let marker = Color(red: 1.00, green: 0.78, blue: 0.27)
    private static let ink = Color(red: 0.17, green: 0.15, blue: 0.36)

    var body: some View {
        GeometryReader { geo in
            let s = min(geo.size.width, geo.size.height)
            let tile = RoundedRectangle(cornerRadius: s * 0.225, style: .continuous)
            ZStack {
                tile.fill(LinearGradient(colors: [Color(red: 0.49, green: 0.45, blue: 0.97), Color(red: 0.30, green: 0.25, blue: 0.76),
                                                  Color(red: 0.17, green: 0.13, blue: 0.48)], startPoint: .top, endPoint: .bottom))
                tile.fill(RadialGradient(colors: [.white.opacity(0.34), .white.opacity(0)], center: UnitPoint(x: 0.28, y: 0.04),
                                         startRadius: 0, endRadius: s * 0.72))
                sheet(s, glyph: "A", font: .system(size: s * 0.19, weight: .bold, design: .serif),
                      paper: [.white, Color(red: 0.925, green: 0.925, blue: 0.965)], lines: [1, 0.86, 0.62])
                    .rotationEffect(.degrees(-7))
                    .offset(x: -s * 0.135, y: -s * 0.018)
                sheet(s, glyph: "文", font: .custom("Songti SC", size: s * 0.19).weight(.black),
                      paper: [Color(red: 1, green: 0.985, blue: 0.945), Color(red: 0.975, green: 0.925, blue: 0.835)], lines: [1, 0.74, 0.9])
                    .rotationEffect(.degrees(5))
                    .offset(x: s * 0.13, y: s * 0.028)
                tile.strokeBorder(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.06), .black.opacity(0.12)],
                                                 startPoint: .top, endPoint: .bottom), lineWidth: max(0.5, s * 0.007))
            }
            .frame(width: s, height: s)
            .clipShape(tile)
            .shadow(color: .black.opacity(0.28), radius: s * 0.022, y: s * 0.014)
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private func sheet(_ s: CGFloat, glyph: String, font: Font, paper: [Color], lines: [CGFloat]) -> some View {
        let w = s * 0.45, inner = w - s * 0.10
        return RoundedRectangle(cornerRadius: s * 0.032, style: .continuous)
            .fill(LinearGradient(colors: paper, startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: s * 0.034) {
                    Text(glyph).font(font).foregroundStyle(Self.ink).frame(height: s * 0.185)
                    // the matching line
                    Capsule().fill(Self.ink.opacity(0.75)).frame(width: inner * 0.8, height: s * 0.019)
                        .padding(.horizontal, s * 0.014).padding(.vertical, s * 0.016)
                        .background(Self.marker, in: RoundedRectangle(cornerRadius: s * 0.014))
                        .padding(.leading, -s * 0.014)
                    ForEach(lines, id: \.self) { l in
                        Capsule().fill(Self.ink.opacity(0.22)).frame(width: inner * l, height: s * 0.019)
                    }
                }
                .padding(.top, s * 0.048).padding(.leading, s * 0.052)
            }
            .overlay(RoundedRectangle(cornerRadius: s * 0.032, style: .continuous).strokeBorder(.white.opacity(0.7), lineWidth: s * 0.004))
            .frame(width: w, height: s * 0.60)
            .compositingGroup()
            .shadow(color: .black.opacity(0.30), radius: s * 0.030, x: 0, y: s * 0.020)
    }
}

/// A small colored tile with a white symbol, as in System Settings.
struct IconTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 24

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
        Image(systemName: symbol)
            .font(.system(size: size * 0.52, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: shape)
            .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.4), .clear], startPoint: .top, endPoint: .center), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.14), radius: 1, y: 0.5)
    }
}
