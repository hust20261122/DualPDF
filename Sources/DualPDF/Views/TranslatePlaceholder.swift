import PDFKit
import SwiftUI

/// The translated side before there is a translation: an empty sheet the size of
/// the page, with a card to start, follow or retry the translation. The lines
/// of the sheet fill in as the translation goes on.
struct TranslatePlaceholder: View {
    @ObservedObject var doc: ReaderDocument
    @Environment(\.readingTheme) private var theme
    @ObservedObject private var engine = EngineManager.shared

    private var fraction: Double {
        if case .running(_, let f) = doc.phase { return f ?? 0 }
        return 0
    }

    private var ratio: CGFloat {
        guard let box = doc.original.page(at: 0)?.bounds(for: .cropBox), box.height > 0 else { return 0.77 }
        return box.width / box.height
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(200, geo.size.width - 40)
            ZStack(alignment: .top) {
                BlankSheet(filled: fraction, running: doc.phase.isRunning)
                    .frame(width: width, height: width / ratio)
                    .paperEdge(radius: 1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                card
                    .padding(26)
                    .frame(width: min(380, width - 24))
                    .floatingSurface(radius: 20, lift: 1.3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, 40)
            }
        }
        .clipped()
        .background(theme.canvas)
        .task { if engine.status == .unknown { await engine.check() } }
    }

    @ViewBuilder
    private var card: some View {
        switch doc.phase {
        case .running(let stage, let fraction): TranslationProgressCard(doc: doc, stage: stage, fraction: fraction)
        case .failed(let message): TranslationFailedCard(doc: doc, message: message)
        case .idle: TranslationStartCard(doc: doc)
        }
    }
}

/// A page with lines where the text will be.
private struct BlankSheet: View {
    let filled: Double
    let running: Bool
    @Environment(\.readingTheme) private var theme

    /// widths of the lines, paragraph by paragraph
    private static let paragraphs: [[CGFloat]] = [[1, 0.97, 1, 0.99, 0.62], [1, 0.98, 0.96, 1, 0.97, 0.44], [0.99, 1, 0.97, 0.78],
                                                  [1, 0.96, 1, 0.99, 0.97, 0.55], [1, 0.98, 0.7]]

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, unit = w / 100
            let count = Self.paragraphs.reduce(0) { $0 + $1.count }
            let done = Int((Double(count) * filled).rounded())
            VStack(spacing: 0) {
                bar(unit * 44, unit * 3, lit: filled > 0.02).padding(.top, unit * 12)
                bar(unit * 26, unit * 1.6, lit: filled > 0.02).padding(.top, unit * 3).padding(.bottom, unit * 7)
                VStack(alignment: .leading, spacing: unit * 3.4) {
                    ForEach(Array(Self.paragraphs.enumerated()), id: \.offset) { p, lines in
                        let before = Self.paragraphs[..<p].reduce(0) { $0 + $1.count }
                        VStack(alignment: .leading, spacing: unit * 1.7) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
                                bar(unit * 70 * l, unit * 1.3, lit: before + i < done)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(theme.sheet)
        .animation(.easeInOut(duration: 0.5), value: filled)
        .accessibilityHidden(true)
    }

    private func bar(_ width: CGFloat, _ height: CGFloat, lit: Bool) -> some View {
        Capsule()
            .fill(lit && running ? theme.accent.opacity(0.38) : theme.ink.opacity(0.07))
            .frame(width: width, height: height)
    }
}

private struct TranslationStartCard: View {
    @ObservedObject var doc: ReaderDocument
    @ObservedObject private var engine = EngineManager.shared
    @ObservedObject private var models = LocalModelManager.shared
    @AppStorage(SettingsKey.targetLang) private var targetLang = "zh-Hans"
    @AppStorage(SettingsKey.provider) private var provider = ProviderKind.local.rawValue
    @AppStorage(SettingsKey.localModel) private var localModel = LocalModelSpec.recommended.id
    @Environment(\.readingTheme) private var theme

    private var kind: ProviderKind { ProviderKind(rawValue: provider) ?? .local }

    var body: some View {
        VStack(spacing: 0) {
            IconTile(symbol: "translate", color: theme.accentFill, size: 46)
            Text("翻译成\(Languages.name(targetLang))")
                .font(.system(size: 19, weight: .semibold))
                .padding(.top, 14)
            Text(detail)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 5)
            Button { doc.translate() } label: { Text("翻译全文（\(doc.pageCount) 页）").frame(maxWidth: .infinity) }
                .buttonStyle(FilledButtonStyle())
                .keyboardShortcut(.defaultAction)
                .padding(.top, 20)
            Button("只翻译当前页") { doc.translateCurrentPage() }
                .buttonStyle(QuietButtonStyle())
                .padding(.top, 6)
            if let note { note.font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top, 12) }
        }
    }

