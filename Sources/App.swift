import SwiftUI
import UIKit
import ImageIO
import AetherKit
import FSKit
import UniformTypeIdentifiers
import WebKit

// MARK: - 主题
enum Theme {
    // 深色跟随系统：动态色，深浅两套
    static let bg = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.07, green: 0.07, blue: 0.09, alpha: 1)
        : UIColor(red: 0.96, green: 0.96, blue: 0.98, alpha: 1) })
    static let card = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.13, green: 0.13, blue: 0.16, alpha: 1) : .white })
    static let separator = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor.white.withAlphaComponent(0.12)
        : UIColor.black.withAlphaComponent(0.08) })
    static let accent = Color(red: 0.45, green: 0.35, blue: 0.95)
    static let accentSoft = Color(red: 0.45, green: 0.35, blue: 0.95).opacity(0.12)
    static let live = Color(red: 1, green: 0.23, blue: 0.19)
    // chip 未选描边：与 bg 边界对比 ≥3:1（旧未选白底对 bg 仅约 1.09:1）
    static let chipBorder = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor.white.withAlphaComponent(0.45)
        : UIColor.black.withAlphaComponent(0.45) })
    // 圆角四档：8 小标签 / 12 按钮·海报 / 16 面板·浮层 / 20 大卡片（胶囊只给 chip/pill/LIVE）
    enum Radius { static let s: CGFloat = 8; static let m: CGFloat = 12; static let l: CGFloat = 16; static let xl: CGFloat = 20 }
    // 间距档：4/8/12/16/24，页面边距 16，分区间距 24
    enum Space { static let xs: CGFloat = 4; static let s: CGFloat = 8; static let m: CGFloat = 12; static let l: CGFloat = 16; static let xl: CGFloat = 24 }
    // 动效三档：fast 0.16（hint/气泡）/ base spring（控制层/chip/按压）/ drawer 0.28（面板）
    enum Motion {
        static let fast = Animation.easeOut(duration: 0.16)
        static let base = Animation.spring(response: 0.34, dampingFraction: 0.86)
        static let drawer = Animation.easeOut(duration: 0.28)
    }
    // Emby 来源卡图标渐变（渐变只许来源卡图标容器）
    static let embyGradient = LinearGradient(
        colors: [Color(red: 0.2, green: 0.75, blue: 0.45),
                 Color(red: 0.1, green: 0.5, blue: 0.85)],
        startPoint: .topLeading, endPoint: .bottomTrailing)
    // 渐变只留来源卡图标容器一处品牌识别，选中态/按钮/控制层一律纯色（impeccable 收敛）
    static let gradient = LinearGradient(
        colors: [Color(red: 0.55, green: 0.35, blue: 0.98),
                 Color(red: 0.25, green: 0.55, blue: 0.98)],
        startPoint: .topLeading, endPoint: .bottomTrailing)
}

// 来源大卡片统一规格：全宽行卡，图标56+标题+副标题+chevron，模块/猫源/Emby 共用
struct SourceRowCard<Icon: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var icon: Icon
    var body: some View {
        HStack(spacing: 14) {
            icon.frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(title).font(.headline).foregroundStyle(.primary).lineLimit(1)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: Theme.Space.s)
            Image(systemName: "chevron.right")
                .font(.subheadline.bold()).foregroundStyle(.tertiary)
        }
        .padding(Theme.Space.l)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.xl).stroke(Theme.separator, lineWidth: 1))
        .contentShape(Rectangle())
    }
}

// 按压反馈：缩放 + 轻触觉。卡片/chip/播放按钮/控制层共用，替代 .plain 无反馈。
struct PressableButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.96
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(Theme.Motion.base, value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { pressed in
                if pressed { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            }
    }
}


// 筛选折叠条（1.1.19 片C）：筛选行多时（猫源花卷 6 行）固定占上半屏挤列表，
// 默认折叠只留一行「筛选+已选摘要」，点开才展全部行。猫源/Hamo 共用同一组件。
struct FilterCollapseBar: View {
    @Binding var expanded: Bool
    let summary: String
    var body: some View {
        Button {
            withAnimation(Theme.Motion.base) { expanded.toggle() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.subheadline.bold())
                    .foregroundStyle(summary.isEmpty ? Color.secondary : Theme.accent)
                Text("筛选").font(.subheadline.bold()).foregroundStyle(.primary)
                Text(summary.isEmpty ? "全部" : summary)
                    .font(.subheadline)
                    .foregroundStyle(summary.isEmpty ? Color.secondary : Theme.accent)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption.bold()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(expanded ? "收起筛选" : "展开筛选")
        .accessibilityValue(summary.isEmpty ? "全部" : summary)
    }
}

// MARK: - 即时反馈（BUG-22）：骨架屏与阶段加载
extension Theme {
    // 骨架灰：与 bg 有区分、与卡片同位替换不跳版
    static let surfaceMuted = Color.black.opacity(0.10)
}

// 骨架块：微光扫过，reduce motion 时静态
struct SkeletonBlock: View {
    var height: CGFloat = 16
    var radius: CGFloat = Theme.Radius.s
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shimmer = false
    var body: some View {
        RoundedRectangle(cornerRadius: radius)
            .fill(Theme.surfaceMuted)
            .frame(height: height)
            .overlay {
                if !reduceMotion {
                    GeometryReader { geo in
                        LinearGradient(colors: [.clear, .white.opacity(0.45), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: geo.size.width * 0.5)
                            .offset(x: shimmer ? geo.size.width : -geo.size.width * 0.5)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: radius))
                }
            }
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) { shimmer = true }
            }
    }
}

// 详情骨架：海报位（已缓存海报直接显）+标题+简介三行+线路 chip+选集网格，与真实布局同位
struct DetailSkeletonView: View {
    var posterURL: String? = nil
    var module: JSModule? = nil
    var title: String = ""
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ZStack(alignment: .bottom) {
                    Color.clear.aspectRatio(16 / 9, contentMode: .fit)
                        .overlay {
                            if let posterURL { PosterImage(urlString: posterURL, module: module) }
                            else { Theme.surfaceMuted }
                        }
                        .clipped()
                    LinearGradient(colors: [.clear, Theme.bg.opacity(0.55), Theme.bg],
                                   startPoint: .top, endPoint: .bottom)
                    VStack(spacing: 10) {
                        if title.isEmpty { SkeletonBlock(height: 24).frame(width: 180) }
                        else {
                            Text(title).font(.title2.bold()).multilineTextAlignment(.center)
                                .lineLimit(3).padding(.horizontal, 28)
                        }
                        SkeletonBlock(height: 14).frame(width: 120)
                    }
                    .padding(.bottom, 8)
                }
                VStack(alignment: .leading, spacing: 20) {
                    SkeletonBlock(height: 54, radius: Theme.Radius.xl)
                    VStack(alignment: .leading, spacing: 8) {
                        SkeletonBlock(height: 14)
                        SkeletonBlock(height: 14)
                        SkeletonBlock(height: 14).frame(width: 160)
                    }
                    HStack(spacing: 8) {
                        ForEach(0..<3, id: \.self) { _ in
                            SkeletonBlock(height: 32, radius: 16).frame(width: 84)
                        }
                    }
                    EpisodeGridSkeleton()
                }
                .padding(.horizontal, 20)
            }
        }
        .accessibilityLabel("正在加载")
    }
}

// 选集剧照占位：无剧照时集号+播放标占位，与真实剧照同尺寸同圆角，不跳版
struct EpisodeStillPlaceholder: View {
    var episode: Int? = nil
    // 诊断区分（BUG-25）：still 为空 vs 有地址拉图失败，占位上直接标明
    var reason: String? = nil
    var body: some View {
        ZStack {
            Theme.accentSoft
            VStack(spacing: 2) {
                Image(systemName: "play.rectangle.fill")
                    .foregroundStyle(Theme.accent)
                if let episode {
                    Text("第\(episode)集").font(.caption2.bold())
                        .foregroundStyle(Theme.accent)
                }
                if let reason {
                    Text(reason).font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
        .accessibilityLabel(episode.map { "第\($0)集，\(reason ?? "无剧照")" } ?? (reason ?? "无剧照"))
    }
}

// 选集网格骨架：与集数格同尺寸（96 最小宽、高约 42）
struct EpisodeGridSkeleton: View {
    var count: Int = 8
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 10) {
            ForEach(0..<count, id: \.self) { _ in
                SkeletonBlock(height: 42, radius: Theme.Radius.m)
            }
        }
    }
}

// 详情悬浮返回钮（映匣形态）：圆钮悬在背景图上，不占系统顶栏整条
struct FloatingBackButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left").font(.headline.bold())
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("返回")
    }
}

// 全屏页统一返回：fullScreenCover 无系统返回/下滑关闭，左上悬浮返回钮
struct FullScreenBackModifier: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    func body(content: Content) -> some View {
        content.overlay(alignment: .topLeading) {
            FloatingBackButton { dismiss() }
                .padding(.leading, 12).padding(.top, 54)
        }
    }
}
extension View {
    func fullScreenBack() -> some View { modifier(FullScreenBackModifier()) }
}

// 播放页阶段加载：黑底+顶栏叉立即显可点+中央菊花+阶段文案（不显标题）；
// 超时（默认解析 10 秒）显诊断与重试/取消出口，不干等
struct PlayerLoadingView: View {
    let stage: String
    var timeout: Double = 10
    var onCancel: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var extraActionLabel: String? = nil
    var onExtraAction: (() -> Void)? = nil
    @State private var started = Date()
    @State private var elapsed: Double = 0
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    if let onCancel {
                        Button { onCancel() } label: {
                            Image(systemName: "xmark").font(.headline)
                                .frame(width: 44, height: 44)
                                .background(.ultraThinMaterial, in: Circle())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel("关闭")
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                Spacer()
                VStack(spacing: 16) {
                    ProgressView().tint(.white).controlSize(.large)
                    Text(stage).font(.subheadline).foregroundStyle(.white.opacity(0.9))
                    if elapsed > timeout {
                        Text("已等待 \(Int(elapsed)) 秒，仍在「\(stage)」：可能是源站慢或网络不通，可重试或换线路")
                            .font(.footnote).foregroundStyle(.orange)
                            .multilineTextAlignment(.center).padding(.horizontal, 32)
                        HStack(spacing: 14) {
                            if let onRetry {
                                Button("重试") { started = Date(); elapsed = 0; onRetry() }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 20).padding(.vertical, 10)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .buttonStyle(PressableButtonStyle())
                            }
                            if let extraActionLabel, let onExtraAction {
                                Button(extraActionLabel) { onExtraAction() }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 20).padding(.vertical, 10)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .buttonStyle(PressableButtonStyle())
                            }
                            if let onCancel {
                                Button("取消") { onCancel() }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 20).padding(.vertical, 10)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .buttonStyle(PressableButtonStyle())
                            }
                        }
                    } else if let extraActionLabel, let onExtraAction {
                        Button(extraActionLabel) { onExtraAction() }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                            .buttonStyle(PressableButtonStyle())
                    }
                }
                Spacer()
            }
        }
        .task {
            started = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                elapsed = Date().timeIntervalSince(started)
            }
        }
    }
}

// 简介展开：3 行截断 + 展开/收起，高度动画。TMDB/Emby/猫源/Hamo 详情共用。
struct ExpandableText: View {
    let text: String
    var color: Color = .primary
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(.subheadline).foregroundStyle(color)
                .lineLimit(expanded ? nil : 3)
            if text.count > 90 {
                Button(expanded ? "收起" : "展开") {
                    withAnimation(Theme.Motion.base) { expanded.toggle() }
                }
                .font(.subheadline.bold())
                .buttonStyle(PressableButtonStyle())
            }
        }
    }
}

@main
struct MerlinPlayerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = ModuleStore()
    @StateObject private var embyStore = EmbyStore()
    var body: some Scene {
        WindowGroup {
            RootView()
                .task { CatNode.shared.startIfDownloaded() }
                .environmentObject(store)
                .environmentObject(embyStore)
        }
    }
}

// LibraryView（媒体库方块网格 + 文件夹，FEAT-08）已移至 LibraryGrid.swift

struct ModuleCard: View {
    let module: JSModule
    var body: some View {
        SourceRowCard(title: module.name, subtitle: module.subscriptionName.map { "Hamo 模块 · v\(module.version) · \($0)" } ?? "Hamo 模块 · v\(module.version)") {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.l).fill(Theme.gradient)
                if let icon = module.icon, let url = URL(string: icon) {
                    AsyncImage(url: url, transaction: Transaction(animation: Theme.Motion.fast)) { phase in
                        if let img = phase.image {
                            img.resizable().scaledToFill().transition(.opacity)
                        } else { Color.clear }
                    }
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                } else {
                    Image(systemName: "film.fill")
                        .font(.title2)
                        .foregroundStyle(.white)
                }
            }
        }
    }
}

