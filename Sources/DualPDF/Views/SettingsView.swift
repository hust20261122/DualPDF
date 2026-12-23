import SwiftUI
import Translation

enum SettingsPage: String, CaseIterable, Identifiable {
    case service, language, style, reading, annotation, engine, shortcuts
    var id: String { rawValue }

    var title: String {
        switch self {
        case .service: return "翻译服务"
        case .language: return "语言"
        case .style: return "术语与风格"
        case .reading: return "阅读"
        case .annotation: return "批注"
        case .engine: return "排版引擎"
        case .shortcuts: return "快捷键"
        }
    }

    var symbol: String {
        switch self {
        case .service: return "translate"
        case .language: return "globe"
        case .style: return "text.book.closed.fill"
        case .reading: return "book.fill"
        case .annotation: return "highlighter"
        case .engine: return "gearshape.fill"
        case .shortcuts: return "command"
        }
    }

    var color: Color {
        switch self {
        case .service: return Color(red: 0.36, green: 0.32, blue: 0.80)
        case .language: return Color(red: 0.16, green: 0.52, blue: 0.92)
        case .style: return Color(red: 0.85, green: 0.42, blue: 0.30)
        case .reading: return Color(red: 0.90, green: 0.58, blue: 0.16)
        case .annotation: return Color(red: 0.87, green: 0.36, blue: 0.55)
        case .engine: return Color(red: 0.45, green: 0.47, blue: 0.53)
        case .shortcuts: return Color(red: 0.22, green: 0.60, blue: 0.50)
        }
    }
}