    private var detail: String {
        kind == .local ? "\(LocalModelSpec.resolve(localModel).name) · 在本机运行，离线、免费" : "使用 \(kind.shortTitle)"
    }

    private var note: Text? {
        let spec = LocalModelSpec.resolve(localModel)
        if engine.status == .installing { return Text("正在安装排版引擎…") }
        if kind == .local, !models.isInstalled(spec) { return Text("第一次会先下载模型（\(spec.sizeText)，只需一次）") }
        if case .missing(let why) = engine.status {
            return Text(engine.pythonURL == nil ? "第一次会先安装排版引擎（约 30 MB）" : "排版引擎：\(why)")
        }
        return nil
    }
}

private struct TranslationProgressCard: View {
    @ObservedObject var doc: ReaderDocument
    let stage: String
    let fraction: Double?
    @Environment(\.readingTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("正在翻译").font(.system(size: 17, weight: .semibold))
                Spacer()
                if let fraction {
                    Text("\(Int(fraction * 100))%")
                        .font(.system(size: 17, weight: .semibold)).monospacedDigit().foregroundStyle(theme.accent)
                        .contentTransition(.numericText())
                }
            }
            VStack(alignment: .leading, spacing: 13) {
                ForEach(TranslationStep.allCases, id: \.self) { s in row(s) }
            }
            .padding(.top, 18)
            Button("停止") { doc.cancelTranslation() }
                .buttonStyle(QuietButtonStyle())
                .frame(maxWidth: .infinity)
                .help("已完成的部分会保留，下次接着翻译")
                .padding(.top, 18)
        }
        .animation(.easeOut(duration: 0.25), value: doc.step)
    }

    private func row(_ s: TranslationStep) -> some View {
        let state = s.rawValue - doc.step.rawValue   // < 0 done, 0 now, > 0 to come
        return HStack(alignment: .top, spacing: 11) {
            ZStack {
                if state < 0 {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.accent)
                } else if state == 0 {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "circle").foregroundStyle(.tertiary)
                }
            }
            .font(.system(size: 15))
            .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(s.title)
                    .font(.system(size: 13, weight: state == 0 ? .semibold : .regular))
                    .foregroundStyle(state > 0 ? .secondary : .primary)
                if state == 0 {
                    Text([stage, doc.timeLeft].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct TranslationFailedCard: View {
    @ObservedObject var doc: ReaderDocument
    let message: String
    @ObservedObject private var engine = EngineManager.shared
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(spacing: 0) {
            IconTile(symbol: "exclamationmark", color: .orange, size: 46)
            Text("翻译没有完成").font(.system(size: 19, weight: .semibold)).padding(.top, 14)
            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            Button { doc.translate() } label: { Text("重试").frame(maxWidth: .infinity) }
                .buttonStyle(FilledButtonStyle())
                .keyboardShortcut(.defaultAction)
                .padding(.top, 20)
            HStack(spacing: 6) {
                Button("打开设置") { openSettings() }
                if engine.status == .installing {
                    ProgressView().controlSize(.small)
                } else if case .missing = engine.status {
                    Button("重新安装排版引擎") { Task { await engine.install() } }
                }
            }
            .buttonStyle(QuietButtonStyle())
            .padding(.top, 6)
        }
    }
}

/// The one thing to do on a page or card.
struct FilledButtonStyle: ButtonStyle {
    @Environment(\.readingTheme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .frame(height: 34)
            .background(theme.accentFill.gradient, in: shape)
            .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.32), .clear], startPoint: .top, endPoint: .center), lineWidth: 1))
            .overlay(shape.fill(.black.opacity(configuration.isPressed ? 0.15 : 0)))
            .shadow(color: theme.accentFill.opacity(0.28), radius: 5, y: 2)
            .contentShape(shape)
    }
}

/// Second choices: text that gets a background under the pointer.
struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Quiet(configuration: configuration) }

    private struct Quiet: View {
        let configuration: Configuration
        @ViewState private var hovering = false
        @Environment(\.readingTheme) private var theme

        var body: some View {
            configuration.label
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.accent)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(theme.accent.opacity(configuration.isPressed ? 0.2 : hovering ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}