struct ImportView: View {
    @EnvironmentObject var store: ModuleStore
    @Environment(\.dismiss) var dismiss
    @State private var urlText = ""
    @State private var busy = false
    @State private var error: String?
    @State private var showFile = false
    @State private var pasteText = ""
    @State private var result: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 18) {
                    Text("从直链导入（模块 / 订阅）").font(.headline)
                    TextField("https://…/module.js 或 subscription.hawk", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(14)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                    Button {
                        Task { await importURL() }
                    } label: {
                        HStack {
                            if busy { ProgressView().tint(.white) }
                            Text(busy ? (store.importProgress ?? "导入中…") : "导入")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
                        .foregroundStyle(.white)
                    }
                    .disabled(busy || urlText.isEmpty)
                    Button {
                        Task { await importClipboard() }
                    } label: {
                        Label("识别剪贴板里的订阅链接并导入", systemImage: "doc.on.clipboard")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
                    }
                    .disabled(busy)
                    Button { showFile = true } label: {
                        Label("从文件导入（.js / .hawk）", systemImage: "doc.badge.plus")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
                    }
                    .disabled(busy)
                    Text("粘贴代码 / 订阅清单导入").font(.headline)
                    TextEditor(text: $pasteText)
                        .frame(height: 90)
                        .padding(8)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                        .scrollContentBackground(.hidden)
                    Button {
                        Task { await importPaste() }
                    } label: {
                        Text("导入粘贴的内容").font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
                    }
                    .disabled(busy || pasteText.isEmpty)
                    if let result {
                        Text(result).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let error {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                    Spacer()
                }
                .padding(20)
            }
            .navigationTitle("添加订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(result == nil ? "取消" : "完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showFile) {
                DocumentPicker { url in
                    Task { await importFile(url) }
                }
            }
        }
    }

    private func importURL() async {
        busy = true; error = nil; result = nil
        do {
            let r = try await store.importURL(urlText)
            if r.isSubscription || !r.failures.isEmpty || !r.skipped.isEmpty { result = r.summary } else { dismiss() }
        } catch { self.error = error.localizedDescription }
        busy = false
    }
    private func importClipboard() async {
        guard let text = UIPasteboard.general.string,
              let range = text.range(of: #"https?://[^\s"'<>]+"#,
                                     options: .regularExpression) else {
            error = "剪贴板里没有 http(s) 链接"
            return
        }
        urlText = String(text[range])
        await importURL()
    }
    private func importPaste() async {
        busy = true; error = nil; result = nil
        do {
            let r = try await store.importAnyCode(pasteText)
            if r.isSubscription || !r.failures.isEmpty || !r.skipped.isEmpty { result = r.summary } else { dismiss() }
        } catch { self.error = error.localizedDescription }
        busy = false
    }
    private func importFile(_ url: URL) async {
        busy = true; error = nil; result = nil
        do {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: url)
            guard data.count <= 1_500_000 else {
                throw JSError.message("文件过大（上限 1,500,000 字节）")
            }
            let r = try await store.importAny(data: data, sourceURL: nil)
            if r.isSubscription || !r.failures.isEmpty || !r.skipped.isEmpty { result = r.summary } else { dismiss() }
        } catch { self.error = error.localizedDescription }
        busy = false
    }
}

// MARK: - 模块首页
/// capabilities 声明了且无 search 时不显搜索框（点了必报错的死入口）
struct SearchableGate: ViewModifier {
    let enabled: Bool
    @Binding var keyword: String
    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $keyword, prompt: "搜索")
        } else {
            content
        }
    }
}

struct ModuleHomeView: View {
    let module: JSModule
    var initialKeyword: String = ""
    @State private var categories: [Category] = []
    @State private var selected: Category?
    @State private var selectedChild: Category?
    @State private var topFilters: [Category.Filter] = []
    private var effectiveCategory: Category? { selectedChild ?? selected }
    private var effectiveFilters: [Category.Filter] {
        if let f = effectiveCategory?.filters, !f.isEmpty { return f }
        if let f = selected?.filters, !f.isEmpty { return f }
        return topFilters
    }
    @State private var items: [Item] = []
    @State private var page = 1
    @State private var filters: [String: String] = [:]
    // 筛选默认折叠（片C）：只留折叠条一行，点开才展全部筛选行
    @State private var filterExpanded = true
    private var filterSummary: String {
        effectiveFilters.compactMap { f -> String? in
            guard let v = filters[f.key], !v.isEmpty,
                  let opt = f.options.first(where: { $0.value == v }),
                  !["全部", "不限", "默认"].contains(opt.name) else { return nil }
            return "\(f.name):\(opt.name)"
        }.joined(separator: "·")
    }
    @State private var loading = false
    @State private var error: String?
    @State private var keyword = ""
    @State private var submittedKeyword = ""
    @State private var pageCount: Int?
    @State private var searching = false
    @State private var hasMore = true
    @State private var generation = 0
    @State private var homeMode = true
    @Namespace private var chipNS

    private var host: JSModuleHost { JSModuleHost(module: module) }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                if (!categories.isEmpty || !effectiveFilters.isEmpty) && !searching {
                    if !categories.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            chip("推荐", active: homeMode, slideId: "chip-cat") {
                                Task { await loadHome() }
                            }
                            ForEach(categories) { c in
                                chip(c.name, active: !homeMode && selected?.id == c.id, slideId: "chip-cat") {
                                    selected = c
                                    selectedChild = nil
                                    filters = [:]
                                    topFilters = []
                                    filterExpanded = true
                                    Task { await loadCategory(reset: true) }
                                }
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 10)
                    }
                    .background(Theme.card)
                    }
                    if let kids = selected?.children, !kids.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                chip("全部", active: selectedChild == nil, slideId: "chip-subcat") {
                                    selectedChild = nil
                                    filters = [:]
                                    filterExpanded = true
                                    Task { await loadCategory(reset: true) }
                                }
                                ForEach(kids) { c in
                                    chip(c.name, active: selectedChild?.id == c.id, slideId: "chip-subcat") {
                                        selectedChild = c
                                        filters = [:]
                                        filterExpanded = true
                                        Task { await loadCategory(reset: true) }
                                    }
                                }
                            }
                            .padding(.horizontal, 16).padding(.bottom, 10)
                        }
                        .background(Theme.card)
                    }
                    let f = effectiveFilters
                    if !f.isEmpty {
                        VStack(spacing: 0) {
                            FilterCollapseBar(expanded: $filterExpanded, summary: filterSummary)
                            if filterExpanded {
                        VStack(alignment: .leading, spacing: 6) {
                            if effectiveCategory == nil {
                                // 协议（hamo_source §5/§6）：filters 只挂分类下、categoryId
                                // 必填为 home 分类 id，home 入参只有 extra。模块无分类只回
                                // 顶层筛选时无协议入口可调，chip 不可点并明说，不做死按钮
                                Text("模块未给分类，筛选不可用")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(f) { filter in
                                HStack(alignment: .center, spacing: 8) {
                                    Text(filter.name).font(.caption.bold())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 44, alignment: .leading)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 8) {
                                            ForEach(filter.options) { opt in
                                                chip(opt.name, active: (filters[filter.key] ?? filter.defaultValue ?? "") == opt.value, slideId: "chip-\(filter.key)") {
                                                    guard effectiveCategory != nil else { return }
                                                    filters[filter.key] = opt.value
                                                    Task { await loadCategory(reset: true) }
                                                }
                                                .disabled(effectiveCategory == nil)
                                                .opacity(effectiveCategory == nil ? 0.45 : 1)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 16).padding(.bottom, 10)
                            }
                        }
                        .background(Theme.card)
                        .overlay(alignment: .bottom) { Rectangle().fill(Theme.separator).frame(height: 1) }
                    } else {
                        Rectangle().fill(Theme.separator).frame(height: 1)
                    }
                }
                if loading && !items.isEmpty {
                    // 切分类/搜索：旧内容保留，顶部细进度，不整页清空转圈（BUG-22）
                    ProgressView().progressViewStyle(.linear).tint(Theme.accent)
                }
                if loading && items.isEmpty {
                    Spacer(); ProgressView().controlSize(.large); Spacer()
                } else if let error, items.isEmpty {
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).padding(.horizontal)
                        Button("重试") { Task { await refreshCurrent() } }
                    }
                    Spacer()
                } else {
                    ScrollViewReader { proxy in
                    ScrollView {
                        Color.clear.frame(height: 1).id("top")
                        if let error, !items.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text(error).font(.footnote).lineLimit(2)
                                Spacer()
                                Button("重试") { Task { await refreshCurrent() } }
                                    .font(.footnote.bold())
                            }
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(Color.orange.opacity(0.12))
                        }
                        if items.isEmpty && !loading {
                            VStack(spacing: 10) {
                                Image(systemName: "tray").font(.largeTitle)
                                    .foregroundStyle(.secondary)
                                Text(searching ? "没有搜到「\(submittedKeyword)」"
                                     : "这里暂时没有内容")
                                    .font(.subheadline).foregroundStyle(.secondary)
                                Button("刷新") { Task { await refreshCurrent() } }
                            }
                            .frame(maxWidth: .infinity).padding(.top, 80)
                        }
                        if !items.isEmpty {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(searching ? "搜索结果" : (homeMode ? "推荐" : (effectiveCategory?.name ?? "推荐")))
                                    .font(.title3.bold())
                                Text("\(items.count)").font(.subheadline).foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 16).padding(.top, 12)
                        }
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                            GridItem(.flexible(), spacing: 12),
                                            GridItem(.flexible(), spacing: 12)],
                                  spacing: 16) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                                NavigationLink {
                                    DetailView(module: module, item: item)
                                } label: { ItemCard(item: item, module: module) }
                                .buttonStyle(PressableButtonStyle())
                                .onAppear {
                                    // 提前 9 条触发：只等最后一条 onAppear 在 LazyVGrid 里不可靠
                                    // （末行未完全进入/复用时可能不触发，列表就停在第一页）
                                    if idx >= items.count - 9 { Task { await loadMore() } }
                                }
                            }
                        }
                        .padding(16)
                        if loading { ProgressView().padding(.bottom, 20) }
                        else if hasMore {
                            // 页脚兜底：自动触发失效时用户可手动续拉，不停在第一页；
                            // 首页态同样给入口（home 无 page，续拉走首分类，见 continueHome）
                            Button("加载更多") { Task { await loadMore() } }
                                .padding(.bottom, 20)
                        }
                    }
                    .refreshable { await refreshCurrent() }
                    .onChange(of: selected?.id) { _ in
                        withAnimation(Theme.Motion.base) { proxy.scrollTo("top", anchor: .top) }
                    }
                    }
                }
            }
        }
        .animation(Theme.Motion.base, value: items.count)
        .navigationTitle(module.name)
        .navigationBarTitleDisplayMode(.inline)
        .modifier(SearchableGate(enabled: module.capabilities == nil
                                || module.capabilities?.contains("search") == true,
                                keyword: $keyword))
        .onChange(of: keyword) { newValue in
            if newValue.isEmpty && searching {
                searching = false
                Task { await loadHome() }
            }
        }
        .onSubmit(of: .search) {
            if keyword.isEmpty {
                searching = false
                submittedKeyword = ""
                Task { await loadHome() }
            } else {
                searching = true
                submittedKeyword = keyword
                Task { await loadSearch(reset: true) }
            }
        }
                .task {
            if !initialKeyword.isEmpty && items.isEmpty {
                keyword = initialKeyword
                submittedKeyword = initialKeyword
                searching = true
                await loadSearch(reset: true)
            } else if items.isEmpty { await loadHome() }
        }
    }

    private func chip(_ title: String, active: Bool, slideId: String, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(Theme.Motion.base) { action() }
        } label: {
            Text(title)
                .font(.subheadline.weight(active ? .bold : .regular))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background {
                    // 选中高亮在 chip 间滑动（matchedGeometry），同行共用 slideId、行间隔离防串
                    if active {
                        Capsule().fill(Theme.accent)
                            .matchedGeometryEffect(id: slideId, in: chipNS)
                    } else {
                        Capsule().fill(Theme.accentSoft)
                            .overlay(Capsule().stroke(Theme.chipBorder, lineWidth: 1))
                    }
                }
                .foregroundStyle(active ? .white : .primary)
        }
        .buttonStyle(PressableButtonStyle())
    }

    /// 下拉刷新/重试按当前模式分派（旧版一律跳首页丢分类/搜索态）
    private func refreshCurrent() async {
        if searching {
            await loadSearch(reset: true)
        } else if homeMode {
            await loadHome()
        } else {
            await loadCategory(reset: true)
        }
    }
    private func loadHome() async {
        generation += 1; let gen = generation
        loading = true; error = nil; searching = false; homeMode = true
        do {
            let r: HomeResult = try await host.call("home", params: ["extra": [:]])
            guard gen == generation else { return }
            categories = r.categories
            topFilters = r.filters ?? []
            pageCount = nil
            items = dedupe(r.items)
            page = 1
            // 每次刷新按 id 重绑选中分类：旧对象 filters/children 过时会导致筛选行消失
            selected = r.categories.first { $0.id == selected?.id } ?? r.categories.first
            selectedChild = selected?.children?.first { $0.id == selectedChild?.id }
            // home 按协议无 page（只回推荐第一批，如半糖 home 恒 50 条），
            // 有分类时首页可续拉：滚到底/页脚走 continueHome 接首分类分页；
            // 无分类的模块 home 即全部，协议无分页入口，hasMore=false 明说边界
            hasMore = !items.isEmpty && selected != nil
            if items.isEmpty, selected != nil {
                // home 只给分类不给条目：落首分类第一页，分页由 loadCategory 接管
                loading = false
                await loadCategory(reset: true)
                return
            }
        } catch { if gen == generation { self.error = error.localizedDescription } }
        if gen == generation { loading = false }
    }
    private func dedupe(_ list: [Item]) -> [Item] {
        var seen = Set<String>(); return list.filter { seen.insert($0.id).inserted }
    }
    private func loadCategory(reset: Bool) async {
        guard let c = effectiveCategory else { return }
        if reset { page = 1; generation += 1; homeMode = false }
        let gen = generation
        loading = true; error = nil
        do {
            let r: ListResult = try await host.call("category", params: [
                "categoryId": c.id, "page": page, "filters": filters, "extra": [:]])
            guard gen == generation else { return }
            pageCount = r.pageCount
            if reset {
                items = dedupe(r.items)
                hasMore = !r.items.isEmpty && (r.pageCount.map { page < $0 } ?? true)
            } else {
                let known = Set(items.map { $0.id })
                let fresh = dedupe(r.items).filter { !known.contains($0.id) }
                items += fresh
                if fresh.isEmpty {
                    // 整页重复但 pagecount 说还有：再探一页（防单页重复假死）
                    if let pc = r.pageCount, page < pc {
                        page += 1
                        loading = false
                        await loadCategory(reset: false)
                        return
                    }
                    hasMore = false
                } else if let pc = r.pageCount {
                    hasMore = page < pc
                }
            }
            if let f = r.filters, !f.isEmpty { topFilters = f }
            if let cats = r.categories, !cats.isEmpty {
                categories = cats
                selected = cats.first { $0.id == selected?.id } ?? selected
                selectedChild = selected?.children?.first { $0.id == selectedChild?.id } ?? selectedChild
            }
        } catch {
            if gen == generation {
                self.error = error.localizedDescription
                if !reset { page = max(1, page - 1) }
            }
        }
        if gen == generation { loading = false }
    }
    private func loadSearch(reset: Bool) async {
        if reset { page = 1; generation += 1; homeMode = false }
        let gen = generation
        loading = true; error = nil
        do {
            let r: ListResult = try await host.call("search", params: [
                "keyword": submittedKeyword.isEmpty ? keyword : submittedKeyword,
                "page": page, "extra": [:]])
            guard gen == generation else { return }
            pageCount = r.pageCount
            if reset {
                items = dedupe(r.items)
                hasMore = !r.items.isEmpty && (r.pageCount.map { page < $0 } ?? true)
            } else {
                let known = Set(items.map { $0.id })
                let fresh = dedupe(r.items).filter { !known.contains($0.id) }
                items += fresh
                if fresh.isEmpty {
                    if let pc = r.pageCount, page < pc {
                        page += 1
                        loading = false
                        await loadSearch(reset: false)
                        return
                    }
                    hasMore = false
                } else if let pc = r.pageCount {
                    hasMore = page < pc
                }
            }
        } catch {
            if gen == generation {
                self.error = error.localizedDescription
                if !reset { page = max(1, page - 1) }
            }
        }
        if gen == generation { loading = false }
    }
    private func loadMore() async {
        if loading || !hasMore { return }
        if searching {
            page += 1
            await loadSearch(reset: false)
        } else if homeMode {
            await continueHome()
        } else if selected != nil {
            page += 1
            await loadCategory(reset: false)
        }
    }
    // 首页续拉（BUG-24 片B）：home 协议无 page、只回第一批（半糖恒 50 条），
    // 旧版 homeMode 直接禁 loadMore+藏页脚，首页滚到底停在 50 条不能续拉。
    // 修法不编造 home 分页字段：先探当前分类第 1 页与首页条目重合度——
    // 首页即该分类第一页（半糖 home=公开房 page1）则接第 2 页 append；
    // 不重合（首页是精选推荐）则切到该分类全表第一页再分页，不混排不跳页。
    private func continueHome() async {
        guard let c = effectiveCategory else { hasMore = false; return }
        generation += 1; let gen = generation
        loading = true; error = nil
        do {
            let first: ListResult = try await host.call("category", params: [
                "categoryId": c.id, "page": 1, "filters": filters, "extra": [:]])
            guard gen == generation else { return }
            let firstItems = dedupe(first.items)
            if firstItems.isEmpty { hasMore = false; loading = false; return }
            let known = Set(items.map { $0.id })
            let overlap = firstItems.filter { known.contains($0.id) }.count
            homeMode = false
            if overlap * 2 >= firstItems.count && items.count >= firstItems.count {
                // 首页已是整页：直接接第 2 页（去重、整页无新条目判结束）
                page = 2
                let second: ListResult = try await host.call("category", params: [
                    "categoryId": c.id, "page": 2, "filters": filters, "extra": [:]])
                guard gen == generation else { return }
                let fresh = dedupe(second.items).filter { !known.contains($0.id) }
                items += fresh
                hasMore = !fresh.isEmpty
                if let f = second.filters, !f.isEmpty { topFilters = f }
            } else {
                // 首页是精选：切分类全表第一页，后续滚到底走 loadCategory 分页
                items = firstItems
                page = 1
                hasMore = true
                if let f = first.filters, !f.isEmpty { topFilters = f }
            }
        } catch {
            // 失败不跳页不丢首页：留在 homeMode，hasMore 保留，页脚可重试
            if gen == generation { homeMode = true; page = 1 }
        }
        if gen == generation { loading = false }
    }
}