struct SettingsView: View {
    @AppStorage("settingsPage") private var page = SettingsPage.service
    @AppStorage(SettingsKey.readingTheme) private var theme = ReadingTheme.paper
    @ObservedObject private var system = SystemAppearance.shared

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 2) {
                ForEach(SettingsPage.allCases) { p in
                    Button { page = p } label: {
                        HStack(spacing: 10) {
                            IconTile(symbol: p.symbol, color: p.color, size: 23)
                            Text(p.title).font(.system(size: 13))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(page == p ? .white : .primary)
                        .padding(.horizontal, 8)
                        .frame(height: 34)
                        .background(page == p ? theme.accentFill : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(page == p ? .isSelected : [])
                }
                Spacer()
            }
            .padding(12)
            .frame(width: 196)
            .background(theme.sidebar)
            Divider()
            Group {
                switch page {
                case .service: ServiceSettingsView()
                case .language: LanguageSettingsView()
                case .style: StyleSettingsView()
                case .reading: ReadingSettingsView()
                case .annotation: AnnotationSettingsView()
                case .engine: EngineSettingsView()
                case .shortcuts: ShortcutsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .scrollContentBackground(theme == .warm ? .hidden : .automatic)
            .background(theme == .warm ? theme.card : .clear)
        }
        .frame(width: 780, height: 580)
        .navigationTitle(page.title)
        .tint(theme.accent)
        .environment(\.readingTheme, theme)
        .preferredColorScheme(theme.colorScheme(system: system.scheme))
    }
}

// MARK: - Translation service

struct ServiceSettingsView: View {
    @AppStorage(SettingsKey.provider) private var provider = ProviderKind.local.rawValue
    @AppStorage(SettingsKey.claudeModel) private var claudeModel = "claude-opus-5-5"
    @AppStorage(SettingsKey.claudeEffort) private var claudeEffort = "low"
    @AppStorage(SettingsKey.openAIBaseURL) private var baseURL = "https://api.deepseek.com/v1"
    @AppStorage(SettingsKey.openAIModel) private var openAIModel = "deepseek-chat"
    @AppStorage(SettingsKey.sourceLang) private var sourceLang = "auto"
    @AppStorage(SettingsKey.targetLang) private var targetLang = "zh-Hans"
    @AppStorage(SettingsKey.concurrency) private var concurrency = 4

    @ViewState private var claudeKey = ""
    @ViewState private var openAIKey = ""
    @ViewState private var testResult: String?
    @ViewState private var testing = false

    private var kind: ProviderKind { ProviderKind(rawValue: provider) ?? .local }
    private var openAIAccount: String { "openai:" + (URL(string: baseURL)?.host ?? baseURL) }

    var body: some View {
        Form {
            Section("用什么翻译") {
                ForEach(ProviderKind.allCases) { k in
                    ChoiceRow(title: k.shortTitle, summary: k.summary, symbol: k.symbol, color: k.color, chosen: kind == k) { provider = k.rawValue }
                }
            }
            switch kind {
            case .local:
                LocalModelSettings()
            case .claude:
                Section("Claude") {
                    SecureField("API Key", text: $claudeKey, prompt: Text("sk-ant-…"))
                        .onChange(of: claudeKey) { Keychain.set(claudeKey, for: "claude") }
                    HStack {
                        TextField("模型", text: $claudeModel)
                        Menu("常用") {
                            ForEach(AppDefaults.claudeModels, id: \.self) { m in Button(m) { claudeModel = m } }
                        }
                        .fixedSize()
                    }
                    Picker("思考强度", selection: $claudeEffort) {
                        Text("低（快、省，推荐）").tag("low")
                        Text("中").tag("medium")
                        Text("高（更讲究术语）").tag("high")
                        Text("模型默认").tag("default")
                    }
                    Text("Key 只保存在本机钥匙串中。在 console.anthropic.com 创建。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            case .openAI:
                Section("接口") {
                    HStack {
                        TextField("接口地址", text: $baseURL, prompt: Text("https://…/v1"))
                        Menu("预设") {
                            ForEach(OpenAIPreset.all) { p in
                                Button(p.name) { baseURL = p.baseURL; openAIModel = p.model }
                            }
                        }
                        .fixedSize()
                    }
                    TextField("模型", text: $openAIModel)
                    SecureField("API Key", text: $openAIKey, prompt: Text("本地模型（Ollama / LM Studio）可留空"))
                        .onChange(of: openAIKey) { Keychain.set(openAIKey, for: openAIAccount) }
                    Text("支持任何 OpenAI 兼容的 /chat/completions 接口。想完全离线：安装 Ollama 后执行 `ollama pull qwen2.5:7b`，再选“Ollama（本地模型）”预设。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .apple:
                Section("离线语言包") { AppleTranslationStatus(sourceLang: sourceLang, targetLang: targetLang) }
            }
            Section {
                // the built-in model has a best value of its own
                if provider != ProviderKind.local.rawValue { Stepper("同时翻译的请求数：\(concurrency)", value: $concurrency, in: 1...16) }
                HStack {
                    Button(testing ? "测试中…" : "测试翻译") { test() }.disabled(testing)
                    if let testResult {
                        Text(testResult).font(.callout).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            claudeKey = Keychain.get("claude") ?? ""
            openAIKey = Keychain.get(openAIAccount) ?? ""
        }
        .onChange(of: baseURL) { openAIKey = Keychain.get(openAIAccount) ?? "" }
    }

    private func test() {
        testing = true
        testResult = nil
        Task {
            defer { testing = false }
            do {
                let s = TranslationSettings.current()
                let t = try await TranslatorFactory.make(s)
                let out = try await t.translate(["Attention is all you need: the Transformer relies entirely on self-attention."],
                                                context: TranslatorFactory.context(for: s))
                testResult = "✅ " + ((out.first ?? nil) ?? "（空结果）")
            } catch {
                testResult = "❌ " + error.localizedDescription
            }
        }
    }
}

extension ProviderKind {
    var color: Color {
        switch self {
        case .local: return Color(red: 0.36, green: 0.32, blue: 0.80)
        case .claude: return Color(red: 0.82, green: 0.45, blue: 0.32)
        case .openAI: return Color(red: 0.16, green: 0.56, blue: 0.62)
        case .apple: return Color(white: 0.32)
        }
    }
}

/// One of several things to choose from, with a tile, a line of explanation
/// and a tick.
struct ChoiceRow: View {
    let title: String
    let summary: String
    let symbol: String
    let color: Color
    let chosen: Bool
    let choose: () -> Void
    @Environment(\.readingTheme) private var theme

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 12) {
                IconTile(symbol: symbol, color: color, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .medium))
                    Text(summary).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17))
                    .foregroundStyle(chosen ? AnyShapeStyle(theme.accent) : AnyShapeStyle(.quaternary))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// The small print under a section.
struct FormNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
    }
}

// MARK: - Language, terms

struct LanguageSettingsView: View {
    @AppStorage(SettingsKey.sourceLang) private var sourceLang = "auto"
    @AppStorage(SettingsKey.targetLang) private var targetLang = "zh-Hans"
    @AppStorage(SettingsKey.skipReferences) private var skipReferences = true

    var body: some View {
        Form {
            Section {
                Picker("原文语言", selection: $sourceLang) {
                    ForEach(Languages.sources) { Text($0.name).tag($0.code) }
                }
                Picker("翻译成", selection: $targetLang) {
                    ForEach(Languages.targets) { Text($0.name).tag($0.code) }
                }
            }
            Section {
                Toggle(isOn: $skipReferences) {
                    Text("参考文献保留原文")
                    Text("“References / 参考文献”标题下的条目不翻译，标题本身和后面的附录照常翻译。")
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct StyleSettingsView: View {
    @AppStorage(SettingsKey.glossary) private var glossary = ""
    @AppStorage(SettingsKey.extraPrompt) private var extraPrompt = ""

    var body: some View {
        Form {
            Section {
                editor($glossary, height: 190, mono: true)
            } header: {
                Text("术语表")
            } footer: {
                FormNote("每行一条，例如：attention = 注意力")
            }
            Section {
                editor($extraPrompt, height: 90, mono: false)
            } header: {
                Text("额外要求")
            } footer: {
                FormNote("例如：这是一篇医学论文，请使用医学术语")
            }
        }
        .formStyle(.grouped)
    }

    private func editor(_ text: Binding<String>, height: CGFloat, mono: Bool) -> some View {
        TextEditor(text: text)
            .font(.system(size: 13, design: mono ? .monospaced : .default))
            .scrollContentBackground(.hidden)
            .frame(height: height)
    }
}

// MARK: - Reading, annotations

struct ReadingSettingsView: View {
    @AppStorage(SettingsKey.syncScroll) private var syncScroll = true
    @AppStorage(SettingsKey.linkParagraphs) private var linkParagraphs = true
    @AppStorage(SettingsKey.autoHideDock) private var autoHideDock = true
    @AppStorage(SettingsKey.readingTheme) private var theme = ReadingTheme.paper

    var body: some View {
        Form {
            Section("阅读主题") {
                HStack(spacing: 18) {
                    ForEach(ReadingTheme.allCases) { t in themeCard(t) }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            Section("双栏对照") {
                Toggle("两侧同步滚动和缩放", isOn: $syncScroll)
                Toggle(isOn: $linkParagraphs) {
                    Text("标出另一侧对应的段落")
                    Text("鼠标指到一段时，原文和译文里的这一段同时标出底色。")
                }
            }
            Section("底部工具条") {
                Toggle(isOn: $autoHideDock) {
                    Text("阅读时自动隐藏")
                    Text("鼠标移到窗口底部时出现。选中工具后会一直显示。")
                }
            }
        }
        .formStyle(.grouped)
    }

    private func themeCard(_ t: ReadingTheme) -> some View {
        Button { theme = t } label: {
            VStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("文 Aa").font(.system(size: 13, weight: .semibold, design: .serif)).foregroundStyle(t.ink.opacity(0.85))
                    ForEach([1, 0.9, 0.6], id: \.self) { w in
                        Capsule().fill(t.ink.opacity(0.2)).frame(width: 74 * w, height: 3.5)
                    }
                }
                .padding(12)
                .frame(width: 112, height: 74, alignment: .topLeading)
                .background(t.sheet, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(theme == t ? theme.accent : Color.primary.opacity(0.15), lineWidth: theme == t ? 2.5 : 1))
                Text(t.longTitle).font(.system(size: 12, weight: theme == t ? .semibold : .regular))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(theme == t ? .isSelected : [])
    }
}

struct AnnotationSettingsView: View {
    @AppStorage(SettingsKey.authorName) private var authorName = NSFullUserName()
    @AppStorage(SettingsKey.autosave) private var autosave = true
    @AppStorage(SettingsKey.inkWidth) private var inkWidth = 2.0

    var body: some View {
        Form {
            Section {
                TextField("作者名", text: $authorName)
                Toggle(isOn: $autosave) {
                    Text("自动保存批注")
                    Text("直接写进 PDF 文件，其他阅读器也能看到。")
                }
            }
            Section("画笔") {
                HStack {
                    Text("粗细")
                    Slider(value: $inkWidth, in: 0.5...8, step: 0.5)
                    Text(String(format: "%.1f pt", inkWidth)).monospacedDigit().frame(width: 50, alignment: .trailing)
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct ShortcutsView: View {
    private static let groups: [(String, [(String, String)])] = [
        ("阅读", [("原文 / 双栏 / 译文", "⌘1 ⌘2 ⌘3"), ("搜索", "⌘F"), ("上一个 / 下一个结果", "⇧⌘G ⌘G"), ("返回 / 前进", "⌘[ ⌘]"),
                  ("跳转到页面", "⌥⌘G"), ("放大 / 缩小", "⌘+ ⌘-"), ("适合宽度", "⌘9")]),
        ("翻译", [("翻译全文", "⇧⌘T"), ("只翻译当前页", "⌥⌘T"), ("翻译所选文字", "⇧⌘E"), ("停止", "⌘.")]),
        ("批注工具", AnnotationTool.allCases.map { ($0.title, "⌃⌘\($0.key.character.uppercased())") } + [("回到选择", "Esc")]),
    ]

    var body: some View {
        Form {
            ForEach(Self.groups, id: \.0) { group in
                Section(group.0) {
                    ForEach(group.1, id: \.0) { item in
                        LabeledContent(item.0) {
                            HStack(spacing: 6) {
                                ForEach(item.1.split(separator: " "), id: \.self) { key in
                                    Text(key)
                                        .font(.system(size: 12, weight: .medium, design: .rounded))
                                        .padding(.horizontal, 7).padding(.vertical, 2.5)
                                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
                                }
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Apple translation

struct AppleTranslationStatus: View {
    let sourceLang: String
    let targetLang: String
    @ViewState private var status = "检查中…"
    @ViewState private var config: TranslationSession.Configuration?

    private var src: Locale.Language { Locale.Language(identifier: sourceLang == "auto" ? "en" : sourceLang) }
    private var tgt: Locale.Language { Locale.Language(identifier: targetLang) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(status).font(.callout)
            HStack {
                Button("下载离线语言包") {
                    config = TranslationSession.Configuration(source: src, target: tgt)
                }
                Button("重新检查") { Task { await refresh() } }
            }
            Text("完全在本机运行、免费，但学术文本的质量不如大模型。原文语言为“自动检测”时按英文处理。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .translationTask(config) { session in
            do {
                try await session.prepareTranslation()
            } catch {
                status = "下载失败：\(error.localizedDescription)"
            }
            await refresh()
        }
        .task(id: sourceLang + targetLang) { await refresh() }
    }

    private func refresh() async {
        guard #available(macOS 26.0, *) else {
            status = "需要 macOS 26 或更新版本"
            return
        }
        let s = await LanguageAvailability().status(from: src, to: tgt)
        switch s {
        case .installed: status = "✅ 语言包已安装，可以使用"
        case .supported: status = "⬇️ 支持该语言组合，但需要先下载语言包"
        case .unsupported: status = "❌ 不支持该语言组合"
        @unknown default: status = "未知状态"
        }
    }
}

// MARK: - Engine

struct EngineSettingsView: View {
    @ObservedObject private var engine = EngineManager.shared
    @AppStorage(SettingsKey.pythonPath) private var pythonPath = ""

    var body: some View {
        Form {
            Section {
                LabeledContent("状态") {
                    switch engine.status {
                    case .unknown: Text("未检测")
                    case .checking: ProgressView().controlSize(.small)
                    case .ready(let info): Label(info, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .missing(let why): Label(why, systemImage: "xmark.octagon").foregroundStyle(.orange)
                    case .installing: HStack { ProgressView().controlSize(.small); Text("安装中…") }
                    }
                }
                HStack {
                    Button("检测") { Task { await engine.check() } }
                    Button(engine.isReady ? "重新安装引擎" : "安装引擎") { Task { await engine.install() } }
                        .disabled(engine.status == .installing)
                    Spacer()
                    Button("打开数据文件夹") { NSWorkspace.shared.open(EngineManager.appSupport) }
                }
                Text("排版引擎基于 PyMuPDF：只删除原文文字（图片、公式、表格线保持不动），再把译文按原位置、字号、颜色排回去。安装会在应用数据目录里建立独立的 Python 环境，不影响系统。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("高级") {
                TextField("自定义 Python 路径（可选）", text: $pythonPath, prompt: Text("留空则使用内置环境"))
                    .onSubmit { Task { await engine.check() } }
            }
            Section("诊断") {
                LabeledContent("版本", value: "DualPDF \(AppInfo.version)（\(AppInfo.build)）")
                HStack {
                    Button("导出诊断信息…") { Diagnostics.export() }
                    Button("显示日志") { Diagnostics.showLogs() }
                }
                Text("遇到问题时，把诊断文件发给开发者。里面是版本、设置和运行日志，不含文档内容、文件名和 API Key。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !engine.log.isEmpty {
                Section("安装日志") {
                    ScrollView {
                        Text(engine.log)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 180)
                }
            }
        }
        .formStyle(.grouped)
        .task { if engine.status == .unknown { await engine.check() } }
    }
}

// MARK: - Built-in local model

struct LocalModelSettings: View {
    @ObservedObject private var models = LocalModelManager.shared
    @ObservedObject private var server = LocalModelServer.shared
    @AppStorage(SettingsKey.localModel) private var selected = LocalModelSpec.recommended.id
    @AppStorage(SettingsKey.modelSource) private var source = ModelSource.preferred.rawValue
    @ViewState private var confirmDelete: LocalModelSpec?
    @Environment(\.readingTheme) private var theme

    var body: some View {
        Section {
            ForEach(LocalModelSpec.all) { spec in
                row(spec)
            }
            Picker("下载源", selection: $source) {
                ForEach(ModelSource.allCases) { Text($0.title).tag($0.rawValue) }
            }
            HStack(spacing: 8) {
                switch server.status {
                case .stopped:
                    Label("模型未运行（翻译时自动启动）", systemImage: "moon.zzz").foregroundStyle(.secondary)
                case .starting(let msg):
                    ProgressView().controlSize(.small)
                    Text(msg)
                case .running(let msg):
                    Label(msg, systemImage: "bolt.fill").foregroundStyle(.green)
                    Spacer()
                    Button("停止并释放内存") { ReaderDocument.releaseModel() }
                case .failed(let msg):
                    Label(msg, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        .lineLimit(3).textSelection(.enabled)
                }
            }
            .font(.callout)
        } header: {
            Text("模型")
        } footer: {
            FormNote("腾讯开源的 Hy-MT3 翻译专用模型（Apache-2.0），由内置的 llama.cpp 在本机 GPU 上运行：完全离线、免费，不消耗任何 token。首次加载约 10 秒，空闲 10 分钟后自动释放内存。")
        }
        .onAppear { models.refresh() }
        .alert("删除模型？", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
            Button("删除", role: .destructive) { if let s = confirmDelete { models.delete(s) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除 \(confirmDelete?.name ?? "")（\(confirmDelete?.sizeText ?? "")），以后需要时可以重新下载。")
        }
    }

    @ViewBuilder
    private func row(_ spec: LocalModelSpec) -> some View {
        let installed = models.isInstalled(spec)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: selected == spec.id ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected == spec.id ? AnyShapeStyle(theme.accent) : AnyShapeStyle(.quaternary))
                .font(.system(size: 17))
                .onTapGesture { selected = spec.id }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(spec.name).font(.headline)
                    Text(spec.sizeText).font(.caption).foregroundStyle(.secondary)
                    if spec.id == LocalModelSpec.recommended.id {
                        Text("推荐").font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(theme.accent.opacity(0.16)))
                    }
                }
                Text("\(spec.summary)，运行时约占 \(String(format: "%.0f", spec.memoryGB)) GB 内存")
                    .font(.caption).foregroundStyle(.secondary)
                if let p = models.progress[spec.id] {
                    ProgressView(value: p.verifying ? nil : p.fraction).frame(maxWidth: 320)
                    Text(p.text).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                } else if let err = models.errors[spec.id] {
                    Text(err).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { selected = spec.id }
            Spacer()
            if models.isDownloading(spec) {
                Button("暂停") { models.cancel(spec) }
            } else if installed {
                Label("已下载", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout)
                Button { confirmDelete = spec } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .help("删除模型文件")
            } else {
                Button(LocalModelManager.partialBytes(spec) > 0 ? "继续下载" : "下载") {
                    selected = spec.id
                    models.download(spec)
                }
            }
        }
        .padding(.vertical, 2)
    }
}