struct ItemCard: View {
    let item: Item
    var module: JSModule? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                Color.clear
                    .aspectRatio(min(max(item.aspectRatio ?? 0.72, 0.3), 3.0), contentMode: .fit)
                    .overlay { PosterImage(urlString: item.poster, module: module) }
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 3)
                if let status = item.status, !status.isEmpty {
                    Text(status)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.65), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(6)
                }
            }
            Text(item.title).font(.footnote.weight(.medium)).lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct PosterImage: View {
    static let lazyCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>()
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()
    static let imageCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 120 * 1024 * 1024
        return c
    }()
    // 负缓存（失败 5 分钟内不重拉）+ in-flight 合并（同图多 cell 只拉一次）
    private static let stateLock = NSLock()
    private static var negativeCache: [String: Date] = [:]
    private static var inflight: [String: Task<UIImage?, Never>] = [:]
    static func clearCaches() {
        lazyCache.removeAllObjects()
        imageCache.removeAllObjects()
        stateLock.lock()
        negativeCache.removeAll()
        stateLock.unlock()
    }
    /// 降采样解码：封面显示最大约 800px，原图几千像素整解码费内存
    static func decodeDownsampled(_ data: Data, maxPixel: Int = 800) -> UIImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary)
        else { return UIImage(data: data) }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(
            source, 0, thumbOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cg)
    }
    static func fetchImage(key: String, url: URL,
                           headers: [String: String]) async -> UIImage? {
        if let cached = imageCache.object(forKey: key as NSString) { return cached }
        stateLock.lock()
        if let failedAt = negativeCache[key],
           Date().timeIntervalSince(failedAt) < 300 {
            stateLock.unlock()
            return nil
        }
        if let task = inflight[key] {
            stateLock.unlock()
            return await task.value
        }
        let task = Task<UIImage?, Never> {
            var req = URLRequest(url: url)
            req.timeoutInterval = 15
            headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
            if req.value(forHTTPHeaderField: "User-Agent") == nil {
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                             forHTTPHeaderField: "User-Agent")
            }
            var image: UIImage?
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               (resp as? HTTPURLResponse).map({ $0.statusCode < 400 }) ?? true {
                image = decodeDownsampled(data)
            }
            stateLock.lock()
            inflight[key] = nil
            if let image {
                let cost = Int(image.size.width * image.size.height * 4)
                imageCache.setObject(image, forKey: key as NSString, cost: cost)
                negativeCache[key] = nil
            } else {
                negativeCache[key] = Date()
            }
            stateLock.unlock()
            return image
        }
        inflight[key] = task
        stateLock.unlock()
        return await task.value
    }
    let urlString: String?
    var module: JSModule? = nil
    // 猫源相对封面（/proxy?…、pic/…）的解析基准（猫源 base）；Hamo/TMDB 不传
    var baseURL: String? = nil
    // 兜底链（BUG-25）：主图为空/解析不出/加载失败时依次试 fallbackURLStrings，
    // 全失败且给了 fallbackEpisode 时显集号占位，不留空白/破图
    var fallbackURLStrings: [String] = []
    var fallbackEpisode: Int? = nil
    // 主图失败原因透传兜底链（BUG-25 诊断）：最终占位标明 still 空还是拉图失败
    var primaryReason: String? = nil
    private var currentReason: String {
        if normalized == nil { return "无剧照地址" }
        if failedURL == normalized { return "剧照加载失败" }
        return "剧照地址无效"
    }
    private var normalized: String? {
        let t = urlString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? nil : t
    }
    // 图与 URL 绑定存放：cell 复用换 URL 时旧图不串显（只靠 task 里清 nil 会先闪一帧旧图）
    @State private var lazyData: (url: String, data: Data)?
    @State private var decodedImage: (url: String, image: UIImage)?
    @State private var failedURL: String?
    private var unusable: Bool {
        // 主图为空、或已实测加载失败（failedURL 与当前图绑定，换图不误触发）
        normalized == nil || failedURL == normalized
            || (normalized?.hasPrefix("image://") == true && module == nil)
            || (normalized?.hasPrefix("fengproxy://") == true && module == nil)
            || (normalized.map { !$0.hasPrefix("image://") && !$0.hasPrefix("data:image")
                                  && !$0.hasPrefix("fengproxy://")
                                  && Self.parse($0, baseURL: baseURL) == nil } ?? false)
    }
    var body: some View {
        if unusable {
            if let idx = fallbackURLStrings.firstIndex(where: {
                let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return !t.isEmpty && t != normalized
            }) {
                PosterImage(urlString: fallbackURLStrings[idx], module: module, baseURL: baseURL,
                            fallbackURLStrings: Array(fallbackURLStrings.dropFirst(idx + 1)),
                            fallbackEpisode: fallbackEpisode,
                            primaryReason: primaryReason ?? currentReason)
            } else if let fallbackEpisode {
                EpisodeStillPlaceholder(episode: fallbackEpisode,
                                        reason: primaryReason ?? currentReason)
            } else {
                placeholder
            }
        } else {
            mainBody
        }
    }
    @ViewBuilder private var mainBody: some View {
        if let s = normalized, s.hasPrefix("fengproxy://"), let module {
            // 映匣 getProxy 封面：回调模块 proxy(params) 拿图，与 lazyImage 同缓存/兜底
            Group {
                if let lazyData, lazyData.url == s, let ui = UIImage(data: lazyData.data) {
                    Image(uiImage: ui).resizable().scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                        .contentShape(Rectangle())
                        .transition(.opacity)
                } else { placeholder }
            }
            .task(id: module.id + "|" + s) {
                if lazyData?.url != s { lazyData = nil }
                if let cached = Self.lazyCache.object(forKey: (module.id + "|" + s) as NSString) {
                    if UIImage(data: cached as Data) != nil { lazyData = (s, cached as Data) }
                    else if !Task.isCancelled, normalized == s { failedURL = s }
                    return
                }
                var params: [String: Any] = [:]
                if let comps = URLComponents(string: s) {
                    for item in comps.queryItems ?? [] {
                        params[item.name] = item.value ?? ""
                    }
                }
                if let data = try? await JSModuleHost(module: module).proxyImage(params: params),
                   UIImage(data: data) != nil {
                    Self.lazyCache.setObject(data as NSData, forKey: (module.id + "|" + s) as NSString)
                    if !Task.isCancelled, normalized == s {
                        withAnimation(Theme.Motion.fast) { lazyData = (s, data) }
                    }
                } else if !Task.isCancelled, normalized == s {
                    failedURL = s
                }
            }
        } else if let s = normalized, s.hasPrefix("image://"), let module {
            Group {
                if let lazyData, lazyData.url == s, let ui = UIImage(data: lazyData.data) {
                    Image(uiImage: ui).resizable().scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                        .contentShape(Rectangle())
                        .transition(.opacity)
                } else { placeholder }
            }
            .task(id: module.id + "|" + s) {
                if lazyData?.url != s { lazyData = nil }
                // 缓存键带模块 id：不同模块同名 image:// 地址不串图
                if let cached = Self.lazyCache.object(forKey: (module.id + "|" + s) as NSString) {
                    if UIImage(data: cached as Data) != nil { lazyData = (s, cached as Data) }
                    else if !Task.isCancelled, normalized == s { failedURL = s }
                    return
                }
                struct LazyResult: Codable { var mimeType: String?; var base64: String }
                // capabilities 已声明且无 lazyImage：不白调（未声明的存量模块照调）
                let lazyDeclared = module.capabilities.map { $0.contains("lazyImage") } ?? true
                if lazyDeclared,
                   let r: LazyResult = try? await JSModuleHost(module: module)
                    .call("lazyImage", params: ["address": s]),
                   let data = Data(base64Encoded: r.base64),
                   UIImage(data: data) != nil {
                    Self.lazyCache.setObject(data as NSData, forKey: (module.id + "|" + s) as NSString,
                                             cost: data.count)
                    // 旧任务迟到回写校验：url 已变或任务已取消不写
                    if !Task.isCancelled, normalized == s { withAnimation(Theme.Motion.fast) { lazyData = (s, data) } }
                } else if !Task.isCancelled, normalized == s {
                    failedURL = s // lazyImage 失败走兜底链，不停在占位
                }
            }
        } else if let s = normalized, s.hasPrefix("data:image"),
                  let comma = s.firstIndex(of: ","),
                  let data = Data(base64Encoded: String(s[s.index(after: comma)...])),
                  let ui = UIImage(data: data) {
            Image(uiImage: ui).resizable().scaledToFill()
                .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                .contentShape(Rectangle())
        } else if let s = normalized, let parsed = Self.parse(s, baseURL: baseURL) {
            // 带防盗链头请求 + 内存缓存。旧版 AsyncImage 剥头直拉，防盗链封面 403，
            // 且无缓存滚动重复解码掉帧。
            Group {
                if let decodedImage, decodedImage.url == s {
                    let ui = decodedImage.image
                    Image(uiImage: ui).resizable().scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                        .contentShape(Rectangle())
                        .transition(.opacity)
                } else { placeholder }
            }
            .task(id: (module?.id ?? "") + "|" + (baseURL ?? "") + "|" + s) {
                if decodedImage?.url != s { decodedImage = nil }
                // 缓存键含 module/base：同相对地址不同源不串图
                let cacheKey = (module?.id ?? "") + "|" + (baseURL ?? "") + "|" + s
                if let ui = await Self.fetchImage(key: cacheKey, url: parsed.url,
                                                  headers: parsed.headers) {
                    if !Task.isCancelled, normalized == s {
                        withAnimation(Theme.Motion.fast) { decodedImage = (s, ui) }
                    }
                } else if !Task.isCancelled, normalized == s {
                    failedURL = s // 网络/状态码/解码失败走兜底链，不停在破图占位
                }
            }
        } else {
            placeholder
        }
    }
    private var placeholder: some View {
        ZStack {
            Theme.card
            VStack(spacing: 4) {
                Image(systemName: "photo").foregroundStyle(.secondary)
                Text("暂无海报").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
    /// Hamo 防盗链后缀 <url>@Referer=..&User-Agent=..，解析出头带上请求
    /// 封面地址归一化：协议相对 //cdn/… 补 https、相对路径按 baseURL 解析、
    /// 含空格/中文时百分号编码。旧版 URL(string:) 直吃，相对地址请求必失败占位。
    static func makeURL(_ raw: String, baseURL: String?) -> URL? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        if t.hasPrefix("//") { t = "https:" + t }
        func acceptable(_ u: URL?) -> URL? {
            guard let u, let scheme = u.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", u.host != nil else { return nil }
            return u
        }
        if let u = acceptable(URL(string: t)) { return u }
        if let baseURL, let base = URL(string: baseURL),
           let u = acceptable(URL(string: t, relativeTo: base)?.absoluteURL) { return u }
        if let enc = t.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let u = acceptable(URL(string: enc)) { return u }
        return nil
    }
    static func parse(_ s: String, baseURL: String? = nil) -> (url: URL, headers: [String: String])? {
        if s.hasPrefix("image://") { return nil }
        // 取最早出现的标记（UA 在 Referer 前也认）；只按已知键名切分，
        // 头值里含 & 不被拆坏（& 后不是已知键名= 就归当前值）
        let markers = ["@Referer=", "@User-Agent=", "@Cookie=", "@Origin="]
        let found = markers.compactMap {
            s.range(of: $0, options: .caseInsensitive)
        }.min { $0.lowerBound < $1.lowerBound }
        if let at = found {
            let base = String(s[..<at.lowerBound])
            guard let url = makeURL(base, baseURL: baseURL) else { return nil }
            var headers: [String: String] = [:]
            var rest = String(s[at.lowerBound...].dropFirst()) // Referer=..&User-Agent=..
            while !rest.isEmpty {
                guard let eq = rest.firstIndex(of: "=") else { break }
                let key = String(rest[..<eq])
                var value = String(rest[rest.index(after: eq)...])
                var nextRest = ""
                // 找下一个 &已知键= 的位置作为值边界
                var searchFrom = value.startIndex
                while let amp = value.range(of: "&", range: searchFrom..<value.endIndex) {
                    let after = String(value[amp.upperBound...])
                    if markers.contains(where: {
                        after.lowercased().hasPrefix(String($0.dropFirst()).lowercased())
                    }) {
                        nextRest = after
                        value = String(value[..<amp.lowerBound])
                        break
                    }
                    searchFrom = amp.upperBound
                }
                headers[key] = value.removingPercentEncoding ?? value
                rest = nextRest
            }
            return (url, headers)
        }
        if let url = makeURL(s, baseURL: baseURL) { return (url, [:]) }
        return nil
    }
}

// MARK: - 详情（Hamo 形态）
/// 换源续播交接：详情页点换源时记下剧名/集号/进度秒数，用户在其他模块
/// 打开同剧详情时消费一次（选同集、种子进度、自动开播）。10 分钟过期，
/// 只认不同模块、标题归一后相等或互含，避免串到别的剧。
enum SwitchSourceHandoff {
    struct Pending {
        var title: String
        var episodeNumber: Int
        var progressSeconds: Int
        var fromModuleId: String
        var createdAt: Date
    }
    static var pending: Pending?
    static func normalize(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }
    static func consume(moduleId: String, detailTitle: String) -> Pending? {
        guard let p = pending else { return nil }
        if Date().timeIntervalSince(p.createdAt) > 600 { pending = nil; return nil }
        guard p.fromModuleId != moduleId else { return nil }
        let a = normalize(p.title), b = normalize(detailTitle)
        guard !a.isEmpty, a == b || a.contains(b) || b.contains(a) else { return nil }
        pending = nil
        return p
    }
}

struct DetailView: View {
    let module: JSModule
    let item: Item
    @State private var detail: DetailResult?
    @State private var error: String?
    // 初始即 loading：转场首帧出骨架，不先白屏等 .task 置位（BUG-22）
    @State private var loading = true
    @State private var sourceIndex = 0
    @State private var episodeIndex = 0
    // 模块精选展开态：key=大组|档位子组，展开后该组全量、其余仍精选 3
    @State private var expandedResourceGroups: Set<String> = []
    @ObservedObject var watchlist = WatchlistStore.shared
    @EnvironmentObject var store: ModuleStore
    @Environment(\.dismiss) private var dismissDetail
    @State private var showSwitchSource = false
    @State private var episodeReversed = false
    @State private var forceInlinePlay = false
    @State private var detailGen = 0

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if loading {
                // 骨架与转场同帧：海报/标题用列表已有数据，内容到齐原位替换
                DetailSkeletonView(posterURL: item.backdrop ?? item.poster, module: module, title: item.title)
                    .ignoresSafeArea(edges: .top)
            } else if let detail {
                // 照映匣 watchBody 结构（SitesView.swift:4969-4988 实查）：
                // ZStack 顶对齐，VStack 里 Color.clear 占位 playerHeight + 下方 ScrollView，
                // 播放器 overlay 固定 frame(height: playerHeight)；状态栏条由黑底
                // background ignoresSafeArea(.top) 填，播放器本体在安全区内贴状态栏下。
                // 控件显隐只在播放器内部 overlay，不参与外层布局，画面不跳。
                let playerHeight = UIScreen.main.bounds.width * 9 / 16
                ZStack(alignment: .top) {
                    VStack(spacing: 0) {
                        if isAutoPlay(detail) {
                            Color.clear.frame(height: playerHeight)
                        }
                        ScrollView {
                            VStack(alignment: .leading, spacing: 20) {
                                if !isAutoPlay(detail) {
                                    header(detail)
                                }
                                VStack(alignment: .leading, spacing: 20) {
                                    if isAutoPlay(detail) {
                                        titleBlock(detail)
                                    }
                                    actionRow(detail)
                                    if let summary = detail.summary, !summary.isEmpty {
                                        ExpandableText(text: summary)
                                    }
                                    DetailRatingRow(primaryLabel: "站方评分",
                                                    primaryValue: detail.rating,
                                                    doubanValue: detail.doubanRating)
                                    episodesSection(detail)
                                    castSection(detail)
                                    genreSection(detail)
                                    stillsSection(detail)
                                }
                                .padding(.horizontal, 20)
                                .padding(.top, isAutoPlay(detail) ? 16 : 0)
                                .padding(.bottom, 32)
                            }
                        }
                        .refreshable { await load() }
                    }
                    if isAutoPlay(detail) {
                        header(detail)
                            // 贴边全宽：显式屏宽，不吃父级留白/安全区横向 inset
                            .frame(width: UIScreen.main.bounds.width, height: playerHeight)
                            .frame(maxWidth: .infinity, alignment: .top)
                    }
                }
                .background(alignment: .top) {
                    if isAutoPlay(detail) {
                        Color.black.frame(height: playerHeight).ignoresSafeArea(edges: .top)
                    }
                }
                .ignoresSafeArea(edges: isAutoPlay(detail) ? [] : .top)
                .overlay(alignment: .topLeading) {
                    if !isAutoPlay(detail) {
                        FloatingBackButton { dismissDetail() }
                            .padding(.leading, 12)
                            .padding(.top, 54)
                    }
                }
            } else if let error {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    Button("重试") { Task { await load() } }
                }
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .tabBar)
        .toolbar(.hidden, for: .navigationBar)
        .edgeSwipeBack()
        .task { if detail == nil { await load() } }
    }

    private func isAutoPlay(_ d: DetailResult) -> Bool {
        (forceInlinePlay || UserDefaults.standard.bool(forKey: "settings.autoPlayOnDetail"))
            && d.sources.indices.contains(sourceIndex)
            && d.sources[sourceIndex].episodes.indices.contains(episodeIndex)
    }

    private func header(_ d: DetailResult) -> some View {
        // 自动播放开：播放窗固定顶部（状态栏下）内嵌小窗播，不跟滚、不带标题
        if isAutoPlay(d) {
            return AnyView(
                PlayerPage(module: module, detail: d,
                           source: d.sources[sourceIndex],
                           episode: d.sources[sourceIndex].episodes[episodeIndex],
                           sourceItem: item, inlineEmbedded: true)
                    // 切线路/集重建播放器（episode 是 @State 初值，不重建不换流）
                    .id("\(sourceIndex)|\(episodeIndex)")
                    .frame(height: UIScreen.main.bounds.width * 9 / 16)
                    .clipped()
                    .background(Color.black)
            )
        }
        return AnyView(ZStack(alignment: .bottom) {
            // 沉浸式大背景：占大半屏（屏高 62%），标题压图下沿、渐变过渡到页面底色
            Color.clear.frame(height: UIScreen.main.bounds.height * 0.62)
                .overlay {
                    PosterImage(urlString: item.backdrop ?? d.backdrop ?? d.poster ?? item.poster, module: module)
                }
                .clipped()
            LinearGradient(colors: [.black.opacity(0.25), .clear, Theme.bg.opacity(0.35), Theme.bg.opacity(0.85), Theme.bg],
                           startPoint: .top, endPoint: .bottom)
            VStack(spacing: 10) {
                Text(d.title)
                    .font(.largeTitle.bold())
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 28)
                Text(metaLine(d))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.bottom, 8)
        })
    }

    // 照映匣：播放窗下标题+年份/类型/状态+评分块
    private func titleBlock(_ d: DetailResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(d.title).font(.title2.bold()).lineLimit(2)
            HStack(spacing: 8) {
                let meta = metaLine(d)
                if !meta.isEmpty {
                    Text(meta).font(.subheadline).foregroundStyle(.secondary)
                }
                if let r = d.rating ?? d.doubanRating, r > 0 {
                    Label(String(format: "%.1f", r), systemImage: "star.fill")
                        .font(.subheadline.bold()).foregroundStyle(.orange)
                }
            }
        }
    }

    private func metaLine(_ d: DetailResult) -> String {
        var parts: [String] = []
        if let year = d.year, !year.isEmpty { parts.append(year) }
        let genres = (d.genres?.isEmpty == false ? d.genres : item.genres) ?? []
        if !genres.isEmpty { parts.append(genres.prefix(3).joined(separator: " / ")) }
        if let status = d.status, !status.isEmpty { parts.append(status) }
        // 来源：模块名（如 CN影院），标题下明示从哪个源来
        if !module.name.isEmpty { parts.append(module.name) }
        return parts.joined(separator: " · ")
    }


    // 缓存/收藏/换源三圆钮（借映匣形态）：收藏真切换，换源跳同剧其他模块搜索，
    // 缓存（离线下载）底板无播放链路，点了明说未做不假装
    private func actionRow(_ d: DetailResult) -> some View {
        HStack(spacing: 28) {
            Spacer()
            circleAction(icon: "arrow.down.circle", title: "缓存") {
                NotificationCenter.default.post(
                    name: Notification.Name("MerlinToast"),
                    object: "离线缓存还没做，列下一版")
            }
            circleAction(icon: watchlist.containsModule(moduleId: module.id, item: item)
                         ? "heart.fill" : "heart", title: "收藏") {
                watchlist.toggleModule(moduleId: module.id, item: item)
            }
            circleAction(icon: "arrow.triangle.2.circlepath", title: "换源") {
                // 记下当前集号与已落盘进度（播放器每约5秒落一次），换过去同集续播
                let epNum = selectedEpisodeNumber(d)
                let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
                var best = 0
                for src in d.sources {
                    for ep in src.episodes
                    where (DanmakuTitle.episodeNumber(in: ep.name) ?? -1) == epNum {
                        best = max(best, dict["\(module.id)|\(d.id)|\(src.id)|\(ep.id)|\(ep.name)"] ?? 0)
                    }
                }
                SwitchSourceHandoff.pending = .init(
                    title: d.title, episodeNumber: epNum, progressSeconds: best,
                    fromModuleId: module.id, createdAt: Date())
                showSwitchSource = true
            }
            Spacer()
        }
        .fullScreenCover(isPresented: $showSwitchSource) {
            NavigationStack {
                List {
                    Section("在其他模块搜「\(d.title)」") {
                        if let p = SwitchSourceHandoff.pending {
                            Text("打开同剧将带第 \(p.episodeNumber) 集\(p.progressSeconds > 0 ? " · 进度 \(p.progressSeconds / 60):\(String(format: "%02d", p.progressSeconds % 60))" : "") 续播")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        ForEach(store.modules.filter { $0.isEnabled && $0.id != module.id }) { other in
                            NavigationLink {
                                ModuleHomeView(module: other, initialKeyword: d.title)
                            } label: {
                                Text(other.name)
                            }
                        }
                    }
                }
                .navigationTitle("换源")
                .navigationBarTitleDisplayMode(.inline)
            }
            .fullScreenBack()
            .presentationDetents([.medium, .large])
        }
    }

    private func circleAction(icon: String, title: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.title3)
                    .frame(width: 52, height: 52)
                    .background(Theme.card, in: Circle())
                Text(title).font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(PressableButtonStyle())
    }

    // 线路胶囊 chip：选中黑底，替代重复名列表的第一眼选择
    private func sourceChips(_ d: DetailResult) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(d.sources.enumerated()), id: \.offset) { idx, source in
                    Button {
                        sourceIndex = idx
                        expandedResourceGroups = []
                    } label: {
                        Text(source.name.isEmpty ? "线路\(idx + 1)" : source.name)
                            .font(.subheadline.weight(idx == sourceIndex ? .bold : .regular))
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(idx == sourceIndex ? Color.black : Theme.card,
                                        in: Capsule())
                            .foregroundStyle(idx == sourceIndex ? .white : .primary)
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }
            .padding(.trailing, 4)
        }
    }

    private func playRow(_ d: DetailResult) -> some View {
        // 大播放键播当前选中的集（默认恢复上次看到的集），不再恒播第 1 集
        let selectedNumber = selectedEpisodeNumber(d)
        // 同集多清晰度全量候选，播放行默认最高画质变体；同画质优先当前选中线路
        var source: DetailResult.Source?
        var episode: DetailResult.Episode?
        var bestRank = Int.max
        var bestFormat = Int.max
        var bestSize = -1.0
        for (idx, candidate) in d.sources.enumerated() {
            for ep in EpisodeMatcher.matchAll(candidate.episodes, number: selectedNumber) {
                let rank = QualityBucket.rank(QualityBucket.bucket(candidate.name + " " + ep.name))
                let format = QualityBucket.formatRank(candidate.name + " " + ep.name)
                let size = QualityBucket.parseSize(ep.name)
                if rank < bestRank || (rank == bestRank && format < bestFormat)
                    || (rank == bestRank && format == bestFormat && size > bestSize)
                    || (rank == bestRank && format == bestFormat && size == bestSize && idx == sourceIndex) {
                    bestRank = rank; bestFormat = format; bestSize = size; source = candidate; episode = ep
                }
            }
        }
        let epCount = d.sources.map { $0.episodes.count }.max() ?? 0
        let progressDict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        let resumeKey = (source != nil && episode != nil) ? "\(module.id)|\(d.id)|\(source!.id)|\(episode!.id)|\(episode!.name)" : ""
        let resume = progressDict[resumeKey] ?? 0
        return HStack(spacing: 12) {
            if let source, let episode {
                Button {
                    if let idx = d.sources.firstIndex(where: { $0.id == source.id }) {
                        sourceIndex = idx
                    }
                    if let ei = source.episodes.firstIndex(where: { $0.id == episode.id }) {
                        episodeIndex = ei
                    }
                    forceInlinePlay = true
                } label: {
                    Label(resume > 0 ? "继续播放" : (epCount > 1 ? "播放第 \(selectedNumber) 集" : "播放"),
                          systemImage: "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity).padding(.vertical, 16)
                        .background(Color.black, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                        .foregroundStyle(.white)
                }
                .buttonStyle(PressableButtonStyle())
            }
            Button { watchlist.toggleModule(moduleId: module.id, item: item) } label: {
                Image(systemName: watchlist.containsModule(moduleId: module.id, item: item) || watchlist.contains(d.title) ? "bookmark.fill" : "bookmark")
                    .font(.title3)
                    .frame(width: 58, height: 54)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                    .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
            }
            .buttonStyle(PressableButtonStyle())
        }
    }

    // 选中集号：集名解析优先，无集号按集序；资源按此集号匹配，集数不足的线路跳过不错位
    private func selectedEpisodeNumber(_ d: DetailResult) -> Int {
        let name = d.sources.first { $0.episodes.indices.contains(episodeIndex) }?
            .episodes[episodeIndex].name ?? ""
        return DanmakuTitle.episodeNumber(in: name) ?? (episodeIndex + 1)
    }

    // 剧照行：集 still 去重横滚，无剧照整段隐藏不占位
    private func stillsSection(_ d: DetailResult) -> some View {
        var seen = Set<String>()
        var urls: [String] = []
        for source in d.sources {
            for ep in source.episodes {
                if let still = ep.still, !still.isEmpty, seen.insert(still).inserted {
                    urls.append(still)
                }
            }
        }
        return Group {
            if !urls.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("剧照").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(urls, id: \.self) { url in
                                PosterImage(urlString: url, module: module)
                                    .frame(width: 240, height: 135)
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                            }
                        }
                        .padding(.trailing, 4)
                    }
                }
            }
        }
    }

    private func episodesSection(_ d: DetailResult) -> some View {
        // Rex 模子：上面一整排集数点选，下面挂该集的播放资源（线路）再选
        let epCount = d.sources.map { $0.episodes.count }.max() ?? 0
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("选集").font(.title3.bold())
                Text("共 \(epCount) 集").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button {
                    episodeReversed.toggle()
                } label: {
                    Label(episodeReversed ? "倒序" : "正序",
                          systemImage: "arrow.up.arrow.down")
                        .font(.subheadline)
                }
            }
            if d.sources.count > 1 {
                sourceChips(d)
            }
            if epCount > 0 {
                ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(episodeReversed ? Array((0..<epCount).reversed()) : Array(0..<epCount), id: \.self) { i in
                            let name = d.sources.first { $0.episodes.indices.contains(i) }?.episodes[i].name ?? "第\(i + 1)集"
                            Button {
                                // 点选集直接在详情窗换集播（旧版只换选中态、窗里还是旧集）
                                if !d.sources[sourceIndex].episodes.indices.contains(i),
                                   let si = d.sources.firstIndex(where: { $0.episodes.indices.contains(i) }) {
                                    sourceIndex = si
                                }
                                episodeIndex = i
                                expandedResourceGroups = []
                                forceInlinePlay = true
                            } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    Color.clear.aspectRatio(16 / 9, contentMode: .fit)
                                        .frame(width: 168)
                                        .overlay {
                                            // 单集剧照优先（协议 episode.still，跨线路取首个有图的同集）；
                                            // 无剧照退详情 backdrop/海报/列表图，全无才集号占位。
                                            // 旧版只用 d.poster ?? item.poster，still 解了没接线，剧照永不显。
                                            let still = d.sources.lazy
                                                .compactMap { $0.episodes.indices.contains(i) ? $0.episodes[i].still : nil }
                                                .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                                            if let poster = still ?? d.backdrop ?? d.previewPoster ?? d.poster ?? item.backdrop ?? item.poster,
                                               !poster.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                                PosterImage(urlString: poster, module: module,
                                                            fallbackURLStrings: [d.backdrop, d.previewPoster, d.poster,
                                                                                 item.backdrop, item.poster].compactMap { $0 },
                                                            fallbackEpisode: i + 1,
                                                            primaryReason: still == nil ? "无单集剧照" : nil)
                                            } else {
                                                EpisodeStillPlaceholder(episode: i + 1)
                                            }
                                        }
                                        .overlay(alignment: .bottomLeading) {
                                            Text("\(i + 1)")
                                                .font(.caption2.bold()).foregroundStyle(.white)
                                                .padding(.horizontal, 6).padding(.vertical, 2)
                                                .background(.black.opacity(0.55), in: Capsule())
                                                .padding(6)
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l)
                                            .stroke(i == episodeIndex ? Theme.accent : .clear, lineWidth: 3))
                                    Text(name).font(.subheadline.weight(.medium)).lineLimit(1)
                                        .foregroundStyle(i == episodeIndex ? Theme.accent : .primary)
                                }
                                .frame(width: 168, alignment: .leading)
                            }
                            .buttonStyle(PressableButtonStyle())
                            .id(i)
                        }
                    }
                    .padding(.trailing, 4)
                }
                .onAppear { proxy.scrollTo(episodeIndex, anchor: .center) }
                .onChange(of: episodeIndex) { _, newIndex in
                    withAnimation { proxy.scrollTo(newIndex, anchor: .center) }
                }
                }
            }
            if d.sources.isEmpty || epCount == 0 {
                Text("无集数（站方未返回）").foregroundStyle(.secondary)
            }
        }
    }

    // 类型（照映匣详情下半：选集→演员→类型）
    private func genreSection(_ d: DetailResult) -> some View {
        Group {
            let genres = (d.genres?.isEmpty == false ? d.genres : item.genres) ?? []
            if !genres.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("类型").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(genres, id: \.self) { g in
                                Text(g).font(.subheadline)
                                    .padding(.horizontal, 14).padding(.vertical, 8)
                                    .background(Theme.card, in: Capsule())
                            }
                        }
                    }
                }
            }
        }
    }

    private func castSection(_ d: DetailResult) -> some View {
        Group {
            let names = (d.cast?.isEmpty == false) ? d.cast!.map { $0.name } : (d.actors ?? [])
            if !names.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("演职人员").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 18) {
                            ForEach(Array(names.enumerated()), id: \.offset) { idx, name in
                                NavigationLink {
                                    if module.capabilities?.contains("person") == true,
                                       let cast = d.cast, idx < cast.count {
                                        ModulePersonView(module: module, cast: cast[idx])
                                    } else {
                                        PersonView(name: name)
                                    }
                                } label: {
                                VStack(spacing: 8) {
                                    ZStack {
                                        Circle().fill(Color.gray.opacity(0.15))
                                            .frame(width: 76, height: 76)
                                        if let cast = d.cast, idx < cast.count, let avatar = cast[idx].avatar {
                                            PosterImage(urlString: avatar, module: module)
                                                .frame(width: 76, height: 76)
                                                .clipShape(Circle())
                                        } else {
                                            TMDBCastAvatar(name: name)
                                        }
                                    }
                                    Text(name).font(.caption).foregroundStyle(.primary)
                                        .lineLimit(2).frame(width: 84)
                                    if let cast = d.cast, idx < cast.count,
                                       let ch = cast[idx].character, !ch.isEmpty {
                                        Text(ch).font(.caption2).foregroundStyle(.secondary)
                                            .lineLimit(1).frame(width: 84)
                                    }
                                }
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                    }
                }
            }
        }
    }

    private func load() async {
        detailGen += 1; let gen = detailGen
        if detail == nil { loading = true }
        error = nil
        do {
            let host = JSModuleHost(module: module)
            var params: [String: Any] = ["itemId": item.id, "extra": [:]]
            params["ref"] = item.ref?.foundation ?? [:]
            do {
                let fresh: DetailResult = try await host.call("detail", params: params)
                guard gen == detailGen else { return }
                detail = fresh
            } catch {
                // 旧历史记录没存 ref（聚合模块靠 ref.pluginId 路由，会报 undefined）：
                // 按标题搜回原条目，带 ref 重试详情
                guard item.ref == nil else { throw error }
                let keyword = item.title.components(separatedBy: " · ").first ?? item.title
                let r: ListResult = try await host.call("search", params: ["keyword": keyword, "page": 1, "extra": [:]])
                guard let hit = r.items.first(where: { $0.id == item.id })
                        ?? r.items.first(where: { $0.title == keyword }) else { throw error }
                var p2: [String: Any] = ["itemId": hit.id, "extra": [:]]
                p2["ref"] = hit.ref?.foundation ?? [:]
                let fresh: DetailResult = try await host.call("detail", params: p2)
                guard gen == detailGen else { return }
                detail = fresh
            }
        } catch {
            if gen == detailGen, detail == nil {
                self.error = error.localizedDescription
            } else if gen == detailGen {
                NotificationCenter.default.post(
                    name: Notification.Name("MerlinToast"),
                    object: "刷新详情失败：\(error.localizedDescription)")
            }
        }
        if gen == detailGen, let detail {
            restoreSelection(detail)
            applySwitchSourceHandoff(detail)
        }
        if gen == detailGen { loading = false }
    }

    // 换源续播落地：同集号选集（集号解析优先、无集号按集序），进度只往前种子
    // 不覆盖目标源已有更靠后进度；自动开播。找不到同集只种子集序内最近一集不乱跳。
    private func applySwitchSourceHandoff(_ d: DetailResult) {
        guard let p = SwitchSourceHandoff.consume(moduleId: module.id, detailTitle: d.title)
        else { return }
        var picked: (Int, Int)? = nil
        for (si, src) in d.sources.enumerated() {
            if let ei = src.episodes.firstIndex(where: {
                DanmakuTitle.episodeNumber(in: $0.name) == p.episodeNumber
            }) { picked = (si, ei); break }
        }
        if picked == nil {
            // 全无集号：按集序对位（第 N 集 = 下标 N-1），越界钳到末集
            for (si, src) in d.sources.enumerated() where !src.episodes.isEmpty {
                picked = (si, min(max(p.episodeNumber - 1, 0), src.episodes.count - 1))
                break
            }
        }
        guard let (si, ei) = picked else { return }
        sourceIndex = si
        episodeIndex = ei
        if p.progressSeconds > 5 {
            let src = d.sources[si], ep = src.episodes[ei]
            let key = "\(module.id)|\(d.id)|\(src.id)|\(ep.id)|\(ep.name)"
            var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
            if (dict[key] ?? 0) < p.progressSeconds {
                dict[key] = p.progressSeconds
                UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
            }
        }
        forceInlinePlay = true
        NotificationCenter.default.post(
            name: Notification.Name("MerlinToast"),
            object: "已换源：第 \(p.episodeNumber) 集\(p.progressSeconds > 5 ? "从 \(p.progressSeconds / 60):\(String(format: "%02d", p.progressSeconds % 60)) 续播" : "开始播放")")
    }

    // 恢复上次看到的线路/集，大播放键与选集高亮都对准它
    private func restoreSelection(_ d: DetailResult) {
        guard let entry = HistoryStore.shared.entries.first(where: { $0.id == "\(module.id)|\(d.id)" }),
              let key = entry.progressKey else { return }
        let parts = key.split(separator: "|", maxSplits: 4).map(String.init)
        guard parts.count == 5,
              let si = d.sources.firstIndex(where: { $0.id == parts[2] }),
              let ei = d.sources[si].episodes.firstIndex(where: { $0.id == parts[3] })
        else { return }
        sourceIndex = si
        episodeIndex = ei
    }
}

// MARK: - 播放页
struct PlayerPage: View {
    let module: JSModule
    let detail: DetailResult
    // 外部传入的线路/集（详情选集改它）；内部 @State 跟随同步换流。
    // 旧版 episode 是 @State 初值，父级改 episodeIndex 后 @State 不更新，
    // .id 在 AnyView 里又不保证重建 → 换集仍播第1集。
    let externalSource: DetailResult.Source
    let externalEpisode: DetailResult.Episode
    @State var source: DetailResult.Source
    @State var episode: DetailResult.Episode
    var sourceItem: Item? = nil
    init(module: JSModule, detail: DetailResult, source: DetailResult.Source,
         episode: DetailResult.Episode, sourceItem: Item? = nil, inlineEmbedded: Bool = false) {
        self.module = module; self.detail = detail
        self.externalSource = source; self.externalEpisode = episode
        _source = State(initialValue: source)
        _episode = State(initialValue: episode)
        self.sourceItem = sourceItem; self.inlineEmbedded = inlineEmbedded
    }
    // 内嵌小窗模式（详情顶部自动播放）：不自动全屏，点全屏钮才全屏
    var inlineEmbedded = false
    @State private var resolved: ResolveResult?
    @State private var error: String?
    @State private var loading = false
    @State private var currentURL: URL?
    @State private var currentHeaders: [String: String] = [:]
    // 自动切换：Aether 起始+预探怪流直达 FS，黑屏/失败自动切 FS
    // 默认内核原样保留：选「自动」就显示自动（内部先 Aether、预探怪流切 FS），
    // 不再映射成 aether 导致菜单勾 Aether（真机：设置选自动、播放里显 Aether）
    @State private var kernel: String = {
        let d = UserDefaults.standard.string(forKey: "settings.defaultKernel") ?? "auto"
        return ["auto", "aether", "fsplayer", "avplayer", "remux"].contains(d) ? d : "auto"
    }()
    // 用户手动切过（含自动回退降档）后，resolve 的模块自报 kernel 不得再覆盖；
    @State private var kernelManuallySet = false
    // 自动路由预探结果（按 URL 记，切集/切档重新探）：怪流预探直达 FSPlayer
    @State private var autoFSURL: String? = nil
    // FS 自动回退状态位（按 URL 记）：FS 已失败过的 URL 不再自动进 FS，防 Aether↔FS 互踢
    @State private var fsFailedURL: String? = nil
    var failedKernelList: [String] {
        var list: [String] = []
        let cur = currentURL?.absoluteString
        if fsFailedURL == cur { list.append("fsplayer") }
        if remuxFailedURL == cur { list.append("remux") }
        if nativeFallbackURL == cur { list.append("avplayer") }
        return list
    }
    @State private var probeDoneURL: String? = nil
    // AV 直连失败自动降档只降一次（按 URL 记，防环）
    @State private var nativeFallbackURL: String? = nil
    // 重封装失败回退状态位（按 URL 记）：压过分离音轨强制重封装条件，
    // 否则失败只改 kernel、useRemux 仍 true，停在 spinner 假出口。手动再选重封装时清除重试
    @State private var remuxFailedURL: String? = nil
    @State private var resolveGen = 0
    @State private var showFullscreen = false
    @State private var currentVariant = 0
    @State private var subtitleCues: [(start: Double, end: Double, text: String)] = []
    @State private var subtitleCueKey = ""
    @Environment(\.dismiss) private var dismissPage
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    // 横屏（iPhone 高度 compact）：播放窗铺满全屏，不被下方选集区挤成小窗
    private var isLandscape: Bool { verticalSizeClass == .compact }
    // 弹幕时钟三内核共用；状态/匹配/面板收宿主 controller 一份
    @State private var aetherTime: Double = 0
    @State private var danmakuPlaying = true
    @StateObject private var danmaku = DanmakuController()
    @State private var showDanmakuPanel = false
    private var danmakuInfoText: String {
        danmaku.isOn ? "开（\(danmaku.items.count) 条）" : "关"
    }

    // 各内核同一进度 key / 同一按剧标记 key，互通续播与片头片尾
    private var progressKey: String { "\(module.id)|\(detail.id)|\(source.id)|\(episode.id)|\(episode.name)" }
    // 卡顿记忆线路身份：模块+线路+画质桶（尺寸维度），集名不进 key 下一集同跳
    private var stallLine: String {
        StallMemory.lineKey(module.id, detail.id, source.id, QualityBucket.bucket(source.name + " " + episode.name))
    }
    // 弹幕 task id 必须含剧/线路/集名/集号/resolved 到位标记：旧 id 只有 episode.id+danmaku，
    // resolved 无自带弹幕时 id 前后不变（"ep|"→"ep|"），task 不重跑、自动匹配永不触发；
    // 切到同 episode.id 的另一部剧也不重跑，旧弹幕串上屏（片A P0）
    private var danmakuTaskID: String {
        let epNum = DanmakuTitle.episodeNumber(in: episode.name)
            ?? ((source.episodes.firstIndex { $0.id == episode.id } ?? 0) + 1)
        return "\(progressKey)|\(detail.title)|ep\(epNum)|live=\(isLiveStream)"
            + "|resolved=\(resolved != nil)|danmaku=\(resolved?.danmaku ?? "")"
    }
    // 自动路由资格：选了「自动」，或没手动切、模块没钉内核且默认 Aether 时预探怪流
    private var autoRouteEligible: Bool {
        kernel == "auto" || (!kernelManuallySet && resolved?.kernel == nil && kernel == "aether")
    }
    // 预探判定怪流（HEVC-in-TS/伪装分片）直达 FS，不再绕重封装；FS 失败自动降重封装
    private var probeRoutedFS: Bool {
        autoRouteEligible && autoFSURL != nil && autoFSURL == currentURL?.absoluteString
            && fsFailedURL != currentURL?.absoluteString
    }
    private var useFS: Bool {
        (kernel == "fsplayer" || probeRoutedFS) && resolved?.audio == nil
    }
    private var useRemux: Bool {
        // 重封装已失败回退的 URL 不再进重封装（压过下面分离音轨强制条件）
        if remuxFailedURL != nil && remuxFailedURL == currentURL?.absoluteString { return false }
        // 分离音轨只能靠重封装合流（Aether/原生都无 split 接口）：除手动 AVPlayer（显性无声提示）
        // 外一律强制重封装，手动选 Aether/自动也不落无声假出口，菜单 pill 显实际路由「重封装」
        // 直播守卫（片A P0）：分离音轨强制/预探自动路由不进重封装（贴边缘冻结）；
        // kernel=="remux" 是用户手动选，保留。直播分离音轨落 Aether/AV 并有无声 notice
        // 分离音轨 FS 也无合流接口：强制重封装压过 FS（手动 AV 除外显性无声）
        // 用户默认封装遇直播不进重封装（手动切的保留）；分离音轨直播同守卫
        return (kernel == "remux" && (kernelManuallySet || !isLiveStream))
            || (!isLiveStream && resolved?.audio != nil && kernel != "avplayer")
    }
    private var probePending: Bool {
        // 直播不挡预探（FLV 直播本就不路由重封装）；分离音轨已强制重封装也不探
        !isLiveStream && resolved?.audio == nil && autoRouteEligible
            && currentURL != nil && probeDoneURL != currentURL?.absoluteString
    }
    private var isLiveStream: Bool {
        // 任一信号命中即直播：模块 type 自报 live，或标题/集名/线路名含「直播」。
        // 旧口径 type 非 live 就不再看标题，模块回 type:"video" 的直播间全被判点播
        // （真机：标题带「· 直播」仍出进度条/选集/跳过，2026-12-18）。
        let type = resolved?.type?.lowercased() ?? ""
        if type == "live" || type.contains("直播") { return true }
        return detail.title.contains("直播") || episode.name.contains("直播")
            || source.name.contains("直播")
    }
    private var aetherStartAt: Double {
        guard !isLiveStream else { return 0 }
        let defaults = UserDefaults.standard
        let saved = (defaults.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true)
            ? Double((defaults.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:])[progressKey] ?? 0) : 0
        // 只按本剧标记跳片头，不用全局默认秒数（用户定版）；续播位置更靠后时以续播为准
        return max(saved, Double(defaults.integer(forKey: "skipIntro." + detail.title)))
    }

    var body: some View { AnyView(playerPageContent) }
    private var playerPageContent: AnyView { AnyView(
        GeometryReader { geo in
        // 顶对齐：旧版 ZStack 默认居中，内嵌小窗被撑到屏幕中段、上下留白
        ZStack(alignment: .top) {
            if inlineEmbedded { Color.black } else { Color.black.ignoresSafeArea() }
            VStack(spacing: 0) {
                // 小窗播放（映匣形态）：全屏只由全屏钮触发，退全屏回小窗
                if !showFullscreen {
                    // 全屏钮用播放器自带的，不再外层叠一个重复钮
                    kernelPlayerContent(inline: true)
                        // 固定 16:9 显式尺寸：aspectRatio fit 会随安全区/控件显隐的
                        // proposed size 变化重算，画面大小跳
                        .frame(width: geo.size.width,
                               height: isLandscape ? geo.size.height : geo.size.width * 9 / 16)
                        .clipped()
                } else {
                    ZStack {
                        Color.black
                        if loading { ProgressView().tint(.white).controlSize(.large) }
                        else if let error {
                            VStack(spacing: 10) {
                                Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                                Text(error).font(.footnote).foregroundStyle(.white.opacity(0.8))
                                    .multilineTextAlignment(.center).padding(.horizontal)
                                Button("重试") { Task { await resolve() } }
                            }
                        }
                    }
                    .frame(width: geo.size.width,
                           height: isLandscape ? geo.size.height : geo.size.width * 9 / 16)
                }
                if !isLandscape {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let variants = resolved?.variants, variants.count > 1 {
                            Text("清晰度").font(.subheadline.bold())
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(Array(variants.enumerated()), id: \.offset) { idx, v in
                                        Button(v.label) { selectVariant(idx) }
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background(currentURL?.absoluteString == v.url
                                                    ? AnyShapeStyle(Theme.accent)
                                                    : AnyShapeStyle(Theme.accentSoft), in: Capsule())
                                        .overlay(Capsule().stroke(currentURL?.absoluteString == v.url ? Color.clear : Theme.chipBorder, lineWidth: 1))
                                        .foregroundStyle(currentURL?.absoluteString == v.url ? .white : .primary)
                                        .buttonStyle(PressableButtonStyle())
                                    }
                                }
                            }
                        }
                        Text("选集").font(.subheadline.bold())
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 10) {
                            ForEach(source.episodes) { ep in
                                Button(ep.name) {
                                    episode = ep
                                    Task { await resolve() }
                                }
                                .font(.subheadline)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(ep.id == episode.id
                                            ? AnyShapeStyle(Theme.accent)
                                             : AnyShapeStyle(Theme.card),
                                            in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                .foregroundStyle(ep.id == episode.id ? .white : .primary)
                            }
                            .buttonStyle(PressableButtonStyle())
                        }
                    }
                    .padding(16)
                }
                .frame(height: inlineEmbedded ? 0 : nil)
                .opacity(inlineEmbedded ? 0 : 1)
                .clipped()
                .background(Theme.bg)
                }
            }
            // 内嵌小窗高度锁 16:9，不再被 GeometryReader 撑满详情页上半截留白；
            // 加载/报错时只留加载页自带叉钮，外层不再叠一个返回钮重复
            .frame(height: inlineEmbedded && !isLandscape ? geo.size.width * 9 / 16 : nil)
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .tabBar)
        .toolbar(.hidden, for: .navigationBar)
        .task {
            HistoryStore.shared.record(id: "\(module.id)|\(detail.id)",
                                       title: "\(detail.title) · \(episode.name)",
                                       poster: (detail.poster?.isEmpty == false ? detail.poster : sourceItem?.poster),
                                       progressKey: "\(module.id)|\(detail.id)|\(source.id)|\(episode.id)|\(episode.name)", moduleId: module.id, itemId: sourceItem?.id ?? detail.id, itemRef: sourceItem?.ref)
            await resolve()
        }
        .onChange(of: externalEpisode) { _, newEp in
            guard newEp.id != episode.id || newEp.name != episode.name else { return }
            episode = newEp
            Task { await resolve() }
        }
        .onChange(of: externalSource) { _, newSource in
            guard newSource.id != source.id else { return }
            source = newSource
            episode = externalEpisode
            Task { await resolve() }
        }
        .onAppear {
            // 卡顿记忆：本线路某内核卡过，下次直达替代内核跳过卡顿档；
            // kernelManuallySet 置位防 resolve 模块钉内核覆盖（手动菜单切回清除记忆）
            if !kernelManuallySet, kernel != "auto", let pref = StallMemory.preferredKernel(line: stallLine) {
                kernel = pref
                kernelManuallySet = true
            }
            // 照映匣：详情/点播都先小窗竖屏播，点全屏钮才全屏，绝不自动跳全屏横屏。
            // 非内嵌页同样算小窗（旧版只认 inlineEmbedded，手动点播页被自动旋转顶成横屏）
            OrientationResolver.inlineMode = !showFullscreen
            if !showFullscreen { OrientationResolver.exitPlayer() }
        }
        .onChange(of: showFullscreen) { shown in
            // 退全屏回小窗竖屏继续播（映匣形态），不退出页面；
            // 全屏层内才允许按全屏方向自动旋转，小窗绝不自动横屏
            OrientationResolver.inlineMode = !shown
            OrientationResolver.setFullscreenCover(shown)
            if !shown { OrientationResolver.exitPlayer() }
        }
        .fullScreenCover(isPresented: $showFullscreen) {
            kernelPlayerContent(inline: false)
        }
        }
    ) }

    // 内核返回钮：全屏层退回小窗，小窗退页面（详情内嵌则退详情），不叠外层返回钮
    private func closePlayerPage() {
        OrientationResolver.exitPlayer()
        if showFullscreen { showFullscreen = false } else { dismissPage() }
    }

    // 内核播放区：内嵌小窗与全屏共用一份，探测/弹幕都在区内，不黑屏全屏等
    // inline=true 详情小窗：全屏钮开全屏层不旋转；全屏层内全屏钮旋转方向
    private func kernelPlayerContent(inline: Bool) -> some View {
            ZStack {
                if inline { Color.black } else { Color.black.ignoresSafeArea() }
                if let url = currentURL {
                    if probePending {
                        PlayerLoadingView(stage: "探测流形态…", timeout: 8,
                                          onCancel: { closePlayerPage() },
                                          extraActionLabel: "跳过探测直接播",
                                          onExtraAction: { probeDoneURL = url.absoluteString })
                    } else if useRemux {
                        RemuxPlayerView(url: url, headers: currentHeaders,
                                        audioURL: resolved?.audio.flatMap { URL(string: $0.url) },
                                        audioHeaders: resolved?.audio?.headers ?? [:],
                                        title: "\(detail.title) · \(episode.name)",
                                        danmakuInfoText: danmakuInfoText,
                                        onOpenDanmakuPanel: { showDanmakuPanel = true },
                                        onTime: { aetherTime = $0 },
                                        onPlayingChange: { danmakuPlaying = $0 },
                                        autoRouted: fsFailedURL == url.absoluteString, isLive: isLiveStream,
                                        fallbackLabel: resolved?.audio != nil
                                            ? "无声播放（分离音轨未合流）" : "切 Aether 播放",
                                        failedKernels: failedKernelList,
                                        onClose: { closePlayerPage() },
                                        onKernelChange: { k in
                                            kernelManuallySet = true
                                            StallMemory.clear(line: stallLine, ifBadKernel: k)
                                            if k == "remux" { remuxFailedURL = nil }
                                            kernel = k
                                        },
                                        onFallback: {
                                            // 记失败状态位压过分离音轨强制重封装；分离音轨降 AV 无声
                                            // （显性 notice），其余降 Aether。不记位会停 spinner 假出口
                                            remuxFailedURL = url.absoluteString
                                            StallMemory.record(line: stallLine, badKernel: "remux")
                                            kernelManuallySet = true
                                            // 自动链 Aether→FS→重封装→AV：FS 已失败过不再回 Aether 互踢
                                            kernel = (resolved?.audio != nil || fsFailedURL == url.absoluteString)
                                                ? "avplayer" : "aether"
                                        },
                                        progressKey: progressKey,
                                        episodeNames: source.episodes.map { $0.name },
                                        currentEpisode: source.episodes.firstIndex { $0.id == episode.id } ?? 0,
                                        onSelectEpisode: { idx in
                                            guard source.episodes.indices.contains(idx) else { return }
                                            episode = source.episodes[idx]
                                            Task { await resolve() }
                                        },
                                        variantLabels: (resolved?.variants ?? []).map { $0.label },
                                        currentVariant: currentVariant,
                                        onSelectVariant: { idx in selectVariant(idx) },
                                        onNext: nextEpisodeAction, onPrev: prevEpisodeAction,
                                        onFullscreenTap: inline ? { showFullscreen = true } : nil, inline: inline)
                            .ignoresSafeArea(edges: inline ? [] : .all)
                            .id("remux" + url.absoluteString + episode.id)
                    } else if useFS {
                        makeFSPlayerTrialView(
                            url: url, headers: currentHeaders,
                            onClose: { closePlayerPage() },
                            onFullscreen: { if inline { showFullscreen = true } else { OrientationResolver.toggleFullscreen() } },
                            title: "\(detail.title) · \(episode.name)",
                            episodeNames: source.episodes.map { $0.name },
                            currentEpisode: source.episodes.firstIndex { $0.id == episode.id } ?? 0,
                            onSelectEpisode: { idx in
                                guard source.episodes.indices.contains(idx) else { return }
                                episode = source.episodes[idx]
                                Task { await resolve() }
                            },
                            variantLabels: (resolved?.variants ?? []).map { $0.label },
                            currentVariant: currentVariant,
                            onSelectVariant: { idx in selectVariant(idx) },
                            onNext: nextEpisodeAction, onPrev: prevEpisodeAction,
                            isLive: isLiveStream, currentKernel: kernel == "auto" ? "auto" : "fsplayer",
                            danmakuOn: danmaku.isOn, danmakuCount: danmaku.items.count,
                            onToggleDanmaku: { danmaku.isOn = $0 },
                            onOpenDanmakuPanel: { showDanmakuPanel = true },
                            externalSubtitles: (resolved?.subtitles ?? []).compactMap { sub in
                                URL(string: sub.url).map { FSExternalSubtitle(url: $0, label: sub.label, headers: sub.headers) }
                            },
                            onKernel: { k in
                                kernelManuallySet = true
                                StallMemory.clear(line: stallLine, ifBadKernel: k)
                                if k == "remux" { remuxFailedURL = nil }
                                if k == "fsplayer" { fsFailedURL = nil }
                                kernel = k
                            },
                            onTime: { [key = progressKey, live = isLiveStream] t in
                                if abs(t - aetherTime) >= 1 {
                                    aetherTime = t
                                    if !live && t > 5 && (UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true) {
                                        var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
                                        if ProgressGate.shouldWrite(key: key, t: Int(t)) { dict[key] = Int(t) }
                                        UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
                                    }
                                }
                            },
                            onPlayingChange: { danmakuPlaying = $0 },
                            onVideoSize: { size in
                                OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLiveStream)
                            },
                            startAt: aetherStartAt,
                            onMarkIntro: { [show = detail.title] t in
                                UserDefaults.standard.set(Int(t), forKey: "skipIntro." + show)
                            },
                            onMarkOutro: { [show = detail.title] remain in
                                UserDefaults.standard.set(Int(remain), forKey: "skipOutro." + show)
                            },
                            onResetSkip: { [show = detail.title] in
                                UserDefaults.standard.removeObject(forKey: "skipIntro." + show)
                                UserDefaults.standard.removeObject(forKey: "skipOutro." + show)
                            },
                            skipOutro: isLiveStream ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + detail.title)),
                            failedKernels: failedKernelList,
                            onFailure: fsFailedURL == url.absoluteString ? nil : { _ in
                                // FS 失败自动降重封装（分离音轨已强制重封装不会进 FS）；
                                // 重封装也失败过则降 Aether，链有界不互踢
                                fsFailedURL = url.absoluteString
                                StallMemory.record(line: stallLine, badKernel: "fsplayer")
                                kernelManuallySet = true
                                kernel = remuxFailedURL == url.absoluteString ? "aether" : "remux"
                            }, inline: inline)
                            .ignoresSafeArea(edges: inline ? [] : .all)
                            .id("fsplayer" + url.absoluteString + episode.id)
                            .onAppear { NativePiPSession.shared.takeover(except: nil) }
                            .playerOrientation(isLive: isLiveStream)
                    } else if (kernel == "aether" || kernel == "auto") && resolved?.audio == nil {
                        makeAetherTrialView(url: url, headers: currentHeaders,
                                            onClose: { closePlayerPage() },
                                            onFullscreen: { if inline { showFullscreen = true } else { OrientationResolver.toggleFullscreen() } },
                                            title: "\(detail.title) · \(episode.name)",
                                            episodeNames: source.episodes.map { $0.name },
                                            currentEpisode: source.episodes.firstIndex { $0.id == episode.id } ?? 0,
                                            onSelectEpisode: { idx in
                                                guard source.episodes.indices.contains(idx) else { return }
                                                episode = source.episodes[idx]
                                                Task { await resolve() }
                                            },
                                            variantLabels: (resolved?.variants ?? []).map { $0.label },
                                            currentVariant: currentVariant,
                                            onSelectVariant: { idx in selectVariant(idx) },
                                            onNext: nextEpisodeAction, onPrev: prevEpisodeAction,
                                            isLive: isLiveStream,
                                            currentKernel: kernel,
                                            danmakuOn: danmaku.isOn,
                                            danmakuCount: danmaku.items.count,
                                            onToggleDanmaku: { danmaku.isOn = $0 },
                                            onOpenDanmakuPanel: { showDanmakuPanel = true },
                                            externalSubtitles: (resolved?.subtitles ?? []).compactMap { sub in
                                                URL(string: sub.url).map { AetherExternalSubtitle(url: $0, label: sub.label, headers: sub.headers) }
                                            },
                                            onKernel: { k in
                                                kernelManuallySet = true
                                                // 手动切离 Aether 记坏内核下次跳过；切回清记忆可选回
                                                if k == "remux" || k == "fsplayer" {
                                                    StallMemory.record(line: stallLine, badKernel: "aether")
                                                    if k == "remux" { remuxFailedURL = nil }
                                                    if k == "fsplayer" { fsFailedURL = nil }
                                                } else {
                                                    StallMemory.clear(line: stallLine, ifBadKernel: k)
                                                }
                                                kernel = k
                                            },
                                            onAutoFailure: {
                                                // Aether 黑屏/失败自动切 FS；FS 已失败过的 URL 改降重封装防环
                                                StallMemory.record(line: stallLine, badKernel: "aether")
                                                kernelManuallySet = true
                                                kernel = fsFailedURL == url.absoluteString ? "remux" : "fsplayer"
                                            },
                                            onTime: { [key = progressKey, live = isLiveStream] t in
                                                if abs(t - aetherTime) >= 1 {
                                                    aetherTime = t
                                                    // 直播不记进度；点播按设置节流落盘（key 按值捕获，切集不串写）
                                                    if !live && t > 5 && (UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true) {
                                                        var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
                                                        if ProgressGate.shouldWrite(key: key, t: Int(t)) { dict[key] = Int(t) }
                                                        UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
                                                    }
                                                }
                                            },
                                            onPlayingChange: { danmakuPlaying = $0 },
                                            onVideoSize: { size in
                                                OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLiveStream)
                                            },
                                            startAt: aetherStartAt,
                                            onMarkIntro: { [show = detail.title] t in
                                                UserDefaults.standard.set(Int(t), forKey: "skipIntro." + show)
                                            },
                                            onMarkOutro: { [show = detail.title] remain in
                                                UserDefaults.standard.set(Int(remain), forKey: "skipOutro." + show)
                                            },
                                            onResetSkip: { [show = detail.title] in
                                                UserDefaults.standard.removeObject(forKey: "skipIntro." + show)
                                                UserDefaults.standard.removeObject(forKey: "skipOutro." + show)
                                            },
                                            skipOutro: isLiveStream ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + detail.title)),
                                            failedKernels: failedKernelList, inline: inline)
                            .ignoresSafeArea(edges: inline ? [] : .all)
                            .id("aether" + url.absoluteString + kernel + episode.id)
                            // Aether 页接管：停旧 Native 小窗，防跨内核双播
                            .onAppear { NativePiPSession.shared.takeover(except: nil) }
                            .playerOrientation(isLive: isLiveStream)
                    } else {
                    MerlinPlayerView(url: url, headers: currentHeaders,
                                      title: "\(detail.title) · \(episode.name)",
                                      danmakuInfoText: danmakuInfoText,
                                      onOpenDanmakuPanel: { showDanmakuPanel = true },
                                      onTime: { aetherTime = $0 },
                                        onPlayingChange: { danmakuPlaying = $0 },
                                      kernel: Binding(get: { kernel }, set: {
                                          kernelManuallySet = true
                                          StallMemory.clear(line: stallLine, ifBadKernel: $0)
                                          if $0 == "remux" { remuxFailedURL = nil }
                                          kernel = $0
                                      }),
                                      progressKey: progressKey,
                                      onPlaybackFailure: {
                                          // AV 直连失败自动降档一次：分离音轨降重封装合流，其余降 Aether
                                          guard nativeFallbackURL != url.absoluteString else { return }
                                          nativeFallbackURL = url.absoluteString
                                          StallMemory.record(line: stallLine, badKernel: "avplayer")
                                          kernelManuallySet = true
                                          // 直播自动降档不进重封装（手动错误页出口保留）
                                          kernel = (!isLiveStream && resolved?.audio != nil) ? "remux" : "aether"
                                      },
                                      episodeNames: source.episodes.map { $0.name },
                                      currentEpisode: source.episodes.firstIndex { $0.id == episode.id } ?? 0,
                                      onSelectEpisode: { idx in
                                          guard source.episodes.indices.contains(idx) else { return }
                                          episode = source.episodes[idx]
                                          Task { await resolve() }
                                      },
                                      variantLabels: (resolved?.variants ?? []).map { $0.label },
                                      currentVariant: currentVariant,
                                      onSelectVariant: { idx in selectVariant(idx) },
                                      onNext: nextEpisodeAction, onPrev: prevEpisodeAction, isLive: isLiveStream,
                                      notice: (resolved?.audio != nil && (kernel == "avplayer" || isLiveStream
                                          || remuxFailedURL == currentURL?.absoluteString))
                                          ? "分离音轨未合流（无声）· 切重封装可合流" : nil,
                                      // 错误页手动出口与自动降档同路：分离音轨切重封装合流
                                      // （切 Aether 会被强制路由顶回重封装，是假出口），其余切 Aether；
                                      // 手动点击不走 nativeFallbackURL 一次守卫，自动降过也能再选
                                      fallbackLabel: resolved?.audio != nil
                                          ? "切重封装合流播放" : "切 Aether 播放",
                                      failedKernels: failedKernelList,
                                      onErrorFallback: {
                                          kernelManuallySet = true
                                          StallMemory.clear(line: stallLine, ifBadKernel: resolved?.audio != nil ? "remux" : "aether")
                                          if resolved?.audio != nil {
                                              remuxFailedURL = nil
                                              kernel = "remux"
                                          } else {
                                              kernel = "aether"
                                          }
                                      },
                                      onFullscreenTap: inline ? { showFullscreen = true } : nil, inline: inline)
                        .ignoresSafeArea(edges: inline ? [] : .all)
                        .id("fs" + url.absoluteString + kernel + episode.id)
                    }
                } else if let error {
                    VStack(spacing: 16) {
                        Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                        Text(error).font(.footnote).foregroundStyle(.white.opacity(0.85))
                            .multilineTextAlignment(.center).padding(.horizontal, 32)
                        HStack(spacing: 14) {
                            Button("重试") { Task { await resolve() } }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20).padding(.vertical, 10)
                                .background(.ultraThinMaterial, in: Capsule())
                            Button("取消") { closePlayerPage() }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20).padding(.vertical, 10)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                    }
                } else {
                    // 解析不等转场：进全屏立即显阶段，>10 秒出诊断+重试（BUG-22）
                    PlayerLoadingView(stage: "解析地址…", timeout: 10,
                                      onCancel: { closePlayerPage() },
                                      onRetry: { Task { await resolve() } })
                }
                // 外挂字幕 overlay：原生/重封装无外挂接口，宿主按时钟渲染，切内核不丢
                if (useRemux || kernel == "avplayer"),
                   let cue = subtitleCues.first(where: { aetherTime >= $0.start && aetherTime <= $0.end }) {
                    VStack {
                        Spacer()
                        Text(cue.text)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                            .padding(.horizontal, 24).padding(.bottom, 72)
                    }
                    .allowsHitTesting(false)
                }
                // 弹幕宿主层：三内核共用一份渲染+面板，切内核不丢不重下
                if currentURL != nil {
                    DanmakuOverlay(controller: danmaku, currentTime: aetherTime, isPlaying: danmakuPlaying)
                        .ignoresSafeArea(edges: inline ? [] : .all)
                }
                if showDanmakuPanel {
                    DanmakuPanel(controller: danmaku) { showDanmakuPanel = false }
                }
            }
            .animation(Theme.Motion.drawer, value: showDanmakuPanel)
            .statusBarHidden(true)
            .task(id: resolved?.subtitles?.first?.url ?? "") {
                guard let sub = resolved?.subtitles?.first,
                      let subURL = URL(string: sub.url), subURL.host != nil
                else { subtitleCues = []; return }
                guard subtitleCueKey != sub.url else { return }
                subtitleCueKey = sub.url
                var req = URLRequest(url: subURL)
                req.timeoutInterval = 10
                (sub.headers ?? [:]).forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
                guard let (data, _) = try? await URLSession.shared.data(for: req),
                      data.count <= 4 * 1024 * 1024,
                      let text = String(data: data, encoding: .utf8)
                          ?? String(data: data, encoding: .isoLatin1) else { return }
                guard subtitleCueKey == sub.url else { return }
                subtitleCues = DirectPlayerPage.parseSubtitleCues(text)
            }
            .task(id: danmakuTaskID) {
                // resolved 到位才 prepare：自带源与自动匹配一次定案，不先搜后被自带覆盖。
                // 集号优先集名解析，解析不到用集序（废弃标题末数字组猜集）
                guard resolved != nil else { return }
                let epNum = DanmakuTitle.episodeNumber(in: episode.name)
                    ?? ((source.episodes.firstIndex { $0.id == episode.id } ?? 0) + 1)
                danmaku.prepare(title: detail.title, episodeIndex: epNum - 1,
                                isLive: isLiveStream, providedURL: resolved?.danmaku,
                                identity: progressKey)
            }
            .task(id: (currentURL?.absoluteString ?? "") + (autoRouteEligible ? "|probe" : "")) {
                guard !isLiveStream, resolved?.audio == nil, autoRouteEligible, let url = currentURL else { return }
                let r = await StreamProbe.probe(url: url, headers: currentHeaders, isLive: isLiveStream)
                // 期间切集/切档或用户已点「跳过探测直接播」：结果作废，不中途换内核
                guard currentURL == url, probeDoneURL != url.absoluteString else { return }
                if let size = r.videoSize {
                    OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLiveStream)
                }
                if r.useRemux { autoFSURL = url.absoluteString }
                probeDoneURL = url.absoluteString
            }
    }

    private var prevEpisodeAction: (() -> Void)? {
        guard let idx = source.episodes.firstIndex(where: { $0.id == episode.id }),
              idx > 0 else { return nil }
        return {
            episode = source.episodes[idx - 1]
            Task { await resolve() }
        }
    }

    private var nextEpisodeAction: (() -> Void)? {
        guard UserDefaults.standard.object(forKey: "settings.autoNextEpisode") as? Bool ?? true,
              let idx = source.episodes.firstIndex(where: { $0.id == episode.id }),
              idx + 1 < source.episodes.count else { return nil }
        return {
            episode = source.episodes[idx + 1]
            Task { await resolve() }
        }
    }

    // http/https 绝对地址，或宿主 $file 发放的本地文件（HamoFileCache 目录内，
    // 协议 format:"file"）。相对串/垃圾串/任意 file:// 一律拒，进播放器就是黑屏困死。
    /// 播放地址防盗链后缀 <url>@Referer=..&User-Agent=.. 剥离：
    /// 旧版播放路不剥，后缀进 URL 当 path 一部分必 404。
    static func splitPlaySuffix(_ s: String) -> (url: String, headers: [String: String]) {
        let markers = ["@Referer=", "@User-Agent=", "@Cookie=", "@Origin="]
        var cut: String.Index? = nil
        for m in markers {
            if let r = s.range(of: m, options: .caseInsensitive),
               cut == nil || r.lowerBound < cut! {
                cut = r.lowerBound
            }
        }
        guard let cut else { return (s, [:]) }
        let base = String(s[..<cut])
        let suffix = String(s[s.index(after: cut)...])
        var headers: [String: String] = [:]
        for pair in suffix.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = String(kv[0])
            let value = String(kv[1]).removingPercentEncoding ?? String(kv[1])
            headers[key] = value
        }
        return (base, headers)
    }

    static func playURL(_ s: String) -> URL? {
        let s = splitPlaySuffix(s).url
        guard let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = u.scheme?.lowercased() else { return nil }
        if scheme == "http" || scheme == "https" {
            return u.host != nil ? u : nil
        }
        if scheme == "file" {
            let cacheRoot = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("HamoFileCache").standardizedFileURL.path
            let path = u.standardizedFileURL.path
            if path.hasPrefix(cacheRoot + "/"),
               FileManager.default.fileExists(atPath: path) {
                return u
            }
        }
        return nil
    }

    // AdSkip + format 生效：HLS（后缀 .m3u8 或 format:"hls"）经本地代理清洗广告段；
    // AdSkip 关但 format:"hls" 无后缀时只重写给 .m3u8 形态，内核明确按 HLS 打开。
    // 本地文件/直播不清洗；代理失败回原地址不挡播放。
    private func applyAdSkip(url: URL, headers: [String: String],
                             format: String?) async -> URL {
        guard url.scheme == "http" || url.scheme == "https" else { return url }
        let fmt = format?.lowercased() ?? ""
        let isHLS = url.pathExtension.lowercased() == "m3u8" || fmt == "hls"
        guard isHLS else { return url }
        if isLiveStream {
            // 直播不清洗，但 format:"hls" 无后缀仍给 .m3u8 形态（raw 只绝对化不删段）
            if url.pathExtension.lowercased() == "m3u8" { return url }
            return await AdSkipProxy.shared.playlistURL(for: url, headers: headers, clean: false) ?? url
        }
        let clean = AdSkip.enabled
        if !clean && url.pathExtension.lowercased() == "m3u8" { return url }
        return await AdSkipProxy.shared.playlistURL(for: url, headers: headers, clean: clean) ?? url
    }
    // 切清晰度统一入口：面板/chips 都走 AdSkip 清洗（旧版面板裸赋值广告回来），
    // 代次+档位双守卫防连点/切集串档
    private func selectVariant(_ idx: Int) {
        guard let v = resolved?.variants, v.indices.contains(idx),
              let u = Self.playURL(v[idx].url) else { return }
        currentVariant = idx
        currentHeaders = (v[idx].headers ?? resolved?.headers ?? [:])
            .merging(Self.splitPlaySuffix(v[idx].url).headers) { _, new in new }
        let hdrs = currentHeaders
        let fmt = resolved?.format
        let gen = resolveGen
        Task {
            let cleaned = await applyAdSkip(url: u, headers: hdrs, format: fmt)
            guard gen == resolveGen, currentVariant == idx else { return }
            currentURL = cleaned
        }
    }
    private func resolve() async {
        resolveGen += 1; let gen = resolveGen
        loading = true; error = nil; currentURL = nil; resolved = nil; aetherTime = 0
        do {
            var params: [String: Any] = [
                "itemId": detail.id, "sourceId": source.id, "episodeId": episode.id,
                "mediaTitle": detail.title, "episodeName": episode.name, "extra": [:]]
            params["ref"] = episode.ref?.foundation ?? [:]
            let r: ResolveResult = try await JSModuleHost(module: module).call("resolve", params: params)
            guard gen == resolveGen else { return }
            resolved = r
            // 模块自报 kernel 生效：旧模块钉的 ffmpeg 软解档映射 auto（Aether 本就是
            // FFmpeg 拆流+硬解，先 Aether、预探只拦 HEVC-in-TS/伪装分片、失败降重封装），
            // 不再映射重封装——真机好多 Aether 能播的被顶进重封装又卡（2026-12-19）。
            // 模块明钉 remux/avplayer/aether/auto 照单。
            if !kernelManuallySet, kernel != "auto", let k = r.kernel?.lowercased().trimmingCharacters(in: .whitespaces) {
                if isLiveStream && (k == "ffmpeg" || k == "remux") {
                    // 直播模块钉的旧软解档不映射重封装：FLV 直播走重封装本地 EVENT
                    // 清单只有几秒产出、贴直播边缘播一下就停且控制无反应；Aether 直开
                    // 低延迟。用户仍可在内核菜单手动切重封装。
                    kernel = "aether"
                } else if k == "avplayer" || k == "system" || k == "native" { kernel = "avplayer" }
                else if k == "mpv" { kernel = "fsplayer" }
                else if k == "aether" || k == "remux" || k == "auto" || k == "fsplayer" { kernel = k }
                else if k == "ffmpeg" {
                    // 看剧AI海外线（wikjdd.cn）模块钉 ffmpeg：Aether 黑屏有声、重封装卡，
                    // FSPlayer 真机已验可播（2026-12-19），直达 FS 不再预探/降档绕圈。
                    // 其余模块钉 ffmpeg 维持 auto（先 Aether、怪流预探、失败降重封装）。
                    kernel = (r.url.lowercased().contains("wikjdd.cn") || source.name.contains("海外"))
                        ? "fsplayer" : "auto"
                }
            }
            // 画质优先：默认选最高档 variant（旧版固定第 0 档，点 4K 线路播 1080）
            if let variants = r.variants, variants.count > 1 {
                func score(_ label: String) -> Int {
                    let s = label.lowercased()
                    if s.contains("原画") { return 4320 }
                    if s.contains("4k") || s.contains("2160") || s.contains("uhd") { return 2160 }
                    if s.contains("2k") || s.contains("1440") { return 1440 }
                    // 蓝光/原盘多为 1080，不再排到 4K 之上（与 QualityBucket 同口径）
                    if s.contains("1080") || s.contains("蓝光") || s.contains("原盘") { return 1080 }
                    if s.contains("超高清") || s.contains("超清") { return 1080 }
                    if s.contains("720") || s.contains("高清") { return 720 }
                    if s.contains("480") { return 480 }
                    return 0
                }
                // 同画质格式优先：杜比>HDR>SDR>无标记（分差远小于画质档差，不跨档）
                func totalScore(_ label: String) -> Int {
                    score(label) * 10 + (3 - QualityBucket.formatRank(label))
                }
                currentVariant = variants.indices.max { totalScore(variants[$0].label) < totalScore(variants[$1].label) } ?? 0
            } else {
                currentVariant = 0
            }
            // 不预下载：整文件下载与播放抢带宽且播放器不用该缓存（PreloadCache 已下线）
            // parse:1 与 type:"web" 同路嗅探；url 已是直链后缀的标错模块跳过嗅探直播
            let directExt = ["m3u8", "mp4", "flv", "mpd"].contains(
                URL(string: r.url)?.pathExtension.lowercased() ?? "")
            if r.type == "web" || (r.needsParse && !directExt) {
                // 嗅探是第二个 await：期间切集/重试会 bump resolveGen，旧嗅探结果不得覆盖新一轮状态
                let found: String?
                if let pageURL = URL(string: r.url) {
                    found = await WebSniffer().sniff(url: pageURL, headers: r.headers ?? [:])
                } else { found = nil }
                guard gen == resolveGen else { return }
                if let found, let url = Self.playURL(found) {
                    currentHeaders = (r.headers ?? [:])
                        .merging(Self.splitPlaySuffix(found).headers) { _, new in new }
                    let cleaned = await applyAdSkip(url: url, headers: currentHeaders,
                                                    format: r.format)
                    guard gen == resolveGen else { return }
                    currentURL = cleaned
                } else {
                    error = "网页嗅探未找到播放地址"
                }
            } else if let variants = r.variants, variants.indices.contains(currentVariant),
                      let url = Self.playURL(variants[currentVariant].url) {
                currentHeaders = (variants[currentVariant].headers ?? r.headers ?? [:])
                    .merging(Self.splitPlaySuffix(variants[currentVariant].url).headers) { _, new in new }
                let cleaned = await applyAdSkip(url: url, headers: currentHeaders,
                                                format: r.format)
                guard gen == resolveGen else { return }
                currentURL = cleaned
            } else if let url = Self.playURL(r.url) {
                currentHeaders = (r.headers ?? [:])
                    .merging(Self.splitPlaySuffix(r.url).headers) { _, new in new }
                let cleaned = await applyAdSkip(url: url, headers: currentHeaders,
                                                format: r.format)
                guard gen == resolveGen else { return }
                currentURL = cleaned
            } else {
                error = "播放地址无效"
            }
        } catch { if gen == resolveGen { self.error = error.localizedDescription } }
        if gen == resolveGen { loading = false }
    }
}


struct DocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    @Environment(\.dismiss) var dismiss
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: DocumentPicker
        init(_ parent: DocumentPicker) { self.parent = parent }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { parent.onPick(url) }
            parent.dismiss()
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.dismiss()
        }
    }
}
