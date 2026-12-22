import SwiftUI
import AetherKit
import FSKit
import WebKit
import MediaPlayer
import UniformTypeIdentifiers

// 详情页右滑返回兜底：系统边缘手势会被 ScrollView 吃掉时，左边缘右滑手动 dismiss
struct EdgeSwipeBack: ViewModifier {
    // 全屏时禁用：左缘右滑只许退全屏/seek，不许直接退详情（0.3.113）
    var enabled = true
    @Environment(\.dismiss) private var dismiss
    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    if enabled, value.startLocation.x < 28,
                       value.translation.width > 80,
                       abs(value.translation.height) < 60 {
                        dismiss()
                    }
                }
        )
    }
}
extension View {
    func edgeSwipeBack(enabled: Bool = true) -> some View {
        modifier(EdgeSwipeBack(enabled: enabled))
    }
}

// MARK: - 设置键
enum SettingsKey {
    static let tmdbKey = "settings.tmdbKey"
    static let danmakuBase = "settings.danmakuBase"
    static let defaultRate = "settings.defaultRate"
    static let aspectFill = "settings.aspectFill"
    static let rememberProgress = "settings.rememberProgress"
    static let autoRotate = "settings.autoRotate"
    static let bufferSeconds = "settings.bufferSeconds"
    static let defaultKernel = "settings.defaultKernel"
    static let autoPiP = "settings.autoPiP"
    static let fullscreenDirection = "settings.fullscreenDirection" // auto/landscape/portrait
    static let longPressRate = "settings.longPressRate"
    static let doubleTapAction = "settings.doubleTapAction" // 旧单键，已被分区键取代
    static let doubleTapLeft = "settings.doubleTapLeft"
    static let doubleTapCenter = "settings.doubleTapCenter"
    static let doubleTapRight = "settings.doubleTapRight"
    static let brightnessVolumeGesture = "settings.brightnessVolumeGesture"
    static let watchlist = "watchlist.v1"
    static let progress = "progress.v1"
    static let keepControlsVisible = "settings.keepControlsVisible"
}

// 自动播放语义（2026-12-21 用户定版）：默认开、都自动播不分单集剧集；
// 进详情自动播续播集、无历史第1集，推翻剧集等选集。
// 存量用户显式关过保持关（object判无值才用新默认）。
enum AutoPlayPref {
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "settings.autoPlayOnDetail") as? Bool ?? true
    }
}

// MARK: - 匹配/搜索调度（映匣式全源并发思路，只借思路）
// 旧版每4个一批、批批等最慢者：222模块=56轮屏障，真机1分钟才40个。
// 现滑动窗口：任一完成立即补下一个；总并发20、py并发6（子解释器上限8+GIL，
// 全齐发曾闪退）；快源优先（历史耗时EMA，未知居中，慢/超时沉底）；
// 单源超时由调用方给8秒；结果增量回调；任务取消即停补位。
enum MatchLatency {
    private static let key = "matchLatency.v1"
    // 滑窗 20 并发完成回调在各任务里记账，读-改-写无锁会互相覆盖丢账；
    // load/record/prioritized 共用一把锁串行化
    private static let lock = NSLock()
    static func load() -> [String: Double] {
        lock.lock(); defer { lock.unlock() }
        return (UserDefaults.standard.dictionary(forKey: key) as? [String: Double]) ?? [:]
    }
    static func record(id: String, seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        var all = (UserDefaults.standard.dictionary(forKey: key) as? [String: Double]) ?? [:]
        let old = all[id]
        all[id] = old.map { $0 * 0.6 + seconds * 0.4 } ?? seconds
        if all.count > 600 { // 防无限涨：只留最快的600
            all = Dictionary(uniqueKeysWithValues:
                all.sorted { $0.value < $1.value }.prefix(600).map { ($0.key, $0.value) })
        }
        UserDefaults.standard.set(all, forKey: key)
    }
    // py 冷启动：首次搜索含子解释器+模块加载，给 12 秒（热源/JS 仍 8 秒）；
    // 冷启动成败耗时都不记账，免一次冷启把健康源沉底。热后恢复原记账。
    static func searchTimeout(_ module: JSModule) -> Double {
        module.kind == "python" && !PythonModuleHost.isWarmed(moduleId: module.id)
            ? 12 : 8
    }
    static func recordSearch(_ module: JSModule, seconds: Double, wasCold: Bool,
                             cancelled: Bool = false) {
        // 取消（退页/新搜索顶掉旧搜索）不记沉底：不是源慢，是用户走了
        if wasCold || cancelled { return }
        record(id: module.id, seconds: seconds)
    }
    static func isCold(_ module: JSModule) -> Bool {
        module.kind == "python" && !PythonModuleHost.isWarmed(moduleId: module.id)
    }
    static func prioritized(_ modules: [JSModule]) -> [JSModule] {
        let lat = load()
        return modules.sorted {
            let a = (lat[$0.id] ?? 3.0) + ($0.kind == "python" ? 0.5 : 0)
            let b = (lat[$1.id] ?? 3.0) + ($1.kind == "python" ? 0.5 : 0)
            return a < b
        }
    }
}

@MainActor
func slidingWindowSearch<T: Sendable>(
    modules: [JSModule], totalCap: Int = 20, pyCap: Int = 6,
    work: @escaping @Sendable (JSModule) async -> T,
    onResult: @escaping @MainActor (JSModule, T) -> Void
) async {
    if Task.isCancelled { return }
    var queue = MatchLatency.prioritized(modules)
    var running = 0
    var runningPy = 0
    await withTaskGroup(of: (JSModule, T).self) { group in
        func fill() {
            while running < totalCap, !queue.isEmpty, !Task.isCancelled {
                // py名额满时跳过py先跑JS，慢py不堵快JS
                guard let idx = queue.firstIndex(where: {
                    $0.kind != "python" || runningPy < pyCap
                }) else { return }
                let module = queue.remove(at: idx)
                running += 1
                if module.kind == "python" { runningPy += 1 }
                group.addTask { (module, await work(module)) }
            }
        }
        fill()
        for await (module, result) in group {
            running -= 1
            if module.kind == "python" { runningPy -= 1 }
            if Task.isCancelled { group.cancelAll(); return }
            onResult(module, result)
            fill()
        }
    }
}

// MARK: - 根标签栏
struct RootView: View {
    @State private var selectedTab = 0
    @State private var toast: String?
    @State private var toastToken = UUID()
    @State private var toastWork: DispatchWorkItem?
    var body: some View {
        TabView(selection: $selectedTab) {
            TMDBHomeView()
                .tabItem { Label("首页", systemImage: "house.fill") }.tag(0)
            LibraryView()
                .tabItem { Label("点播源", systemImage: "externaldrive.fill") }.tag(1)
            MediaLibraryView()
                .tabItem { Label("媒体库", systemImage: "square.grid.2x2.fill") }.tag(2)
            GlobalSearchView(embedded: true)
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }.tag(3)
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape.fill") }.tag(4)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("MerlinSwitchTab"))) { note in
            if let tab = note.object as? Int { selectedTab = tab }
        }
        .tint(Theme.accent)
        .overlay(alignment: .top) {
            if let toast {
                Text(toast).font(.subheadline.bold())
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.black.opacity(0.8), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(.top, 60)
                    // toast 只展示不吃触摸：顶部居中正压发现页胶囊行，
                    // 不关 hitTesting 时 toast 在场那几秒胶囊点不动
                    .allowsHitTesting(false)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(Theme.Motion.base, value: toast)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MerlinToast"))) { note in
            // token + 取消旧 timer 双保险：连续 toast 旧计时器不误清新 toast
            let token = UUID(); toastToken = token
            toastWork?.cancel()
            withAnimation(Theme.Motion.base) { toast = note.object as? String }
            let work = DispatchWorkItem {
                if toastToken == token { withAnimation(Theme.Motion.base) { toast = nil } }
            }
            toastWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
        }
    }
}

// MARK: - TMDB 首页
struct TMDBItem: Codable, Identifiable, Hashable {
    var id: Int
    var title: String?
    var name: String?
    var poster_path: String?
    var backdrop_path: String?
    var overview: String?
    var vote_average: Double?
    var vote_count: Int?
    var popularity: Double?
    var release_date: String?
    var first_air_date: String?
    var media_type: String?
    var isTV: Bool { media_type == "tv" || (media_type == nil && name != nil && title == nil) }
    var displayTitle: String { title ?? name ?? "" }
    var year: String {
        // 空串日期不算有值（旧版 release_date="" 时 ?? 不跳过、年份恒空）；
        // 只认 4 位数字年，脏日期不显半截
        for d in [release_date, first_air_date] {
            let y = String((d ?? "").prefix(4))
            if y.count == 4, y.allSatisfy(\.isNumber) { return y }
        }
        return ""
    }
    var posterURL: String? { poster_path.map { "https://image.tmdb.org/t/p/w500" + $0 } }
}
struct TMDBResponse: Codable { var results: [TMDBItem]; var total_pages: Int? }

// 继续观看：TMDB 首页与无 Key 源首页共用，无 Key 不丢续播
struct ContinueWatchingView: View {
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @ObservedObject private var historyStore = HistoryStore.shared
    @AppStorage("catBase") private var catBase = ""
    // 胜出条来源已删/停用回落同组可播条；路由与历史记录共用 HistoryRouter
    private func playable(_ e: HistoryEntry) -> Bool {
        HistoryRouter.playable(e, modules: store.modules,
                               isEnabled: { store.isModuleEnabled($0) },
                               embyServers: embyStore.servers, catBase: catBase)
    }
    var body: some View {
        if !historyStore.entries.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("继续观看").font(.title3.bold())
                    Spacer()
                    NavigationLink { HistoryView() } label: {
                        Text("历史").font(.subheadline)
                    }
                }.padding(.horizontal, 16)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(historyStore.mergedEntries(playable: playable).prefix(12)) { e in
                            NavigationLink {
                                HistoryRouter.destination(e, modules: store.modules,
                                                          isEnabled: { store.isModuleEnabled($0) },
                                                          embyServers: embyStore.servers, catBase: catBase)
                            } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Color.clear.aspectRatio(0.72, contentMode: .fit)
                                    .frame(width: 118)
                                    .overlay { PosterImage(urlString: e.poster,
                                           module: e.moduleId.flatMap { mid in store.modules.first { $0.id == mid } },
                                           baseURL: (e.moduleId?.hasPrefix("cat|") == true) ? catBase : nil) }
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                Text(e.title).font(.footnote.weight(.medium))
                                    .lineLimit(2).frame(width: 118, alignment: .leading)
                                if let s = historyStore.progressSeconds(e), s > 0 {
                                    if let frac = historyStore.progressFraction(e) {
                                        GeometryReader { geo in
                                            ZStack(alignment: .leading) {
                                                Capsule().fill(Theme.separator)
                                                Capsule().fill(Theme.accent)
                                                    .frame(width: geo.size.width * frac)
                                            }
                                        }.frame(width: 118, height: 3)
                                    }
                                    Text("看到 \(s / 60):\(String(format: "%02d", s % 60))")
                                        .font(.caption2).foregroundStyle(Theme.accent)
                                }
                            }
                            .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) { historyStore.removeMerged(e) } label: {
                                    Label("删除记录", systemImage: "trash")
                                }
                            }
                        }
                    }.padding(.horizontal, 16)
                }
            }
        }
    }
}

// MARK: - 发现页数据源（唯一状态源）
// 旧版胶囊/发现根页/分类网格各一份 @AppStorage("discover.source")，
// 存值与有效源可脱节：存 tmdb 但 Key 当时为空→有效源回落豆瓣、页面停在
// 豆瓣面，此时点 TMDB 写回的还是同值 tmdb，AppStorage 同值写入不触发
// 父页刷新，表现就是真机「豆瓣页 TMDB 胶囊点了没反应」；网格里存 douban
// 但豆瓣曾被关→有效源 tmdb，同理点豆瓣退不回去。现全 App 只剩这一个
// ObservableObject：同值写入也强制发变更，各页观察同一对象并现读
// Key/豆瓣开关重算有效源；同值点按另发逐页重拉令牌，不再靠闭包捕获
// 父视图 @State（AnyView 快照里的旧闭包同为死按钮来源，一并摘掉）。
enum DiscoverPageScope: Hashable {
    case tmdbHome     // 发现页 TMDB 面（海报墙/加载/报错/无 Key 源推荐）
    case doubanModule // 豆瓣发现页（推荐/分类/筛选/搜索同属 ModuleHomeView）
    case tmdbGrid     // TMDB 分类网格
}

final class DiscoverSourceStore: ObservableObject {
    static let shared = DiscoverSourceStore()
    private static let defaultsKey = "discover.source"
    @Published private(set) var source: String
    // 每次点按选择都递增（含同值）：网格靠它退回豆瓣，不靠 source 变化
    @Published private(set) var selectionToken = 0
    @Published private(set) var reselectTokens: [DiscoverPageScope: Int] = [:]
    private init() {
        let stored = UserDefaults.standard.string(forKey: Self.defaultsKey) ?? "douban"
        source = (stored == "tmdb" || stored == "douban") ? stored : "douban"
    }
    // 有效源唯一口径：豆瓣被关回落 TMDB（有 Key）/源推荐（无 Key），
    // 选 TMDB 无 Key 停 TMDB 填 Key 面；高亮与内容共用这一份判定
    func effectiveSource(tmdbKeyEmpty: Bool, doubanAvailable: Bool) -> String {
        if source == "douban" {
            if doubanAvailable { return "douban" }
            return tmdbKeyEmpty ? "source" : "tmdb"
        }
        // 0.3.117：选了 TMDB 就停 TMDB 面，无 Key 显填 Key 面+源推荐。
        // 旧版无 Key 回落豆瓣面、只靠 alert 区分，alert 一旦没弹就是
        // 真机「TMDB 胶囊点了没反应」；切面本身必须可见，不靠弹窗。
        return "tmdb"
    }
    func select(_ value: String) {
        // 同值也赋值并递增令牌：强制观察页重算有效源，杜绝同值死按钮
        objectWillChange.send()
        source = value
        UserDefaults.standard.set(value, forKey: Self.defaultsKey)
        selectionToken += 1
    }
    func reselect(_ scope: DiscoverPageScope) {
        reselectTokens[scope, default: 0] += 1
    }
    func reselectToken(_ scope: DiscoverPageScope) -> Int {
        reselectTokens[scope] ?? 0
    }
    // Key 填改/豆瓣开关变化不在本对象内：回发现页时 poke 强制重算有效源
    func poke() { objectWillChange.send() }
}

struct DiscoverSourcePicker: View {
    @EnvironmentObject var store: ModuleStore
    @ObservedObject private var discover = DiscoverSourceStore.shared
    // 本胶囊所在页：同值点按重拉哪一页、哪一源算「本页源」由此定，
    // 不只看有效源高亮（有效源与本页面可脱节，见上）
    let scope: DiscoverPageScope
    let pageSource: String
    // 单 alert 状态：旧版同一 HStack 挂两个 .alert，SwiftUI 只认其一，
    // 另一提示点了等于没反应；现合并成一个 alert 按 hint 换文案
    @State private var showDoubanHint = false
    private var tmdbKey: String { SecureStore.tmdbKey }
    private var doubanAvailable: Bool {
        guard let m = store.modules.first(where: { $0.id == "lab.douban-discover" })
        else { return false }
        return store.isModuleEnabled(m)
    }
    private var effectiveSource: String {
        discover.effectiveSource(tmdbKeyEmpty: tmdbKey.isEmpty,
                                 doubanAvailable: doubanAvailable)
    }
    var body: some View {
        HStack(spacing: 10) {
            capsule("TMDB", icon: "film.fill", value: "tmdb")
            capsule("豆瓣", icon: "star.fill", value: "douban")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Theme.bg)
        .contentShape(Rectangle())
        .allowsHitTesting(true)
        // 胶囊行在分类/筛选/列表之上且不被其背景层盖：显式抬层保点按
        .zIndex(10)
        .alert("豆瓣发现已关闭", isPresented: $showDoubanHint) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("到点播源里开启「豆瓣发现」模块（或其所属订阅）后可用。")
        }
    }
    private func capsule(_ title: String, icon: String, value: String) -> some View {
        let active = effectiveSource == value
        return Button {
            // 无 Key 点 TMDB：切到 TMDB 填 Key 面（可见切面，不靠 alert）；
            // 豆瓣被关点豆瓣：alert+toast 双反馈，不做死按钮
            if value == "tmdb", tmdbKey.isEmpty {
                withAnimation(Theme.Motion.base) { discover.select(value) }
                NotificationCenter.default.post(
                    name: Notification.Name("MerlinToast"),
                    object: "已切到 TMDB，还没填 Key")
            } else if value == "douban", !doubanAvailable {
                showDoubanHint = true
                NotificationCenter.default.post(
                    name: Notification.Name("MerlinToast"),
                    object: "豆瓣发现已关闭，到点播源开启后可用")
            } else if value == pageSource {
                // 本页源同值点按一律重拉本页（已有内容/空/报错同路，
                // 保分类/筛选/搜索态由所在页的重拉实现负责）；
                // 先 select 强制重算有效源，纠正存值与有效源脱节
                withAnimation(Theme.Motion.base) { discover.select(value) }
                discover.reselect(scope)
            } else {
                withAnimation(Theme.Motion.base) { discover.select(value) }
            }
        } label: {
            Label(title, systemImage: icon)
                .font(.headline)
                .frame(maxWidth: .infinity).frame(height: 52)
                .foregroundStyle(active ? .white : .primary)
                .background {
                    if active {
                        Capsule().fill(LinearGradient(
                            colors: [Theme.accent, Theme.accent.opacity(0.75)],
                            startPoint: .leading, endPoint: .trailing))
                            .shadow(color: Theme.accent.opacity(0.35), radius: 8, y: 3)
                    } else {
                        Capsule().fill(Theme.card)
                            .overlay(Capsule().stroke(Theme.separator, lineWidth: 1))
                    }
                }
                .contentShape(Capsule())
        }
        // 胶囊不用 Pressable 样式（0.3.120）：真机豆瓣页点 TMDB 没反应，
        // 投递链逐段排除时把按钮样式一并摘掉，plain + 整胶囊热区
        .buttonStyle(.plain)
        .contentShape(Capsule())
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct TMDBHomeView: View {
    @EnvironmentObject var store: ModuleStore
    @ObservedObject private var discover = DiscoverSourceStore.shared
    private var tmdbKey: String { SecureStore.tmdbKey }
    private var doubanAvailable: Bool {
        guard let m = store.modules.first(where: { $0.id == "lab.douban-discover" })
        else { return false }
        return store.isModuleEnabled(m)
    }
    private var effectiveSource: String {
        discover.effectiveSource(tmdbKeyEmpty: tmdbKey.isEmpty,
                                 doubanAvailable: doubanAvailable)
    }
    @State private var sections: [(String, [TMDBItem])] = []
    private var orderedSections: [(String, [TMDBItem])] {
        let order = UserDefaults.standard.stringArray(forKey: "home.sectionOrder") ?? []
        let hidden = Set(UserDefaults.standard.stringArray(forKey: "home.hiddenSections") ?? [])
        let visible = sections.filter { !hidden.contains($0.0) }
        guard !order.isEmpty else { return visible }
        return visible.sorted {
            (order.firstIndex(of: $0.0) ?? 999) < (order.firstIndex(of: $1.0) ?? 999)
        }
    }
    @State private var loading = false
    @State private var error: String?
    @State private var failedSections = 0
    @State private var loadGen = 0
    // 程序化导航：点击先清后设重触发，防手势竞态/identity 残留吞点击（偶发没反应）
    @State private var navItem: TMDBItem?
    // 胶囊提到发现页根层单实例（0.3.117）：旧版豆瓣面胶囊经 AnyView
    // topHeader 塞进 ModuleHomeView、TMDB 面另起一份，两份实例+alert
    // 挂在 AnyView 内，真机点 TMDB 仍没反应。现根层只剩一份，scope/
    // pageSource 随有效源走，同值点按只重拉所在面；alert 挂根层胶囊。
    private var discoverPicker: some View {
        DiscoverSourcePicker(
            scope: effectiveSource == "douban" ? .doubanModule : .tmdbHome,
            pageSource: effectiveSource == "douban" ? "douban" : "tmdb")
    }
    // 无 Key TMDB 面横幅：切面可见+直达设置填 Key，不靠 alert
    private var tmdbKeyBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "key.fill").foregroundStyle(Theme.accent)
            Text("还没填 TMDB Key，填了显示 TMDB 海报墙；下面先看源推荐。")
                .font(.footnote).foregroundStyle(.secondary)
            Spacer()
            Button("去填 Key") {
                NotificationCenter.default.post(
                    name: Notification.Name("MerlinSwitchTab"), object: 4)
            }.font(.footnote.bold())
        }
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
        .padding(.horizontal, 16).padding(.top, 4)
    }
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                VStack(spacing: 0) {
                if effectiveSource == "douban",
                   let m = store.modules.first(where: { $0.id == "lab.douban-discover" }),
                   store.isModuleEnabled(m) {
                    // 豆瓣面：分类/筛选/搜索态胶囊常显（根层单实例）
                    ModuleHomeView(module: m,
                                   header: AnyView(ContinueWatchingView()),
                                   reloadToken: discover.reselectToken(.doubanModule))
                } else if tmdbKey.isEmpty {
                    // TMDB 无 Key 面 / 豆瓣被关源推荐面：横幅+源推荐
                    VStack(spacing: 0) {
                        if effectiveSource == "tmdb" { tmdbKeyBanner }
                        SourceHomeView()
                    }
                } else if loading && sections.isEmpty {
                    VStack(spacing: 0) {
                        Spacer(); ProgressView().controlSize(.large); Spacer()
                    }
                } else if let error, sections.isEmpty {
                    VStack(spacing: 0) {
                    Spacer()
                    VStack(spacing: 12) {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).padding(.horizontal)
                        Button("重试") { Task { await load() } }
                    }
                    Spacer()
                    }
                } else {
                    VStack(spacing: 0) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 22) {
                            if failedSections > 0 {
                                HStack(spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                    Text("\(failedSections) 个分区加载失败，下拉可重试")
                                        .font(.footnote)
                                    Spacer()
                                }
                                .padding(.horizontal, 16)
                            }
                            if !sections.isEmpty,
                               sections.allSatisfy({ $0.1.allSatisfy { $0.posterURL == nil } }) {
                                HStack(spacing: 10) {
                                    Image(systemName: "key.fill").foregroundStyle(Theme.accent)
                                    Text("海报没出来多半是 TMDB Key 没填或失效，到「设置 → TMDB」填入 API Key 后下拉刷新。")
                                        .font(.footnote).foregroundStyle(.secondary)
                                    Spacer()
                                }
                                .padding(12)
                                .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                .padding(.horizontal, 16)
                            }
                            ContinueWatchingView()
                            if sections.isEmpty {
                                VStack(spacing: 12) {
                                    Text("TMDB 暂无内容").font(.subheadline)
                                        .foregroundStyle(.secondary)
                                    Button("重试") { Task { await load() } }
                                }
                                .frame(maxWidth: .infinity).padding(.top, 60)
                            }
                            ForEach(orderedSections, id: \.0) { section in
                                VStack(alignment: .leading, spacing: 10) {
                                    NavigationLink {
                                        TMDBGridView(title: section.0, initial: section.1, path: sectionPath(section.0))
                                    } label: {
                                        HStack {
                                            Text(section.0).font(.title3.bold())
                                            Image(systemName: "chevron.right").font(.subheadline.bold())
                                                .foregroundStyle(.secondary)
                                            Spacer()
                                        }.padding(.horizontal, 16)
                                    }.buttonStyle(.plain)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        LazyHStack(alignment: .top, spacing: 12) {
                                            ForEach(section.1) { item in
                                                // 不用 NavigationLink(value:)：同一条目多货架重复，
                                                // value identity 撞车 push 后弹回。程序化导航
                                                // 先清后设，每次点击都重触发；按压样式给反馈。
                                                Button {
                                                    navItem = nil
                                                    DispatchQueue.main.async { navItem = item }
                                                } label: {
                                                    VStack(alignment: .leading, spacing: 6) {
                                                        Color.clear
                                                            .aspectRatio(0.72, contentMode: .fit)
                                                            .frame(width: 118)
                                                            .overlay { PosterImage(urlString: item.posterURL) }
                                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                                        Text(item.displayTitle).font(.footnote.weight(.medium))
                                                            .lineLimit(2).frame(width: 118, alignment: .leading)
                                                        if let v = item.vote_average, v > 0 {
                                                            Text(String(format: "★ %.1f  %@", v, item.year))
                                                                .font(.caption2).foregroundStyle(.secondary)
                                                        }
                                                    }
                                                    .contentShape(Rectangle())
                                                }
                                                .buttonStyle(PressableButtonStyle())
                                            }
                                        }
                                        .padding(.horizontal, 16)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 16)
                    }
                    .refreshable { await load() }
                    }
                }
                }
            }
            // 胶囊提 safeAreaInset 顶层（0.3.120）：旧版在 VStack 流内，
            // 下面 ModuleHomeView 的 ZStack 背景 ignoresSafeArea 向上
            // 扩张盖住胶囊区、Color 吃触摸，zIndex 只在 VStack 内排序
            // 挡不住跨层扩张——真机豆瓣页点 TMDB 没反应。inset 层在
            // 内容之上且内容自动让位，投递不经下面任何一层。
            .safeAreaInset(edge: .top, spacing: 0) { discoverPicker }
            .navigationTitle("Fengplayer")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink {
                        WatchlistView()
                    } label: {
                        Label("待看", systemImage: "bookmark.fill")
                    }
                }
            }
            .onChange(of: discover.reselectToken(.tmdbHome)) { _, _ in
                // TMDB 胶囊同值点按：海报墙/空/报错一律重拉
                if effectiveSource == "tmdb", !tmdbKey.isEmpty { Task { await load() } }
            }
            .onAppear { discover.poke() }
            .task(id: tmdbKey) {
                if tmdbKey.isEmpty { loadGen += 1; loading = false }
                else { await load() }
            }
            .navigationDestination(item: $navItem) { item in
                TMDBDetailView(item: item)
            }
        }
    }

    // 每个分区必须有自己的 path。旧版只认 3 个名字、其余全落欧美剧，
    // 点进网格一翻页就串台。新增分区时这里必须同步加映射。
    private static var todayString: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }
    private func sectionPath(_ name: String) -> String {
        switch name {
        case "电影": return "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(Self.todayString)&vote_count.gte=10&with_original_language=zh"
        case "剧集": return "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(Self.todayString)&vote_count.gte=10&with_original_language=zh"
        case "动漫": return "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=16&with_original_language=ja"
        case "欧美剧": return "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(Self.todayString)&vote_count.gte=10&with_original_language=en"
        case "热门电影": return "movie/popular?"
        case "热门剧集": return "tv/popular?"
        case "高分电影": return "movie/top_rated?"
        case "高分剧集": return "tv/top_rated?"
        case "正在热映": return "movie/now_playing?"
        case "今日播出": return "tv/airing_today?"
        case "韩剧": return "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(Self.todayString)&vote_count.gte=10&with_original_language=ko"
        case "日剧": return "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(Self.todayString)&vote_count.gte=10&with_original_language=ja"
        case "动作电影": return "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=28"
        case "喜剧电影": return "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=35"
        case "爱情电影": return "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=10749"
        case "科幻电影": return "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=878"
        case "综艺": return "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=10764&with_original_language=zh"
        case "纪录片": return "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=99"
        default: return "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(Self.todayString)&vote_count.gte=10"
        }
    }

    private func fetch(_ path: String, key: String) async throws -> [TMDBItem] {
        var comps = URLComponents(string: "https://api.themoviedb.org/3/" + path)!
        comps.queryItems = (comps.queryItems ?? []) + [
            URLQueryItem(name: "api_key", value: key),
            URLQueryItem(name: "language", value: "zh-CN")]
        guard let url = comps.url else { throw JSError.message("TMDB 地址无效") }
        let (data, resp) = try await URLSession.shared.data(from: url)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw JSError.message("TMDB 请求失败 HTTP \(http.statusCode)，检查 Key")
        }
        return try JSONDecoder().decode(TMDBResponse.self, from: data).results
    }

    private func load() async {
        loadGen += 1; let gen = loadGen; let key = tmdbKey
        loading = true; error = nil
        do {
            async let movies = fetch("discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(Self.todayString)&vote_count.gte=10&with_original_language=zh", key: key)
            async let tv = fetch("discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(Self.todayString)&vote_count.gte=10&with_original_language=zh", key: key)
            async let anime = fetch("discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=16&with_original_language=ja", key: key)
            async let usTv = fetch("discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(Self.todayString)&vote_count.gte=10&with_original_language=en", key: key)
            let m = try await movies
            guard gen == loadGen else { return }
            var failed = 0
            func section(_ name: String, _ value: [TMDBItem]?) -> (String, [TMDBItem]) {
                if value == nil { failed += 1 }
                return (name, value ?? [])
            }
            var result: [(String, [TMDBItem])] = [("电影", m),
                        section("剧集", try? await tv),
                        section("动漫", try? await anime),
                        section("欧美剧", try? await usTv)]
            let extra: [(String, String)] = [
                ("热门电影", "movie/popular?"), ("热门剧集", "tv/popular?"),
                ("高分电影", "movie/top_rated?"), ("高分剧集", "tv/top_rated?"),
                ("正在热映", "movie/now_playing?"), ("今日播出", "tv/airing_today?"),
                ("韩剧", "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(Self.todayString)&vote_count.gte=10&with_original_language=ko"),
                ("日剧", "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(Self.todayString)&vote_count.gte=10&with_original_language=ja"),
                ("动作电影", "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=28"),
                ("喜剧电影", "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=35"),
                ("爱情电影", "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=10749"),
                ("科幻电影", "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=878"),
                ("综艺", "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=10764&with_original_language=zh"),
                ("纪录片", "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(Self.todayString)&vote_count.gte=10&with_genres=99"),
            ]
            await withTaskGroup(of: (String, [TMDBItem]?).self) { group in
                for (name, path) in extra {
                    group.addTask { (name, try? await self.fetch(path, key: key)) }
                }
                var collected: [String: [TMDBItem]] = [:]
                for await (name, items) in group {
                    if let items { collected[name] = items } else { failed += 1 }
                }
                for (name, _) in extra {
                    if let items = collected[name], !items.isEmpty { result.append((name, items)) }
                }
            }
            guard gen == loadGen else { return }
            failedSections = failed
            sections = result.filter { !$0.1.isEmpty }
        } catch {
            guard gen == loadGen else { return }
            self.error = error.localizedDescription
        }
        if gen == loadGen { loading = false }
    }
}

struct TMDBGridView: View {
    @Environment(\.dismiss) private var dismissGrid
    @ObservedObject private var discover = DiscoverSourceStore.shared
    let title: String
    let initial: [TMDBItem]
    let path: String
    private var tmdbKey: String { SecureStore.tmdbKey }
    @State private var items: [TMDBItem] = []
    @State private var page = 0
    @State private var loading = false
    @State private var gridError: String?
    @State private var year = 0
    @State private var genre = 0
    @State private var loadGen = 0
    @State private var loadingGen = -1
    @State private var hasMore = true
    private let genres: [(String, Int)] = [("全部",0),("动作",28),("喜剧",35),("爱情",10749),("科幻",878),("悬疑",9648),("恐怖",27),("剧情",18),("动画",16),("犯罪",80),("战争",10752)]
    private var filterable: Bool { path.contains("discover") }
    var body: some View {
        VStack(spacing: 0) {
            // 分类网格顶部常显双胶囊（放筛选上面），与首页同位；状态认
            // 唯一状态源：同值点 TMDB 重拉本网格（保筛选），点豆瓣切源
            // 退回首页豆瓣页，提示 alert 在本页弹
            if filterable {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach([0,2026,2025,2024,2023,2022,2021,2020,2019,2018], id: \.self) { y in
                        Button(y == 0 ? "全部年份" : "\(y)") { year = y; Task { await reload() } }
                            .font(.subheadline.bold())
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(year == y ? Theme.accent : Theme.accentSoft, in: Capsule())
                            .overlay(Capsule().stroke(year == y ? Color.clear : Theme.chipBorder, lineWidth: 1))
                            .foregroundStyle(year == y ? .white : .primary)
                            .buttonStyle(PressableButtonStyle())
                    }
                }.padding(.horizontal, 16).padding(.vertical, 8)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(genres, id: \.1) { g in
                        Button(g.0) { genre = g.1; Task { await reload() } }
                            .font(.subheadline.bold())
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(genre == g.1 ? Theme.accent : Theme.accentSoft, in: Capsule())
                            .overlay(Capsule().stroke(genre == g.1 ? Color.clear : Theme.chipBorder, lineWidth: 1))
                            .foregroundStyle(genre == g.1 ? .white : .primary)
                            .buttonStyle(PressableButtonStyle())
                    }
                }.padding(.horizontal, 16).padding(.bottom, 8)
            }
            }
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12)], spacing: 16) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    NavigationLink { TMDBDetailView(item: item) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            PosterImage(urlString: item.posterURL)
                                .aspectRatio(0.72, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                            Text(item.displayTitle).font(.footnote.weight(.medium)).lineLimit(2)
                            Text(item.year).font(.caption2).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(PressableButtonStyle())
                    .onAppear { if idx >= items.count - 9 { Task { await loadMore() } } }
                }
            }.padding(16)
            if let gridError {
                VStack(spacing: 8) {
                    Text(gridError).font(.footnote).foregroundStyle(.secondary)
                    Button("重试") { Task { await loadMore() } }
                }.padding(.bottom, 20)
            } else if loading { ProgressView().padding(.bottom, 20) }
            else if hasMore {
                Button("加载更多") { Task { await loadMore() } }.padding(.bottom, 20)
            } else if items.isEmpty {
                Text("暂无内容").font(.subheadline).foregroundStyle(.secondary)
                    .padding(.top, 60)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        // 网格胶囊同提 inset 顶层，免 ScrollView 背景扩张盖点按（0.3.120）
        .safeAreaInset(edge: .top, spacing: 0) {
            DiscoverSourcePicker(scope: .tmdbGrid, pageSource: "tmdb")
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: discover.reselectToken(.tmdbGrid)) { _, _ in
            // TMDB 胶囊同值点按：重拉本网格，保年份/类型筛选
            Task { await reload() }
        }
        .onChange(of: discover.selectionToken) { _, _ in
            // 分类网格里点豆瓣胶囊：退回首页豆瓣页，不留在 TMDB 网格。
            // 靠 selectionToken 不靠 source 变化：存值本就是 douban
            // （豆瓣曾被关、有效源回落 TMDB）时同值写入也要退得回去
            if discover.source == "douban" || tmdbKey.isEmpty { dismissGrid() }
        }
        .task {
            if items.isEmpty {
                items = initial
                page = initial.isEmpty ? 0 : 1
                if initial.isEmpty { await loadMore() }
            }
        }
        }
    }
    private func reload() async {
        loadGen += 1; let gen = loadGen
        page = 0; items = []; hasMore = true
        await loadMore(gen: gen)
    }
    private func loadMore() async {
        await loadMore(gen: loadGen)
    }
    private func loadMore(gen: Int) async {
        guard gen == loadGen, hasMore, !(loading && loadingGen == gen) else { return }
        loading = true; loadingGen = gen; page += 1
        let reqPage = page; let reqYear = year; let reqGenre = genre; let reqKey = tmdbKey
        var fullPath = path
        if reqYear > 0 {
            fullPath += path.contains("movie") ? "&primary_release_year=\(reqYear)" : "&first_air_date_year=\(reqYear)"
        }
        if reqGenre > 0 {
            // 分区 path 里可能已有 with_genres，先剥掉再拼，避免重复参数
            if let r = fullPath.range(of: "&with_genres=") {
                let tail = fullPath[r.upperBound...]
                let rest = tail.firstIndex(of: "&").map { String(tail[$0...]) } ?? ""
                fullPath = String(fullPath[..<r.lowerBound]) + rest
            }
            fullPath += "&with_genres=\(reqGenre)"
        }
        var comps = URLComponents(string: "https://api.themoviedb.org/3/" + fullPath)!
        comps.queryItems = (comps.queryItems ?? []) + [
            URLQueryItem(name: "api_key", value: reqKey),
            URLQueryItem(name: "language", value: "zh-CN"),
            URLQueryItem(name: "page", value: String(reqPage))]
        var ok = false
        do {
            guard let url = comps.url else { throw JSError.message("TMDB 地址无效") }
            let (data, resp) = try await URLSession.shared.data(from: url)
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                throw JSError.message("TMDB 请求失败 HTTP \(http.statusCode)，检查 Key")
            }
            let decoded = try JSONDecoder().decode(TMDBResponse.self, from: data)
            if gen == loadGen {
                ok = true
                gridError = nil
                let fresh = decoded.results.filter { r in !items.contains { $0.id == r.id } }
                items += fresh
                hasMore = !fresh.isEmpty && (decoded.total_pages.map { reqPage < $0 } ?? true)
            }
        } catch {
            if gen == loadGen { gridError = error.localizedDescription }
        }
        if gen == loadGen {
            if !ok { page = max(0, page - 1) } // 失败回滚，页脚重试不跳页
            loading = false
        }
    }
}

struct TMDBSeasonInfo: Codable, Identifiable, Hashable {
    var id: Int
    var season_number: Int
    var name: String?
    var episode_count: Int?
}
struct TMDBTVDetail: Codable { var seasons: [TMDBSeasonInfo]? }
struct TMDBEpisodeInfo: Codable, Identifiable, Hashable {
    var id: Int
    var episode_number: Int
    var name: String?
    var overview: String?
    var air_date: String?
    var runtime: Int?
    var still_path: String?
    // TMDB still_path 是相对路径（/xxx.jpg），拼 image CDN w300（still 合法尺寸
    // w92/w185/w300/original，无需鉴权）；容忍已是完整 URL / 缺前导斜杠 / 带空白
    var stillURL: String? {
        let t = still_path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if t.isEmpty { return nil }
        if t.hasPrefix("http://") || t.hasPrefix("https://") { return t }
        return "https://image.tmdb.org/t/p/w300" + (t.hasPrefix("/") ? t : "/" + t)
    }
}
struct TMDBSeasonDetail: Codable { var episodes: [TMDBEpisodeInfo]? }


struct TMDBCastMember: Codable, Identifiable, Hashable {
    var id: Int
    var name: String
    var character: String?
    var profile_path: String?
    var order: Int?
}
struct TMDBCreditsResponse: Codable { var cast: [TMDBCastMember]? }
struct TMDBImagesResponse: Codable {
    struct Img: Codable, Hashable { var file_path: String? }
    var backdrops: [Img]?
    var posters: [Img]?
}
// 资源画质分组：只按线路名+集名里的画质标记分桶（模块名带 4K 字样会误桶，不参与），
// 顺序 4K→1080→720→其他（录屏排版）；4K 只认 4K/2160/UHD 实际标记，
// 蓝光/原盘多为 1080P 归 1080P（1080 原盘不再误桶 4K，带 4K 标记才进 4K）
enum QualityBucket {
    static func bucket(_ text: String) -> String {
        let t = text.lowercased()
        func tok(_ p: String) -> Bool {
            t.range(of: "(?<![a-z0-9])" + p + "(?![a-z0-9])",
                    options: .regularExpression) != nil
        }
        // 4K60/1080p60 帧率后缀、3840x2160 等分辨率写法都要认
        func res(_ p: String) -> Bool {
            // 后缀只许帧率档（4k60/1080p60）或编码紧跟（4KHEVC）；
            // 216060 这类裸数字拼接不认，防误判
            t.range(of: "(?<![a-z0-9])" + p
                    + "(?=(24|25|30|48|50|60|120)(?![0-9])|hevc|h265|h\\.265|x265|av1|(?![a-z0-9]))",
                    options: .regularExpression) != nil
        }
        if res("4k") || (res("2160p") || tok("2160")) || res("uhd")
            || t.contains("3840x2160") || t.contains("3840×2160") { return "4K" }
        if (res("1080p") || tok("1080")) || t.contains("1920x1080") || t.contains("1920×1080")
            || t.contains("蓝光") || t.contains("原盘")
            || t.contains("超清") || t.contains("超高清") { return "1080P" }
        if (res("720p") || tok("720")) || t.contains("1280x720") || t.contains("1280×720")
            || t.contains("高清") { return "720P" }
        return "其他"
    }
    static let order = ["4K", "1080P", "720P", "其他"]
    // 画质优先排序键：4K 最小；播放行默认选最高画质变体用
    static func rank(_ bucket: String) -> Int { order.firstIndex(of: bucket) ?? order.count }
    // 格式徽标（用户令并入资源卡）：只认线路名+集名里的明确标记，
    // 无标记不编造。杜比全景声/Atmos 是音频标记，不冒充杜比视界；
    // 裸「杜比/Dolby」（非全景声语境）按站方简写认杜比档。
    // SDR 与杜比/HDR 互斥展示：同名带杜比/HDR 时不再挂 SDR
    static func badges(_ text: String) -> [String] {
        let t = text.lowercased()
        func token(_ pattern: String) -> Bool {
            t.range(of: "(?<![a-z0-9])" + pattern + "(?![a-z0-9])",
                    options: .regularExpression) != nil
        }
        let atmos = token("atmos") || t.contains("全景声")
        // 剥掉全景声语境再判杜比视频档，防「杜比全景声」误升杜比视界
        var video = t
        for phrase in ["dolby atmos", "dolbyatmos", "杜比全景声", "全景声"] {
            video = video.replacingOccurrences(of: phrase, with: " ")
        }
        let vision = video.contains("杜比视界") || video.contains("杜比影像")
            || video.contains("dolby vision") || video.contains("dolbyvision")
            || video.range(of: "(?<![a-z0-9])(dv|dovi)(?![a-z0-9])",
                           options: .regularExpression) != nil
        let dolby = vision || video.contains("杜比")
            || video.range(of: "(?<![a-z0-9])dolby(?![a-z0-9])",
                           options: .regularExpression) != nil
        let hdrPlus = token("hdr10\\+")
        let hdr = hdrPlus || token("hdr10") || token("hdr") || token("hlg")
        var out: [String] = []
        // 规格徽章（Marco 形态）：分辨率/动态范围/编码/音轨，只认明确标记不编造
        let bucket = bucket(text)
        if bucket != "其他" { out.append(bucket) }
        if vision { out.append("杜比视界") } else if dolby { out.append("杜比") }
        if hdrPlus { out.append("HDR10+") } else if hdr { out.append("HDR") }
        if token("av1") { out.append("AV1") }
        else if token("hevc") || token("h265") || token("h\\.265") || token("x265") { out.append("HEVC") }
        if atmos { out.append("Atmos") }
        else if token("dd\\+") || token("ddp") || token("eac3") || token("e-ac-3") { out.append("DD+") }
        else if token("dts") { out.append("DTS") }
        if t.range(of: "(?<![0-9.])7\\.1(?![0-9])", options: .regularExpression) != nil { out.append("7.1") }
        else if t.range(of: "(?<![0-9.])5\\.1(?![0-9])", options: .regularExpression) != nil { out.append("5.1") }
        if !dolby, !hdr, token("sdr") { out.append("SDR") }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }
    // 同画质格式排序键：杜比 > HDR > SDR > 无标记；Atmos 只挂徽标不参与
    static func formatRank(_ text: String) -> Int {
        let found = badges(text)
        if found.contains("杜比视界") || found.contains("杜比") { return 0 }
        if found.contains("HDR") || found.contains("HDR10+") { return 1 }
        if found.contains("SDR") { return 2 }
        return 3
    }
    // 文件名里解析大小（2.0GB/800MB 等）作同画质码率代理；无大小回 0 不编造。
    // 收窄口径：数字须有左边界（前字非字母数字，不抓 EP12GB 这类尾巴数字；
    // 点号是文件名分隔符放行，HDR.18.5GB 要能抓）、单位只认
    // TB/GB/MB/KB 全称（单字母 G/M 会误抓 5G/60M，混写 Mb/Gb 是比特不认）、
    // 单位后跟字母或 /s 是码率（10Mbps/10MB/s）不抓
    static func parseSize(_ text: String) -> Double {
        let pattern = #"(?<![0-9A-Za-z])([0-9]+(?:\.[0-9]+)?)\s*(TB|GB|MB|KB|tb|gb|mb|kb)(?![A-Za-z]|/s(?![A-Za-z]))"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let numRange = Range(m.range(at: 1), in: text),
              let unitRange = Range(m.range(at: 2), in: text),
              let value = Double(text[numRange]) else { return 0 }
        switch text[unitRange].uppercased() {
        case "TB": return value * 1_099_511_627_776
        case "GB": return value * 1_073_741_824
        case "MB": return value * 1_048_576
        case "KB": return value * 1_024
        default: return 0
        }
    }
}

// 档位/线路类型分组（用户追加）：百度/夸克/UC/115/阿里/迅雷/天翼/123/无限/直连
// 各成一组不跨组抢名额，每组内留最优三个；组序无测速数据按站方原序（首现顺序），
// 不编造速度。认不出的线路以线路名自成一组（等各成一组）
enum DriveGroup {
    // 大组：网盘类型。先认网盘名（夸克无限属夸克、UC无限属UC，不因「无限」
    // 误并百度）；「无限」只作兜底——无网盘名的裸「无限」是百度无限简写，归百度
    static func major(_ lineName: String) -> String {
        let t = lineName.lowercased()
        if t.contains("百度") { return "百度" }
        if t.contains("夸克") { return "夸克" }
        // UC/115/123 边界匹配，与 sub 同口径，防英文词/长数字误认
        if t.range(of: "(?<![a-z])uc(?![a-z])", options: .regularExpression) != nil { return "UC" }
        if t.range(of: "(?<![0-9])115(?![0-9])", options: .regularExpression) != nil { return "115" }
        if t.contains("阿里") { return "阿里" }
        if t.contains("迅雷") { return "迅雷" }
        if t.contains("天翼") { return "天翼" }
        if t.range(of: "(?<![0-9])123(?![0-9])", options: .regularExpression) != nil { return "123" }
        if t.contains("直连") { return "直连" }
        if t.contains("无限") { return "百度" }
        let name = lineName.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "其他" : name
    }
    // 子组（档位池）：已知网盘一律归一化为规范池名（百度/百度无限/夸克/
    // 夸克无限/UC/UC无限/115/阿里/迅雷/天翼/123/直连，带「无限」加后缀），
    // 站方写法差异（百度网盘/阿里云盘/夸克网盘4K-2 等）不再各成一池；
    // 未知线路保留原名，只剥画质词与镜像后缀 -2/-3/-4
    static func sub(_ lineName: String) -> String {
        let t = lineName.lowercased()
        // 顺序与 major 一致；UC/115/123 用边界匹配防英文词/长数字误认
        let known: [(token: String, canonical: String)] = [
            ("百度", "百度"), ("夸克", "夸克"),
            ("(?<![a-z])uc(?![a-z])", "UC"),
            ("(?<![0-9])115(?![0-9])", "115"),
            ("阿里", "阿里"), ("迅雷", "迅雷"), ("天翼", "天翼"),
            ("(?<![0-9])123(?![0-9])", "123"), ("直连", "直连"),
        ]
        for entry in known
        where t.range(of: entry.token, options: .regularExpression) != nil {
            // 直连无无限池；其余已知网盘带「无限」归无限池
            if entry.canonical != "直连", t.contains("无限") {
                return entry.canonical + "无限"
            }
            return entry.canonical
        }
        var name = lineName
        // 数字 token 须边界匹配，10800 不许剥成 0 误判 1080P
        for token in ["2160P", "2160", "1080P", "1080", "720P", "720", "4K", "UHD"] {
            name = name.replacingOccurrences(
                of: "(?i)(?<![A-Za-z0-9])" + token + "(?![A-Za-z0-9])",
                with: "", options: .regularExpression)
        }
        for token in ["原盘", "蓝光", "超高清", "超清", "高清"] {
            name = name.replacingOccurrences(of: token, with: "", options: [.caseInsensitive])
        }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: " \t-_|·/"))
        // 镜像后缀：尾部 -数字（-2/-3/-4…）剥掉归池；循环防 -2-3 连缀
        while let dash = name.lastIndex(of: "-") {
            let tail = name[name.index(after: dash)...]
            guard !tail.isEmpty, tail.allSatisfy({ $0.isNumber }) else { break }
            name = String(name[..<dash])
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t-_|·/"))
        }
        if name.isEmpty { return major(lineName) }
        // 裸「无限」=百度无限简写，与百度无限同池；未知线路带无限保留原名
        if name == "无限" { return "百度无限" }
        return name
    }
    // 两层全量分组（同壳不同策的分组底座）：大组（首现顺序，无测速不编造
    // 速度）→ 档位子组（首现顺序）→ 组内全量，画质优先、同画质比大小、
    // 其余原序。模块精选与猫源全量共用此分组，只差展示策略
    static func groupTwoLevel<T>(_ items: [T], line: (T) -> String,
                                 bucket: (T) -> String, size: (T) -> Double,
                                 formatRank: (T) -> Int = { _ in 3 })
        -> [(major: String, subs: [(sub: String, entries: [T])])] {
        var majorOrder: [String] = []
        var subOrder: [String: [String]] = [:]
        var grouped: [String: [String: [T]]] = [:]
        for item in items {
            let lineName = line(item)
            let m = major(lineName), s = sub(lineName)
            if grouped[m] == nil { majorOrder.append(m) }
            if grouped[m]?[s] == nil { subOrder[m, default: []].append(s) }
            grouped[m, default: [:]][s, default: []].append(item)
        }
        // 大组按盘序（首选置顶+拖拽序），非网盘组保持首现相对序排后
        let sortedMajors = majorOrder.enumerated().sorted {
            let ra = NetdiskLinePrefs.driveRank(lineName: $0.element)
            let rb = NetdiskLinePrefs.driveRank(lineName: $1.element)
            return ra != rb ? ra < rb : $0.offset < $1.offset
        }.map(\.element)
        return sortedMajors.map { m in
            (major: m, subs: (subOrder[m] ?? []).map { s in
                (sub: s, entries: (grouped[m]?[s] ?? []).enumerated().sorted {
                    let ra = NetdiskLinePrefs.qualityRank(text: bucket($0.element) + " " + line($0.element))
                    let rb = NetdiskLinePrefs.qualityRank(text: bucket($1.element) + " " + line($1.element))
                    if ra != rb { return ra < rb }
                    let fa = formatRank($0.element), fb = formatRank($1.element)
                    if fa != fb { return fa < fb }
                    let sa = size($0.element), sb = size($1.element)
                    if sa != sb { return sa > sb }
                    return $0.offset < $1.offset
                }.map(\.element))
            })
        }
    }
}

// 选集资源对位：先按集名集号匹配（线路集数不足/起始集号偏移时不错位），
// 集名全无集号才按索引；对不上返回 nil，调用方跳过该线路，不展开全部集数刷屏
enum EpisodeMatcher {
    // 复数对位：同线路同集多清晰度变体（百度/夸克一集 4K/1080/720 多文件）全量返回，
    // 不再 first 截断只剩首个。去重只去完全相同条目（同 id+同名），
    // 不同清晰度/大小/后缀（名或 id 任一不同）一律保留
    static func matchAll(_ episodes: [DetailResult.Episode], number: Int) -> [DetailResult.Episode] {
        guard number > 0, !episodes.isEmpty else { return [] }
        let hits = episodes.filter { DanmakuTitle.episodeNumber(in: $0.name) == number }
        if !hits.isEmpty {
            var seen = Set<String>()
            return hits.filter { seen.insert($0.id + "|" + $0.name).inserted }
        }
        let anyNumbered = episodes.contains { DanmakuTitle.episodeNumber(in: $0.name) != nil }
        if anyNumbered { return [] }
        return episodes.indices.contains(number - 1) ? [episodes[number - 1]] : []
    }
}

// 四详情共用资源卡：短名宽 200 名称 2 行；长资源名（长集文件名带
// HDR/音轨/字幕后缀）单独占一行整行显示不截尾（映匣 1.7.7(95) 同口径，
// 用户令并进 1.1.20）——卡加宽到 340、三段文字不限行数，末尾信息看得清
// 演职无头像：名字首字 + 按名字哈希的彩色圆底（不用灰占位）
struct CastInitialAvatar: View {
    let name: String
    var size: CGFloat = 76
    private var color: Color {
        let palette: [Color] = [.orange, .blue, .purple, .teal, .pink, .indigo, .green, .red]
        let hash = name.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return palette[abs(hash) % palette.count]
    }
    var body: some View {
        Text(String(name.prefix(1)))
            .font(.system(size: size * 0.42, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color, in: Circle())
    }
}

// 演职无头像：按名查 TMDB 补头像（有 Key 才查，结果缓存，查不到留首字圆）
struct TMDBCastAvatar: View {
    let name: String
    var size: CGFloat = 76
    @State private var profilePath: String? = nil
    private static var cache: [String: String?] = [:]
    var body: some View {
        Group {
            if let profilePath {
                PosterImage(urlString: "https://image.tmdb.org/t/p/w185" + profilePath)
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                CastInitialAvatar(name: name, size: size)
            }
        }
        .task(id: name) { await load() }
    }
    private func load() async {
        if let hit = Self.cache[name] { profilePath = hit; return }
        let key = SecureStore.tmdbKey
        guard !key.isEmpty else { return }
        var comps = URLComponents(string: "https://api.themoviedb.org/3/search/person")!
        comps.queryItems = [URLQueryItem(name: "api_key", value: key),
                            URLQueryItem(name: "language", value: "zh-CN"),
                            URLQueryItem(name: "query", value: name)]
        guard let url = comps.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let search = try? JSONDecoder().decode(TMDBSearchPerson.self, from: data)
        else { return }
        // 同名优先有头像且名字对得上的
        let hit = search.results.first { $0.name == name && $0.profile_path != nil }
            ?? search.results.first { $0.profile_path != nil }
        Self.cache[name] = hit?.profile_path
        profilePath = hit?.profile_path
    }
}


// 横排资源卡紧凑：一屏两个完整。卡宽按屏宽动态算：
// 外宽=(屏宽-40边距-10间距)/2，390宽外宽170两卡+间距=350=内容宽不裁边
// （旧版写死172、注释按边距32算错，第二张裁4pt）
struct HorizontalResourceCard: View {
    let bucket: String
    let title: String
    var subtitle: String = ""
    var isPlaying: Bool = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(bucket.isEmpty ? "资源" : bucket)
                    .font(.headline.bold())
                Spacer(minLength: 0)
                if isPlaying {
                    Label("正在播放", systemImage: "waveform")
                        .font(.caption.bold()).foregroundStyle(Theme.accent)
                } else {
                    Image(systemName: "play.circle.fill").foregroundStyle(Theme.accent)
                }
            }
            Text(title)
                .font(.subheadline)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .frame(width: max(120, (UIScreen.main.bounds.width - 50) / 2 - 24),
               alignment: .leading)
        .padding(12)
        .background(isPlaying ? Theme.accent.opacity(0.12) : Theme.card,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.l))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l).stroke(
            isPlaying ? Theme.accent : Color.clear, lineWidth: 1.5))
    }
}

struct DetailResourceCard: View {
    var icon: String = "puzzlepiece.extension.fill"
    var title: String
    var subtitle: String
    var detail: String
    // 徽标认字文本：默认线路名+集名（subtitle+detail），标题是模块/服务器名
    // 不参与防误标；猫源卡标题即集名，调用方显式传线路名+集名
    var badgeText: String? = nil
    var isPlaying: Bool = false
    var isLoading: Bool = false
    private var formatBadges: [String] {
        QualityBucket.badges(badgeText ?? (subtitle + " " + detail))
    }
    // 线路名去重：subtitle/detail/title 段落重复只显一遍
    // （如 subtitle=无广①、detail=无广① · 第01集 → detail 只剩第01集）
    // 徽章已表达的分辨率不在 subtitle/detail 文字里重复（跨字段双 4K）
    private func stripBadgeTokens(_ text: String) -> String {
        var out = text
        for badge in formatBadges where ["4K", "1080P", "720P"].contains(badge) {
            out = out.replacingOccurrences(
                of: "(?i)(?<![A-Za-z0-9])" + badge
                    + "(24|25|30|48|50|60|120)?(?![A-Za-z0-9])",
                with: "", options: .regularExpression)
        }
        return out.replacingOccurrences(of: #"\s{2,}"#, with: " ",
                                        options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
    private var cleanSubtitle: String {
        subtitle == title ? "" : stripBadgeTokens(subtitle)
    }
    private var cleanDetail: String {
        let seen: Set<String> = [title, subtitle]
        let parts = detail.components(separatedBy: " · ")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !seen.contains($0) }
        var uniq: [String] = []
        for part in parts where !uniq.contains(part) { uniq.append(part) }
        return stripBadgeTokens(uniq.joined(separator: " · "))
    }
    // 徽章分色（照 Marco）：分辨率蓝、动态范围紫、编码青、音轨橙
    private func badgeColor(_ badge: String) -> Color {
        switch badge {
        case "4K", "1080P", "720P": return .blue
        case "杜比视界", "杜比", "HDR10+", "HDR", "SDR": return .purple
        case "HEVC", "AV1": return .teal
        case "Atmos", "DD+", "DTS", "7.1", "5.1": return .orange
        default: return Theme.accent
        }
    }
    private var isLongName: Bool {
        max(title.count, cleanSubtitle.count, cleanDetail.count) > 28
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: icon).foregroundStyle(Theme.accent)
                Text(title).font(.subheadline.bold())
                    .lineLimit(1)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if isLoading {
                    ProgressView().controlSize(.small)
                } else if isPlaying {
                    Label("正在播放", systemImage: "waveform")
                        .font(.caption.bold()).foregroundStyle(Theme.accent)
                } else {
                    Image(systemName: "play.circle.fill").foregroundStyle(Theme.accent)
                }
            }
            if !formatBadges.isEmpty {
                HStack(spacing: 4) {
                    ForEach(formatBadges, id: \.self) { badge in
                        Text(badge).font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(badgeColor(badge).opacity(0.16), in: Capsule())
                            .overlay(Capsule().strokeBorder(badgeColor(badge).opacity(0.35), lineWidth: 0.5))
                            .foregroundStyle(badgeColor(badge))
                            .fixedSize()
                    }
                    Spacer(minLength: 0)
                }
            }
            if !cleanSubtitle.isEmpty {
                Text(cleanSubtitle).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !cleanDetail.isEmpty {
                // 长集文件名独占一行：整行不限行，HDR/音轨/字幕后缀不截尾
                Text(cleanDetail).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: max(120, (UIScreen.main.bounds.width - 50) / 2 - 20),
               alignment: .leading)
        .padding(10)
        .background(isPlaying ? Theme.accent.opacity(0.12) : Theme.card,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.l))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l).stroke(
            isPlaying ? Theme.accent : Color.clear, lineWidth: 1.5))
    }
}

// 四详情共用评分行：左卡数据源评分（TMDB/站方/Emby），右卡豆瓣。
// 无分数明说暂无评分/暂无数据源，不编造；四详情同壳同位（简介后）
struct DetailRatingRow: View {
    var primaryLabel: String
    var primaryValue: Double?
    var primarySuffix: String = ""
    var doubanValue: Double? = nil
    var body: some View {
        // 评分压成一行小字，不占卡片地方；无数据整行隐藏
        if (primaryValue ?? 0) > 0 || (doubanValue ?? 0) > 0 {
            HStack(spacing: 16) {
                if let v = primaryValue, v > 0 {
                    Text("\(primaryLabel) ★ \(String(format: "%.1f", v))\(primarySuffix)")
                }
                if let v = doubanValue, v > 0 {
                    Text("豆瓣 ★ \(String(format: "%.1f", v))")
                }
                Spacer()
            }
            .font(.subheadline).foregroundStyle(.secondary)
            // 评分只占一行：窄屏缩字号也不许折成两行
            .lineLimit(1).minimumScaleFactor(0.8)
        }
    }
}



// 首页豆瓣推荐入口（内置豆瓣发现，打开就能用；点条目详情里匹配其他源播放）
struct DoubanEntryView: View {
    @EnvironmentObject var store: ModuleStore
    var body: some View {
        if let m = store.modules.first(where: { $0.id == "lab.douban-discover" }),
           store.isModuleEnabled(m) {
            NavigationLink { ModuleHomeView(module: m) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "star.square.on.square.fill")
                        .font(.title2).foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("豆瓣发现").font(.headline)
                        Text("热门电影 · 热播剧集 · 分类筛选，点开匹配其他源播放")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .padding(14)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                .contentShape(Rectangle())
                .padding(.horizontal, 16)
            }.buttonStyle(.plain)
        }
    }
}

// MARK: - 无 TMDB 首页（源推荐）
struct SourceHomeView: View {
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @AppStorage("catBase") private var catBase = ""
    @State private var sections: [(JSModule, [Item])] = []
    @State private var loading = true
    @State private var failedCount = 0

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill").foregroundStyle(Theme.accent)
                    Text("未填 TMDB Key，首页显示源推荐；填了 Key 显示电影 / 剧集海报墙。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(12)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                .padding(.horizontal, 16)
                ContinueWatchingView()
                DoubanEntryView()
                if loading && sections.isEmpty {
                    ProgressView().controlSize(.large)
                        .frame(maxWidth: .infinity).padding(.top, 60)
                } else if sections.isEmpty {
                    VStack(spacing: 12) {
                        Text(failedCount > 0
                             ? "\(failedCount) 个源加载失败，下拉重试"
                             : (!embyStore.servers.isEmpty || !catBase.isEmpty
                                ? "模块源暂无推荐，Emby / 猫源在「媒体库」打开"
                                : "还没有可用的源，去「点播源」添加订阅"))
                            .foregroundStyle(.secondary)
                        Button("重试") { Task { await load() } }
                    }
                    .frame(maxWidth: .infinity).padding(.top, 60)
                } else if failedCount > 0 {
                    Text("\(failedCount) 个源加载失败，其余正常显示")
                        .font(.footnote).foregroundStyle(.orange)
                        .padding(.horizontal, 16)
                }
                ForEach(sections, id: \.0.id) { module, items in
                    VStack(alignment: .leading, spacing: 10) {
                        NavigationLink { ModuleHomeView(module: module) } label: {
                            HStack {
                                Text(module.name).font(.title3.bold())
                                Image(systemName: "chevron.right").font(.subheadline.bold())
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }.padding(.horizontal, 16)
                        }.buttonStyle(.plain)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(items.prefix(20)) { item in
                                    NavigationLink { DetailView(module: module, item: item) } label: {
                                        ItemCard(item: item, module: module).frame(width: 118)
                                    }.buttonStyle(.plain)
                                }
                            }.padding(.horizontal, 16)
                        }
                    }
                }
            }
            .padding(.vertical, 16)
        }
        .refreshable { await load() }
        .task { if sections.isEmpty { await load() } }
    }

    private func load() async {
        loading = true
        let modules = Array(store.enabledModules.prefix(6))
        var result: [(JSModule, [Item])] = []
        await withTaskGroup(of: (Int, JSModule, [Item]).self) { group in
            for (idx, m) in modules.enumerated() {
                group.addTask {
                    let host = ModuleHost(module: m)
                    // home 只调一次（旧版空 items 时重调，慢源双倍等待）
                    guard let r: HomeResult = try? await host.call(
                        "home", params: ["extra": [:]]) else {
                        return (idx, m, [])
                    }
                    if !r.items.isEmpty { return (idx, m, r.items) }
                    if let first = Category.landingStrict(in: r.categories).map({ $0.1 ?? $0.0 }),
                       let list: ListResult = try? await host.call("category", params: [
                           "categoryId": first.id, "page": 1, "filters": [:], "extra": [:]]) {
                        return (idx, m, list.items)
                    }
                    return (idx, m, [])
                }
            }
            var collected: [(Int, JSModule, [Item])] = []
            for await v in group { collected.append(v) }
            failedCount = collected.filter { $0.2.isEmpty }.count
            result = collected.sorted { $0.0 < $1.0 }
                .filter { !$0.2.isEmpty }
                .map { ($0.1, $0.2) }
        }
        sections = result
        loading = false
    }
}

struct LinePickerId: Identifiable { let id: String }

struct TMDBDetailView: View {
    let item: TMDBItem
    // 继续观看回原详情带入：原 progressKey+exact 秒数+force 起播
    var resumeKey: String? = nil
    var resumeSeconds: Int = 0
    var forcePlay: Bool = false
    @Environment(\.dismiss) private var dismissDetail
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @ObservedObject var watchlist = WatchlistStore.shared
    @State private var matches: [(JSModule, DetailResult, Item)] = []
    @State private var embyMatches: [(EmbyServer, EmbyItem)] = []
    // 初始即匹配中：转场首帧骨架/匹配文案，不闪「暂无资源」（BUG-22）
    @State private var matching = true
    @State private var searchedModules = 0
    @State private var seasons: [TMDBSeasonInfo] = []
    @State private var selectedSeason = 1
    @State private var episodes: [TMDBEpisodeInfo] = []
    @State private var episodesLoaded = false
    @State private var selectedEpisode: TMDBEpisodeInfo?
    @State private var episodeReversed = false
    @State private var episodeGroup: Int? = nil
    @State private var embyDiag = ""
    @State private var matchGen = 0
    @State private var seasonGen = 0
    @State private var qualityFilter = "全部"
    @State private var linePickerModuleId: String?
    @State private var cast: [TMDBCastMember] = []
    @State private var stills: [String] = []
    // 统一详情播放窗：点播/选集/选资源都在本页顶部窗内播，不跳播放页
    @State private var inlineModulePlayback: (module: JSModule, detail: DetailResult,
        source: DetailResult.Source, episode: DetailResult.Episode, item: Item)? = nil
    @State private var inlineEmbyPlayback: (server: EmbyServer, item: EmbyItem)? = nil
    @State private var playerFullscreen = false
    // 本页控件显隐来源：下传内嵌播放器三核，悬浮返回只认这份广播
    @State private var controlsSource = UUID()
    @State private var didAutoPlay = false
    // Emby 匹配单独记完成态：自动播等模块+Emby 两路都完成/选定，
    // 不在首个匹配到时抢跑（后面可能有更高画质/Emby 直达）
    @State private var embyMatching = true
    // 用户手动选过集/季（未起播时只定位）：不再触发自动播逻辑抢播
    @State private var manualEpisodePick = false
    @State private var matchTask: Task<Void, Never>? = nil
    private var tmdbKey: String { SecureStore.tmdbKey }
    // 切季/首载集数加载期：selectedEpisode 已清、episodes 未到，
    // 资源区只显骨架，不按未选集展开全部集数刷屏
    private var episodesLoading: Bool { item.isTV && !episodesLoaded }

    var body: some View {
        GeometryReader { geo in
            let safeTop = max(geo.safeAreaInsets.top,
                UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first?.windows.first?.safeAreaInsets.top ?? 0)
            let playerHeight = playerFullscreen ? geo.size.height : geo.size.width * 9 / 16
            ZStack(alignment: .top) {
                Color.black.opacity(playerFullscreen ? 1 : 0)
                VStack(spacing: 0) {
                    Color.clear.frame(height: playerFullscreen ? 0 : max(safeTop - 11, 44) + playerHeight)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.displayTitle).font(.title2.bold()).lineLimit(2)
                                if !metaLine.isEmpty {
                                    Text(metaLine).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                    HStack(spacing: 12) {
                        if firstPlayable != nil {
                            Button { startFirstPlayable() } label: {
                                Label(selectedEpisode.map { "播放第\($0.episode_number)集" } ?? "播放", systemImage: "play.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity).padding(.vertical, 16)
                                    .background(Color.black, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(PressableButtonStyle())
                        } else if !episodesLoading, !embyMatches.isEmpty {
                            Button { startFirstPlayable() } label: {
                                Label("播放（Emby）", systemImage: "play.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity).padding(.vertical, 16)
                                    .background(Color.black, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(PressableButtonStyle())
                        } else {
                            Label(episodesLoading ? "加载集数中…" : (matching ? "匹配资源中…" : (selectedEpisode != nil && !matches.isEmpty ? "该集暂无资源" : "暂无资源")), systemImage: "play.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity).padding(.vertical, 16)
                                .background(Color.gray.opacity(0.35), in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                                .foregroundStyle(.white)
                        }
                        Button { watchlist.toggleItem(item) } label: {
                            Image(systemName: watchlist.contains(item.displayTitle) ? "bookmark.fill" : "bookmark")
                                .font(.title3)
                                .frame(width: 58, height: 54)
                                .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                                .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                        }
                        .buttonStyle(PressableButtonStyle())
                    }
                    if let overview = item.overview, !overview.isEmpty {
                        ExpandableText(text: overview)
                    }
                    ratingRow
                    if item.isTV {
                        HStack {
                            Text("选集").font(.title3.bold())
                            if !episodes.isEmpty {
                                Text("共 \(episodes.count) 集").font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let sel = selectedEpisode {
                                Text("已选第\(sel.episode_number)集").font(.caption).foregroundStyle(.secondary)
                            }
                            Button { episodeReversed.toggle() } label: {
                                Label(episodeReversed ? "倒序" : "正序", systemImage: "arrow.up.arrow.down")
                                    .font(.subheadline)
                            }
                        }
                        EpisodeRangeBar(total: episodes.count,
                                        current: episodes.firstIndex { $0.id == selectedEpisode?.id } ?? 0,
                                        selected: $episodeGroup)
                        if !seasons.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(seasons) { s in
                                        Button(s.name ?? "第\(s.season_number)季") {
                                            guard selectedSeason != s.season_number else { return }
                                            if inlineModulePlayback == nil
                                                && inlineEmbyPlayback == nil {
                                                manualEpisodePick = true
                                            }
                                            selectedSeason = s.season_number
                                            episodeGroup = nil
                                            selectedEpisode = nil
                                            episodes = []; episodesLoaded = false
                                            Task { await loadEpisodes() }
                                        }
                                        .font(.subheadline.weight(selectedSeason == s.season_number ? .bold : .regular))
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background(selectedSeason == s.season_number ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.card), in: Capsule())
                                        .foregroundStyle(selectedSeason == s.season_number ? .white : .primary)
                                        .buttonStyle(PressableButtonStyle())
                                    }
                                }
                                .padding(.trailing, 4)
                            }
                        }
                        if episodes.isEmpty {
                            if episodesLoaded {
                                Text("暂无集数").font(.subheadline).foregroundStyle(.secondary)
                            } else {
                                // 集数骨架与真实集行同高，内容到齐原位替换
                                VStack(spacing: 10) {
                                    ForEach(0..<3, id: \.self) { _ in SkeletonBlock(height: 74, radius: Theme.Radius.l) }
                                }
                            }
                        }
                        if !episodes.isEmpty {
                            ScrollViewReader { proxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(alignment: .top, spacing: 12) {
                                    ForEach(Array(episodes.enumerated()).filter { pair in
                                        EpisodeRangeBar.contains(index: pair.offset, total: episodes.count,
                                                                 current: episodes.firstIndex { $0.id == selectedEpisode?.id } ?? 0,
                                                                 selected: episodeGroup)
                                    }.sorted { episodeReversed ? $0.offset > $1.offset : $0.offset < $1.offset },
                                            id: \.element.id) { pair in
                                        let ep = pair.element
                                        Button { selectEpisode(ep) } label: {
                                            VStack(alignment: .leading, spacing: 8) {
                                                PosterImage(urlString: ep.stillURL,
                                                            fallbackURLStrings: [item.backdrop_path.map {
                                                                "https://image.tmdb.org/t/p/w300" + ($0.hasPrefix("/") ? $0 : "/" + $0)
                                                            }, item.posterURL].compactMap { $0 },
                                                            fallbackEpisode: ep.episode_number,
                                                            primaryReason: ep.stillURL == nil ? "无单集剧照" : nil)
                                                    .frame(width: 168, height: 94)
                                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                                                    .overlay(alignment: .bottomLeading) {
                                                        Text("\(ep.episode_number)")
                                                            .font(.caption2.bold()).foregroundStyle(.white)
                                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                                            .background(.black.opacity(0.55), in: Capsule())
                                                            .padding(6)
                                                    }
                                                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l)
                                                        .stroke(selectedEpisode?.id == ep.id ? Theme.accent : .clear, lineWidth: 3))
                                                Text(ep.name ?? "第\(ep.episode_number)集")
                                                    .font(.subheadline.weight(.medium)).lineLimit(1)
                                                    .foregroundStyle(selectedEpisode?.id == ep.id ? Theme.accent : .primary)
                                                Text([ep.air_date, ep.runtime.map { "\($0) 分钟" }]
                                                    .compactMap { $0 }.joined(separator: " · "))
                                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }
                                            .frame(width: 168, alignment: .leading)
                                        }
                                        .buttonStyle(PressableButtonStyle())
                                        .id(ep.id)
                                    }
                                }
                                .padding(.trailing, 4)
                            }
                            .onAppear {
                                if let sel = selectedEpisode {
                                    proxy.scrollTo(sel.id, anchor: .center)
                                }
                            }
                            .onChange(of: selectedEpisode?.id) { _, newId in
                                guard let newId else { return }
                                withAnimation { proxy.scrollTo(newId, anchor: .center) }
                            }
                            }
                        }
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("资源").font(.title3.bold())
                        Text("\(Set(matches.map { $0.0.name }).count + embyMatches.count)个")
                            .font(.caption).foregroundStyle(.secondary)
                        if matching { ProgressView().controlSize(.small) }
                        Spacer()
                        Text("已搜 \(min(searchedModules, scopedModuleCount))/\(scopedModuleCount) 个模块")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !embyDiag.isEmpty && !embyMatches.isEmpty {
                        Text(embyDiag).font(.caption).foregroundStyle(.secondary)
                    }
                    if matching && matches.isEmpty && embyMatches.isEmpty && !episodesLoading {
                        EpisodeGridSkeleton()
                    }
                    if store.modules.isEmpty {
                        Text("点播源还没有模块，先去添加").font(.subheadline).foregroundStyle(.secondary)
                    } else if matches.isEmpty && embyMatches.isEmpty && !matching {
                        HStack(spacing: 12) {
                            Text("没有模块匹配到《\(item.displayTitle)》")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Button("重试匹配") {
                                // 取消旧搜索再开新一轮，旧滑窗不继续占源/记沉底
                                matchTask?.cancel()
                                matchGen += 1; searchedModules = 0; matching = true
                                embyMatching = true
                                matchTask = Task {
                                    async let a: Void = matchEmby()
                                    async let b: Void = matchModules()
                                    _ = await (a, b)
                                }
                            }
                            .font(.subheadline.bold())
                        }
                    }
                    resourceSection
                    castSection
                    stillsSection
                }
                        .padding(.horizontal, 20)
                        .padding(.top, 16)
                        .padding(.bottom, 32 + geo.safeAreaInsets.bottom)
                        .frame(width: geo.size.width, alignment: .leading)
                    }
                    .opacity(playerFullscreen ? 0 : 1)
                    .allowsHitTesting(!playerFullscreen)
                }
                // 播放框上移贴住灵动岛消小缝（safeTop-11≈岛底），
                // 状态栏仍显示在黑色顶带上；模块/Emby 详情同公式
                tmdbWindow
                    .frame(width: geo.size.width, height: playerHeight)
                    .padding(.top, playerFullscreen ? 0 : max(safeTop - 11, 44))
            }
            .background(alignment: .top) {
                Color.black.frame(height: playerFullscreen ? 0 : max(safeTop - 11, 44) + playerHeight)
            }
            .overlay(alignment: .topLeading) {
                // 结构常驻保显隐态：全屏只透明不吃触摸（全屏 chrome
                // 返回是唯一返回），退回小窗不重建、不闪常显
                FloatingBackButton(onDark: true, followsControls: true,
                                   controlsSource: controlsSource) { dismissDetail() }
                    .padding(.leading, 4)
                    .padding(.top, 39) /*三钮再下移3pt中心61*/
                    .zIndex(20)
                    .opacity(playerFullscreen ? 0 : 1)
                    .allowsHitTesting(!playerFullscreen)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .ignoresSafeArea()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .tabBar)
        // 黑顶带状态栏白字真修（0.3.117）：导航栏不隐藏+透明背景
        // visible+dark scheme，barStyle=.black 定白字；空 bar 触摸
        // 由 detailLightStatusBar 关掉，不拦截三钮（见 App.swift 定义）。
        // 全屏/非内嵌 bar 隐藏、状态栏随全屏隐藏。
        .toolbar(!playerFullscreen ? .visible : .hidden, for: .navigationBar)
        .toolbarBackground(Color.clear, for: .navigationBar)
        .toolbarBackground(!playerFullscreen ? .visible : .hidden, for: .navigationBar)
        .toolbarColorScheme(!playerFullscreen ? .dark : nil, for: .navigationBar)
        .detailLightStatusBar(active: !playerFullscreen)
        .statusBarHidden(playerFullscreen)
        .edgeSwipeBack(enabled: !playerFullscreen)
        .task(id: item.id) {
            qualityFilter = "全部"  // 画质筛选不跨条目残留
            // 进页即匹配（Emby 与模块并行），点集只定位不再重搜
            async let c: Void = loadExtras()
            if item.isTV { await loadSeasons() }
            _ = await c
            async let a: Void = matchEmby()
            async let b: Void = matchModules()
            _ = await (a, b)
        }
        // 不挂 matches/selectedEpisode 的 onChange 抢跑：自动播只在
        // 两路匹配都完成、或首载集数选定后由 tryAutoPlay 判定一次
        .onDisappear { matchTask?.cancel() }
    }


    @ViewBuilder
    private var tmdbWindow: some View {
        if let play = inlineModulePlayback {
            PlayerPage(module: play.module, detail: play.detail, source: play.source,
                       episode: play.episode, sourceItem: play.item, inlineEmbedded: true,
                       controlsSource: controlsSource,
                       forceResumeSeconds: tmdbForceSeconds(episodeName: play.episode.name),
                       historyOrigin: HistoryOrigin(kind: "tmdb", id: String(item.id),
                                                    title: item.displayTitle,
                                                    poster: item.poster_path,
                                                    mediaType: item.isTV ? "tv" : "movie"),
                       onFullscreenChange: { playerFullscreen = $0 })
                .id("tmdb|" + play.module.id + "|" + play.detail.id + "|" + play.source.id + "|" + play.episode.id)
                // 不 clipped：顶栏投屏/弹幕 offset 进黑顶带与返回平齐，裁了看不见点不到
                .background(Color.black)
        } else if let em = inlineEmbyPlayback {
            EmbyDirectPlayView(server: em.server, item: em.item,
                               focusSeason: selectedSeason,
                               focusEpisode: selectedEpisode?.episode_number ?? resumeEpisodeNumber,
                               forceResumeSeconds: tmdbForceSeconds(episodeName: selectedEpisode.map { "第\($0.episode_number)集" } ?? ""),
                               historyOrigin: HistoryOrigin(kind: "tmdb", id: String(item.id),
                                                            title: item.displayTitle,
                                                            poster: item.poster_path,
                                                            mediaType: item.isTV ? "tv" : "movie"),
                               inlineEmbedded: true,
                               controlsSource: controlsSource,
                               onFullscreenChange: { playerFullscreen = $0 })
                .id("tmdb-emby|" + em.server.id + "|" + em.item.Id + "|\(selectedSeason)|\(selectedEpisode?.episode_number ?? 0)")
                // 不 clipped：顶栏投屏/弹幕 offset 进黑顶带与返回平齐，裁了看不见点不到
                .background(Color.black)
        } else {
            UnifiedDetailWindow(
                posterURL: item.backdrop_path.map { "https://image.tmdb.org/t/p/w1280" + $0 } ?? item.posterURL,
                playLabel: episodesLoading ? "加载集数中…"
                    : (firstPlayable != nil || !embyMatches.isEmpty ? "播放"
                       : (matching ? "匹配资源中…" : "暂无资源")),
                canPlay: firstPlayable != nil || !embyMatches.isEmpty,
                onPlay: { startFirstPlayable() })
        }
    }

    // 进详情自动播（用户定版不分单集剧集）：等模块+Emby 匹配都完成、
    // 集数选定后才播续播/首集（首个匹配就播会抢跑低画质/错线路）；
    // 只自动一次，用户手动选集/停/换集后不抢。
    // selectedEpisode 为 nil 不挡死：集数已加载完仍无选中（无集数数据）
    // 时按首集/电影候选播，集数还在加载才等。
    /// 历史同名条目（标题带「 · 集名」后缀，旧版 exact 等于 displayTitle
    /// 恒对不上）：归一标题对位，取最近一条带 progressKey 的
    private var historyEntry: HistoryEntry? {
        let target = HistoryStore.normTitle(item.displayTitle)
        return HistoryStore.shared.entries.first {
            $0.progressKey != nil && HistoryStore.normTitle($0.title) == target
        }
    }
    private var historyExactSeconds: Int {
        // 普通进详情关「记住进度」不强套历史秒数；继续观看带入秒数不受门控
        guard UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true
        else { return 0 }
        return historyEntry.map { HistoryStore.shared.exactProgressSeconds($0) } ?? 0
    }
    /// force 秒数只套续播集：继续观看带入优先，其次历史 exact；
    /// 手动选到别的集不串秒数，电影单集直接套
    private func tmdbForceSeconds(episodeName: String) -> Int {
        let seconds = resumeSeconds > 0 ? resumeSeconds : historyExactSeconds
        guard seconds > 0 else { return 0 }
        guard item.isTV else { return seconds }
        guard let target = resumeEpisodeNumber else { return 0 }
        if let sel = selectedEpisode, sel.episode_number != target { return 0 }
        let n = DanmakuTitle.episodeNumber(in: episodeName)
        return (n == nil || n == target) ? seconds : 0
    }
    private func tryAutoPlay() {
        guard AutoPlayPref.enabled || forcePlay, !didAutoPlay, !manualEpisodePick,
              !matching, !embyMatching,
              inlineModulePlayback == nil, inlineEmbyPlayback == nil,
              !episodesLoading,
              firstPlayable != nil || !embyMatches.isEmpty else { return }
        didAutoPlay = true
        startFirstPlayable()
    }

    private func startFirstPlayable() {
        if let first = firstPlayable {
            // 起播集同步选中集记忆：回 TMDB 详情定位同一集，不回第 1 集
            if let n = DanmakuTitle.episodeNumber(in: first.2.name) {
                UserDefaults.standard.set(n, forKey: "tmdb.selectedEp.\(item.id).\(selectedSeason)")
                if selectedEpisode?.episode_number != n,
                   let hit = episodes.first(where: { $0.episode_number == n }) {
                    selectedEpisode = hit
                }
            }
            inlineEmbyPlayback = nil
            inlineModulePlayback = (first.0, first.3, first.1, first.2, first.4)
        } else if let em = embyMatches.first {
            inlineModulePlayback = nil
            inlineEmbyPlayback = em
        }
    }

    private func selectEpisode(_ ep: TMDBEpisodeInfo) {
        guard selectedEpisode?.id != ep.id else { return }
        // 点集只过滤已匹配资源，不清空不全量重搜（旧版每点一集重搜全部模块，慢且闪空）
        // 未起播时手动选集只定位、不触发自动播；已在播时换集照常
        if inlineModulePlayback == nil && inlineEmbyPlayback == nil {
            manualEpisodePick = true
        }
        selectedEpisode = ep
        // 已在本窗播放时选集直接换集，不跳页；未起播只定位资源
        if inlineModulePlayback != nil || inlineEmbyPlayback != nil {
            startFirstPlayable()
        }
        UserDefaults.standard.set(ep.episode_number,
                                  forKey: "tmdb.selectedEp.\(item.id).\(selectedSeason)")
    }

    // 大播放键目标：选集时按集号在全部匹配里找，对不上不回退第 1 集错位播放
    private var firstPlayable: (JSModule, DetailResult.Source, DetailResult.Episode, DetailResult, Item)? {
        if episodesLoading { return nil }
        // 继续观看/历史原线路原集优先于画质择优：换线后 exact key 对不上、
        // 秒数靠 force 兜底，但集/线能对回原样就不换
        if let key = resumeKey ?? historyEntry?.progressKey {
            let parts = key.split(separator: "|", maxSplits: 4).map(String.init)
            if parts.count == 5 {
                for match in matches where match.0.id == parts[0] {
                    for source in match.1.sources where source.id == parts[2] {
                        if let ep = source.episodes.first(where: {
                            $0.id == parts[3] || $0.name == parts[4]
                        }), selectedEpisode == nil
                            || DanmakuTitle.episodeNumber(in: ep.name) == selectedEpisode?.episode_number
                            || !item.isTV {
                            return (match.0, source, ep, match.1, match.2)
                        }
                    }
                }
            }
        }
        // 同集多清晰度全量候选，播放行默认最高画质变体（线路名+集名分桶，画质优先）
        var best: (drive: Int, rank: Int, format: Int, size: Double, value: (JSModule, DetailResult.Source, DetailResult.Episode, DetailResult, Item))?
        for match in matches {
            for source in match.1.sources {
                let eps: [DetailResult.Episode]
                if let sel = selectedEpisode {
                    eps = EpisodeMatcher.matchAll(source.episodes, number: sel.episode_number)
                } else if item.isTV, let rn = resumeEpisodeNumber {
                    // TMDB 集数没拉到（无 Key/断网）也按续播集号对位，不回第 1 集
                    eps = EpisodeMatcher.matchAll(source.episodes, number: rn)
                } else if item.isTV {
                    eps = Array(source.episodes.prefix(1))
                } else {
                    eps = source.episodes   // 电影多版本全量候选选最高画质
                }
                for ep in eps {
                    let drive = NetdiskLinePrefs.driveRank(lineName: source.name)
                    let rank = NetdiskLinePrefs.qualityRank(text: source.name + " " + ep.name)
                    let format = QualityBucket.formatRank(source.name + " " + ep.name)
                    let size = QualityBucket.parseSize(ep.name)
                    if best == nil || drive < best!.drive
                        || (drive == best!.drive && rank < best!.rank)
                        || (drive == best!.drive && rank == best!.rank && format < best!.format)
                        || (drive == best!.drive && rank == best!.rank && format == best!.format && size > best!.size) {
                        best = (drive, rank, format, size, (match.0, source, ep, match.1, match.2))
                    }
                }
            }
        }
        return best?.value
    }

    // 续播集号：继续观看带入 key 优先，其次本页选中记忆，其次历史条目
    private var resumeEpisodeNumber: Int? {
        if let key = resumeKey,
           let last = key.split(separator: "|").last.map(String.init),
           let n = DanmakuTitle.episodeNumber(in: last) { return n }
        let saved = UserDefaults.standard.integer(forKey: "tmdb.selectedEp.\(item.id).\(selectedSeason)")
        if saved > 0 { return saved }
        guard let key = historyEntry?.progressKey,
              let last = key.split(separator: "|").last.map(String.init) else { return nil }
        if let n = DanmakuTitle.episodeNumber(in: last) { return n }
        if (key.hasPrefix("emby|") || key.hasPrefix("cat|")), let idx = Int(last) {
            return idx + 1
        }
        return nil
    }
    private var resumeSeasonNumber: Int? {
        guard let key = resumeKey ?? historyEntry?.progressKey,
              let last = key.split(separator: "|").last.map(String.init) else { return nil }
        if let r = last.range(of: #"(?i)S(\d{1,2})E\d"#, options: .regularExpression) {
            return Int(last[r].dropFirst().prefix(while: { $0.isNumber }))
        }
        return DetailView.seasonNumber(in: last)
    }

    private var ratingRow: some View {
        DetailRatingRow(primaryLabel: "TMDB", primaryValue: item.vote_average,
                        primarySuffix: item.vote_count.map { " · \($0) 票" } ?? "")
    }

    // 选集后的资源按画质分组（4K/1080P/720P/其他），每组横滚全量可见，不截断
    private struct ResourceEntry: Identifiable {
        var id: String
        var module: JSModule
        var detail: DetailResult
        var item: Item
        var source: DetailResult.Source
        var episode: DetailResult.Episode
        var bucket: String
    }
    private var resourceEntries: [ResourceEntry] {
        if episodesLoading { return [] }
        var out: [ResourceEntry] = []
        var seen = Set<String>()
        for match in matches {
            for source in match.1.sources {
                let eps: [DetailResult.Episode]
                if let sel = selectedEpisode {
                    // 复数对位：同集多清晰度变体全量进资源区，各按自己名称分画质桶；
                    // 集数不足/对不上跳过该线路，不展开全部集数错位刷屏
                    eps = EpisodeMatcher.matchAll(source.episodes, number: sel.episode_number)
                } else {
                    eps = source.episodes
                }
                for ep in eps {
                    // 带 match 条目 id+详情 id+集名：同模块多条目/同集多变体 id 不撞；
                    // 去重只去完全相同条目（同线路同 id 同名），不同清晰度保留
                    let entryId = "\(match.0.id)|\(match.2.id)|\(match.1.id)|\(source.id)|\(ep.id)|\(ep.name)"
                    guard seen.insert(entryId).inserted else { continue }
                    out.append(ResourceEntry(
                        id: entryId,
                        module: match.0, detail: match.1, item: match.2,
                        source: source, episode: ep,
                        bucket: QualityBucket.bucket(source.name + " " + ep.name)))
                }
            }
        }
        // 全量变体收集，分组择优在 resourceSection 按档位组内做；
        // 电视剧未选集时 out 是全部集数，section 不分组截断
        return out
    }
    private var resourceSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if episodesLoading {
                // 切季加载期只骨架：旧季资源不展开、全部集数不刷屏，集数到齐按选中集过滤
                EpisodeGridSkeleton()
            }
            // 资源横排：同源多线路合并一张卡，点开选线路（无精选截断）
            // 画质筛选 chip（借 Rex 形态）：只显实际有的档
            let presentBuckets = QualityBucket.order.filter { b in
                resourceEntries.contains { $0.bucket == b }
            }
            if presentBuckets.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(["全部"] + presentBuckets, id: \.self) { b in
                            Button { qualityFilter = b } label: {
                                HStack(spacing: 4) {
                                    if qualityFilter == b {
                                        Image(systemName: "checkmark").font(.caption.bold())
                                    }
                                    Text(b)
                                }
                                .font(.subheadline.weight(qualityFilter == b ? .bold : .regular))
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                .background(qualityFilter == b ? Theme.selectedBg : Theme.card,
                                            in: Capsule())
                                .foregroundStyle(qualityFilter == b ? Theme.selectedFg : .primary)
                            }
                            .buttonStyle(PressableButtonStyle())
                        }
                    }
                    .padding(.trailing, 4)
                }
            }
            let filteredEntries = qualityFilter == "全部"
                ? resourceEntries
                : resourceEntries.filter { $0.bucket == qualityFilter }
            if !filteredEntries.isEmpty || !embyMatches.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 10) {
                        // 资源统一一排：Emby 卡与模块卡同排，Emby 直接点播不进二级页
                        ForEach(embyMatches, id: \.1.Id) { em in
                            Button {
                                inlineModulePlayback = nil
                                inlineEmbyPlayback = em
                            } label: {
                                DetailResourceCard(icon: "server.rack",
                                                   title: em.0.name,
                                                   subtitle: em.1.Name,
                                                   detail: "Emby",
                                                   badgeText: em.1.Name,
                                                   isPlaying: inlineEmbyPlayback?.item.Id == em.1.Id)
                            }
                            .buttonStyle(PressableButtonStyle())
                        }
                        // 同源多线路合并一张卡（同名不同 id 模块亦合并，
                        // 不出两张 CN影院），点开选线路；与豆瓣同卡
                        ForEach(Array(Dictionary(grouping: filteredEntries, by: { $0.module.name }).values)
                            .sorted { ($0.first?.module.name ?? "") < ($1.first?.module.name ?? "") },
                            id: \.first!.module.name) { entries in
                            Button { linePickerModuleId = entries[0].module.name } label: {
                                DetailResourceCard(
                                    title: entries[0].module.name,
                                    subtitle: entries[0].item.title,
                                    detail: "\(entries.count) 条线路 · 点开选线路",
                                    badgeText: entries[0].bucket + " " + entries[0].source.name,
                                    isPlaying: inlineModulePlayback?.module.name == entries[0].module.name)
                            }
                            .buttonStyle(PressableButtonStyle())
                        }
                    }
                    .padding(.trailing, 4)
                }
                .fullScreenCover(item: Binding(
                    get: { linePickerModuleId.map { LinePickerId(id: $0) } },
                    set: { linePickerModuleId = $0?.id })) { picker in
                    NavigationStack {
                        List {
                            ForEach(filteredEntries.filter { $0.module.name == picker.id }) { entry in
                                Button {
                                    inlineEmbyPlayback = nil
                                    inlineModulePlayback = (entry.module, entry.detail,
                                                            entry.source, entry.episode, entry.item)
                                    if let n = DanmakuTitle.episodeNumber(in: entry.episode.name) {
                                        UserDefaults.standard.set(n, forKey: "tmdb.selectedEp.\(item.id).\(selectedSeason)")
                                    }
                                    linePickerModuleId = nil
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Text(entry.source.name.isEmpty ? entry.module.name : entry.source.name)
                                            if inlineModulePlayback?.module.id == entry.module.id
                                                && inlineModulePlayback?.source.id == entry.source.id {
                                                Label("正在播放", systemImage: "waveform")
                                                    .font(.caption.bold()).foregroundStyle(Theme.accent)
                                            }
                                        }
                                        Text(entry.episode.name).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .navigationTitle(picker.id)
                        .navigationBarTitleDisplayMode(.inline)
                        // 根页返回进工具栏，不穿透推入页双箭头
                        .coverRootBack()
                    }
                    .presentationDetents([.medium, .large])
                }
            }
        }
    }

    private var castSection: some View {
        Group {
            if !cast.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("演员").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 18) {
                            ForEach(cast) { member in
                                NavigationLink { PersonView(name: member.name, personId: member.id) } label: {
                                    VStack(spacing: 8) {
                                        ZStack {
                                            Circle().fill(Color.gray.opacity(0.15)).frame(width: 76, height: 76)
                                            if let path = member.profile_path {
                                                PosterImage(urlString: "https://image.tmdb.org/t/p/w185" + path)
                                                    .frame(width: 76, height: 76)
                                                    .clipShape(Circle())
                                            } else {
                                                CastInitialAvatar(name: member.name)
                                            }
                                        }
                                        Text(member.name).font(.caption).foregroundStyle(.primary)
                                            .lineLimit(2).frame(width: 84)
                                        if let ch = member.character, !ch.isEmpty {
                                            Text(ch).font(.caption2).foregroundStyle(.secondary)
                                                .lineLimit(1).frame(width: 84)
                                        }
                                    }
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                        .padding(.trailing, 4)
                    }
                }
            }
        }
    }

    private var stillsSection: some View {
        Group {
            let urls = stills.isEmpty ? episodes.compactMap { $0.stillURL } : stills
            if !urls.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("剧照").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(Array(urls.enumerated()), id: \.offset) { _, url in
                                PosterImage(urlString: url)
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

    private func loadExtras() async {
        let kind = item.isTV ? "tv" : "movie"
        async let credits: TMDBCreditsResponse? = tmdbGet("\(kind)/\(item.id)/credits")
        async let images: TMDBImagesResponse? = tmdbGet("\(kind)/\(item.id)/images")
        let c = await credits
        cast = (c?.cast ?? []).sorted { ($0.order ?? 999) < ($1.order ?? 999) }
        let im = await images
        stills = (im?.backdrops ?? []).compactMap { $0.file_path }
            .map { "https://image.tmdb.org/t/p/w780" + $0 }
    }

    private func tmdbGet<T: Decodable>(_ path: String) async -> T? {
        var comps = URLComponents(string: "https://api.themoviedb.org/3/" + path)!
        comps.queryItems = [URLQueryItem(name: "api_key", value: tmdbKey),
                            URLQueryItem(name: "language", value: "zh-CN")]
        guard let url = comps.url,
              let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    private func loadSeasons() async {
        let d: TMDBTVDetail? = await tmdbGet("tv/\(item.id)")
        seasons = (d?.seasons ?? []).filter { $0.season_number > 0 }
        // 继续观看带入季号优先定位，不回第 1 季错集
        if let rs = resumeSeasonNumber, seasons.contains(where: { $0.season_number == rs }) {
            selectedSeason = rs
        } else {
            selectedSeason = seasons.first?.season_number ?? 1
        }
        await loadEpisodes(initial: true)
    }
    private func loadEpisodes(initial: Bool = false) async {
        seasonGen += 1
        let gen = seasonGen
        episodesLoaded = false
        let d: TMDBSeasonDetail? = await tmdbGet("tv/\(item.id)/season/\(selectedSeason)")
        guard gen == seasonGen else { return }
        episodes = d?.episodes ?? []
        episodesLoaded = true
        // 默认选中续播/上次集，无则第 1 集：未选集时资源只显该集，不展开全部集数刷屏
        if selectedEpisode == nil || !episodes.contains(where: { $0.id == selectedEpisode?.id }) {
            selectedEpisode = resumeEpisodeNumber.flatMap { n in
                episodes.first { $0.episode_number == n }
            } ?? episodes.first
        }
        // 首载选定集后判定自动播（匹配可能已先完成）；手动切季不走这里
        if initial { tryAutoPlay() }
    }

    private func matchEmby() async {
        let gen = matchGen
        defer {
            if gen == matchGen { embyMatching = false; tryAutoPlay() }
        }
        guard MatchScope.includesEmby() else { return }
        var found = 0, total = 0
        for server in embyStore.servers {
            let client = EmbyClient(server: server)
            // TMDB ID 精确匹配优先（Emby 刮削带 ProviderIds.Tmdb）
            var items = ((try? await client.byTmdbId(item.id)) ?? []).filter { ($0.type == "Series") == item.isTV }
            total += items.count
            if items.isEmpty {
                // 空名不发空搜索；归一为空时 hasPrefix("") 恒真会全命中，必须挡。
                // 1 字正名只认 exact，前缀放宽两侧都须 >=2 字
                let title = item.displayTitle.trimmingCharacters(in: .whitespaces)
                let target = normalize(title)
                let searched = target.isEmpty ? []
                    : ((try? await client.search(title)) ?? [])
                total += searched.count
                items = searched.filter {
                    let n = normalize($0.Name)
                    if n == target { return !target.isEmpty }
                    guard n.count >= 2, target.count >= 2 else { return false }
                    return n.hasPrefix(target) || target.hasPrefix(n)
                }
                if !item.year.isEmpty {
                    items = items.filter { $0.ProductionYear == nil || abs(($0.ProductionYear ?? 0) - (Int(item.year) ?? 0)) <= 1 }
                }
            }
            guard gen == matchGen else { return }
            for it in items where !embyMatches.contains(where: { $0.0.id == server.id && $0.1.Id == it.Id }) {
                embyMatches.append((server, it)); found += 1
            }
        }
        if gen == matchGen { embyDiag = "Emby 搜到 \(total) 条，对上 \(found) 条" }
    }

    private var metaLine: String {
        var parts: [String] = []
        if !item.year.isEmpty { parts.append(item.year) }
        if let v = item.vote_average, v > 0 { parts.append(String(format: "★ %.1f", v)) }
        return parts.joined(separator: " · ")
    }

    private func normalize(_ t: String) -> String {
        // 去标点/季后缀差异：Emby 名常带「第X季/Season X/:副标题」与 TMDB 名不一致致匹配不到
        var s = t.lowercased()
        for sep in ["：", ":", "·", "-", "—", "(", "（"] {
            if let r = s.range(of: sep) { s = String(s[..<r.lowerBound]) }
        }
        return s.components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }

    private var scopedModuleCount: Int {
        store.enabledModules.filter {
            MatchScope.includes(moduleId: $0.id) && $0.supportSearch != false
        }.count
    }
    private func matchModules() async {
        searchedModules = 0
        let enabled = store.enabledModules.filter {
            MatchScope.includes(moduleId: $0.id) && $0.supportSearch != false
        }
        let gen = matchGen
        // 空名不向全模块发空搜索
        let title = item.displayTitle.trimmingCharacters(in: .whitespaces)
        guard !enabled.isEmpty, !title.isEmpty else {
            if gen == matchGen { matching = false; tryAutoPlay() }
            return
        }
        matching = true
        let year = item.year
        let normalizeTitle = normalize(title)
        await slidingWindowSearch(modules: enabled) { module in
            let t0 = Date()
            let host = ModuleHost(module: module)
            let cold = MatchLatency.isCold(module)
            if Task.isCancelled { return nil as (JSModule, DetailResult, Item)? }
            guard let r: ListResult = try? await host.call(
                "search", params: ["keyword": title, "page": 1, "extra": [:]],
                timeout: MatchLatency.searchTimeout(module))
            else {
                // 超时/失败沉底；py 冷启动、取消不沉底
                MatchLatency.recordSearch(module, seconds: 12, wasCold: cold,
                                          cancelled: Task.isCancelled)
                return nil as (JSModule, DetailResult, Item)?
            }
            // detail 试探耗时一并记账（旧版只记 search，detail 慢源不沉底）：
            // 统一在出口按 t0 总耗时记一次
            func norm(_ t: String) -> String {
                var v = t.lowercased()
                for sep in ["：", ":", "·", "-", "—", "(", "（"] {
                    if let r = v.range(of: sep) { v = String(v[..<r.lowerBound]) }
                }
                return v.components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
            }
            // 长度守卫：归一为空挡掉（contains("") 恒真）；1 字正名 exact
            // 不误杀，只挡 loose 放宽（两侧都 >=2 字才算包含）
            guard !normalizeTitle.isEmpty else {
                MatchLatency.recordSearch(module,
                    seconds: Date().timeIntervalSince(t0), wasCold: cold,
                    cancelled: Task.isCancelled)
                return nil
            }
            // 共用清洗（与豆瓣同一份）：未找到占位/解说预告等
            // 非正片标题/状态/类型/简介全查，不占卡不试 detail
            let cleanItems = r.items.filter {
                MatchItemCleaner.isUsable($0, targetTitle: title)
            }
            // 相关性共用判定（与豆瓣同一份）：正名开头才算，
            // 长句埋词对不上不试 detail 不占卡
            let exact = cleanItems.filter {
                MatchItemCleaner.relevance(candidateTitle: $0.title,
                                           targetTitle: title) == 0
            }
            let loose = cleanItems.filter {
                MatchItemCleaner.relevance(candidateTitle: $0.title,
                                           targetTitle: title) == 1
            }
            // 年份作排序键不硬拒：同名翻拍年份近者先试，无年份居中
            func yearRank(_ it: Item) -> Int {
                // Item 无 year 字段：从标题/状态/简介里抠 4 位年份作排序参考
                let text = it.title + " " + (it.status ?? "") + " " + (it.summary ?? "")
                let iy = text.range(of: #"(19|20)\d{2}"#, options: .regularExpression)
                    .flatMap { Int(text[$0]) }
                guard let y = Int(year), let iy else { return 1 }
                return abs(iy - y) <= 1 ? 0 : 2
            }
            // exact 封顶试 6 条（年份近者先；旧版全试，同名多条时 detail
            // 串行试探无上限拖死匹配），loose 按年份+接近度排序后试 3 条
            let looseSorted = loose.sorted {
                let a = yearRank($0), b = yearRank($1)
                if a != b { return a < b }
                return abs(norm($0.title).count - normalizeTitle.count)
                    < abs(norm($1.title).count - normalizeTitle.count)
            }
            var found: (JSModule, DetailResult, Item)? = nil
            // 同源同剧变体去重后再试（exact 在前、loose 在后合并
            // 去重防年份变体两边各试一次），总封顶 9
            let trial = MatchItemCleaner.dedupeCap(
                exact.sorted(by: { yearRank($0) < yearRank($1) })
                    + looseSorted, cap: 9) { $0 }
            for hit in trial {
                if Task.isCancelled { break }
                var params: [String: Any] = ["itemId": hit.id, "extra": [:]]
                params["ref"] = hit.ref?.foundation ?? [:]
                // 首线路集空不算命中：须有任一线路带集，继续试下一条
                guard let detail: DetailResult = try? await host.call("detail", params: params, timeout: 8),
                      detail.sources.contains(where: { !$0.episodes.isEmpty })
                else { continue }
                found = (module, detail, hit)
                break
            }
            MatchLatency.recordSearch(module,
                seconds: Date().timeIntervalSince(t0), wasCold: cold,
                cancelled: Task.isCancelled)
            return Task.isCancelled ? nil : found
        } onResult: { _, result in
            guard gen == matchGen else { return }
            searchedModules += 1
            if let result, !matches.contains(where: { $0.0.id == result.0.id && $0.2.id == result.2.id }) {
                matches.append(result)
            }
        }
        if gen == matchGen { matching = false; tryAutoPlay() }
    }
}

// MARK: - 待看
final class WatchlistStore: ObservableObject {
    static let shared = WatchlistStore()
    @Published var titles: [String] = []
    // TMDB 条目整存，待看页可点进详情；旧版只存标题字符串点不动
    @Published var items: [TMDBItem] = []
    struct ModuleEntry: Codable, Identifiable {
        var moduleId: String
        var item: Item
        var id: String { moduleId + "|" + item.id }
    }
    @Published var moduleEntries: [ModuleEntry] = []
    init() {
        titles = UserDefaults.standard.stringArray(forKey: SettingsKey.watchlist) ?? []
        // 损坏数据保留备份键，不静默当空覆盖
        if let data = UserDefaults.standard.data(forKey: "watchlist.items.v1") {
            if let decoded = try? JSONDecoder().decode([TMDBItem].self, from: data) {
                items = decoded
            } else {
                UserDefaults.standard.set(data, forKey: "watchlist.items.v1.corrupt")
            }
        }
        if let data = UserDefaults.standard.data(forKey: "watchlist.module.v1") {
            if let decoded = try? JSONDecoder().decode([ModuleEntry].self, from: data) {
                moduleEntries = decoded
            } else {
                UserDefaults.standard.set(data, forKey: "watchlist.module.v1.corrupt")
            }
        }
        // 存量去重：同标题三份只留一份（模块条目优先，其次 TMDB，旧标题最后）
        var seen = Set<String>()
        moduleEntries = moduleEntries.filter { seen.insert($0.item.title).inserted }
        items = items.filter { seen.insert($0.displayTitle).inserted }
        titles = titles.filter { seen.insert($0).inserted }
    }
    // 同片身份按标题统一：三份存储同标题只留一份，收藏钮点按能熄灭
    private func purgeTitle(_ t: String, keepingModule: Bool = false) {
        titles.removeAll { $0 == t }
        items.removeAll { $0.displayTitle == t }
        if !keepingModule { moduleEntries.removeAll { $0.item.title == t } }
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: "watchlist.items.v1")
        }
        saveModuleEntries()
    }
    func contains(_ t: String) -> Bool {
        titles.contains(t) || items.contains { $0.displayTitle == t }
            || moduleEntries.contains { $0.item.title == t }
    }
    func toggleItem(_ item: TMDBItem) {
        // 已收藏（任一存储同标题）→ 全部移除熄灭；未收藏 → 只存这一份
        if contains(item.displayTitle) {
            purgeTitle(item.displayTitle)
        } else {
            items.insert(item, at: 0)
            if let data = try? JSONEncoder().encode(items) {
                UserDefaults.standard.set(data, forKey: "watchlist.items.v1")
            }
        }
    }
    func remove(at offsets: IndexSet) {
        titles.remove(atOffsets: offsets)
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
    }
    func containsModule(moduleId: String, item: Item) -> Bool {
        moduleEntries.contains { $0.moduleId == moduleId && $0.item.id == item.id }
    }
    func toggleModule(moduleId: String, item: Item) {
        // 点亮判定含同标题 TMDB/旧标题条目，点按必须同口径全移除，否则熄不掉
        if contains(item.title) {
            purgeTitle(item.title)
        } else {
            moduleEntries.insert(ModuleEntry(moduleId: moduleId, item: item), at: 0)
            saveModuleEntries()
        }
    }
    // 显式置位（Emby 双写同步用）：on 时同标题只留这一份，off 时全移除
    func setModule(moduleId: String, item: Item, on: Bool) {
        purgeTitle(item.title)
        if on {
            moduleEntries.insert(ModuleEntry(moduleId: moduleId, item: item), at: 0)
            saveModuleEntries()
        }
    }
    func removeModuleEntries(at offsets: IndexSet) {
        moduleEntries.remove(atOffsets: offsets)
        saveModuleEntries()
    }
    private func saveModuleEntries() {
        if let data = try? JSONEncoder().encode(moduleEntries) {
            UserDefaults.standard.set(data, forKey: "watchlist.module.v1")
        }
    }
    func removeItems(at offsets: IndexSet) {
        items.remove(atOffsets: offsets)
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: "watchlist.items.v1")
        }
    }
}

struct WatchlistView: View {
    @ObservedObject var watchlist = WatchlistStore.shared
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    var body: some View {
        // 只从首页推入：不套 NavigationStack（嵌套栈吞系统返回、
        // 详情再推一层回不到待看），直接用外层栈
            ZStack {
                Theme.bg.ignoresSafeArea()
                if watchlist.titles.isEmpty && watchlist.items.isEmpty && watchlist.moduleEntries.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "bookmark").font(.system(size: 44))
                            .foregroundStyle(Theme.accent)
                        Text("待看是空的").font(.title3.bold())
                        Text("在首页详情里点「加入待看」").font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    List {
                        ForEach(watchlist.items) { item in
                            NavigationLink { TMDBDetailView(item: item) } label: {
                                HStack(spacing: 12) {
                                    PosterImage(urlString: item.posterURL)
                                        .frame(width: 44, height: 62)
                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.displayTitle).font(.headline).lineLimit(2)
                                        Text(item.year).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .listRowBackground(Color.clear)
                        }
                        .onDelete { watchlist.removeItems(at: $0) }
                        ForEach(watchlist.moduleEntries) { entry in
                            if entry.moduleId.hasPrefix("emby|"),
                               let server = embyStore.servers.first(where: { "emby|" + $0.id == entry.moduleId }) {
                                // Emby 收藏：moduleId 存 emby|serverId，点回 Emby 详情；
                                // 海报地址现拼不落盘（不存带 token 的 URL）
                                NavigationLink {
                                    EmbyDetailView(server: server,
                                                   item: EmbyItem(Id: entry.item.id, Name: entry.item.title,
                                                                  type: { if case .string(let t)? = entry.item.ref { return t }; return nil }()))
                                } label: {
                                    HStack(spacing: 12) {
                                        PosterImage(urlString: "\(EmbyClient(server: server).normalizedBase)/Items/\(entry.item.id)/Images/Primary?maxWidth=200&api_key=\(server.token)")
                                            .frame(width: 44, height: 62)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(entry.item.title).font(.headline).lineLimit(2)
                                            Text(server.name).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .listRowBackground(Color.clear)
                            } else if entry.moduleId.hasPrefix("cat|"),
                               let parsed = CatSite.fromHistory(moduleId: entry.moduleId, currentBase: "") {
                                // 猫源收藏：moduleId 存 cat 历史格式，点回猫源详情
                                NavigationLink {
                                    CatDetailView(base: parsed.base, site: parsed.site,
                                                  item: CatItem(vod_id: entry.item.id, vod_name: entry.item.title,
                                                                vod_pic: entry.item.poster, vod_remarks: nil,
                                                                vod_year: nil, vod_content: nil,
                                                                vod_play_from: nil, vod_play_url: nil))
                                } label: {
                                    HStack(spacing: 12) {
                                        PosterImage(urlString: entry.item.poster, baseURL: parsed.base)
                                            .frame(width: 44, height: 62)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(entry.item.title).font(.headline).lineLimit(2)
                                            Text(parsed.site.name).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .listRowBackground(Color.clear)
                            } else if let module = store.modules.first(where: { $0.id == entry.moduleId }), store.isModuleEnabled(module) {
                                NavigationLink { DetailView(module: module, item: entry.item) } label: {
                                    HStack(spacing: 12) {
                                        PosterImage(urlString: entry.item.poster, module: module)
                                            .frame(width: 44, height: 62)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(entry.item.title).font(.headline).lineLimit(2)
                                            Text(module.name).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .listRowBackground(Color.clear)
                            } else {
                                Text(entry.item.title).listRowBackground(Color.clear)
                            }
                        }
                        .onDelete { watchlist.removeModuleEntries(at: $0) }
                        ForEach(watchlist.titles, id: \.self) { t in
                            Text(t).listRowBackground(Color.clear)
                        }
                        .onDelete { watchlist.remove(at: $0) }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("待看")
            .navigationBarTitleDisplayMode(.inline)
    }
}

// 掩码输入框：SecureField 会禁用第三方输入法（iOS 密码框限制），
/// 改 TextField + 圆点遮罩，输入法自由切换，值不直接露屏。
struct MaskedField: View {
    let placeholder: String
    @Binding var text: String
    var revealed = false
    init(_ placeholder: String, text: Binding<String>, revealed: Bool = false) {
        self.placeholder = placeholder
        self._text = text
        self.revealed = revealed
    }
    var body: some View {
        TextField(placeholder, text: $text)
            .foregroundStyle(revealed || text.isEmpty ? Color.primary : Color.clear)
            .overlay(alignment: .leading) {
                if !revealed && !text.isEmpty {
                    Text(String(repeating: "•", count: min(text.count, 24)))
                        .lineLimit(1).allowsHitTesting(false)
                }
            }
            .textInputAutocapitalization(.never)
    }
}

// MARK: - 环境变量页（媒体库左上直达）
// 0.3.113：数据源=声明∪锚定引用补扫（Python 模块与补扫键都有填写行，
// 含 javdb_user/pass）；按 canonical 单槽去重，账号键只读状态不生成
// 可填副本行（双槽分叉断源）；待授权与逐模块授权清单可审计可撤销。
struct EnvVarsView: View {
    // 设置页推入时 true：用外层栈+系统返回，不套栈不显完成；
    // 点播源 cover 呈现时 false：自带栈+完成出口
    var embeddedInStack = false
    @EnvironmentObject var store: ModuleStore
    @Environment(\.dismiss) var dismiss
    @State private var customKeys: [String] =
        UserDefaults.standard.stringArray(forKey: "env.customKeys") ?? []
    @State private var showAdd = false
    @State private var newKey = ""
    @State private var newValue = ""
    @State private var addError: String?

    private struct ModuleRequests {
        var module: JSModule
        var requests: [EnvAccess.Request]
    }
    // 快照一次算完（0.3.120 卡死修）：旧版计算属性 body 每求值一遍
    // 就对全部模块重扫代码（pending/plain/account/清单各算一遍），
    // 200+ 模块点变量卡死打不开。现后台算一次存 @State，body 只读
    // 快照；EnvAccess 另有扫描缓存，二次打开直接命中。
    @State private var moduleRequests: [ModuleRequests] = []
    @State private var requestsLoaded = false
    /// 待授权：未真注入且未被拒绝的请求（更新新键/存量期限到/
    /// 换源账清空/nil 未建账全算），不注入等点选
    private var pending: [(module: JSModule, request: EnvAccess.Request)] {
        moduleRequests.flatMap { mr in
            mr.requests.filter { r in
                !EnvAccess.isGranted(module: mr.module,
                                     canonical: r.canonical)
                    && !(mr.module.envDenied ?? []).contains(r.canonical)
            }.map { (mr.module, $0) }
        }
    }
    /// 非账号键单槽行：canonical → 来源标注（声明/引用补扫/模块名）
    private var plainKeyRows: [(key: String, sources: [String])] {
        var map: [String: [String]] = [:]
        for mr in moduleRequests {
            for r in mr.requests where !EnvAccess.isAccountKey(r.canonical) {
                let how = r.provenance.contains("declared") ? "声明" : "引用补扫"
                let label = "\(mr.module.name)（\(how)）"
                if !(map[r.canonical] ?? []).contains(label) {
                    map[r.canonical, default: []].append(label)
                }
            }
        }
        return map.keys.sorted().map { ($0, map[$0] ?? []) }
    }
    /// 账号键只读状态行：canonical → 请求模块名
    private var accountRows: [(key: String, sources: [String])] {
        var map: [String: [String]] = [:]
        for mr in moduleRequests {
            for r in mr.requests where EnvAccess.isAccountKey(r.canonical) {
                if !(map[r.canonical] ?? []).contains(mr.module.name) {
                    map[r.canonical, default: []].append(mr.module.name)
                }
            }
        }
        return map.keys.sorted().map { ($0, map[$0] ?? []) }
    }
    private func grantBinding(_ module: JSModule,
                              _ r: EnvAccess.Request) -> Binding<Bool> {
        Binding(
            get: {
                EnvAccess.isGranted(module: module, canonical: r.canonical)
            },
            set: { store.setEnvGrant(moduleId: module.id,
                                     canonical: r.canonical, granted: $0) })
    }
    var body: some View {
        if embeddedInStack {
            formContent
        } else {
            NavigationStack { formContent }
        }
    }
    private var formContent: some View {
            Form {
                if !requestsLoaded {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("正在扫描模块变量请求…").foregroundStyle(.secondary)
                        }
                    }
                }
                if !pending.isEmpty {
                    Section("待授权（新增请求/存量授权到期/换源，未放行不注入）") {
                        ForEach(Array(pending.enumerated()), id: \.offset) { _, item in
                            Toggle(isOn: grantBinding(item.module, item.request)) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(item.module.name) 请求 \(item.request.canonical)")
                                        .font(.subheadline.bold())
                                    Text(item.request.slots.sorted().joined(separator: "、"))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                if !plainKeyRows.isEmpty {
                    Section("模块变量") {
                        ForEach(plainKeyRows, id: \.key) { entry in
                            EnvValueRow(envKey: entry.key, sources: entry.sources)
                        }
                    }
                }
                if !accountRows.isEmpty {
                    Section("账号变量（账号中心管理，这里只看状态）") {
                        ForEach(accountRows, id: \.key) { entry in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.key).font(.subheadline.bold())
                                    Text("来源：\(entry.sources.joined(separator: "、")) 请求")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(EnvAccess.value(forCanonical: entry.key) == nil
                                     ? "未填" : "已填")
                                    .font(.caption)
                                    .foregroundStyle(
                                        EnvAccess.value(forCanonical: entry.key) == nil
                                        ? .orange : .green)
                            }
                        }
                    }
                }
                Section("自己添加") {
                    // 已有模块行/账号键不在此重复（同键单行，旧版双行分叉）
                    ForEach(customKeys.filter { key in
                        !EnvAccess.isAccountKey(key)
                            && !plainKeyRows.contains(where: { $0.key == key })
                    }, id: \.self) { key in
                        EnvValueRow(envKey: key, sources: ["自己添加"], deletable: true) {
                            customKeys.removeAll { $0 == key }
                            UserDefaults.standard.set(customKeys, forKey: "env.customKeys")
                            SecureStore.remove("env.custom.\(key)")
                        }
                    }
                    Button {
                        newKey = ""; newValue = ""; addError = nil
                        showAdd = true
                    } label: {
                        Label("添加变量", systemImage: "plus.circle.fill")
                    }
                    if let addError {
                        Text(addError).font(.footnote).foregroundStyle(.red)
                    }
                    Text("自己添加的键值，模块以明确引用（$env/ENV.get/environ 等）请求同名变量时注入。账号 Cookie 在账号中心填，这里不重复显示。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if !moduleRequests.isEmpty {
                    Section("逐模块授权清单（哪个模块能读哪个变量）") {
                        ForEach(moduleRequests, id: \.module.id) { mr in
                            DisclosureGroup(mr.module.name
                                + (store.isModuleEnabled(mr.module)
                                   ? "" : "（已停用，不注入）")) {
                                ForEach(mr.requests, id: \.canonical) { r in
                                    Toggle(isOn: grantBinding(mr.module, r)) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(r.canonical)
                                                .font(.subheadline)
                                            Text("\(r.slots.sorted().joined(separator: "、")) · \(EnvAccess.value(forCanonical: r.canonical) == nil ? "未填" : "已填")")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("环境变量")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !embeddedInStack {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
            }
            .alert("添加变量", isPresented: $showAdd) {
                TextField("键名（如 javdb_user）", text: $newKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                MaskedField("值", text: $newValue)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("取消", role: .cancel) {}
                Button("添加") { addCustom() }
            } message: {
                Text("键名只用字母、数字、下划线；值可留空稍后填")
            }
            .task {
                guard !requestsLoaded else { return }
                let modules = store.modules
                let snapshot = await Task.detached(priority: .userInitiated) {
                    modules.map {
                        ModuleRequests(module: $0,
                                       requests: EnvAccess.requests(module: $0))
                    }.filter { !$0.requests.isEmpty }
                }.value
                moduleRequests = snapshot
                requestsLoaded = true
            }
    }
    private func addCustom() {
        let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty,
              key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else {
            addError = "键名不合法：只用字母、数字、下划线"
            return
        }
        if EnvAccess.isAccountKey(key) {
            addError = "账号变量在账号中心填，这里不重复添加"
            return
        }
        if !customKeys.contains(key) {
            customKeys.append(key)
            UserDefaults.standard.set(customKeys, forKey: "env.customKeys")
        }
        if !newValue.isEmpty {
            SecureStore.set(newValue, forKey: "env.custom.\(key)")
        }
        addError = nil
    }
}

// MARK: - 设置
struct EnvValueRow: View {
    let envKey: String
    var sources: [String] = []
    var deletable = false
    var onDelete: (() -> Void)? = nil
    @State private var value = ""
    @State private var revealed = false
    private var hint: String {
        switch envKey {
        case "cf_clearance": return "填 Cloudflare cf_clearance Cookie 值（过验证后从浏览器复制）"
        case "youku": return "填优酷登录 Cookie 整串"
        case "pan115": return "填 115 登录 Cookie 整串（网盘页填过则不用重复）"
        case "quark": return "填夸克登录 Cookie 整串（网盘页填过则不用重复）"
        case "baidu": return "填百度网盘登录 Cookie 整串（网盘页填过则不用重复）"
        case "netease": return "填网易云登录 Cookie 整串（含 MUSIC_U）"
        default: return "模块声明的环境变量，空着模块拿到 null；按模块说明填"
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(envKey).font(.subheadline.bold())
                Spacer()
                if value.isEmpty {
                    Text("未填").font(.caption).foregroundStyle(.orange)
                }
                if deletable {
                    Button(role: .destructive) { onDelete?() } label: {
                        Image(systemName: "trash").font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
                Button {
                    revealed.toggle()
                } label: {
                    Image(systemName: revealed ? "eye.slash" : "eye")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }
            MaskedField(hint, text: $value, revealed: revealed)
                .font(.footnote)
            Text(sources.isEmpty ? "来源：模块请求" : "来源：\(sources.joined(separator: "、"))")
                .font(.caption2).foregroundStyle(.secondary)
            if value.isEmpty {
                Text(hint).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .onAppear { value = SecureStore.get("env.custom.\(envKey)") ?? "" }
        .onChange(of: value) { newValue in
            SecureStore.set(newValue, forKey: "env.custom.\(envKey)")
            // 登记键名供备份/drpy 枚举（值在 Keychain，键名清单留 UD）
            var keys = UserDefaults.standard.stringArray(forKey: "env.customKeys") ?? []
            if !keys.contains(envKey) {
                keys.append(envKey)
                UserDefaults.standard.set(keys, forKey: "env.customKeys")
            }
        }
    }
}



// MARK: - 搜索范围（自动匹配，借映匣形态重写）
// 两种模式：排除未勾选（默认，勾选=参与，旧 match.* 开关口径）/
// 只搜索勾选的（白名单，勾选集合存 match.optin）。
// 控制对象：首页 TMDB 详情页自动匹配播放源（matchModules/matchEmby），
// 不影响点播源手动进模块与全局搜索。
enum MatchScope {
    static var optInMode: Bool {
        UserDefaults.standard.string(forKey: "settings.matchMode") == "optin"
    }
    static var optInIds: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: "match.optin") ?? [])
    }
    static func includes(moduleId: String) -> Bool {
        if optInMode { return optInIds.contains(moduleId) }
        return UserDefaults.standard.object(forKey: "match.module.\(moduleId)") as? Bool ?? true
    }
    static func includesEmby() -> Bool {
        if optInMode { return optInIds.contains("__emby") }
        return UserDefaults.standard.object(forKey: "match.emby") as? Bool ?? true
    }
    static func setIncluded(moduleId: String, _ on: Bool) {
        if optInMode {
            var ids = optInIds
            if on { ids.insert(moduleId) } else { ids.remove(moduleId) }
            UserDefaults.standard.set(Array(ids), forKey: "match.optin")
        } else {
            UserDefaults.standard.set(on, forKey: "match.module.\(moduleId)")
        }
    }
    static func setEmbyIncluded(_ on: Bool) {
        if optInMode {
            var ids = optInIds
            if on { ids.insert("__emby") } else { ids.remove("__emby") }
            UserDefaults.standard.set(Array(ids), forKey: "match.optin")
        } else {
            UserDefaults.standard.set(on, forKey: "match.emby")
        }
    }
}

struct SearchScopeView: View {
    @EnvironmentObject var store: ModuleStore
    @Environment(\.dismiss) var dismiss
    @AppStorage("settings.matchMode") private var matchMode = "exclude"
    @State private var refresh = 0

    private var groups: [(id: String, name: String, modules: [JSModule])] {
        var out: [(String, String, [JSModule])] = []
        for sub in store.subscriptions.sorted(by: { $0.sortOrder < $1.sortOrder }) {
            let mods = store.modules(in: sub)
            if !mods.isEmpty { out.append((sub.id, sub.name, mods)) }
        }
        let standalone = store.modules.filter { m in
            guard let sid = m.subscriptionId else { return true }
            return !store.subscriptions.contains { $0.id == sid }
        }
        if !standalone.isEmpty { out.append(("__standalone", "未分组模块", standalone)) }
        return out
    }
    private var totalCount: Int { store.modules.count + 1 }
    private var includedCount: Int {
        _ = refresh
        // 参与数只计双开关启用模块，禁用订阅不虚报
        return store.enabledModules.filter { MatchScope.includes(moduleId: $0.id) }.count
            + (MatchScope.includesEmby() ? 1 : 0)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("勾选的源参与首页 TMDB 详情页自动匹配与全局搜索，未勾选的不参与；两处共用同一份勾选。点播源里手动进模块不受影响。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Picker("模式", selection: $matchMode) {
                        Text("排除未勾选").tag("exclude")
                        Text("只搜索勾选的").tag("optin")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: matchMode) { _ in refresh += 1 }
                    HStack {
                        Text("搜索范围")
                        Spacer()
                        Text("搜索 \(includedCount)/\(totalCount) 个源")
                            .foregroundStyle(.secondary)
                    }
                }
                Section("源") {
                    scopeRow(title: "Emby", included: MatchScope.includesEmby()) {
                        MatchScope.setEmbyIncluded($0); refresh += 1
                    }
                    ForEach(groups, id: \.id) { group in
                        NavigationLink {
                            Form {
                                Section(group.name) {
                                    ForEach(group.modules) { m in
                                        scopeRow(title: m.name,
                                                 included: MatchScope.includes(moduleId: m.id)) {
                                            MatchScope.setIncluded(moduleId: m.id, $0)
                                            refresh += 1
                                        }
                                    }
                                }
                            }
                            .navigationTitle(group.name)
                            .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            HStack {
                                // 订阅行整组勾选：全勾=勾、部分=横杠、未勾=空框；
                                // 点勾整组勾/取消，点行其余处展开逐模块勾（照旧）
                                let inc = group.modules.filter { MatchScope.includes(moduleId: $0.id) }.count
                                Button {
                                    let target = inc != group.modules.count
                                    for m in group.modules {
                                        MatchScope.setIncluded(moduleId: m.id, target)
                                    }
                                    refresh += 1
                                } label: {
                                    Image(systemName: inc == group.modules.count
                                          ? "checkmark.circle.fill"
                                          : (inc == 0 ? "circle" : "minus.circle.fill"))
                                        .foregroundStyle(inc == 0 ? Color.secondary : Color.accentColor)
                                        .font(.title3)
                                }
                                .buttonStyle(.borderless)
                                Text(group.name).lineLimit(1)
                                Spacer()
                                Text("\(inc)/\(group.modules.count)")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("搜索范围")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func scopeRow(title: String, included: Bool,
                          set: @escaping (Bool) -> Void) -> some View {
        Button {
            set(!included)
        } label: {
            HStack {
                Image(systemName: included ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(included ? Theme.accent : .secondary)
                Text(title).foregroundStyle(.primary).lineLimit(1)
                Spacer()
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 播放设置（借映匣分组形态，只放真能生效的项）
// 不做假开关：画质增强/补帧/SDR转HDR/杜比FEL/翻译引擎/仅WiFi缓存
// 底板无对应能力，未列。开始静音/后台声音/按钮显隐/字幕样式来源语言/
// 默认画质/开始全屏/精细倍速已接线（PlayerPrefs 统一键，三内核同读）。
struct PlaybackSettingsView: View {
    @AppStorage("settings.autoPlayOnDetail") private var autoPlayOnDetail = true
    @AppStorage("settings.autoNextEpisode") private var autoNextEpisode = true
    @AppStorage("settings.adSkip") private var adSkip = true
    @AppStorage("danmakuOn") private var danmakuOn = true
    @AppStorage(SettingsKey.defaultRate) private var defaultRate = 1.0
    @AppStorage("settings.fillMode") private var fillMode = 0
    @AppStorage(SettingsKey.rememberProgress) private var rememberProgress = true
    @AppStorage(SettingsKey.autoRotate) private var autoRotate = true
    @AppStorage(SettingsKey.bufferSeconds) private var bufferSeconds = 60.0
    @AppStorage(SettingsKey.autoPiP) private var autoPiP = true
    @AppStorage("seekSeconds") private var seekSeconds = 10
    @AppStorage("controlHide") private var controlHide = 5
    @AppStorage(SettingsKey.keepControlsVisible) private var keepControlsVisible = false
    @AppStorage(SettingsKey.defaultKernel) private var defaultKernel = "auto"
    @AppStorage(SettingsKey.fullscreenDirection) private var fullscreenDirection = "auto"
    @AppStorage(SettingsKey.longPressRate) private var longPressRate = 2.0
    @AppStorage(SettingsKey.doubleTapLeft) private var doubleTapLeft = "seekBack"
    @AppStorage(SettingsKey.doubleTapCenter) private var doubleTapCenter = "playPause"
    @AppStorage(SettingsKey.doubleTapRight) private var doubleTapRight = "seekForward"
    @AppStorage(SettingsKey.brightnessVolumeGesture) private var brightnessVolumeGesture = true
    @AppStorage("settings.startsMuted") private var startsMuted = false
    @AppStorage("settings.backgroundSound") private var backgroundSound = false
    @AppStorage("settings.startFullscreen") private var startFullscreen = false
    @AppStorage("settings.fineSpeed") private var fineSpeed = false
    @AppStorage("settings.qualityDefault") private var qualityDefault = "last"
    @AppStorage("subtitle.fontSize") private var subtitleFontSize = 17.0
    @AppStorage("subtitle.outline") private var subtitleOutline = true
    @AppStorage("subtitle.color") private var subtitleColor = "white"
    @AppStorage("subtitle.background") private var subtitleBackground = 0.0
    @AppStorage("subtitle.bottom") private var subtitleBottom = 28.0
    @AppStorage("subtitle.delay") private var subtitleDelay = 0.0
    @AppStorage("subtitle.sourceModule") private var subtitleSourceModule = true
    @AppStorage("subtitle.sourceManual") private var subtitleSourceManual = true
    @AppStorage("subtitle.language") private var subtitleLanguage = "zh-Hans"
    @State private var buttonRefresh = 0
    @State private var query = ""
    @AppStorage(SettingsKey.danmakuBase) private var danmakuBase = ""
    @State private var danmakuProbe = ""
    @State private var showFontImporter = false
    @ObservedObject private var fontLibrary = FontLibraryStore.shared

    // 设置搜索（照 Marco 分组+搜索）：按组关键词过滤，空搜全显
    private func show(_ keywords: String) -> Bool {
        // 搜完整项名也要命中：query 含任一关键词 token 即算（旧版只查
        // keywords 含 query，搜「进入详情自动播放」整名无结果）
        let query = query.trimmingCharacters(in: .whitespaces)
        if query.isEmpty { return true }
        if keywords.localizedCaseInsensitiveContains(query) { return true }
        return keywords.split(separator: " ").contains {
            query.localizedCaseInsensitiveContains(String($0))
        }
    }

    private func stepSeek(_ dir: Int) {
        let steps = [5, 10, 15, 30, 60]
        let idx = steps.firstIndex(of: seekSeconds) ?? 1
        seekSeconds = steps[min(steps.count - 1, max(0, idx + dir))]
    }

    var body: some View {
        Form {
            // 网盘入口只在设置页顶部（媒体库网格另有入口），播放设置不重复
            if show("自动播放 下一集 详情小窗 auto") {
                Section("自动播放") {
                    Toggle("进入详情自动播放（顶部小窗）", isOn: $autoPlayOnDetail)
                    Toggle("剧集自动播放下一集", isOn: $autoNextEpisode)
                    Text("点播先在详情小窗播；开「开始全屏」后起播自动扩满。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if show("开始静音 后台声音 开始全屏 默认画质 精细倍速 静音 后台 全屏 画质") {
                Section("播放行为") {
                    Toggle("开始静音", isOn: $startsMuted)
                    Text("新开播放先静音，点全屏控制层喇叭取消；换集不重新静音。")
                        .font(.caption2).foregroundStyle(.secondary)
                    Toggle("后台播放声音", isOn: $backgroundSound)
                    Text("开后切后台继续出声、不自动画中画；关则按自动画中画口径。")
                        .font(.caption2).foregroundStyle(.secondary)
                    Toggle("开始全屏", isOn: $startFullscreen)
                    Picker("默认画质", selection: $qualityDefault) {
                        Text("上次选择的").tag("last")
                        Text("第一条").tag("first")
                        Text("最高画质").tag("highest")
                    }
                    Toggle("精细倍速（0.1 一档）", isOn: $fineSpeed)
                }
            }
            if show("按钮显隐 隔空 旋转 刷新 画中画 收藏 截图 倍速 音轨 字幕 弹幕 选集 静音 隐藏按钮") {
                Section("播放器按钮显隐") {
                    ForEach(PlayerPrefs.buttonNames, id: \.0) { name, label in
                        Toggle(label, isOn: Binding(
                            get: { _ = buttonRefresh; return PlayerPrefs.buttonVisible(name) },
                            set: {
                                UserDefaults.standard.set($0, forKey: "settings.button." + name)
                                buttonRefresh += 1
                            }))
                    }
                    Text("藏按钮不禁用功能，播放设置面板里仍有入口；关闭/播放/更多/锁定不藏。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if show("字幕样式 字幕来源 字幕语言 字号 描边 字色 背景 距底 延迟 外挂 简体 繁体 英文") {
                Section("字幕") {
                    HStack {
                        Text("字号")
                        Slider(value: $subtitleFontSize, in: 13...26, step: 1)
                        Text("\(Int(subtitleFontSize))").monospacedDigit()
                    }
                    Toggle("描边", isOn: $subtitleOutline)
                    Picker("字色", selection: $subtitleColor) {
                        Text("白色").tag("white")
                        Text("黄色").tag("yellow")
                    }
                    HStack {
                        Text("背景")
                        Slider(value: $subtitleBackground, in: 0...0.8, step: 0.1)
                        Text(String(format: "%.1f", subtitleBackground)).monospacedDigit()
                    }
                    HStack {
                        Text("距底")
                        Slider(value: $subtitleBottom, in: 8...120, step: 4)
                        Text("\(Int(subtitleBottom))").monospacedDigit()
                    }
                    HStack {
                        Text("延迟")
                        Slider(value: $subtitleDelay, in: -5...5, step: 0.5)
                        Text(String(format: "%+.1f秒", subtitleDelay)).monospacedDigit()
                    }
                    Toggle("模块提供的外挂字幕", isOn: $subtitleSourceModule)
                    Toggle("手动添加的字幕地址", isOn: $subtitleSourceManual)
                    Picker("首选语言", selection: $subtitleLanguage) {
                        Text("简体中文").tag("zh-Hans")
                        Text("繁体中文").tag("zh-Hant")
                        Text("英文").tag("en")
                        Text("不排序").tag("off")
                    }
                    Text("样式作用于自绘外挂字幕；引擎内嵌轨由引擎绘制。外挂按首选语言排序，关掉的来源不加载。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if show("倍速 进度 画面模式 适应 填满 拉伸 记忆") {
                Section("倍速与进度") {
                    Picker("默认倍速", selection: $defaultRate) {
                        ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0], id: \.self) { r in
                            Text(r == 1.0 ? "1×" : String(format: "%g×", r)).tag(r)
                        }
                    }
                    .onChange(of: defaultRate) { _ in
                        // 单键口径：清旧 aether.rate，免迁移逻辑把旧值盖回来
                        UserDefaults.standard.removeObject(forKey: "aether.rate")
                    }
                    Picker("默认画面模式", selection: $fillMode) {
                        Text("适应屏幕").tag(0)
                        Text("填满屏幕").tag(1)
                        Text("拉伸").tag(2)
                    }
                    Toggle("记忆播放进度", isOn: $rememberProgress)
                }
            }
            if show("手势 双击 长按 快进 快退 亮度 音量 锁定") {
                Section("手势") {
                    Picker("长按倍速", selection: $longPressRate) {
                        ForEach([1.5, 2.0, 2.5, 3.0], id: \.self) { r in
                            Text(String(format: "%g×", r)).tag(r)
                        }
                    }
                    HStack {
                        Text("快进快退时长")
                        Spacer()
                        Button { stepSeek(-1) } label: { Image(systemName: "minus") }
                            .buttonStyle(.borderless)
                        Text("\(seekSeconds)秒").monospacedDigit().frame(minWidth: 52)
                        Button { stepSeek(1) } label: { Image(systemName: "plus") }
                            .buttonStyle(.borderless)
                    }
                    Picker("双击左区（<33%）", selection: $doubleTapLeft) {
                        Text("快退").tag("seekBack")
                        Text("播放 / 暂停").tag("playPause")
                        Text("快进").tag("seekForward")
                        Text("全屏").tag("fullscreen")
                        Text("关").tag("off")
                    }
                    Picker("双击中区", selection: $doubleTapCenter) {
                        Text("播放 / 暂停").tag("playPause")
                        Text("快退").tag("seekBack")
                        Text("快进").tag("seekForward")
                        Text("全屏").tag("fullscreen")
                        Text("关").tag("off")
                    }
                    Picker("双击右区（>67%）", selection: $doubleTapRight) {
                        Text("快进").tag("seekForward")
                        Text("播放 / 暂停").tag("playPause")
                        Text("快退").tag("seekBack")
                        Text("全屏").tag("fullscreen")
                        Text("关").tag("off")
                    }
                    Toggle("亮度和音量", isOn: $brightnessVolumeGesture)
                    Text("长按画面以所选倍速播放、横滑调档（1.25–3×）、松手恢复；双击按左/中/右分区执行上选动作；左侧上下滑调亮度、右侧调音量；下半屏上滑 48pt 锁定控制层，点左下锁钮解锁。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if show("画面 全屏方向 横屏 竖屏 画中画 控件自动隐藏 控件 隐藏 缓冲") {
                Section("画面与控件") {
                    Picker("全屏方向", selection: $fullscreenDirection) {
                        Text("自动").tag("auto")
                        Text("横屏").tag("landscape")
                        Text("竖屏").tag("portrait")
                    }
                    Text("视频全屏时的方向。「自动」让横向视频横屏、竖向视频（如短剧）保持竖屏；播放器的旋转按钮仍可旋转正在播放的视频。")
                        .font(.caption2).foregroundStyle(.secondary)
                    Toggle("自动画中画", isOn: $autoPiP)
                    Toggle("始终显示控件", isOn: $keepControlsVisible)
                    HStack {
                        Text("控件自动隐藏")
                        Spacer()
                        Button { controlHide = max(2, controlHide - 1) } label: { Image(systemName: "minus") }
                            .buttonStyle(.borderless)
                        Text("\(controlHide)秒").monospacedDigit().frame(minWidth: 52)
                        Button { controlHide = min(15, controlHide + 1) } label: { Image(systemName: "plus") }
                            .buttonStyle(.borderless)
                    }
                    HStack {
                        Text("播放缓冲")
                        Spacer()
                        Text("\(Int(bufferSeconds)) 秒").foregroundStyle(.secondary)
                    }
                    Slider(value: $bufferSeconds, in: 5...120, step: 5)
                }
            }
            if show("广告 adskip 弹幕 网速 视频信息") {
                Section("广告与弹幕") {
                    Toggle("跳过广告片段（AdSkip）", isOn: $adSkip)
                    Toggle("显示弹幕", isOn: $danmakuOn)
                    TextField("弹幕 API 基址（留空走猫源，可填多个逗号分隔）",
                              text: $danmakuBase)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("测试弹幕基址连通") {
                        Task { danmakuProbe = await DanmakuSearch.probe(
                            base: danmakuBase.components(separatedBy: ",").first ?? "") }
                    }
                    if !danmakuProbe.isEmpty {
                        Text(danmakuProbe).font(.caption).foregroundStyle(.secondary)
                    }
                    Button("导入弹幕字体（ttf/otf）") { showFontImporter = true }
                    ForEach(fontLibrary.imported) { font in
                        HStack {
                            Text(font.displayName)
                            Spacer()
                            Button("删除", role: .destructive) { fontLibrary.delete(font) }
                        }
                    }
                    if let err = fontLibrary.lastError {
                        Text(err).font(.caption).foregroundStyle(.orange)
                    }
                    Text("视频信息在播放页设置面板里开，只作用当前屏，控件隐藏时显示。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if show("内核 aether fsplayer 原生 高级") {
                Section("内核（高级）") {
                    Picker("默认内核", selection: $defaultKernel) {
                        Text("自动").tag("auto")
                        Text("Aether").tag("aether")
                        Text("FSPlayer").tag("fsplayer")
                        Text("系统原生").tag("avplayer")
                    }
                    Text("作用于模块起始播放；模块自报内核、分离音轨与卡顿记忆仍可覆盖，播放失败自动降档不变。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("播放")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "搜索设置")
        .fileImporter(isPresented: $showFontImporter,
                      allowedContentTypes: [.data]) { result in
            if case .success(let url) = result { fontLibrary.importFont(from: url) }
        }
    }
}

struct SettingsView: View {
    private func creditRow(_ name: String, _ desc: String, _ link: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(name)
                Spacer()
                if let link { Text(link).font(.footnote).foregroundStyle(.secondary) }
            }
            Text(desc).font(.footnote).foregroundStyle(.secondary)
        }
    }
    @State private var tmdbKey = ""
    @State private var query = ""
    @AppStorage("appearance.mode") private var appearanceMode = "system"
    @AppStorage("subscriptions.autoUpdate") private var autoUpdateSubs = false

    // 设置搜索（照 Marco 分组+搜索）：常用在前、高级在后，按组关键词过滤
    private func show(_ keywords: String) -> Bool {
        // 搜完整项名也要命中：query 含任一关键词 token 即算（旧版只查
        // keywords 含 query，搜「进入详情自动播放」整名无结果）
        let query = query.trimmingCharacters(in: .whitespaces)
        if query.isEmpty { return true }
        if keywords.localizedCaseInsensitiveContains(query) { return true }
        return keywords.split(separator: " ").contains {
            query.localizedCaseInsensitiveContains(String($0))
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if show("网盘 115 夸克 百度 UC 阿里 天翼 迅雷 pikpak cookie 登录 账号") {
                    Section("网盘") {
                        NavigationLink {
                            NetdiskView()
                        } label: {
                            Label("账号中心（网盘 / 汽水 / 网易云 / 优酷等）",
                                  systemImage: "externaldrive.fill")
                        }
                        Text("115、夸克、百度等网盘账号在这里登录，填一次各源共用。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if show("历史 备份 导入 待看 我的") {
                    Section("我的") {
                        NavigationLink {
                            HistoryView().navigationTitle("播放历史")
                        } label: {
                            Label("播放历史", systemImage: "clock.arrow.circlepath")
                        }
                        NavigationLink {
                            BackupView()
                        } label: {
                            Label("备份与导入", systemImage: "arrow.up.arrow.down.circle.fill")
                        }
                    }
                }
                if show("播放 自动播放 倍速 弹幕 手势 内核 画中画 广告") {
                    Section("播放") {
                        NavigationLink {
                            PlaybackSettingsView()
                        } label: {
                            HStack {
                                Label("播放设置", systemImage: "play.rectangle.fill")
                                Spacer()
                                Text("自动播放 / 手势 / 内核").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if show("外观 深色 浅色 首页 编排 排序 分区") {
                    Section("外观与首页") {
                        Picker("深色模式", selection: $appearanceMode) {
                            Text("跟随系统").tag("system")
                            Text("浅色").tag("light")
                            Text("深色").tag("dark")
                        }
                        NavigationLink {
                            HomeLayoutView()
                        } label: {
                            Label("首页分区排序与显隐", systemImage: "rectangle.grid.1x2")
                        }
                    }
                }
                if show("订阅 自动更新 模块 环境变量 cookie 变量") {
                    Section("订阅与模块") {
                        Toggle("订阅每日自动更新", isOn: $autoUpdateSubs)
                        Text("打开 App 时距上次自动更新满 24 小时才更新，失败只在订阅卡标红。")
                            .font(.footnote).foregroundStyle(.secondary)
                        NavigationLink {
                            EnvVarsView(embeddedInStack: true)
                        } label: {
                            Label("环境变量", systemImage: "slider.horizontal.3")
                        }
                        Text("备份与播放历史在本页「我的」区，网盘账号在本页顶部「网盘」区。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if show("存储 缓存 空间 本地") {
                    Section("存储空间") {
                        StorageBarView()
                        NavigationLink {
                            LocalCacheView()
                        } label: {
                            Label("本地缓存", systemImage: "internaldrive")
                        }
                    }
                }
                if show("tmdb 数据源 海报 key") {
                    Section("数据源") {
                        MaskedField("TMDB API Key（首页海报必填）", text: $tmdbKey)
                            .onAppear { tmdbKey = SecureStore.tmdbKey }
                            .onChange(of: tmdbKey) { SecureStore.set($0.trimmingCharacters(in: .whitespacesAndNewlines), forKey: SettingsKey.tmdbKey) }
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }
                if show("关于 版本 内核 鸣谢") {
                    Section("关于") {
                        HStack { Text("版本"); Spacer(); Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "").foregroundStyle(.secondary) }
                        HStack { Text("内核"); Spacer(); Text("自动（Aether/FSPlayer）").foregroundStyle(.secondary) }
                    }
                    Section("鸣谢") {
                        creditRow("AetherEngine", "播放内核", "github.com/superuser404notfound/AetherEngine")
                        creditRow("Hamo", "JS 模块协议参考（apiVersion 3）", nil)
                        creditRow("TMDB", "影视元数据", "themoviedb.org")
                        creditRow("Emby", "媒体服务器接口", "emby.media")
                        Text("本应用为个人自用工具，模块与媒体内容由用户自行添加。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("设置")
            .searchable(text: $query, prompt: "搜索设置")
        }
    }
}

struct AddEmbyView: View {
    @EnvironmentObject var embyStore: EmbyStore
    @Environment(\.dismiss) var dismiss
    @State private var urlText = ""
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("服务器") {
                    TextField("http://地址:8096", text: $urlText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("用户名", text: $username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    MaskedField("密码", text: $password)
                    if urlText.lowercased().hasPrefix("http://")
                        || (!urlText.isEmpty && !urlText.lowercased().hasPrefix("https://")) {
                        Text("当前是 http 明文连接，密码与 token 在网络上可被窃听；公网服务器建议用 https。")
                            .font(.caption2).foregroundStyle(.orange)
                    }
                }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                Button {
                    Task { await add() }
                } label: {
                    HStack {
                        if busy { ProgressView() }
                        Text(busy ? "登录中…" : "登录并添加")
                    }
                }
                .disabled(busy || urlText.isEmpty || username.isEmpty)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("添加 Emby")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func add() async {
        busy = true; error = nil
        do {
            let server = try await EmbyClient.login(baseURL: urlText, username: username, password: password)
            embyStore.add(server)
            dismiss()
        } catch { self.error = error.localizedDescription }
        busy = false
    }
}

struct EmbyHomeView: View {
    let server: EmbyServer
    @State private var sections: [(EmbyItem, [EmbyItem])] = []
    @State private var loading = false
    @State private var error: String?
    @State private var loadGen = 0
    private var client: EmbyClient { EmbyClient(server: server) }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if loading && sections.isEmpty {
                ProgressView().controlSize(.large)
            } else if let error, sections.isEmpty {
                VStack(spacing: 12) {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    Button("重试") { Task { await load() } }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        ForEach(sections, id: \.0.Id) { section in
                            VStack(alignment: .leading, spacing: 10) {
                                NavigationLink {
                                    EmbyGridView(server: server, section: section.0, initial: section.1)
                                } label: {
                                    HStack {
                                        Text(section.0.Name).font(.title3.bold())
                                        Image(systemName: "chevron.right").font(.subheadline.bold())
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 16)
                                }
                                .buttonStyle(.plain)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 12) {
                                        ForEach(section.1) { item in
                                            // 不用 NavigationLink(value:)：同一条目在继续观看/最新/收藏/媒体库
                                            // 多分区重复出现时 value identity 撞车，push 后立刻弹回上一页
                                            NavigationLink { EmbyDetailView(server: server, item: item) } label: {
                                                VStack(alignment: .leading, spacing: 6) {
                                                    Color.clear.aspectRatio(0.72, contentMode: .fit)
                                                        .frame(width: 118)
                                                        .overlay { PosterImage(urlString: client.imageURL(item: item)) }
                                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                                    Text(item.Name).font(.footnote.weight(.medium))
                                                        .lineLimit(2).frame(width: 118, alignment: .leading)
                                                    if let y = item.ProductionYear {
                                                        Text(String(y)).font(.caption2).foregroundStyle(.secondary)
                                                    }
                                                }
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 16)
                }
                .refreshable { await load() }
            }
        }
        .navigationTitle(server.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { if sections.isEmpty { await load() } }
    }

    private func load() async {
        loadGen += 1; let gen = loadGen
        loading = true; error = nil
        async let resumeTask = try? await client.resume()
        async let latestTask = try? await client.latest()
        async let favTask = try? await client.favorites()
        async let viewsTask = try? await client.views()
        let (resume, latest, favs, views) = await (resumeTask, latestTask, favTask, viewsTask)
        guard gen == loadGen else { return }
        var result: [(EmbyItem, [EmbyItem])] = []
        if let resume, !resume.isEmpty { result.append((EmbyItem(Id: "__resume", Name: "继续观看", type: "Section"), resume)) }
        if let latest, !latest.isEmpty { result.append((EmbyItem(Id: "__latest", Name: "最新添加", type: "Section"), latest)) }
        if let favs, !favs.isEmpty { result.append((EmbyItem(Id: "__fav", Name: "收藏", type: "Section"), favs)) }
        if !result.isEmpty { sections = result }
        if let views {
            await withTaskGroup(of: (Int, EmbyItem, [EmbyItem]).self) { group in
                for (i, view) in views.enumerated() {
                    group.addTask { (i, view, (try? await client.items(parentId: view.Id, limit: 30)) ?? []) }
                }
                var collected: [(Int, EmbyItem, [EmbyItem])] = []
                for await v in group { collected.append(v) }
                for (_, view, items) in collected.sorted(by: { $0.0 < $1.0 }) where !items.isEmpty { result.append((view, items)) }
            }
        }
        guard gen == loadGen else { return }
        sections = result.map { section in
            var seen = Set<String>()
            return (section.0, section.1.filter { seen.insert($0.Id).inserted })
        }
        if result.isEmpty { error = views == nil ? "连不上服务器（超时），下拉重试" : "没有找到媒体" }
        if gen == loadGen { loading = false }
    }
}

struct EmbyGridView: View {
    let server: EmbyServer
    let section: EmbyItem
    let initial: [EmbyItem]
    @State private var items: [EmbyItem] = []
    @State private var loading = false
    @State private var hasMore = true
    private var client: EmbyClient { EmbyClient(server: server) }
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12)], spacing: 16) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    NavigationLink { EmbyDetailView(server: server, item: item) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            PosterImage(urlString: client.imageURL(item: item))
                                .aspectRatio(0.72, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                            Text(item.Name).font(.footnote.weight(.medium)).lineLimit(2)
                            if let y = item.ProductionYear {
                                Text(String(y)).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .onAppear { if idx >= items.count - 9 { Task { await loadMore() } } }
                }
            }
            .padding(16)
            if loading { ProgressView().padding(.bottom, 20) }
            else if hasMore {
                Button("加载更多") { Task { await loadMore() } }.padding(.bottom, 20)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(section.Name)
        .navigationBarTitleDisplayMode(.inline)
        .task { if items.isEmpty { items = initial } }
    }
    private func loadMore() async {
        // 旧版 __ 开头分区（继续观看/最新添加/收藏）直接 return，只剩首页拉的那一页
        guard !loading, hasMore else { return }
        loading = true
        defer { loading = false }
        do {
            let more: [EmbyItem]
            switch section.Id {
            case "__resume":
                more = try await client.resume(startIndex: items.count, limit: 60)
            case "__fav":
                more = try await client.favorites(startIndex: items.count, limit: 60)
            case "__latest":
                more = try await client.latest(limit: items.count + 60)
            default:
                // 首页只拉 30 条，下一页必须从已有条数续拉，写死 page*60 会漏掉 31-60 条
                more = try await client.items(parentId: section.Id, startIndex: items.count, limit: 60)
            }
            let fresh = more.filter { m in !items.contains { $0.Id == m.Id } }
            items += fresh
            if fresh.isEmpty { hasMore = false }
        } catch {
            // 失败保留 hasMore，页脚按钮可重试，不误判到底
        }
    }
}

// Emby 资源卡直接点播：电影直达播放器；剧集先定位季/集再直达，不进二级详情页
struct EmbyDirectPlayView: View {
    let server: EmbyServer
    let item: EmbyItem
    var focusSeason: Int? = nil
    var focusEpisode: Int? = nil
    var forceResumeSeconds: Int = 0
    var historyOrigin: HistoryOrigin? = nil
    var inlineEmbedded = false
    var controlsSource: UUID? = nil
    var onFullscreenChange: ((Bool) -> Void)? = nil
    @State private var episodes: [EmbyItem] = []
    @State private var loaded = false
    private var client: EmbyClient { EmbyClient(server: server) }
    private var isSeries: Bool { item.type == "Series" || item.type == "Episode" }
    private var target: EmbyItem? {
        if !isSeries { return item }
        if let focusEpisode {
            if let ep = episodes.first(where: {
                $0.IndexNumber == focusEpisode
                    && (focusSeason == nil || $0.ParentIndexNumber == nil || $0.ParentIndexNumber == focusSeason)
            }) { return ep }
        }
        return episodes.first
    }
    var body: some View {
        Group {
            if let ep = target {
                DirectPlayerPage(title: isSeries ? "\(item.Name) · \(ep.Name)" : item.Name,
                                 urlString: client.streamURL(itemId: ep.Id),
                                 episodeTitles: isSeries ? episodes.map { "\(item.Name) · \($0.Name)" } : [],
                                 episodeURLs: isSeries ? episodes.map { client.streamURL(itemId: $0.Id) } : [],
                                 startEpisode: isSeries ? (episodes.firstIndex(of: ep) ?? 0) : 0,
                                 headers: client.playbackHeaders, startKernel: "fsplayer",
                                 progressKey: "emby|\(server.id)|\(item.SeriesId ?? item.Id)",
                                 forceResumeSeconds: forceResumeSeconds,
                                 historyId: "emby|\(item.SeriesId ?? item.Id)",
                                 historyTitle: item.SeriesName ?? item.Name,
                                 historyPoster: client.imageURL(item: item),
                                 historyModuleId: "emby|\(server.id)",
                                 historyItemId: item.SeriesId ?? item.Id,
                                 historyItemRef: .string(isSeries ? "Series" : (item.type ?? "Movie")),
                                 historyOrigin: historyOrigin,
                                 episodeIds: isSeries ? episodes.map { $0.Id } : [],
                                 resolveEpisodeURL: isSeries ? { idx in
                                     guard episodes.indices.contains(idx),
                                           let r = try? await client.playbackURL(itemId: episodes[idx].Id)
                                     else { return nil }
                                     return EpisodeResolution(url: r.url, headers: r.headers)
                                 } : nil,
                                                                  inlineEmbedded: inlineEmbedded,
                                 onFullscreenChange: onFullscreenChange,
                                 controlsSource: controlsSource,
resolveInitialURL: { try await client.playbackURL(itemId: ep.Id) })
            } else {
                ZStack {
                    Color.black
                    VStack(spacing: 12) {
                        ProgressView().tint(.white)
                        Text(loaded ? "暂无集数" : "定位集数中…").foregroundStyle(.white.opacity(0.85))
                    }
                }
                .frame(maxWidth: .infinity,
                       maxHeight: inlineEmbedded ? UIScreen.main.bounds.width * 9 / 16 : .infinity)
            }
        }
        .task {
            guard isSeries, episodes.isEmpty else { loaded = true; return }
            let seriesId = item.type == "Episode" ? item.SeriesId : item.Id
            if let seriesId, let seasons = try? await client.seasons(seriesId: seriesId) {
                var all: [EmbyItem] = []
                for season in seasons {
                    all += (try? await client.episodes(seriesId: seriesId, seasonId: season.Id)) ?? []
                }
                episodes = all
            }
            loaded = true
        }
    }
}

struct EmbyDetailView: View {
    let server: EmbyServer
    let item: EmbyItem
    @Environment(\.dismiss) private var dismissDetail
    var focusSeason: Int? = nil
    var focusEpisode: Int? = nil
    // 继续观看带入：原 progressKey+秒数+强制起播（不受自动播/记住进度门控）
    var resumeKey: String? = nil
    var resumeSeconds: Int = 0
    var forcePlay: Bool = false
    var resumeEpisodeId: String? = nil
    @State private var episodes: [EmbyItem] = []
    @State private var loading = true
    @State private var selectedSeason: Int? = nil
    @State private var selectedEpisodeId: String? = nil
    // 同集多版本（MediaSources）全量展示不截断（范围更正：归池留三
    // 只模块 Hamo / TMDB 匹配资源）；仅按画质/大小排序，播放默认第一
    @State private var variants: [EmbyMediaSource] = []
    @State private var variantsForId: String? = nil
    @State private var fetchedSeasonNumbers: [Int] = []
    @State private var favoriteOverride: Bool? = nil
    @State private var inlinePlay = false
    @State private var playerFullscreen = false
    // 本页控件显隐来源：下传内嵌播放器三核，悬浮返回只认这份广播
    @State private var controlsSource = UUID()
    @State private var selectedVariantId: String? = nil
    @ObservedObject private var watchlist = WatchlistStore.shared
    private var client: EmbyClient { EmbyClient(server: server) }
    private var sortedVariants: [EmbyMediaSource] {
        variants.enumerated().sorted {
            let ra = QualityBucket.rank(QualityBucket.bucket($0.element.bucketText))
            let rb = QualityBucket.rank(QualityBucket.bucket($1.element.bucketText))
            if ra != rb { return ra < rb }
            let fa = QualityBucket.formatRank($0.element.bucketText)
            let fb = QualityBucket.formatRank($1.element.bucketText)
            if fa != fb { return fa < fb }
            if $0.element.sortSize != $1.element.sortSize {
                return $0.element.sortSize > $1.element.sortSize
            }
            return $0.offset < $1.offset
        }.map(\.element)
    }
    private var isSeries: Bool { item.type == "Series" || item.type == "Episode" }
    private var seasonNumbers: [Int] {
        let fromEpisodes = Array(Set(episodes.compactMap { $0.ParentIndexNumber })).sorted()
        if !fromEpisodes.isEmpty { return fromEpisodes }
        if !fetchedSeasonNumbers.isEmpty { return fetchedSeasonNumbers }
        // 单季/集无季号时也显选季行（第 1 季），不整段消失
        return isSeries ? [focusSeason ?? 1] : []
    }
    private var seasonEpisodes: [EmbyItem] {
        guard let selectedSeason else { return episodes }
        let filtered = episodes.filter { $0.ParentIndexNumber == selectedSeason }
        // 集全无季号（单季形态）过滤必空，退全量不误显暂无集数
        if filtered.isEmpty, episodes.allSatisfy({ $0.ParentIndexNumber == nil }) {
            return episodes
        }
        return filtered
    }
    // 收藏：本地待看 + Emby 服务端收藏双写，初始态认服务端 UserData
    private var favoriteModuleId: String { "emby|\(server.id)" }
    private var favoriteItemId: String { item.SeriesId ?? item.Id }
    private var favoriteItem: Item {
        var it = Item(id: favoriteItemId, title: item.SeriesName ?? item.Name)
        it.ref = .string(isSeries ? "Series" : (item.type ?? "Movie"))
        return it
    }
    private var isFavorite: Bool {
        favoriteOverride ?? item.UserData?.IsFavorite
            ?? watchlist.containsModule(moduleId: favoriteModuleId, item: favoriteItem)
    }
    private func toggleFavorite() {
        let target = !isFavorite
        favoriteOverride = target
        if watchlist.containsModule(moduleId: favoriteModuleId, item: favoriteItem) != target {
            watchlist.setModule(moduleId: favoriteModuleId, item: favoriteItem, on: target)
        }
        Task {
            do {
                try await client.setFavorite(itemId: favoriteItemId, favorite: target)
            } catch {
                // 服务端失败回滚双边，不留假收藏态
                await MainActor.run {
                    favoriteOverride = !target
                    if watchlist.containsModule(moduleId: favoriteModuleId, item: favoriteItem) == target {
                        watchlist.setModule(moduleId: favoriteModuleId, item: favoriteItem, on: !target)
                    }
                }
            }
        }
    }
    private var selectedEpisode: EmbyItem? {
        episodes.first { $0.Id == selectedEpisodeId } ?? seasonEpisodes.first
    }

    var body: some View {
        GeometryReader { geo in
            let safeTop = max(geo.safeAreaInsets.top,
                UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first?.windows.first?.safeAreaInsets.top ?? 0)
            let playerHeight = playerFullscreen ? geo.size.height : geo.size.width * 9 / 16
            ZStack(alignment: .top) {
                Color.black.opacity(playerFullscreen ? 1 : 0)
                VStack(spacing: 0) {
                    Color.clear.frame(height: playerFullscreen ? 0 : max(safeTop - 11, 44) + playerHeight)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.Name).font(.title2.bold()).lineLimit(2)
                                if !embyMetaLine.isEmpty {
                                    Text(embyMetaLine).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                    // 收藏小钮（大播放按钮已撤，播放走顶部窗/选集/资源卡）
                    HStack(spacing: 12) {
                        Button { toggleFavorite() } label: {
                            Image(systemName: isFavorite ? "bookmark.fill" : "bookmark")
                                .font(.title3)
                                .frame(width: 58, height: 54)
                                .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                                .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel("收藏")
                    }
                    // 段3 简介
                    if let overview = item.Overview, !overview.isEmpty {
                        ExpandableText(text: overview)
                    }
                    // 段4 评分行（四详情同壳）
                    DetailRatingRow(primaryLabel: "Emby 评分", primaryValue: item.CommunityRating)
                    if isSeries {
                        HStack {
                            Text("选集").font(.title3.bold())
                            Spacer()
                            if let ep = selectedEpisode {
                                Text("已选\(episodeLabel(ep))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        // 段5 选季：单季也显
                        if !seasonNumbers.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(seasonNumbers, id: \.self) { n in
                                        Button("第\(n)季") {
                                            guard (selectedSeason ?? seasonNumbers.first) != n else { return }
                                            selectedSeason = n
                                            selectedEpisodeId = episodes.first { $0.ParentIndexNumber == n }?.Id
                                        }
                                        .font(.subheadline.weight((selectedSeason ?? seasonNumbers.first) == n ? .bold : .regular))
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background((selectedSeason ?? seasonNumbers.first) == n ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.card), in: Capsule())
                                        .foregroundStyle((selectedSeason ?? seasonNumbers.first) == n ? .white : .primary)
                                        .buttonStyle(PressableButtonStyle())
                                    }
                                }
                                .padding(.trailing, 4)
                            }
                        }
                        // 段6 集数横滚，选中滚入视野
                        if loading && episodes.isEmpty {
                            EpisodeGridSkeleton()
                        } else if seasonEpisodes.isEmpty {
                            Text("暂无集数").font(.subheadline).foregroundStyle(.secondary)
                        } else {
                            ScrollViewReader { proxy in
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(alignment: .top, spacing: 12) {
                                        ForEach(seasonEpisodes) { ep in
                                            Button {
                                                selectedEpisodeId = ep.Id
                                                selectedVariantId = nil
                                                Task { await startInlinePlay(ep: ep) }
                                            } label: {
                                                VStack(alignment: .leading, spacing: 8) {
                                                    PosterImage(urlString: client.imageURL(item: ep),
                                                                fallbackURLStrings: [client.imageURL(item: item, type: "Backdrop"),
                                                                                     client.imageURL(item: item)].compactMap { $0 },
                                                                fallbackEpisode: ep.IndexNumber)
                                                        .frame(width: 168, height: 94)
                                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                                                        .overlay(alignment: .bottomLeading) {
                                                            Text(episodeLabel(ep))
                                                                .font(.caption2.bold()).foregroundStyle(.white)
                                                                .padding(.horizontal, 6).padding(.vertical, 2)
                                                                .background(.black.opacity(0.55), in: Capsule())
                                                                .padding(6)
                                                        }
                                                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l)
                                                            .stroke(selectedEpisode?.Id == ep.Id ? Theme.accent : .clear, lineWidth: 3))
                                                    Text(ep.Name).font(.subheadline.weight(.medium)).lineLimit(2)
                                                        .multilineTextAlignment(.leading)
                                                        .foregroundStyle(selectedEpisode?.Id == ep.Id ? Theme.accent : .primary)
                                                }
                                                .frame(width: 168, alignment: .leading)
                                            }
                                            .buttonStyle(PressableButtonStyle())
                                            .id(ep.Id)
                                        }
                                    }
                                    .padding(.trailing, 4)
                                }
                                .onAppear {
                                    if let id = selectedEpisode?.Id {
                                        proxy.scrollTo(id, anchor: .center)
                                    }
                                }
                                .onChange(of: selectedEpisodeId) { _, newId in
                                    guard let newId else { return }
                                    withAnimation { proxy.scrollTo(newId, anchor: .center) }
                                }
                            }
                        }
                    }
                    // 段7 资源：Emby 同集多版本全量横滚不截断，画质排序
                    // 画质从高到低横滚；版本未拉到/拉取失败退单卡默认版本
                    if let ep = isSeries ? selectedEpisode : item {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("资源").font(.title3.bold())
                                Text("\(variantsForId == ep.Id && !sortedVariants.isEmpty ? sortedVariants.count : 1)个")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 10) {
                                    if variantsForId == ep.Id && !sortedVariants.isEmpty {
                                        ForEach(sortedVariants) { variant in
                                            playCardLink(ep: ep, variant: variant)
                                        }
                                    } else {
                                        playCardLink(ep: ep)
                                    }
                                }
                                .padding(.trailing, 4)
                            }
                        }
                        .task(id: ep.Id) { await loadVariants(epId: ep.Id) }
                    }
                }
                        .padding(.horizontal, 20)
                        .padding(.top, 16)
                        .padding(.bottom, 32 + geo.safeAreaInsets.bottom)
                        .frame(width: geo.size.width, alignment: .leading)
                    }
                    .opacity(playerFullscreen ? 0 : 1)
                    .allowsHitTesting(!playerFullscreen)
                }
                embyWindow
                    .frame(width: geo.size.width, height: playerHeight)
                    .padding(.top, playerFullscreen ? 0 : max(safeTop - 11, 44))
            }
            .background(alignment: .top) {
                Color.black.frame(height: playerFullscreen ? 0 : max(safeTop - 11, 44) + playerHeight)
            }
            .overlay(alignment: .topLeading) {
                // 结构常驻保显隐态：全屏只透明不吃触摸（全屏 chrome
                // 返回是唯一返回），退回小窗不重建、不闪常显
                FloatingBackButton(onDark: true, followsControls: true,
                                   controlsSource: controlsSource) { dismissDetail() }
                    .padding(.leading, 4)
                    .padding(.top, 39) /*三钮再下移3pt中心61*/
                    .zIndex(20)
                    .opacity(playerFullscreen ? 0 : 1)
                    .allowsHitTesting(!playerFullscreen)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .ignoresSafeArea()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .tabBar)
        // 黑顶带状态栏白字真修（0.3.117）：导航栏不隐藏+透明背景
        // visible+dark scheme，barStyle=.black 定白字；空 bar 触摸
        // 由 detailLightStatusBar 关掉，不拦截三钮（见 App.swift 定义）。
        // 全屏/非内嵌 bar 隐藏、状态栏随全屏隐藏。
        .toolbar(!playerFullscreen ? .visible : .hidden, for: .navigationBar)
        .toolbarBackground(Color.clear, for: .navigationBar)
        .toolbarBackground(!playerFullscreen ? .visible : .hidden, for: .navigationBar)
        .toolbarColorScheme(!playerFullscreen ? .dark : nil, for: .navigationBar)
        .detailLightStatusBar(active: !playerFullscreen)
        .statusBarHidden(playerFullscreen)
        .edgeSwipeBack(enabled: !playerFullscreen)
        .task { await loadEpisodes() }
    }

    private var embyMetaLine: String {
        var parts: [String] = []
        if let y = item.ProductionYear { parts.append(String(y)) }
        if isSeries, !episodes.isEmpty { parts.append("共\(episodes.count)集") }
        parts.append(server.name)
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var embyWindow: some View {
        if inlinePlay, let ep = isSeries ? selectedEpisode : item {
            playerPage(ep: ep,
                       mediaSourceId: selectedVariantId
                           ?? (variantsForId == ep.Id ? sortedVariants.first?.id : nil))
                .id("emby-inline|" + ep.Id + "|" + (selectedVariantId ?? "default"))
                // 不 clipped：投屏/弹幕 offset 进黑顶带，裁了看不见点不到（4号）
                .background(Color.black)
        } else {
            UnifiedDetailWindow(
                posterURL: client.imageURL(item: item, type: "Backdrop") ?? client.imageURL(item: item),
                playLabel: isSeries && selectedEpisode == nil
                    ? (loading ? "加载集数中…" : "暂无集数") : "播放",
                canPlay: !isSeries || selectedEpisode != nil,
                onPlay: {
                    if let ep = isSeries ? selectedEpisode : item {
                        Task { await startInlinePlay(ep: ep) }
                    }
                })
        }
    }

    @ViewBuilder
    private func playLink(ep: EmbyItem, label: String) -> some View {
        // 本页顶部窗内播，不跳独立播放页；默认最高画质版本
        Button {
            selectedEpisodeId = ep.Id
            selectedVariantId = nil
            Task { await startInlinePlay(ep: ep) }
        } label: {
            Label(label, systemImage: "play.fill")
                .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 16)
                .background(Color.black, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                .foregroundStyle(.white)
        }
        .buttonStyle(PressableButtonStyle())
    }

    @ViewBuilder
    private func playCardLink(ep: EmbyItem, variant: EmbyMediaSource? = nil) -> some View {
        Button {
            selectedEpisodeId = ep.Id
            selectedVariantId = variant?.id
            inlinePlay = true
        } label: {
            DetailResourceCard(icon: "server.rack", title: server.name,
                               subtitle: ep.Name,
                               detail: variant.map {
                                   "\(QualityBucket.bucket($0.bucketText)) · \($0.label)"
                               } ?? episodeLabel(ep))
        }
        .buttonStyle(PressableButtonStyle())
    }

    /// 起播前等版本列表到位选最高画质：旧版 inlinePlay 先置位，
    /// 版本后到时 mediaSourceId 仍是 nil 的默认版、窗 id 不变不重解析
    private func startInlinePlay(ep: EmbyItem) async {
        await loadVariants(epId: ep.Id)
        guard (isSeries ? selectedEpisode : item)?.Id == ep.Id else { return }
        if variantsForId == ep.Id {
            selectedVariantId = sortedVariants.first?.id
        }
        inlinePlay = true
    }

    private func loadVariants(epId: String) async {
        if variantsForId == epId && !variants.isEmpty { return }
        let list = (try? await client.mediaSources(itemId: epId)) ?? []
        // 切集竞态：回来时选中集已变不串版本
        guard (isSeries ? selectedEpisode : item)?.Id == epId else { return }
        variants = list
        variantsForId = epId
    }

    @ViewBuilder
    private func playerPage(ep: EmbyItem, mediaSourceId: String? = nil) -> some View {
        if isSeries {
            DirectPlayerPage(title: "\(item.Name) · \(ep.Name)",
                             urlString: client.streamURL(itemId: ep.Id),
                             episodeTitles: episodes.map { "\(item.Name) · \($0.Name)" },
                             episodeURLs: episodes.map { client.streamURL(itemId: $0.Id) },
                             startEpisode: episodes.firstIndex(of: ep) ?? 0,
                             headers: client.playbackHeaders, startKernel: "fsplayer", progressKey: "emby|\(server.id)|\(item.SeriesId ?? item.Id)",
                             forceResumeSeconds: (ep.Id == effectiveResumeEpisodeId
                                 || episodes.firstIndex(of: ep) == resumeEpisodeIndex)
                                 ? effectiveResumeSeconds : 0,
                             historyId: "emby|\(item.SeriesId ?? item.Id)", historyTitle: item.SeriesName ?? item.Name,
                             historyPoster: client.imageURL(item: item), historyModuleId: "emby|\(server.id)",
                             historyItemId: item.SeriesId ?? item.Id, historyItemRef: .string("Series"),
                             episodeIds: episodes.map { $0.Id },
                             resolveEpisodeURL: { idx in
                                 guard episodes.indices.contains(idx),
                                       let r = try? await client.playbackURL(itemId: episodes[idx].Id)
                                 else { return nil }
                                 return EpisodeResolution(url: r.url, headers: r.headers)
                             },
                                                          inlineEmbedded: true,
                             onFullscreenChange: { playerFullscreen = $0 },
                             controlsSource: controlsSource,
resolveInitialURL: { try await client.playbackURL(itemId: ep.Id, mediaSourceId: mediaSourceId) })
        } else {
            DirectPlayerPage(title: item.Name, urlString: client.streamURL(itemId: item.Id), headers: client.playbackHeaders, startKernel: "fsplayer", progressKey: "emby|\(server.id)|\(item.Id)",
                             forceResumeSeconds: effectiveResumeSeconds,
                             historyId: "emby|\(item.Id)", historyTitle: item.Name,
                             historyPoster: client.imageURL(item: item), historyModuleId: "emby|\(server.id)",
                             historyItemId: item.Id, historyItemRef: .string(item.type ?? "Movie"),
                                                          inlineEmbedded: true,
                             onFullscreenChange: { playerFullscreen = $0 },
                             controlsSource: controlsSource,
resolveInitialURL: { try await client.playbackURL(itemId: item.Id, mediaSourceId: mediaSourceId) })
        }
    }

    private func episodeLabel(_ ep: EmbyItem) -> String {
        if let s = ep.ParentIndexNumber, let e = ep.IndexNumber { return "S\(s)E\(e)" }
        return ep.Name
    }

    private func loadEpisodes() async {
        let seriesId = item.type == "Episode" ? item.SeriesId : item.Id
        guard isSeries, let seriesId else {
            loading = false
            if AutoPlayPref.enabled || forcePlay { await startInlinePlay(ep: item) }
            return
        }
        loading = true
        if let seasons = try? await client.seasons(seriesId: seriesId) {
            fetchedSeasonNumbers = seasons.compactMap { $0.IndexNumber }.sorted()
            var all: [EmbyItem] = []
            for season in seasons {
                all += (try? await client.episodes(seriesId: seriesId, seasonId: season.Id)) ?? []
            }
            episodes = all
        }
        loading = false
        // 默认选中：焦点集（TMDB 跳入）> 续播集（历史集序）> 首集，并滚入视野
        if let focusSeason, let focusEpisode,
           let hit = episodes.first(where: { $0.ParentIndexNumber == focusSeason && $0.IndexNumber == focusEpisode }) {
            selectedSeason = focusSeason
            selectedEpisodeId = hit.Id
        } else if let resume = resumeEpisode {
            selectedSeason = resume.ParentIndexNumber ?? seasonNumbers.first
            selectedEpisodeId = resume.Id
        } else {
            selectedSeason = seasonNumbers.first
            selectedEpisodeId = seasonEpisodes.first?.Id ?? episodes.first?.Id
        }
        // 剧集同样自动播（用户定版）：续播集已定位选中，无历史首集；
        // 继续观看 forcePlay 不受自动播开关门控
        if AutoPlayPref.enabled || forcePlay, let ep = selectedEpisode {
            await startInlinePlay(ep: ep)
        }
    }

    private var resumeEpisodeIndex: Int? {
        guard let key = resumeKey, key.hasPrefix("emby|"),
              let last = key.split(separator: "|").last,
              let idx = Int(last), idx >= 0 else { return nil }
        return idx
    }
    /// 稳定集 Id：继续观看带入优先，其次历史条目（普通进详情定位同一集）
    private var effectiveResumeEpisodeId: String? {
        if let resumeEpisodeId { return resumeEpisodeId }
        return HistoryStore.shared.entries.first(
            where: { $0.id == "emby|\(item.SeriesId ?? item.Id)" })?.resumeEpisodeId
    }
    /// exact 秒数：继续观看带入优先，其次历史条目 exact（普通进详情
    /// 自动播也带秒数，不只靠落盘 key 对位）
    private var effectiveResumeSeconds: Int {
        if resumeSeconds > 0 { return resumeSeconds }
        guard UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true
        else { return 0 }
        guard let entry = HistoryStore.shared.entries.first(
            where: { $0.id == "emby|\(item.SeriesId ?? item.Id)" }) else { return 0 }
        return HistoryStore.shared.exactProgressSeconds(entry)
    }
    private var resumeEpisode: EmbyItem? {
        // 稳定集 Id 优先（集序随季列表顺序漂移），其次继续观看集序，
        // 不扫进度表拿最大集序（那可能是别次观看）
        if let rid = effectiveResumeEpisodeId,
           let hit = episodes.first(where: { $0.Id == rid }) { return hit }
        if let idx = resumeEpisodeIndex, episodes.indices.contains(idx) {
            return episodes[idx]
        }
        let keyPrefix = "emby|\(server.id)|\(item.SeriesId ?? item.Id)|"
        let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        let candidates = dict.keys.filter { $0.hasPrefix(keyPrefix) }
            .compactMap { Int($0.dropFirst(keyPrefix.count)) }
        guard let idx = candidates.max(), episodes.indices.contains(idx) else { return nil }
        return episodes[idx]
    }
}

// MARK: - 直连播放页（Emby 等）
/// 切集解析结果：url/headers 之外带新集字幕/弹幕/清晰度档，
/// 旧版只回 url+headers，切集后字幕串上一集、档位作废。
struct EpisodeResolution {
    var url: String
    var headers: [String: String] = [:]
    var subtitles: [AetherExternalSubtitle]? = nil
    var danmakuURL: String?? = nil
    var variantLabels: [String] = []
    var variantURLs: [String] = []
}

struct DirectPlayerPage: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("subtitle.fontSize") private var subFontSize = 17.0
    @AppStorage("subtitle.bottom") private var subBottom = 28.0
    @AppStorage("subtitle.color") private var subColor = "white"
    @AppStorage("subtitle.background") private var subBackground = 0.0
    @AppStorage("subtitle.outline") private var subOutline = true
    @State private var kernel: String? = nil
    let title: String
    let urlString: String
    // 选集/清晰度/下一集（Emby 集列表、猫源集列表传入；无数据不显示对应按钮）
    var episodeTitles: [String] = []
    var episodeURLs: [String] = []
    var startEpisode: Int = 0
    var variantLabels: [String] = []
    var variantURLs: [String] = []
    var startVariant: Int = 0
    var headers: [String: String] = [:]
    var danmakuURL: String? = nil
    var externalSubtitles: [AetherExternalSubtitle] = []
    var startKernel: String = "aether"
    var progressKey: String = ""
    // 继续观看强制续播秒数：显式点继续观看不受「记住进度」门控，
    // 只对带入的那一集生效（宿主按集序判定后传入，切集不串秒数）
    var forceResumeSeconds: Int = 0
    // 历史记录身份（猫源/Emby 传入）：记录的 progressKey 与保存 key 同为 progressKey|集序，切集同步更新
    var historyId: String? = nil
    var historyTitle: String? = nil
    var historyPoster: String? = nil
    var historyModuleId: String? = nil
    var historyItemId: String? = nil
    var historyItemRef: JSONValue? = nil
    // 来源详情身份（TMDB 匹配 Emby 播放）：历史带 origin 回原详情
    var historyOrigin: HistoryOrigin? = nil
    // 稳定集身份表（Emby 集 Id / 猫源集 key），与 episodeTitles 同序
    var episodeIds: [String] = []
    var resolveEpisodeURL: ((Int) async -> EpisodeResolution?)? = nil
    // 统一详情播放窗：内嵌时与源详情 PlayerPage 同形态（顶部 16:9 窗，
    // 全屏原地扩满不跳页）；独立播放页唯一小返回跟控件显隐
    var inlineEmbedded = false
    var onFullscreenChange: ((Bool) -> Void)? = nil
    // 详情悬浮返回跟控件显隐来源（详情持有下传三核）；
    // 独立页用自有来源，页内小返回照样跟控件显隐
    var controlsSource: UUID? = nil
    @State private var ownControlsSource = UUID()
    private var effectiveControlsSource: UUID { controlsSource ?? ownControlsSource }
    @State private var showFullscreen = false
    @State private var didStartFullscreen = false
    private var inlineWindow: Bool { inlineEmbedded && !showFullscreen }
    private func closeDirectPlayer() {
        if showFullscreen {
            showFullscreen = false
            onFullscreenChange?(false)  // 状态栏/父页布局立即恢复，不等onChange
            OrientationResolver.setFullscreenCover(false)
            OrientationResolver.exitPlayer()
        } else {
            OrientationResolver.exitPlayer()
            dismiss()
        }
    }
    private func toggleDirectFullscreen() {
        if inlineEmbedded && !showFullscreen {
            showFullscreen = true
            onFullscreenChange?(true)
        } else {
            // 已全屏点切屏：切竖屏/横屏留在全屏，返回箭头才回详情
            OrientationResolver.togglePortraitFullscreen()
        }
    }
    @State private var historyRecordedEp: Int? = nil
    @State private var subtitleCues: [(start: Double, end: Double, text: String)] = []
    @State private var subtitleCueKey = ""
    @State private var currentSubtitles: [AetherExternalSubtitle]? = nil
    @State private var currentDanmakuURL: String?? = nil
    @State private var currentVariantLabels: [String]? = nil
    @State private var currentVariantURLs: [String]? = nil
    private var activeSubtitles: [AetherExternalSubtitle] {
        // 来源开关关则不下传；首选语言排序后首条为默认
        guard PlayerPrefs.subtitleSourceModule else { return [] }
        return (currentSubtitles ?? externalSubtitles)
            .sorted { PlayerPrefs.subtitleRank(label: $0.label)
                    < PlayerPrefs.subtitleRank(label: $1.label) }
    }
    private var activeDanmakuURL: String? {
        if let currentDanmakuURL { return currentDanmakuURL }
        return curEp == startEpisode ? danmakuURL : nil
    }
    // 初始集异步取流（Emby PlaybackInfo）：解析完才进播放器，失败显诊断并兜底 urlString；
    // 回传 headers 并入播放头（Emby RequiredHttpHeaders 不丢）
    var resolveInitialURL: (() async throws -> (url: String, headers: [String: String]))? = nil
    @State private var resolvedHeaders: [String: String] = [:]
    private var effectiveHeaders: [String: String] {
        headers.merging(resolvedHeaders) { _, new in new }
    }
    @State private var initialResolved = false
    @State private var initialDiag = ""
    @State private var epIndex: Int? = nil
    @State private var selectGen = 0
    @State private var resolvingEpisode = false
    @State private var variantIndex: Int? = nil
    @State private var currentURL: String? = nil
    // 弹幕时钟：Aether onTime / Native·Remux onTime 回调共用，宿主 overlay 一份
    @State private var aetherTime: Double = 0
    @State private var aetherTimeEp: Int? = nil
    @State private var danmakuPlaying = true
    @StateObject private var danmaku = DanmakuController()
    @State private var showDanmakuPanel = false
    @ObservedObject private var watchlist = WatchlistStore.shared
    // 全屏喜欢：有模块身份才显钮，与详情/待看同一份收藏
    private var favoriteIdentity: (moduleId: String, item: Item)? {
        guard let mid = historyModuleId, let iid = historyItemId else { return nil }
        var item = Item(id: iid, title: historyTitle ?? title, poster: historyPoster)
        item.ref = historyItemRef
        return (mid, item)
    }
    private var isFavorite: Bool? {
        favoriteIdentity.map { watchlist.contains($0.item.title) }
    }
    private func toggleFavorite() {
        guard let f = favoriteIdentity else { return }
        watchlist.toggleModule(moduleId: f.moduleId, item: f.item)
    }
    private var prevEpisodeAction: (() -> Void)? {
        curEp > 0 && !episodeTitles.isEmpty ? { selectEpisode(curEp - 1) } : nil
    }
    @State private var currentTitle: String? = nil
    // 切集后 variantLabels/variantURLs 仍是上一集的（resolve 只回单 url），标记失效不再展示/可选
    @State private var variantsStale = false
    // 自动路由预探结果（按 URL 记）：怪流预探直达 FS；Emby 直达 FS 不预探
    @State private var autoFSURL: String? = nil
    // 自动回退状态位（按 URL 记）：FS/重封装已失败过的 URL 不再自动进，防互踢成环
    @State private var fsFailedURL: String? = nil
    var failedKernelList: [String] {
        var list: [String] = []
        if fsFailedURL == activeURL { list.append("fsplayer") }
        if nativeFallbackURL == activeURL { list.append("avplayer") }
        return list
    }
    @State private var probeDoneURL: String? = nil
    // AV 直连失败自动降 Aether 只降一次（按 URL 记，防环）
    @State private var nativeFallbackURL: String? = nil
    @State private var aetherFailedURL: String? = nil
    @State private var triedVariantIdx: Set<Int> = []
    @State private var terminalError: String? = nil
    // 三内核全败自动换未试档，全试完显形终局错误可重试/换线
    private func advanceDirectAfterFailure() {
        let cur = variantIndex ?? startVariant
        triedVariantIdx.insert(cur)
        if let next = activeVariantURLs.indices.first(where: { !triedVariantIdx.contains($0) }) {
            fsFailedURL = nil; nativeFallbackURL = nil; aetherFailedURL = nil
            kernel = nil
            NotificationCenter.default.post(
                name: Notification.Name("MerlinToast"),
                object: "当前档连不上，自动换档")
            selectVariant(next)
            return
        }
        terminalError = "播放失败：三内核都连不上"
            + (URL(string: activeURL)?.host.map { "（\($0)）" } ?? "")
            + "。可重试或换线。"
        triedVariantIdx = []
    }
    // 直连页只有 Emby/猫源点播，isLive 不靠标题猜（含「直播」二字的片名会误判）。
    // isLiveInput 目前无调用方传 true（Emby/猫源三处均默认 false），保留入参供将来直播直连，
    // 下方 onTime/startAt 已按 !isLive 守卫与 App 路一致，接线时不需再改进度逻辑。
    var isLiveInput = false
    // 卡顿记忆线路身份：progressKey（Emby 服务器+剧 / 猫源站源）+画质桶
    private var stallLine: String {
        StallMemory.lineKey(progressKey.isEmpty ? title : progressKey,
                            QualityBucket.bucket((variantLabels.indices.contains(variantIndex ?? startVariant)
                                ? variantLabels[variantIndex ?? startVariant] : "") + " " + title))
    }
    // 卡顿记忆优先于 startKernel：本线路卡过的内核下次直接跳过（手动切回清除）
    private var effectiveStartKernel: String {
        // Emby 直达 FS（用户拍板不再猜取流形态）：卡顿记忆不压过 FS 起始，手动切走仍可
        let userDefault = UserDefaults.standard.string(forKey: SettingsKey.defaultKernel) ?? "auto"
        // 选自动就真自动：Aether 起始+预探路由，不被 Emby 直达 FS/卡顿记忆顶掉
        if userDefault == "auto" { return "aether" }
        if startKernel == "fsplayer" { return "fsplayer" }
        if userDefault != "auto", StallMemory.preferredKernel(line: stallLine) == nil {
            // 用户默认封装遇直播改 Aether（手动切仍可进重封装）
            return userDefault == "remux" ? "aether" : userDefault  // 重封装不作默认首选
        }
        return StallMemory.preferredKernel(line: stallLine) ?? startKernel
    }
    // 显示用内核：设置选「自动」且没手动切/没卡顿记忆/非 Emby 直达 FS 时显示自动，
    // 内部仍 Aether 起始+预探路由（真机：选自动却显 Aether）
    private var displayKernel: String {
        if let kernel { return kernel }
        let userDefault = UserDefaults.standard.string(forKey: SettingsKey.defaultKernel) ?? "auto"
        if userDefault == "auto" {
            return "auto"
        }
        return effectiveStartKernel
    }
    private var autoRouteEligible: Bool {
        kernel == "auto" || (kernel == nil && (effectiveStartKernel == "aether" || effectiveStartKernel == "auto"))
    }
    private var useFS: Bool {
        (kernel ?? effectiveStartKernel) == "fsplayer"
            || (!isLive && autoRouteEligible && autoFSURL != nil && autoFSURL == activeURL
                && fsFailedURL != activeURL)
    }
    private var probePending: Bool { false }  // 探测并行不挡起播
    private var activeURL: String { currentURL ?? urlString }
    private var activeVariantLabels: [String] {
        if let currentVariantLabels { return currentVariantLabels }
        return variantsStale ? [] : variantLabels
    }
    private var activeVariantURLs: [String] {
        if let currentVariantURLs { return currentVariantURLs }
        return variantsStale ? [] : variantURLs
    }
    // 只认 http/https 绝对地址，垃圾串不进播放器黑屏
    private var validURL: URL? {
        guard let u = URL(string: activeURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
              u.host != nil else { return nil }
        return u
    }
    private var activeTitle: String { currentTitle ?? title }
    private var curEp: Int { epIndex ?? startEpisode }
    private var isLive: Bool { isLiveInput }
    // 剧名（去「· 集名」后缀）：片头/片尾标记 key 口径与 App 路一致
    private var showName: String {
        title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title
    }
    // 集号优先集名解析（第X集/EPX），解析不到用集序；废弃标题末数字组猜集
    private var danmakuEpisode: Int {
        DanmakuTitle.episodeNumber(in: activeTitle) ?? (curEp + 1)
    }
    private var danmakuKey: String {
        // 带 progressKey+集序唯一键：同名同集号不同剧/线路切过去必须重跑，不串弹幕
        "\(progressKey)|\(curEp)|\(showName)|\(danmakuEpisode)|\(curEp == startEpisode ? (danmakuURL ?? "") : "")"
    }
    private var danmakuInfoText: String {
        danmaku.isOn ? "开（\(danmaku.items.count) 条）" : "关"
    }
    // Aether 续播起点：直播不续播；点播取 max(记住进度, 本剧片头标记)
    private var aetherStartAt: Double {
        guard !isLive else { return 0 }
        // 本会话实时位是真相：手动拖回后切内核不被落盘旧大值拽回
        if aetherTimeEp == curEp, aetherTime > 5 { return aetherTime }
        let remember = UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true
        let key = (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)"
        let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        let saved = remember ? Double(dict[key] ?? 0) : 0
        // force 秒数只认起始集：切到别的集 curEp 变了不再套用
        let forced = curEp == startEpisode ? Double(max(forceResumeSeconds, 0)) : 0
        return max(saved, forced, Double(UserDefaults.standard.integer(forKey: "skipIntro." + showName)))
    }
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if resolvingEpisode {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("取流中…").font(.footnote).foregroundStyle(.white.opacity(0.9))
                }
            } else if resolveInitialURL != nil && !initialResolved {
                PlayerLoadingView(stage: initialDiag.isEmpty ? "向服务器取流…" : initialDiag,
                                  timeout: 15, onCancel: { closeDirectPlayer() },
                                  hideClose: !showFullscreen)  // 小窗/独立页已有小返回，只全屏加载自带
            } else if let url = validURL {
                if probePending {
                    PlayerLoadingView(stage: "探测流形态…", timeout: 8,
                                      onCancel: { closeDirectPlayer() },
                                      hideClose: !showFullscreen,
                                      extraActionLabel: "跳过探测直接播",
                                      onExtraAction: { probeDoneURL = activeURL })
                } else if useFS {
                    makeFSPlayerTrialView(
                        url: url, headers: effectiveHeaders,
                        onClose: { closeDirectPlayer() },
                        onFullscreen: { toggleDirectFullscreen() },
                        title: activeTitle, episodeNames: episodeTitles, currentEpisode: curEp,
                        onSelectEpisode: episodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                        variantLabels: activeVariantLabels, currentVariant: variantIndex ?? startVariant,
                        onSelectVariant: activeVariantURLs.count > 1 ? { idx in selectVariant(idx) } : nil,
                        onNext: (curEp + 1 < episodeTitles.count) ? { selectEpisode(curEp + 1) } : nil,
                        onPrev: prevEpisodeAction,
                        isLive: isLive, currentKernel: displayKernel == "auto" ? "auto" : "fsplayer",
                        danmakuOn: danmaku.isOn, danmakuCount: danmaku.items.count,
                        onToggleDanmaku: { danmaku.isOn = $0 },
                        onOpenDanmakuPanel: { showDanmakuPanel = true },
                        externalSubtitles: activeSubtitles.map {
                            FSExternalSubtitle(url: $0.url, label: $0.label, headers: $0.headers)
                        },
                        onKernel: { k in
                            StallMemory.clear(line: stallLine, ifBadKernel: k)
                            if k == "fsplayer" { fsFailedURL = nil }
                            kernel = k
                        },
                        onTime: { t in
                            aetherTimeEp = curEp
                            if abs(t - aetherTime) >= 1 {
                                aetherTime = t
                                if t > 1, historyRecordedEp != curEp { recordHistory(ep: curEp) }
                                let key = (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)"
                                if !isLive && t > 5 && (UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true) {
                                    var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
                                    if ProgressGate.shouldWrite(key: key, t: Int(t)) { dict[key] = Int(t) }
                                    UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
                                }
                            }
                        },
                        onPlayingChange: { danmakuPlaying = $0 },
                        onVideoSize: { size in
                            OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLive)
                        },
                        startAt: aetherStartAt,
                        onMarkIntro: { [show = showName] t in
                            UserDefaults.standard.set(Int(t), forKey: "skipIntro." + show)
                        },
                        onMarkOutro: { [show = showName] remain in
                            UserDefaults.standard.set(Int(remain), forKey: "skipOutro." + show)
                        },
                        onResetSkip: { [show = showName] in
                            UserDefaults.standard.removeObject(forKey: "skipIntro." + show)
                            UserDefaults.standard.removeObject(forKey: "skipOutro." + show)
                        },
                        skipOutro: isLive ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + showName)),
                        failedKernels: failedKernelList,
                        onFailure: fsFailedURL == activeURL ? nil : { _ in
                            fsFailedURL = activeURL
                            StallMemory.record(line: stallLine, badKernel: "fsplayer")
                            if aetherFailedURL == activeURL
                                && nativeFallbackURL == activeURL {
                                advanceDirectAfterFailure()
                            } else { kernel = "avplayer" }
                        }, inline: inlineWindow, closeExitsFullscreenOnly: inlineEmbedded && showFullscreen,
                        isFavorite: isFavorite, onToggleFavorite: { toggleFavorite() },
                        controlsSource: effectiveControlsSource)
                        .id(activeURL + "|fsplayer|\(curEp)")
                        .onAppear { NativePiPSession.shared.takeover(except: nil) }
                        .ignoresSafeArea(edges: inlineWindow ? [] : .all)
                        .playerOrientation(isLive: isLive)
                } else if (kernel ?? effectiveStartKernel) == "aether" || (kernel ?? effectiveStartKernel) == "auto" {
                    makeAetherTrialView(
                        url: url, headers: effectiveHeaders,
                        onClose: { closeDirectPlayer() },
                        onFullscreen: { toggleDirectFullscreen() },
                        title: activeTitle, episodeNames: episodeTitles, currentEpisode: curEp,
                        onSelectEpisode: episodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                        variantLabels: activeVariantLabels, currentVariant: variantIndex ?? startVariant,
                        onSelectVariant: activeVariantURLs.count > 1 ? { idx in selectVariant(idx) } : nil,
                        onNext: (curEp + 1 < episodeTitles.count) ? { selectEpisode(curEp + 1) } : nil,
                        onPrev: prevEpisodeAction,
                        isLive: isLive, currentKernel: displayKernel,
                        danmakuOn: danmaku.isOn, danmakuCount: danmaku.items.count,
                        onToggleDanmaku: { danmaku.isOn = $0 },
                        onOpenDanmakuPanel: { showDanmakuPanel = true },
                        externalSubtitles: activeSubtitles,
                        onKernel: { k in
                            if k == "fsplayer" {
                                StallMemory.record(line: stallLine, badKernel: "aether")
                                if k == "fsplayer" { fsFailedURL = nil }
                            } else { StallMemory.clear(line: stallLine, ifBadKernel: k) }
                            kernel = k
                        },
                        onAutoFailure: {
                            aetherFailedURL = activeURL
                            StallMemory.record(line: stallLine, badKernel: "aether")
                            if fsFailedURL == activeURL
                                && nativeFallbackURL == activeURL {
                                advanceDirectAfterFailure()
                            } else {
                                kernel = fsFailedURL == activeURL ? "avplayer" : "fsplayer"
                            }
                        },
                        onTime: { t in
                            aetherTimeEp = curEp
                            if abs(t - aetherTime) >= 1 {
                                aetherTime = t
                                if t > 1, historyRecordedEp != curEp { recordHistory(ep: curEp) }
                                let key = (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)"
                                if !isLive && t > 5 && (UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true) {
                                    var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
                                    if ProgressGate.shouldWrite(key: key, t: Int(t)) { dict[key] = Int(t) }
                                    UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
                                }
                            }
                        }, onPlayingChange: { danmakuPlaying = $0 }, onVideoSize: { size in
                            OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLive)
                        }, startAt: aetherStartAt,
                        onMarkIntro: { [show = showName] t in
                            UserDefaults.standard.set(Int(t), forKey: "skipIntro." + show)
                        }, onMarkOutro: { [show = showName] remain in
                            UserDefaults.standard.set(Int(remain), forKey: "skipOutro." + show)
                        }, onResetSkip: { [show = showName] in
                            UserDefaults.standard.removeObject(forKey: "skipIntro." + show)
                            UserDefaults.standard.removeObject(forKey: "skipOutro." + show)
                        }, skipOutro: isLive ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + showName)),
                        failedKernels: failedKernelList, inline: inlineWindow, closeExitsFullscreenOnly: inlineEmbedded && showFullscreen,
                        isFavorite: isFavorite, onToggleFavorite: { toggleFavorite() },
                        controlsSource: effectiveControlsSource)
                        .id(activeURL + "|aether|" + (kernel ?? effectiveStartKernel) + "|\(curEp)")
                        // Aether 页接管：停旧 Native 小窗，防跨内核双播
                        .onAppear { NativePiPSession.shared.takeover(except: nil) }
                        .ignoresSafeArea(edges: inlineWindow ? [] : .all)
                        .playerOrientation(isLive: isLive)
                } else {
                MerlinPlayerView(url: url, headers: effectiveHeaders,
                                 title: activeTitle,
                                 danmakuInfoText: danmakuInfoText,
                                 danmakuOn: danmaku.isOn,
                                 onToggleDanmaku: { danmaku.isOn = $0 },
                                 onOpenDanmakuPanel: { showDanmakuPanel = true },
                                 onTime: { t in aetherTime = t; aetherTimeEp = curEp; if t > 1, historyRecordedEp != curEp { recordHistory(ep: curEp) } }, onPlayingChange: { danmakuPlaying = $0 },
                                 kernel: Binding(get: { displayKernel }, set: { StallMemory.clear(line: stallLine, ifBadKernel: $0); kernel = $0 }),
                                 progressKey: (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)",
                                 onPlaybackFailure: {
                                     if nativeFallbackURL == activeURL {
                                         if fsFailedURL == activeURL
                                             && aetherFailedURL == activeURL {
                                             advanceDirectAfterFailure()
                                         }
                                         return
                                     }
                                     nativeFallbackURL = activeURL
                                     StallMemory.record(line: stallLine, badKernel: "avplayer")
                                     if fsFailedURL == activeURL
                                         && aetherFailedURL == activeURL {
                                         advanceDirectAfterFailure()
                                     } else {
                                         kernel = "aether"
                                     }
                                 },
                                 episodeNames: episodeTitles,
                                 currentEpisode: curEp,
                                 onSelectEpisode: episodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                                 variantLabels: activeVariantLabels,
                                 currentVariant: variantIndex ?? startVariant,
                                 onSelectVariant: activeVariantURLs.count > 1 ? { idx in selectVariant(idx) } : nil,
                                 onNext: (curEp + 1 < episodeTitles.count) ? { selectEpisode(curEp + 1) } : nil,
                        onPrev: prevEpisodeAction,
                                 isLive: isLive,
                                 // 直连页无分离音轨，AV 失败手动出口与自动降档同路：切 Aether
                                 fallbackLabel: "切 Aether 播放",
                        failedKernels: failedKernelList,
                                 onErrorFallback: { StallMemory.clear(line: stallLine, ifBadKernel: "aether"); kernel = "aether" },
                                 resumeAt: aetherStartAt,
                                 onFullscreenTap: { toggleDirectFullscreen() }, inline: inlineWindow,
                                 closeExitsFullscreenOnly: inlineEmbedded && showFullscreen,
                                 onCloseTap: { closeDirectPlayer() },
                                 controlsSource: effectiveControlsSource,
                                 isFavorite: isFavorite, onToggleFavorite: { toggleFavorite() })
                    .id(activeURL + (kernel ?? effectiveStartKernel) + "|\(curEp)")
                    .ignoresSafeArea(edges: inlineWindow ? [] : .all)
                }
            } else {
                // 无效 URL 错误态：有退出路，不黑屏困死（导航栏已隐藏）
                VStack(spacing: 16) {
                    Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                    Text("播放地址无效").font(.headline).foregroundStyle(.white)
                    Text(activeURL).font(.caption).foregroundStyle(.white.opacity(0.6))
                        .lineLimit(3).multilineTextAlignment(.center).padding(.horizontal, 32)
                    Button("返回") {
                        OrientationResolver.exitPlayer()
                        dismiss()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 24).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                }
            }
            // 外挂字幕 overlay：原生/重封装无外挂字幕接口，宿主层按时钟渲染 SRT/VTT，
            // 切内核不丢（Aether/FS 自带渲染时不叠加）
            if (!useFS && (kernel ?? effectiveStartKernel) == "avplayer"),
               let cue = subtitleCues.first(where: { let t = aetherTime - UserDefaults.standard.double(forKey: "subtitle.delay"); return t >= $0.start && t <= $0.end }) {
                VStack {
                    Spacer()
                    Text(cue.text)
                        .font(.system(size: CGFloat(PlayerPrefs.subtitleFontSize), weight: .semibold))
                            .shadow(color: PlayerPrefs.subtitleOutline ? .black : .clear, radius: 2)
                        .foregroundStyle(PlayerPrefs.subtitleColor)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.black.opacity(PlayerPrefs.subtitleBackground), in: RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal, 24).padding(.bottom, CGFloat(PlayerPrefs.subtitleBottom))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .allowsHitTesting(false)
            }
            // 弹幕宿主层：三内核共用一份渲染+面板，切内核不丢不重下
            if validURL != nil && terminalError == nil {
                DanmakuOverlay(controller: danmaku, currentTime: aetherTime, isPlaying: danmakuPlaying)
                    .ignoresSafeArea()
            }
            if showDanmakuPanel {
                DanmakuPanel(controller: danmaku) { showDanmakuPanel = false }
            }
            if let terminalError {
                VStack(spacing: 14) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.largeTitle).foregroundStyle(.orange)
                    Text(terminalError).font(.footnote)
                        .foregroundStyle(.white.opacity(0.9))
                        .multilineTextAlignment(.center).padding(.horizontal, 28)
                    HStack(spacing: 12) {
                        Button("重试") {
                            self.terminalError = nil
                            triedVariantIdx = []
                            fsFailedURL = nil; nativeFallbackURL = nil
                            aetherFailedURL = nil; kernel = nil
                            selectVariant(variantIndex ?? startVariant)
                        }
                        if activeVariantURLs.count > 1 {
                            Button("换线") {
                                self.terminalError = nil
                                triedVariantIdx = [variantIndex ?? startVariant]
                                fsFailedURL = nil; nativeFallbackURL = nil
                                aetherFailedURL = nil; kernel = nil
                                advanceDirectAfterFailure()
                            }
                        }
                        Button("取消") { closeDirectPlayer() }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18).padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: Capsule())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
            }
        }
        .overlay(alignment: .topLeading) {
            // 独立直连页内核恒全屏 chrome 形态（自带关闭钮），播放中
            // 不再叠悬浮返回成双出口；只在加载/报错/地址无效（chrome
            // 不在场）时悬浮返回兜底。内嵌小窗由详情小返回负责。
            if !inlineWindow && !showFullscreen
                && (resolvingEpisode
                    || (resolveInitialURL != nil && !initialResolved)
                    || validURL == nil || terminalError != nil) {
                FloatingBackButton(onDark: true, followsControls: true,
                                   controlsSource: effectiveControlsSource) {
                    closeDirectPlayer()
                }
                    .padding(.leading, 4)
                    .padding(.top, 39) /*三钮再下移3pt中心61*/
                    .zIndex(50)
            }
        }
        .frame(maxWidth: .infinity,
               maxHeight: inlineWindow ? UIScreen.main.bounds.width * 9 / 16 : .infinity)
        // 不 clipped：同上，顶栏按钮 offset 出窗外不许被裁
        .animation(Theme.Motion.drawer, value: showDanmakuPanel)
        // 内嵌时导航栏为状态栏白字而可见，标题须空免片名露黑顶带中央
        .navigationTitle(inlineWindow ? "" : activeTitle)
        .navigationBarTitleDisplayMode(.inline)
        // 系统返回一律藏：详情小返回/全屏 chrome/独立小返回三选一，
        // 不许系统玻璃圆底再叠一份（Emby/猫详情重叠旧口）
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .tabBar)
        // 黑顶带状态栏白字真修（0.3.117）：导航栏不隐藏+透明背景
        // visible+dark scheme，barStyle=.black 定白字；空 bar 触摸
        // 由 detailLightStatusBar 关掉，不拦截三钮（见 App.swift 定义）。
        // 全屏/非内嵌 bar 隐藏、状态栏随全屏隐藏。
        .toolbar(inlineWindow ? .visible : .hidden, for: .navigationBar)
        .toolbarBackground(Color.clear, for: .navigationBar)
        .toolbarBackground(inlineWindow ? .visible : .hidden, for: .navigationBar)
        .toolbarColorScheme(inlineWindow ? .dark : nil, for: .navigationBar)
        .detailLightStatusBar(active: inlineWindow)
        .onChange(of: showFullscreen) { shown in
            onFullscreenChange?(shown)
            OrientationResolver.inlineMode = !shown
            OrientationResolver.setFullscreenCover(shown)
            if !shown { OrientationResolver.exitPlayer() }
        }
        .onDisappear {
            if showFullscreen {
                onFullscreenChange?(false)
                OrientationResolver.setFullscreenCover(false)
                OrientationResolver.exitPlayer()
            }
        }
        .onAppear {
            // 开始全屏：内嵌首载自动扩满，只转一次
            if PlayerPrefs.startFullscreen && inlineEmbedded && !didStartFullscreen {
                didStartFullscreen = true
                showFullscreen = true
            }
            if inlineEmbedded {
                OrientationResolver.inlineMode = !showFullscreen
                if !showFullscreen { OrientationResolver.exitPlayer() }
            } else {
                // Emby/猫源/网盘直达播放页先锁竖屏，点全屏钮才横屏，不自动跳横屏
                OrientationResolver.beginDirectPlayer()
            }
            // 历史等真播出时间再记（旧版进页就记，播不了也进历史）
        }
        .task {
            guard let resolveInitialURL, !initialResolved else { return }
            do {
                let resolved = try await resolveInitialURL()
                currentURL = resolved.url
                resolvedHeaders = resolved.headers
            } catch {
                initialDiag = "取流失败：\(error.localizedDescription)，已兜底直链"
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
            initialResolved = true
        }
        .task {
            // 初始档与切档同口径清洗：只有带清晰度档位的外部直连（猫源）走，
            // Emby 无档位不进、原链路零影响。切集后 selectGen 变，迟到结果作废。
            guard variantURLs.count > 1, currentURL == nil,
                  let u = URL(string: urlString), u.host != nil else { return }
            let gen = selectGen
            let cleaned = await Self.applyAdSkipDirect(url: u, headers: effectiveHeaders, isLive: isLive)
            guard gen == selectGen, currentURL == nil, variantIndex == nil else { return }
            if cleaned.absoluteString != urlString { currentURL = cleaned.absoluteString }
        }
        .task(id: activeSubtitles.first?.url.absoluteString ?? "") {
            guard let sub = activeSubtitles.first else { subtitleCues = []; return }
            let key = sub.url.absoluteString
            guard subtitleCueKey != key else { return }
            subtitleCueKey = key
            var req = URLRequest(url: sub.url)
            req.timeoutInterval = 10
            (sub.headers ?? [:]).forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
            guard let (data, _) = try? await URLSession.shared.data(for: req),
                  data.count <= 4 * 1024 * 1024,
                  let text = String(data: data, encoding: .utf8)
                      ?? String(data: data, encoding: .isoLatin1) else { return }
            guard subtitleCueKey == key else { return }
            subtitleCues = Self.parseSubtitleCues(text)
        }
        .task(id: danmakuKey) {
            // 自带弹幕只认首集那份：切集 resolveEpisodeURL 不回弹幕，旧 URL 是上一集的，
            // 切集后 provided 置 nil 走自动匹配（旧版切集串弹幕/恒 0 条）
            danmaku.prepare(title: showName,
                            episodeIndex: danmakuEpisode - 1,
                            isLive: isLive,
                            providedURL: activeDanmakuURL,
                            identity: "\(progressKey)|\(curEp)")
        }
        .task(id: activeURL + (autoRouteEligible ? "|probe" : "")) {
            guard !isLive, autoRouteEligible, let url = validURL else { return }
            // 按进入时的原始串记账：activeURL 与 url.absoluteString 编码形态可能不同，
            // 旧版拿两者互比会把结果丢掉、probePending 永不解除
            let target = activeURL
            let r = await StreamProbe.probe(url: url, headers: effectiveHeaders, isLive: isLive)
            // 期间切集/切档或用户已点「跳过探测直接播」：结果作废，不中途换内核
            guard activeURL == target, probeDoneURL != target else { return }
            if let size = r.videoSize {
                OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLive)
            }
            if r.weirdStream && aetherTime < 2 { autoFSURL = target }
            probeDoneURL = target
        }
    }
    // 与进度保存同 key：progressKey|集序，继续观看「看到 mm:ss」才查得到
    func recordHistory(ep: Int) {
        guard let historyId, !progressKey.isEmpty else { return }
        historyRecordedEp = ep
        if let historyPoster, !historyPoster.isEmpty {
            UserDefaults.standard.set(historyPoster, forKey: "nowPlaying.artworkURL")
        }
        HistoryStore.shared.record(id: historyId, title: historyTitle ?? title,
                                   poster: historyPoster, progressKey: "\(progressKey)|\(ep)",
                                   moduleId: historyModuleId, itemId: historyItemId, itemRef: historyItemRef,
                                   origin: historyOrigin, clearOrigin: historyOrigin == nil,
                                   resumeEpisodeId: episodeIds.indices.contains(ep) ? episodeIds[ep] : nil)
    }
}

// MARK: - 网页嗅探
final class WebSniffer: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<String?, Never>?
    private var timer: Timer?
    private var cancelled = false

    func sniff(url: URL, headers: [String: String]) async -> String? {
        sniffHeaders = headers
        // 真取消：切资源/取消解析时停 WebView 与计时，不靠代次丢弃迟到结果
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
            if cancelled { cont.resume(returning: nil); return }
            continuation = cont
            DispatchQueue.main.async { [weak self] in
                guard let self else { cont.resume(returning: nil); return }
                let config = WKWebViewConfiguration()
                let script = WKUserScript(source: """
                (function(){
                  window.__found = [];
                  function push(u){ try{
                    if(!u) return;
                    u = new URL(String(u), location.href).href;
                    if(!/\\.(m3u8|mp4|flv|mpd)(\\?|$)/i.test(u)
                       && !/(playlist|manifest|hls|stream)/i.test(u)) return;
                    if(window.__found.some(function(f){return f.u===u;})) return;
                    window.__found.push({u:u, t:Date.now()});
                  }catch(e){} }
                  var of = window.fetch;
                  window.fetch = function(){ try{ push(arguments[0] && arguments[0].url || arguments[0]); }catch(e){} return of.apply(this, arguments); };
                  var oo = XMLHttpRequest.prototype.open;
                  XMLHttpRequest.prototype.open = function(m, u){ push(u); return oo.apply(this, arguments); };
                  setInterval(function(){
                    document.querySelectorAll('video,source').forEach(function(v){ push(v.src || v.currentSrc); });
                    try{ performance.getEntriesByType('resource').forEach(function(r){ push(r.name); }); }catch(e){}
                  }, 500);
                })();
                """, injectionTime: .atDocumentStart, forMainFrameOnly: false)
                config.userContentController.addUserScript(script)
                let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
                wv.navigationDelegate = self
                self.webView = wv
                var req = URLRequest(url: url)
                headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
                wv.load(req)
                var ticks = 0
                self.timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
                    guard let self else { t.invalidate(); return }
                    ticks += 1
                    // m3u8 优先：先有非 m3u8 时多等约 1 秒看有没有 m3u8
                    let js = """
                    (function(){
                      var f = window.__found || [];
                      if (!f.length) return '';
                      var m = f.filter(function(x){ return /\\.m3u8(\\?|$)/i.test(x.u); });
                      // 候选全回 Swift 侧验时长：广告清单常先到且短，只取第一个会播广告
                      if (m.length) return JSON.stringify(f.map(function(x){return x.u;}));
                      if (Date.now() - f[0].t > 1000) return JSON.stringify(f.map(function(x){return x.u;}));
                      return '';
                    })()
                    """
                    self.webView?.evaluateJavaScript(js) { value, _ in
                        if let s = value as? String, !s.isEmpty {
                            self.finish(s)
                        } else if ticks >= 25 {
                            self.finish(nil)
                        }
                    }
                }
            }
            }
        } onCancel: {
            DispatchQueue.main.async { [weak self] in
                self?.cancelled = true
                self?.finish(nil)
            }
        }
    }

    private var sniffHeaders: [String: String] = [:]
    private func finish(_ result: String?) {
        timer?.invalidate(); timer = nil
        webView?.stopLoading(); webView = nil
        let cont = continuation
        continuation = nil
        guard let result,
              let data = result.data(using: .utf8),
              let candidates = try? JSONDecoder().decode([String].self, from: data),
              !candidates.isEmpty else {
            cont?.resume(returning: result)
            return
        }
        // 候选校验：m3u8 拉清单算总时长，短广告清单（<30s）让位给长清单；
        // 全短/拉不到回第一个 m3u8（或第一个候选），不吞结果
        let headers = sniffHeaders
        Task {
            var best: (url: String, duration: Double)? = nil
            var firstHLS: String? = nil
            for cand in candidates.prefix(6) {
                guard let u = URL(string: cand), u.host != nil else { continue }
                let isHLS = u.pathExtension.lowercased() == "m3u8"
                    || cand.lowercased().contains("m3u8")
                if isHLS, firstHLS == nil { firstHLS = cand }
                guard isHLS else { continue }
                var req = URLRequest(url: u)
                req.timeoutInterval = 6
                headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
                guard let (data, _) = try? await URLSession.shared.data(for: req),
                      data.count <= 2 * 1024 * 1024,
                      let text = String(data: data, encoding: .utf8),
                      text.contains("#EXTM3U") else { continue }
                var duration = 0.0
                for line in text.components(separatedBy: .newlines)
                where line.hasPrefix("#EXTINF:") {
                    duration += Double(line.dropFirst(8).split(separator: ",").first ?? "") ?? 0
                }
                // master 清单无 EXTINF：视为长清单优先
                if duration == 0, text.contains("#EXT-X-STREAM-INF") { duration = 99999 }
                if best == nil || duration > best!.duration { best = (cand, duration) }
                if duration >= 30 { break }
            }
            cont?.resume(returning: best?.url ?? firstHLS ?? candidates.first)
        }
    }
}


extension DirectPlayerPage {
    /// 直连页切清晰度统一走 AdSkip 清洗（与 PlayerPage.selectVariant 同口径）：
    /// 旧版四内核直赋裸 URL，猫源 HLS 广告永不清洗、切档广告回来。
    /// 代次+档位双守卫防连点/切集串档；清洗失败回原地址不挡播放。
    func selectVariant(_ idx: Int) {
        guard activeVariantURLs.indices.contains(idx),
              let u = URL(string: activeVariantURLs[idx]), u.host != nil else { return }
        variantIndex = idx
        if activeVariantLabels.indices.contains(idx) {
            PlayerPrefs.rememberQualityLabel(activeVariantLabels[idx])
        }
        let gen = selectGen
        let hdrs = effectiveHeaders
        Task { @MainActor in
            let cleaned = await Self.applyAdSkipDirect(url: u, headers: hdrs, isLive: isLive)
            guard gen == selectGen, variantIndex == idx else { return }
            currentURL = cleaned.absoluteString
        }
    }

    /// HLS 经本地代理清洗；直播只重写给 .m3u8 形态不删段；非 HLS/本地回原址。
    static func applyAdSkipDirect(url: URL, headers: [String: String], isLive: Bool) async -> URL {
        guard url.scheme == "http" || url.scheme == "https" else { return url }
        guard url.pathExtension.lowercased() == "m3u8" else { return url }
        if isLive {
            return await AdSkipProxy.shared.playlistURL(for: url, headers: headers, clean: false) ?? url
        }
        guard AdSkip.enabled else { return url }
        return await AdSkipProxy.shared.playlistURL(for: url, headers: headers, clean: true) ?? url
    }

    static func parseSubtitleCues(_ text: String) -> [(start: Double, end: Double, text: String)] {
        func stamp(_ s: String) -> Double? {
            let parts = s.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: ",", with: ".").split(separator: ":")
            guard parts.count == 3 || parts.count == 2 else { return nil }
            let nums = parts.map { Double($0) ?? -1 }
            guard nums.allSatisfy({ $0 >= 0 }) else { return nil }
            return nums.count == 3 ? nums[0] * 3600 + nums[1] * 60 + nums[2]
                                   : nums[0] * 60 + nums[1]
        }
        var cues: [(Double, Double, String)] = []
        for block in text.components(separatedBy: "\n\n") {
            let lines = block.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard let timing = lines.first(where: { $0.contains("-->") }) else { continue }
            let sides = timing.components(separatedBy: "-->")
            guard sides.count == 2,
                  let start = stamp(String(sides[0].split(separator: " ").last ?? "")),
                  let end = stamp(String(sides[1].split(separator: " ").first ?? ""))
            else { continue }
            let body = lines.filter { $0 != timing && Int($0) == nil }
                .joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            if !body.isEmpty { cues.append((start, end, body)) }
            if cues.count >= 10000 { break }
        }
        return cues
    }

    func selectEpisode(_ idx: Int) {
        guard episodeTitles.indices.contains(idx) else { return }
        selectGen += 1
        let gen = selectGen
        epIndex = idx
        // 切集重置 tried 账：旧集试过的档不带到新集
        triedVariantIdx = []
        terminalError = nil
        aetherTime = 0   // 弹幕时钟随切集归零，旧集时刻不串新集窗口
        // 清晰度串台修复：旧集档位作废（标签/下标都不沿用），本集只有 resolve 回的单 url
        variantIndex = nil
        variantsStale = true
        if let resolveEpisodeURL {
            // 解析期先停旧流（哨兵空串防回落首集 urlString）、标题/历史等成功后才换，
            // 代次守卫防 A→B→A 串台；旧版旧流顶新标题播、进度写进新集
            resolvingEpisode = true
            currentURL = ""
            Task { @MainActor in
                let r = await resolveEpisodeURL(idx)
                guard gen == selectGen else { return }
                resolvingEpisode = false
                if let r {
                    currentURL = r.url
                    resolvedHeaders = r.headers
                    if let subs = r.subtitles { currentSubtitles = subs }
                    if let dm = r.danmakuURL { currentDanmakuURL = dm }
                    if !r.variantURLs.isEmpty {
                        currentVariantLabels = r.variantLabels
                        currentVariantURLs = r.variantURLs
                        variantsStale = false
                        variantIndex = r.variantURLs.firstIndex(of: r.url)
                    }
                } else if episodeURLs.indices.contains(idx), !episodeURLs[idx].isEmpty {
                    currentURL = episodeURLs[idx]
                } else {
                    currentURL = nil
                }
                currentTitle = episodeTitles[idx]
                recordHistory(ep: idx)
            }
        } else if episodeURLs.indices.contains(idx), !episodeURLs[idx].isEmpty {
            currentURL = episodeURLs[idx]
            currentTitle = episodeTitles[idx]
            recordHistory(ep: idx)
        }
    }
}

// MARK: - 播放器（原生 AVPlayer：规矩流直开 / 重封装本地 HLS 呈现）
struct MerlinPlayerView: View {
    let url: URL
    var headers: [String: String] = [:]
    let title: String
    // 弹幕状态/面板在宿主 DanmakuController，本页只剩入口回调+信息快照+时钟上报
    var danmakuInfoText: String = "关"
    var danmakuOn: Bool = true
    var onToggleDanmaku: ((Bool) -> Void)? = nil
    var onOpenDanmakuPanel: (() -> Void)? = nil
    var onTime: ((Double) -> Void)? = nil
    var onPlayingChange: ((Bool) -> Void)? = nil
    @Binding var kernel: String
    var progressKey: String = ""
    var onPlaybackFailure: (() -> Void)? = nil
    // Rex 面板数据（选集/清晰度/下一集），无数据时对应按钮不出现
    var episodeNames: [String] = []
    var currentEpisode: Int = 0
    var onSelectEpisode: ((Int) -> Void)? = nil
    var variantLabels: [String] = []
    var currentVariant: Int = 0
    var onSelectVariant: ((Int) -> Void)? = nil
    var onNext: (() -> Void)? = nil
    var onPrev: (() -> Void)? = nil
    var isLive = false
    // 重封装真实时长/产出完成态：EVENT 清单时长是产出量，不能拿它判播完/清进度
    // 显性提示（如分离音轨未合流无声），不许静默
    var notice: String? = nil
    // 错误页主出口文案+动作由宿主按实际回退路由下传，不许写死「切 Aether」：
    // 分离音轨切 Aether 会被强制重封装路由顶回（假出口），须切重封装合流；
    // 重封装内层失败须走宿主 onFallback（无声 AV/Aether），文案与动作必须一致。
    // fallbackLabel 传 nil 则只剩「关闭」出口；onErrorFallback 为 nil 时默认切 Aether
    var fallbackLabel: String? = "切 Aether 播放"
    var failedKernels: [String] = []
    var currentKernelName: String = "avplayer"
    var onErrorFallback: (() -> Void)? = nil
    // 重封装重建/干扰恢复时宿主下传的续播位置（>5 优先于进度记录，BUG-21）
    var resumeAt: Double = 0
    // 内嵌小窗全屏钮：宿主接管开全屏层；nil 时默认旋转方向
    var onFullscreenTap: (() -> Void)? = nil
    // 内嵌小窗标记：顶栏边距按窗内算，不扩安全区
    var inline = false
    var closeExitsFullscreenOnly = false
    // 全屏返回箭头专用回调（回详情），与切屏 onFullscreenTap 分开，
    // 旧版共用导致 Direct 原生点箭头只旋转不回详情
    var onCloseTap: (() -> Void)? = nil
    // 详情悬浮返回跟控件显隐来源（详情持有下传）：显隐变化广播，nil 不广播
    var controlsSource: UUID? = nil
    // 全屏喜欢钮：宿主下传收藏态+切换（同步详情收藏），无身份传 nil 不显钮
    var isFavorite: Bool? = nil
    var onToggleFavorite: (() -> Void)? = nil
    @Environment(\.scenePhase) private var scenePhase
    @State private var wasBackgrounded = false
    @State private var skippedIntro = false
    @State private var skippedOutro = false
    @State private var autoNextFired = false
    @State private var sawMidPlayback = false
    @State private var stallSeconds = 0
    @State private var lastStallCheckTime = -1
    @State private var stallFired = false
    @StateObject private var coordinator = NativePlayerCoordinator()
    @State private var seekHint: String?
    @State private var dragStartTime: Int?
    @State private var dragStartBrightness: CGFloat = 0.5
    @State private var dragStartVolume: Float = 0.5
    @State private var skipTask: Task<Void, Never>?
    @State private var manualOrientationOverride = false
    @State private var showControls = true
    @State private var videoRotation = 0
    @State private var hideTask: Task<Void, Never>?
    @State private var panel: String?
    // 设置面板：竖屏底部弹屏（sheet 盖详情下半屏，照映匣）、横屏右侧栏 panel="settings"
    @State private var showSettingsSheet = false
    @State private var settingsPage: String? = nil
    @State private var timerTick = 0
    @State private var infoOverlayOn = false  // 当前屏会话态，离开即灭
    // 手势设置（播放设置「手势」区，四内核同键）
    @AppStorage(SettingsKey.longPressRate) private var longPressRate = 2.0
    @AppStorage(SettingsKey.brightnessVolumeGesture) private var brightnessVolumeGesture = true
    @AppStorage("seekSeconds") private var seekSeconds = 10
    @State private var rateBeforeLongPress: Float? = nil
    @State private var gestureLocked = false
    // 播放窗实测尺寸：手势分区/底栏让行按窗算不按屏算（内嵌小窗
    // 高只有 16:9，按屏高判底栏 150pt 永不命中、拖底栏误 seek，
    // Aether/FS 早已按 geo 算，原生漏改）
    @State private var playerSize: CGSize = .zero
    private var gestureWidth: CGFloat {
        playerSize.width > 0 ? playerSize.width : UIScreen.main.bounds.width
    }
    private var gestureHeight: CGFloat {
        playerSize.height > 0 ? playerSize.height : UIScreen.main.bounds.height
    }
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        playerContent
            .playerOrientation(isLive: isLive)
            // 全局定时自查 + 锁屏 Now Playing 上报（照映匣，四内核同貌）
            .task {
                while !Task.isCancelled {
                    checkSleepTimer()
                    NowPlayingBridge.post(title: title,
                                          pos: Double(coordinator.currentTime),
                                          dur: Double(coordinator.totalTime),
                                          playing: !coordinator.isPaused,
                                          rate: coordinator.rate)
                    timerTick += 1
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NowPlayingBridge.commandName)) { note in
                handleRemoteCommand(note.userInfo)
            }
    }

    private var playerContent: some View {
        ZStack {
            GeometryReader { geo in
                // 旋转画面：90/270 宽高互换再转，包围盒回容器不裁切
                // （旧版只 rotationEffect 不互换，画面被 clipped 裁掉大半）
                let surface = PictureMode.surfaceSize(container: geo.size,
                                                      rotation: videoRotation)
                NativePlayerLayerView(coordinator: coordinator)
                    .id(url.absoluteString + (inline ? "-inline" : "-full"))
                    .frame(width: surface.width, height: surface.height)
                    .scaleEffect(x: PictureMode.coverScale(container: surface, fill: coordinator.fillMode, aspect: coordinator.aspectMode).width,
                                 y: PictureMode.coverScale(container: surface, fill: coordinator.fillMode, aspect: coordinator.aspectMode).height)
                    .rotationEffect(.degrees(Double(videoRotation)))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .onAppear { playerSize = geo.size }
                    .onChange(of: geo.size) { _, size in playerSize = size }
            }
            .clipped()
            // 手势只挂画面层（与 Aether 页同口径）：旧版挂整个 ZStack，
            // 双击/单击 exclusive 手势与控制层按钮抢点按，点了没反应。
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture(count: 2).onEnded { value in
                guard !gestureLocked else { return }
                handleDoubleTap(x: value.location.x, width: gestureWidth)
            }.exclusively(before: TapGesture().onEnded {
                guard !gestureLocked else { return }
                if panel != nil { closePanel(); return }
                withAnimation(Theme.Motion.base) { showControls.toggle() }
                if showControls { scheduleHide() } else { hideTask?.cancel() }
            }))
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onChanged { value in
                        guard !gestureLocked else { return }
                        // 下半屏上滑 48pt 锁定（Marco）：先于亮度/音量判定，锁后只剩解锁钮
                        if !inline, value.translation.height < -48,
                           abs(value.translation.height) > abs(value.translation.width),
                           value.startLocation.y > gestureHeight * 0.55 {
                            gestureLocked = true; showControls = false
                            seekHint = nil; dragStartTime = nil
                            return
                        }
                        // 进度条/底栏区域让行：外层横滑不在底部 150pt 内抢 seek（双 seek/底栏误 seek）
                        if value.startLocation.y > gestureHeight - 150 { return }
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if abs(dx) > abs(dy) {
                            if isLive { return }
                            if dragStartTime == nil { dragStartTime = coordinator.currentTime }
                            let delta = Int(dx / 10)
                            // 提示落点与 seek 钳制同口径（已产出范围），不提示假落点
                            var target = max(0, (dragStartTime ?? 0) + delta)
                            let end = coordinator.seekableEnd
                            if end > 0 { target = min(target, max(0, Int(end) - 1)) }
                            seekHint = "\(delta >= 0 ? "+" : "")\(delta)s  \(fmt(target)) / \(coordinator.totalTime > 0 ? fmt(coordinator.totalTime) : "--:--")"
                        } else if !brightnessVolumeGesture {
                            return
                        } else if value.startLocation.x < gestureWidth / 2 {
                            if dragStartTime == nil { dragStartBrightness = UIScreen.main.brightness; dragStartTime = -1 }
                            UIScreen.main.brightness = min(1, max(0, dragStartBrightness - dy / 300))
                            seekHint = "亮度 \(Int(UIScreen.main.brightness * 100))%"
                        } else {
                            if dragStartTime == nil { dragStartVolume = coordinator.volume; dragStartTime = -1 }
                            coordinator.volume = min(1, max(0, dragStartVolume - Float(dy) / 300))
                            seekHint = "音量 \(Int(coordinator.volume * 100))%"
                        }
                    }
                    .onEnded { value in
                        if value.startLocation.y > gestureHeight - 150 {
                            dragStartTime = nil
                            return
                        }
                        if abs(value.translation.width) > abs(value.translation.height),
                           let start = dragStartTime, start >= 0 {
                            coordinator.seek(time: TimeInterval(max(0, start + Int(value.translation.width / 10))))
                        }
                        dragStartTime = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { seekHint = nil }
                    }
            )
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.45)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .onChanged { state in
                        guard !gestureLocked else { return }
                        if case .second(_, let drag) = state, !coordinator.isPaused {
                            if rateBeforeLongPress == nil { rateBeforeLongPress = coordinator.rate }
                            // 长按横滑调档 1.25–3×，松手恢复原倍速
                            coordinator.rate = PlayerGesturePrefs.adjustedRate(
                                base: longPressRate, dx: drag?.translation.width ?? 0)
                            seekHint = PlayerGesturePrefs.rateText(coordinator.rate)
                        }
                    }
                    .onEnded { _ in endLongPress() }
            )
            // 首帧前加载提示：knownDuration 使 totalTime 起播前就非 0，
            // 旧条件 totalTime==0 致提示消失、黑屏无反馈；改看首帧信号
            if coordinator.errorText == nil && coordinator.currentTime == 0
                && coordinator.naturalSize == .zero {
                // 加载态与 Aether 同文案：直播「直播加载中」、点播菊花
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(isLive ? "直播加载中" : "连接源站 · 缓冲中…")
                        .font(.footnote).foregroundStyle(.white.opacity(0.9))
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
            if let err = coordinator.errorText {
                // 错误页必须压过控制层：旧版在控制层下层，中央播放键/底栏 pill
                // 压住错误页按钮，点了没反应像 UI 全死。控制层同时隐藏（见下）。
                ZStack {
                    Color.black.opacity(0.55).ignoresSafeArea()
                // 紧凑排布：内嵌小窗只有 16:9 高，旧版内容超高被 clipped，
                // 顶部「播放失败」顶到导航栏下被遮。缩小图标/间距/按钮内边距，
                // 整体留出顶部安全边距，标题不再与导航栏重叠。
                VStack(spacing: 6) {
                    Image(systemName: "play.slash").font(.title3).foregroundStyle(.orange)
                    Text("播放失败").font(.headline).foregroundStyle(.white)
                    Text(err).font(.footnote).foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center).padding(.horizontal, 32)
                    // 全内核切换：分离音轨等特殊回退仍走 fallbackLabel 主出口，
                    // 其余逐个可切，当前/已试失败标灰
                    KernelSwitchRow(current: currentKernelName,
                                    failedKernels: failedKernels) { value in
                        if value == "aether", onErrorFallback != nil {
                            onErrorFallback?()
                        } else {
                            kernel = value
                        }
                    }
                    HStack(spacing: 14) {
                        Button("重试") { coordinator.retryPlayback() }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16).padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                        if let fallbackLabel, fallbackLabel != "切 Aether 播放" {
                            Button(fallbackLabel) {
                                if let onErrorFallback { onErrorFallback() }
                                else { kernel = "aether" }
                            }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16).padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        Button("复制诊断") {
                            let text = "Fengplayer 播放诊断\n内核: \(currentKernelName)\n错误: \(err)\n地址: \(url.scheme ?? "")://\(url.host ?? "")\(url.port.map { ":\($0)" } ?? "")\(url.path)?\(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name).joined(separator: "&") ?? "")\nAdSkip: \(AdSkip.enabled ? "开" : "关")\nheaders键: \(headers.keys.sorted().joined(separator: ","))\n时间: \(Date())"
                            UIPasteboard.general.string = text
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        Button("关闭") { closePlayer() }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16).padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }
                .padding(.top, 12).padding(.bottom, 8)
                }
                .zIndex(2)
            }
            if let notice {
                VStack {
                    Text(notice).font(.caption.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                }
                .padding(.top, 64)
                .allowsHitTesting(false)
            }
            if infoOverlayOn && !showControls {
                PlaybackInfoOverlay(lines: infoOverlayLines)
                    .padding(.leading, 12).padding(.top, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: .topLeading)
            }
            if showControls && !gestureLocked && coordinator.errorText == nil {
                RexOverlay(coordinator: coordinator,
                           kernel: $kernel,
                           onClose: { closePlayer() },
                           onFullscreen: { if let onFullscreenTap { onFullscreenTap() } else { toggleOrientation() } },
                           onInteract: { scheduleHide() },
                           onPanel: { kind in
                               // 弹幕/倍速/选集与设置同面板：直达对应子页，
                               // 不浮层盖播放窗（2026-12-21 定版）
                               if kind == "danmaku" { openSettings(page: "danmaku") }
                               else if kind == "speed" { openSettings(page: "speed") }
                               else if kind == "episodes" { openSettings(page: "episodes") }
                               else if kind == "settings" { openSettings() }
                               else { withAnimation(Theme.Motion.drawer) { panel = kind } }
                           },
                           onNext: onNext, onPrev: onPrev,
                           isLive: isLive, inline: inline, closeAsBack: closeExitsFullscreenOnly,
                           title: title, isFavorite: isFavorite,
                           onFavorite: onToggleFavorite,
                           hasEpisodes: !episodeNames.isEmpty)
                    .buttonStyle(PressableButtonStyle())
            }
            if let panel {
                panelView(panel)
            }
            if coordinator.isPiPActive {
                PiPPlaceholderView { coordinator.restoreFromPiPIfNeeded() }
                    .zIndex(25)
            }
            if gestureLocked {
                GestureLockOverlay { gestureLocked = false; showControls = true; scheduleHide() }
                    .zIndex(30)
            }
            if let seekHint {
                VStack(spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: seekHint.hasPrefix("亮度") ? "sun.max.fill"
                              : seekHint.hasPrefix("音量") ? "speaker.wave.2.fill" : "forward.fill")
                        Text(seekHint).font(.headline.monospacedDigit())
                    }
                    if let pct = hintPercent(seekHint) {
                        Capsule().fill(.white.opacity(0.3))
                            .frame(width: 120, height: 4)
                            .overlay(alignment: .leading) {
                                Capsule().fill(.white).frame(width: 120 * pct, height: 4)
                            }
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
                .foregroundStyle(.white)
                .offset(y: -110)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(Theme.Motion.base, value: showControls)
        .onChange(of: showControls) { _, v in
            PlayerPrefs.postControlsVisible(source: controlsSource, visible: v)
        }
        .animation(Theme.Motion.drawer, value: panel)
        .sheet(isPresented: $showSettingsSheet, onDismiss: { scheduleHide() }) {
            settingsPanel
                .presentationDetents([.fraction(0.62), .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
                .presentationBackground(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
        }
        .animation(Theme.Motion.fast, value: seekHint)
        .onChange(of: coordinator.currentTime) { t in
            // 续播定位未落地 currentTime 是种子/真实 0 交替，不报宿主
            if !coordinator.resumePending { onTime?(Double(t)) }
        }
        .onChange(of: coordinator.isPaused) { paused in onPlayingChange?(!paused) }
        .onChange(of: coordinator.isWaiting) { waiting in
            if waiting { onPlayingChange?(false) }
            else if !coordinator.isPaused { onPlayingChange?(true) }
        }
        .onAppear {
            PlayerPrefs.postControlsVisible(source: controlsSource, visible: showControls)
            scheduleHide()
            coordinator.rate = Float({ () -> Double in
                if let legacy = UserDefaults.standard.object(forKey: "aether.rate") as? Double {
                    UserDefaults.standard.set(legacy, forKey: SettingsKey.defaultRate)
                    UserDefaults.standard.removeObject(forKey: "aether.rate")
                    return legacy
                }
                // 按剧倍速键与 Aether/FS 同口径（只认「 · 」分隔，
                // 裸·截断会与另两核存的键对不上、不同剧同首段串速）
                if let saved = PlayerPrefs.savedShowRate(title: title) {
                    return saved
                }
                return UserDefaults.standard.object(forKey: SettingsKey.defaultRate) as? Double ?? 1.0
            }())
            coordinator.fillMode = PictureMode.loadFill()
            coordinator.aspectMode = PictureMode.loadAspect()
            coordinator.onFailure = onPlaybackFailure
            coordinator.progressKey = progressKey
            let startAt: Double = {
                // resumeAt 由宿主按记住进度门控后下传（含跳片头/实时进度），此处直接用
                if !isLive, resumeAt > 5 { return resumeAt }
                guard !isLive, !progressKey.isEmpty,
                      UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true,
                      let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int],
                      let t = dict[progressKey], t > 5 else { return 0 }
                return Double(t)
            }()
            coordinator.load(url: url, headers: headers, startAt: startAt,
                             bufferSeconds: UserDefaults.standard.object(forKey: SettingsKey.bufferSeconds) as? Double ?? 60,
                             isLive: isLive,
                             knownDuration: 0)
            skipTask?.cancel()
            skipTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    let cur = coordinator.currentTime
                    let total = coordinator.totalTime
                    if !isLive, !progressKey.isEmpty, !coordinator.resumePending, cur > 5, cur % 5 == 0,
                       UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true {
                        var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
                        if ProgressGate.shouldWrite(key: progressKey, t: cur) { dict[progressKey] = cur }
                        UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
                    }
                    let effectiveTotal = total
                    // 只按本剧标记自动跳，不用全局默认秒数（用户定版）
                    let showKey = title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title
                    let skipIntro = UserDefaults.standard.integer(forKey: "skipIntro." + showKey)
                    let skipOutro = UserDefaults.standard.integer(forKey: "skipOutro." + showKey)
                    // 跳片头目标未产出时不消费标记：等产出追上再跳，
                    // 旧版 seek 钳边缘+标记已清，片头永远跳不过去
                    if skipIntro > 0 && !skippedIntro && cur > 0 && cur < skipIntro
                        && coordinator.canSeek(to: TimeInterval(skipIntro)) {
                        skippedIntro = true
                        coordinator.seek(time: TimeInterval(skipIntro))
                    }
                    if skipOutro > 0 && !skippedOutro && effectiveTotal > 0
                        && cur >= effectiveTotal - skipOutro {
                        skippedOutro = true
                        coordinator.seek(time: TimeInterval(effectiveTotal))
                    }
                    // 自动下一集：播到片尾触发一次；
                    // 须先真实播过中段，防续播落在片尾/时长误报一进页就跳集；直播 total=0 不触发
                    if total > 10 && cur > 2 && cur < total - 2 { sawMidPlayback = true }
                    // 卡死看门狗：播放中进度不推进触发失败回退（原生档此前只有 item.failed）；
                    // 起播卡在 0 给 30 秒（慢网探测），已起播冻结 15 秒
                    // waiting（贴直播边缘/断流等数据）也算卡死：旧版只认 !isPaused，
                    // AVPlayer waiting 时 isPaused 可能为 true，看门狗永不触发。
                    // 小窗活跃/App 非活跃不判卡死：后台进度信号不可靠，误判切内核会杀
                    // 小窗且重封装后台拉不到流 open_input 失败；期间清零，回前台重新计时。
                    let suppressStall = coordinator.isPictureInPictureActive
                        || coordinator.isInterruptionSuppressed
                        || UIApplication.shared.applicationState != .active
                    if !suppressStall && Date().timeIntervalSince(coordinator.lastSeekAt) > 20 && (!coordinator.isPaused || coordinator.isWaiting) {
                        if cur == lastStallCheckTime { stallSeconds += 1 } else { stallSeconds = 0 }
                        lastStallCheckTime = cur
                        let stallLimit = isLive ? 8 : (!sawMidPlayback ? 20 : 15) // 无首帧20秒定版（续播位同样）
                        if stallSeconds >= stallLimit && !stallFired && coordinator.errorText == nil {
                            stallFired = true
                            coordinator.errorText = "播放卡住"
                            onPlaybackFailure?()
                        }
                    } else {
                        stallSeconds = 0
                        lastStallCheckTime = cur
                    }
                    if sawMidPlayback && !autoNextFired
                        && (UserDefaults.standard.object(forKey: "settings.autoNextEpisode") as? Bool ?? true)
                        && effectiveTotal > 10 && cur >= effectiveTotal - 1,
                       let onNext {
                        autoNextFired = true
                        onNext()
                    }
                }
            }
            // 尺寸已就绪（续播/重封装本地流）立刻判方向；未就绪等 onChange，不再 100ms 轮询，
            // 慢源超过旧版 10 秒轮询上限也能转。手动切过不覆盖。
            if !manualOrientationOverride {
                OrientationResolver.autoRotateIfEnabled(videoSize: coordinator.naturalSize, isLive: isLive)
            }
        }
        .onChange(of: inline) { nowInline in
            // 切回内嵌：意图在播则恢复（画面层 updateUIView 已重挂 player）
            if nowInline && coordinator.wantsPlayback { coordinator.play() }
        }
        .onChange(of: scenePhase) { phase in
            // inactive（控制中心/PiP 转场/来电横幅）不快照不误停；
            // 只有真进 background 才快照，回 active 才恢复
            switch phase {
            case .background:
                wasBackgrounded = true
                coordinator.handleScenePhaseBackground()
            case .active:
                if wasBackgrounded {
                    wasBackgrounded = false
                    coordinator.handleScenePhaseActive()
                }
            case .inactive:
                break
            @unknown default:
                break
            }
        }
        .onChange(of: coordinator.naturalSize) { size in
            if !manualOrientationOverride {
                OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLive)
            }
        }
        .onDisappear {
            // 退场/切核恢复返回常显，详情海报态不许停在藏返回
            PlayerPrefs.postControlsVisible(source: controlsSource, visible: true)
            endLongPress()
            skipTask?.cancel(); skipTask = nil
            hideTask?.cancel(); hideTask = nil
            if !isLive, !progressKey.isEmpty, !coordinator.resumePending,
               UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true {
                var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
                let cur = coordinator.currentTime, total = coordinator.totalTime
                if total > 0 && cur >= total - 10 { dict.removeValue(forKey: progressKey) }
                else if cur > 5 { if ProgressGate.shouldWrite(key: progressKey, t: cur) { dict[progressKey] = cur } }
                UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
            }
            coordinator.teardown()
            // 方向退出由 playerOrientation 代次守卫统一处理：切集旧视图消失不误转竖屏。
        }
    }

    // 双击分区自定义（左<33%/中/右>67%，设置「手势」区三选）
    private func handleDoubleTap(x: CGFloat, width: CGFloat) {
        switch PlayerGesturePrefs.doubleTapAction(x: x, width: width) {
        case "seekBack", "seekForward":
            guard !isLive else { return }
            let back = PlayerGesturePrefs.doubleTapAction(x: x, width: width) == "seekBack"
            let target = max(0, coordinator.currentTime + (back ? -seekSeconds : seekSeconds))
            coordinator.seek(time: TimeInterval(target))
            seekHint = "\(back ? "-" : "+")\(seekSeconds)s  \(fmt(target)) / \(coordinator.totalTime > 0 ? fmt(coordinator.totalTime) : "--:--")"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { seekHint = nil }
        case "fullscreen":
            if let onFullscreenTap { onFullscreenTap() } else { toggleOrientation() }
        case "off":
            break
        default:
            if coordinator.isPaused { coordinator.play() } else { coordinator.pause() }
            scheduleHide()
        }
    }

    private func endLongPress() {
        guard let prev = rateBeforeLongPress else { return }
        rateBeforeLongPress = nil
        coordinator.rate = prev
        seekHint = nil
    }

    private func closePanel() {
        withAnimation(Theme.Motion.drawer) { panel = nil }
        showSettingsSheet = false
        scheduleHide()
    }

    // 设置入口：竖屏底部弹屏（内嵌小窗也盖到详情下半屏，与映匣同形态），
    // 横屏走右侧栏。判向看屏幕不看播放窗（内嵌窗恒横向 16:9）。
    private func openSettings(page: String? = nil) {
        hideTask?.cancel()
        settingsPage = page
        if UIScreen.main.bounds.width < UIScreen.main.bounds.height {
            showSettingsSheet = true
        } else {
            withAnimation(Theme.Motion.drawer) { panel = "settings" }
        }
    }

    private var settingsPanel: some View {
        _ = timerTick
        let showKey = title.components(separatedBy: "·").first?
            .trimmingCharacters(in: .whitespaces) ?? title
        let skipSet = UserDefaults.standard.integer(forKey: "skipIntro." + showKey) > 0
            || UserDefaults.standard.integer(forKey: "skipOutro." + showKey) > 0
        let kernelName = kernel == "auto" ? "自动" : "系统原生"
        let variantName = variantLabels.count > 1 && variantLabels.indices.contains(currentVariant)
            ? variantLabels[currentVariant] : nil
        return PlayerSettingsPanel(
            state: PlayerSettingsState(
                fillMode: coordinator.fillMode,
                aspectMode: coordinator.aspectMode,
                sourceText: [kernelName, variantName].compactMap { $0 }.joined(separator: " · "),
                subtitleText: coordinator.selectedOption(.legible)?.displayName ?? "关",
                audioText: coordinator.selectedOption(.audible)?.displayName ?? "默认",
                danmakuText: danmakuInfoText,
                skipText: isLive ? nil : (skipSet ? "已设置" : "未设置"),
                timerMode: SleepTimerStore.mode,
                timerText: SleepTimerStore.text,
                hasEpisodes: !episodeNames.isEmpty && !isLive,
                episodeText: episodeNames.isEmpty ? "" : "\(currentEpisode + 1) / \(episodeNames.count)",
                currentEpisodeIndex: episodeNames.isEmpty ? nil : currentEpisode,
                speedText: String(format: "%g×", coordinator.rate),
                rotation: videoRotation, infoOn: infoOverlayOn),
            actions: PlayerSettingsActions(
                setFillMode: { mode in
                    coordinator.fillMode = mode
                    PictureMode.save(fill: mode, aspect: coordinator.aspectMode)
                },
                setAspectMode: { mode in
                    coordinator.aspectMode = mode
                    PictureMode.save(fill: coordinator.fillMode, aspect: mode)
                },
                setTimer: { minutes in setSleepTimer(minutes) },
                openDanmaku: onOpenDanmakuPanel.map { open in
                    { showSettingsSheet = false; panel = nil; open() }
                },
                rotate: { videoRotation = (videoRotation + 90) % 360 },
                toggleInfo: { infoOverlayOn.toggle() }),
            page: $settingsPage,
            onClose: { closePanel() }
        ) { page in
            settingsSubpage(page)
        }
    }

    @ViewBuilder
    private func settingsSubpage(_ page: String) -> some View {
        switch page {
        case "speed":
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()),
                                GridItem(.flexible())], spacing: 8) {
                ForEach(PlayerPrefs.rateSteps, id: \.self) { r in
                    Button {
                        coordinator.rate = r
                        PlayerPrefs.rememberShowRate(title: title, rate: r)
                    } label: {
                        HStack(spacing: 2) {
                            Text(String(format: "%.2gx", r)).monospacedDigit()
                            if coordinator.rate == r {
                                Image(systemName: "checkmark").font(.caption.bold())
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(coordinator.rate == r ? .white : .primary)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(coordinator.rate == r ? Theme.accent : Theme.accentSoft,
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }
        case "episodes":
            panelContent("episodes")
        case "source":
            VStack(alignment: .leading, spacing: 10) {
                Text("内核").font(.subheadline.bold()).foregroundStyle(.white)
                panelContent("kernel")
                if variantLabels.count > 1 {
                    Text("清晰度").font(.subheadline.bold()).foregroundStyle(.white)
                        .padding(.top, 8)
                    panelContent("variants")
                }
            }
        case "danmaku":
            Toggle("弹幕开关", isOn: Binding(get: { danmakuOn },
                                            set: { onToggleDanmaku?($0) }))
                .foregroundStyle(.white)
            Text(danmakuInfoText).font(.subheadline).foregroundStyle(.white)
        default:
            panelContent(page)
        }
    }

    private func setSleepTimer(_ mode: Int) {
        SleepTimerStore.set(mode)
        timerTick += 1
    }

    // 全局定时：截止时间存 UserDefaults，切集/切内核新视图照样自查到时暂停
    private func checkSleepTimer() {
        let due = SleepTimerStore.expired
            || (!isLive && SleepTimerStore.episodeShouldStop(
                pos: Double(coordinator.currentTime), dur: Double(coordinator.totalTime)))
        guard due, SleepTimerStore.mode != 0 else { return }
        SleepTimerStore.clear()
        coordinator.pause()
        NotificationCenter.default.post(
            name: Notification.Name("MerlinToast"),
            object: "定时关闭：已暂停播放")
    }

    private func handleRemoteCommand(_ info: [AnyHashable: Any]?) {
        switch info?["command"] as? String {
        case "play": coordinator.play()
        case "pause": coordinator.pause()
        case "toggle": coordinator.isPaused ? coordinator.play() : coordinator.pause()
        case "forward": coordinator.seek(time: TimeInterval(coordinator.currentTime + 15))
        case "backward": coordinator.seek(time: TimeInterval(max(0, coordinator.currentTime - 15)))
        case "seek": coordinator.seek(time: info?["value"] as? Double ?? 0)
        case "next": onNext?()
        case "prev": onPrev?()
        default: break
        }
    }

    // 控制栏自动隐藏（秒数读设置 controlHide，旧版是死开关）
    private func scheduleHide() {
        hideTask?.cancel()
        // 始终显示控件（映匣同思路）：不排自动隐藏，手动点按仍可藏
        if UserDefaults.standard.bool(forKey: SettingsKey.keepControlsVisible) { return }
        let seconds = UserDefaults.standard.object(forKey: "controlHide") as? Int ?? 5
        hideTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(2, seconds)) * 1_000_000_000)
            if !Task.isCancelled && panel == nil && !showSettingsSheet {
                withAnimation(Theme.Motion.base) { showControls = false }
            }
        }
    }

    // 退出：先停播、转回竖屏，等旋转动画再关页，旧版同帧叠加＝跳一下
    private func closePlayer() {
        // 内嵌全屏X只退全屏继续播，不暂停不关页
        if closeExitsFullscreenOnly { (onCloseTap ?? onFullscreenTap)?(); return }
        manualOrientationOverride = true
        coordinator.pause()
        if OrientationResolver.isLandscape {
            OrientationResolver.exitPlayer()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { dismiss() }
        } else {
            dismiss()
        }
    }

    @ViewBuilder
    private func panelView(_ kind: String) -> some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.35).ignoresSafeArea()
                .onTapGesture { closePanel() }
            if kind == "settings" {
                // 横屏设置右侧栏：与竖屏底部弹屏同一份面板内容
                settingsPanel
                    .frame(width: min(360, UIScreen.main.bounds.width - 48))
                    .frame(maxHeight: .infinity)
                    .background(.ultraThinMaterial)
                    .background(Color.black.opacity(0.45))
                    .environment(\.colorScheme, .dark)
            } else {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(panelTitle(kind)).font(.headline).foregroundStyle(.white)
                    Spacer()
                    Button { closePanel() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.8))
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        panelContent(kind)
                    }
                }
            }
            .padding(18)
            .frame(width: min(320, UIScreen.main.bounds.width - 48))
            .frame(maxHeight: .infinity)
            .background(.ultraThinMaterial)
            }
        }
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }

    @ViewBuilder
    private func panelContent(_ kind: String) -> some View {
        switch kind {
                        case "episodes":
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 10)], spacing: 10) {
                                ForEach(Array(episodeNames.enumerated()), id: \.offset) { idx, name in
                                    Button(name) {
                                        closePanel()
                                        onSelectEpisode?(idx)
                                    }
                                    .font(.subheadline).lineLimit(1)
                                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                                    .background(idx == currentEpisode
                                                ? AnyShapeStyle(Theme.accent)
                                                : AnyShapeStyle(Color.white.opacity(0.15)),
                                                in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                    .foregroundStyle(.white)
                                    .id("ep-\(idx)")
                                }
                            }
                        case "variants":
                            ForEach(Array(variantLabels.enumerated()), id: \.offset) { idx, label in
                                Button {
                                    closePanel()
                                    onSelectVariant?(idx)
                                } label: {
                                    HStack {
                                        Text(label).foregroundStyle(.white)
                                        Spacer()
                                        if idx == currentVariant {
                                            Image(systemName: "checkmark").foregroundStyle(.white)
                                        }
                                    }
                                    .padding(12)
                                    .background(idx == currentVariant ? Theme.accent : Color.white.opacity(0.12),
                                                in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                }
                            }
                        case "kernel":
                            ForEach([("auto", "自动"), ("aether", "Aether"), ("fsplayer", "FSPlayer"), ("avplayer", "系统原生")], id: \.0) { value, label in
                                Button {
                                    closePanel()
                                    kernel = value
                                } label: {
                                    HStack {
                                        Text(label).foregroundStyle(.white)
                                        Spacer()
                                        if kernel == value {
                                            Image(systemName: "checkmark").foregroundStyle(.white)
                                        }
                                    }
                                    .padding(12)
                                    .background(kernel == value ? Theme.accent : Color.white.opacity(0.12),
                                                in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                }
                            }
                        case "skip":
                            let showKey = title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title
                            let introMark = UserDefaults.standard.integer(forKey: "skipIntro." + showKey)
                            if introMark > 0 {
                                Button("立即跳过片头（跳到 \(fmt(introMark))）") {
                                    coordinator.seek(time: TimeInterval(introMark))
                                    skippedIntro = true
                                    closePanel()
                                }.foregroundStyle(.white)
                            }
                            Button("片头（记当前帧）") {
                                UserDefaults.standard.set(coordinator.currentTime, forKey: "skipIntro." + showKey)
                                closePanel()
                            }.foregroundStyle(.white)
                            Button("片尾（记当前帧）") {
                                let remain = max(0, coordinator.totalTime - coordinator.currentTime)
                                UserDefaults.standard.set(remain, forKey: "skipOutro." + showKey)
                                closePanel()
                            }.foregroundStyle(.white)
                            Button("重置") {
                                UserDefaults.standard.removeObject(forKey: "skipIntro." + showKey)
                                UserDefaults.standard.removeObject(forKey: "skipOutro." + showKey)
                                closePanel()
                            }.foregroundStyle(.white)
        case "audio":
            TracksPanel(coordinator: coordinator, section: "audio")
        case "subtitle":
            TracksPanel(coordinator: coordinator, section: "subtitle")
        default: // tracks
            TracksPanel(coordinator: coordinator, )
        }
    }

    private func hintPercent(_ hint: String) -> CGFloat? {
        guard hint.hasSuffix("%"),
              let n = Int(hint.filter { $0.isNumber }) else { return nil }
        return min(1, max(0, CGFloat(n) / 100))
    }

    // 视频信息 overlay 三行（照映匣）：编码·分辨率·帧率 / 音频·采样·声道 / 码率·下载
    private var infoOverlayLines: [(icon: String, text: String)] {
        var lines: [(icon: String, text: String)] = []
        if let v = PlaybackInfoFormat.join([
            coordinator.videoCodec,
            PlaybackInfoFormat.resolution(coordinator.naturalSize),
            coordinator.frameRate.map { String(format: "%.0f fps", $0) },
        ]) { lines.append((icon: "film", text: v)) }
        if let v = PlaybackInfoFormat.join([
            coordinator.audioCodec, coordinator.audioFormatText,
        ]) { lines.append((icon: "waveform", text: v)) }
        if let v = PlaybackInfoFormat.join([
            PlaybackInfoFormat.bitrate(coordinator.videoBitrate).map { "码率 \($0)" },
            PlaybackInfoFormat.speed(coordinator.downloadSpeed).map { "下载 \($0)" },
        ]) { lines.append((icon: "gauge.with.dots.needle.50percent", text: v)) }
        return lines
    }


    private func panelTitle(_ kind: String) -> String {
        switch kind {
        case "episodes": return "选集"
        case "variants": return "清晰度"
        case "danmaku": return "弹幕"
        case "info": return "播放信息"
        case "kernel": return "内核"
        case "skip": return "跳过片头 / 片尾"
        case "settings": return "设置"
        case "audio": return "音轨"
        case "subtitle": return "字幕"
        default: return "字幕 / 音轨"
        }
    }

    private func fmt(_ s: Int) -> String {
        s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                  : String(format: "%d:%02d", s / 60, s % 60)
    }

    private func toggleOrientation() {
        manualOrientationOverride = true
        OrientationResolver.toggleFullscreen()
    }
}

// 字幕 / 音轨面板（AVMediaSelectionGroup）
struct TracksPanel: View {
    @ObservedObject var coordinator: NativePlayerCoordinator
    // FEAT-06/07 重封装边界：MRDemuxer 只取第一条过门音频、不映射字幕流，
    // 本地清单只有单音轨无字幕轨，面板明说不假装可选（多轨请切 Aether）。
    var section: String = "all"  // all / audio / subtitle（全屏音轨字幕分钮）
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if section != "audio" {
            Text("字幕").font(.subheadline.bold()).foregroundStyle(.white)
            let legible = coordinator.selectionGroup(.legible)?.options ?? []
            if legible.isEmpty {
                Text("无字幕轨").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            Button {
                coordinator.select(option: nil, characteristic: .legible)
            } label: {
                trackRow("关闭字幕", selected: coordinator.selectedOption(.legible) == nil)
            }
            ForEach(Array(legible.enumerated()), id: \.offset) { _, option in
                Button {
                    coordinator.select(option: option, characteristic: .legible)
                } label: {
                    trackRow(option.displayName,
                             selected: coordinator.selectedOption(.legible)?.isEqual(option) == true)
                }
            }
            }
            if section != "subtitle" {
            Text("音轨").font(.subheadline.bold()).foregroundStyle(.white)
                .padding(.top, section == "all" ? 8 : 0)
            let audios = coordinator.selectionGroup(.audible)?.options ?? []
            if audios.isEmpty {
                Text("无可选音轨").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            ForEach(Array(audios.enumerated()), id: \.offset) { _, option in
                Button {
                    coordinator.select(option: option, characteristic: .audible)
                } label: {
                    trackRow(option.displayName,
                             selected: coordinator.selectedOption(.audible)?.isEqual(option) == true)
                }
            }
            }
            // 选中态刷新靠 coordinator.select 里的 objectWillChange,不用透明 Text 撑
        }
    }
    private func trackRow(_ name: String, selected: Bool) -> some View {
        HStack {
            Text(name).foregroundStyle(.white).lineLimit(1)
            Spacer()
            if selected { Image(systemName: "checkmark").foregroundStyle(.white) }
        }
        .padding(12)
        .background(selected ? Theme.accent : Color.white.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.m))
    }
}

// 方向单一判据：期望方向（已请求、可能还在旋转动画中）优先，未锁方向时看真实场景方向。
// Aether/原生共用；begin/end 带代次，切集/切内核时旧视图消失不得把新播放页转回竖屏。
enum OrientationResolver {
    private static var generation = 0
    private static var currentGeneration = 0
    private static var desiredLandscape: Bool? = nil
    // 用户手动切过方向后自动旋转不再覆盖（进新播放页重置）
    private(set) static var manualOverride = false
    // 最近一次已知视频尺寸：全屏按钮/双击全屏在「自动」时按它判方向
    private static var lastVideoSize: CGSize = .zero
    // 详情内嵌小窗：锁竖屏、禁止自动横屏；进全屏层由宿主清掉
    static var inlineMode = false
    // 用户点全屏钮/进全屏层后才算全屏态：此前拿到视频尺寸绝不自动横屏
    // （Emby/猫源直达页旧版一拿到尺寸就自动旋转跳横屏）
    private(set) static var userEnteredFullscreen = false
    // 全屏层(fullScreenCover)是否开着：内嵌视图消失/新视图出现顺序不定，
    // 旧版 endPlayer 先跑把 userEnteredFullscreen 清掉+锁竖屏，延迟重发被守卫挡，
    // 横屏片放大仍竖屏。cover 开着时 begin/end/exit 一律不许踢回竖屏。
    private(set) static var fullscreenCoverShown = false
    // 设置「全屏方向」：auto 按视频横竖、landscape 恒横、portrait 恒竖
    static var fullscreenDirection: String {
        UserDefaults.standard.string(forKey: SettingsKey.fullscreenDirection) ?? "auto"
    }
    private static var scene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
    static var isLandscape: Bool {
        desiredLandscape ?? scene?.interfaceOrientation.isLandscape ?? false
    }
    @discardableResult
    static func beginPlayer(isLive: Bool) -> Int {
        generation += 1
        currentGeneration = generation
        if fullscreenCoverShown {
            if !manualOverride {
                userEnteredFullscreen = true
                inlineMode = false
                applyFullscreenDirection()
            }
            return generation
        }
        if userEnteredFullscreen {
            // 全屏中切内核/切集重建视图：保持当前方向，不踢回竖屏
            return generation
        }
        manualOverride = false
        // 小窗/直达页/直播一律先锁竖屏，横屏只由全屏钮触发
        apply(.portrait)
        return generation
    }
    // 直达播放页（Emby/猫源/网盘）进页：清全屏态、锁竖屏
    static func beginDirectPlayer() {
        inlineMode = false
        userEnteredFullscreen = false
        manualOverride = false
        apply(.portrait)
    }
    // 模块详情全屏层开/关：开才允许按全屏方向自动旋转
    // 按全屏方向设置当场转：已知尺寸按横竖，未知默认横屏（不等尺寸）
    static func applyFullscreenDirection() {
        switch fullscreenDirection {
        case "landscape": apply(.landscape)
        case "portrait": apply(.portrait)
        default:
            if lastVideoSize.width > 0 {
                apply(lastVideoSize.width > lastVideoSize.height ? .landscape : .portrait)
            } else { apply(.landscape) }
        }
    }
    static func setFullscreenCover(_ shown: Bool) {
        fullscreenCoverShown = shown
        userEnteredFullscreen = shown
        if shown {
            manualOverride = false
            inlineMode = false
            applyFullscreenDirection()
            // fullScreenCover 动画期 requestGeometryUpdate 常被系统吞、
            // 内嵌视图消失还会抢跑锁竖屏：动画后两次重发，守卫只认 cover 开关
            for delay in [0.6, 1.2] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    guard fullscreenCoverShown, !manualOverride else { return }
                    userEnteredFullscreen = true
                    inlineMode = false
                    applyFullscreenDirection()
                }
            }
        }
    }
    static func endPlayer(_ token: Int) {
        if fullscreenCoverShown { return }
        guard token != 0, token == currentGeneration else { return }
        exitPlayer()
    }
    static func exitPlayer() {
        if fullscreenCoverShown { return }
        generation += 1
        currentGeneration = generation
        manualOverride = false
        userEnteredFullscreen = false
        apply(.portrait)
    }
    // 切屏钮：全屏内横竖互切，不退出全屏不黑屏（返回箭头才回详情）
    static func togglePortraitFullscreen() {
        manualOverride = true
        userEnteredFullscreen = true
        inlineMode = false
        apply(isLandscape ? .portrait : .landscape)
    }
    static func toggleFullscreen() {
        // 全屏钮是进横屏的唯一入口：进全屏按「全屏方向」设置转，
        // 再点退回竖屏小窗态（映匣口径：旋转钮仍可旋转正在播放的视频）
        inlineMode = false
        if userEnteredFullscreen {
            manualOverride = true
            userEnteredFullscreen = false
            apply(.portrait)
        } else {
            // 进全屏不算手动覆盖：之后尺寸变化仍自动跟转（旧版置 manual 后 auto 全被挡）
            manualOverride = false
            userEnteredFullscreen = true
            switch fullscreenDirection {
            case "landscape": apply(.landscape)
            case "portrait": apply(.portrait)
            default:
                apply(lastVideoSize.width > 0 && lastVideoSize.width <= lastVideoSize.height
                      ? .portrait : .landscape)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard userEnteredFullscreen else { return }
                if lastVideoSize.width > 0 { autoRotate(videoSize: lastVideoSize) }
                else if fullscreenDirection != "portrait" { apply(.landscape) }
            }
        }
    }
    static func autoRotate(videoSize: CGSize) {
        guard !manualOverride, videoSize.width > 0, videoSize.height > 0 else { return }
        switch fullscreenDirection {
        case "landscape": apply(.landscape)
        case "portrait": apply(.portrait)
        default: apply(videoSize.width > videoSize.height ? .landscape : .portrait)
        }
    }
    // 三路共用入口：直播不转、手动切过不覆盖；
    // 「自动」仍受旧自动旋转开关门控（关过的不被新设置偷偷打开），
    // 明确选横/竖是显式指令，不受旧开关影响。
    static func autoRotateIfEnabled(videoSize: CGSize, isLive: Bool) {
        if videoSize.width > 0 { lastVideoSize = videoSize }
        // 没点全屏钮绝不自动横屏：小窗与 Emby/猫源直达页都先竖屏播，
        // 只有用户已进全屏态才按全屏方向跟视频尺寸转
        guard !isLive, !inlineMode, userEnteredFullscreen else { return }
        if fullscreenDirection == "auto",
           !(UserDefaults.standard.object(forKey: SettingsKey.autoRotate) as? Bool ?? true) {
            return
        }
        autoRotate(videoSize: videoSize)
    }
    private static func apply(_ mask: UIInterfaceOrientationMask, request: Bool = true) {
        AppDelegate.orientationLock = mask
        desiredLandscape = mask == .landscape ? true : mask == .portrait ? false : nil
        guard request, let scene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
        scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

struct PlayerOrientationModifier: ViewModifier {
    let isLive: Bool
    var enabled = true
    @State private var token = 0
    func body(content: Content) -> some View {
        content
            .onAppear {
                if enabled { token = OrientationResolver.beginPlayer(isLive: isLive) }
            }
            .onChange(of: isLive) { live in
                if enabled { token = OrientationResolver.beginPlayer(isLive: live) }
            }
            .onDisappear {
                if enabled { OrientationResolver.endPlayer(token) }
            }
    }
}

extension View {
    func playerOrientation(isLive: Bool, enabled: Bool = true) -> some View {
        modifier(PlayerOrientationModifier(isLive: isLive, enabled: enabled))
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .allButUpsideDown
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }
}

// MARK: - 添加猫源（内嵌 Node）
struct AddCatView: View {
    @Environment(\.dismiss) var dismiss
    @AppStorage("catBase") private var catBase = ""
    @ObservedObject var node = CatNode.shared
    @State private var urlText = CatNode.md5URL
    @State private var showConfig = false
    var body: some View {
        NavigationStack {
            Form {
                Section("猫源脚本 MD5 地址") {
                    TextField("index.js.md5 地址", text: $urlText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text("App 内下载脚本并在本机运行（内嵌 Node），不用外部服务。更新脚本后须重启 App 生效。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("状态") {
                    Text(node.status)
                    Button("导入并启动") {
                        Task {
                            await node.importAndStart(md5Address: urlText.trimmingCharacters(in: .whitespacesAndNewlines))
                            if node.running { catBase = CatNode.base }
                        }
                    }
                    .disabled(node.importing)
                    if node.running {
                        Button("配置（网盘/弹幕）") { showConfig = true }
                    }
                }
            }
            .navigationTitle("猫源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .fullScreenCover(isPresented: $showConfig) {
                NavigationStack {
                    CatConfigWebView()
                        .navigationTitle("猫源配置")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { showConfig = false }
                            }
                        }
                }
            }
        }
    }
}

struct CatConfigWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let wv = WKWebView()
        if let url = URL(string: CatNode.base + "/website?_ct=" + CatNode.token) {
            wv.load(URLRequest(url: url))
        }
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 全局搜索（跨模块 + Emby）
struct GlobalSearchView: View {
    var embedded = false  // 搜索 tab 内嵌：无关闭钮
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @Environment(\.dismiss) var dismiss
    @State private var keyword = ""
    @State private var results: [(JSModule, [Item])] = []
    @State private var embyResults: [(EmbyServer, [EmbyItem])] = []
    @State private var searching = false
    @State private var searched = 0
    @State private var searchFailed = 0
    @State private var searchGen = 0
    @State private var searchTask: Task<Void, Never>?
    @State private var showSearchScope = false
    @AppStorage("search.history") private var searchHistoryJSON = "[]"
    @FocusState private var searchFocused: Bool
    private var searchHistory: [String] {
        (try? JSONDecoder().decode([String].self, from: Data(searchHistoryJSON.utf8))) ?? []
    }
    /// 同剧合并：标题归一（去空格/标点/大小写）相同跨源并一张卡，点开选源
    private var mergedResults: [(title: String, entries: [(JSModule, Item)])] {
        var order: [String] = []
        var groups: [String: [(JSModule, Item)]] = [:]
        var titles: [String: String] = [:]
        for (module, items) in results {
            for item in items {
                let key = item.title.lowercased()
                    .components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
                if groups[key] == nil { order.append(key); titles[key] = item.title }
                if groups[key]?.contains(where: { $0.0.id == module.id }) != true {
                    groups[key, default: []].append((module, item))
                }
            }
        }
        return order.compactMap { k in
            groups[k].map { (title: titles[k] ?? k, entries: $0) }
        }
    }
    private var scopedModules: [JSModule] {
        // 搜索顺序（管理页拖动，search.moduleOrder）：靠前先搜、结果靠前
        let rank = Dictionary(uniqueKeysWithValues:
            SearchOrderStore.order.enumerated().map { ($0.element, $0.offset) })
        // 协议 1.2.0：supportSearch=false 聚合搜索跳过；脚本加载后以 capabilities 为准
        return store.enabledModules.filter {
            MatchScope.includes(moduleId: $0.id)
                && $0.supportSearch != false
                && ($0.capabilities == nil || $0.capabilities?.contains("search") == true)
        }.sorted {
            (rank[$0.id] ?? 9999) < (rank[$1.id] ?? 9999)
        }
    }
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField("在搜索范围内搜模块和 Emby", text: $keyword)
                                .focused($searchFocused)
                                .submitLabel(.search)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .onSubmit { startSearch() }
                            if !keyword.isEmpty {
                                Button { keyword = "" } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(12)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                        if keyword.isEmpty && !searchHistory.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("搜索历史").font(.subheadline.bold())
                                    Spacer()
                                    Button("清除") { searchHistoryJSON = "[]" }
                                        .font(.caption)
                                }
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(searchHistory, id: \.self) { word in
                                            Button(word) {
                                                keyword = word
                                                startSearch()
                                            }
                                            .font(.subheadline)
                                            .padding(.horizontal, 12).padding(.vertical, 6)
                                            .background(Theme.card, in: Capsule())
                                            .overlay(Capsule().stroke(Theme.chipBorder, lineWidth: 1))
                                            .contextMenu {
                                                Button(role: .destructive) {
                                                    let rest = searchHistory.filter { $0 != word }
                                                    searchHistoryJSON = String(
                                                        data: (try? JSONEncoder().encode(rest)) ?? Data("[]".utf8),
                                                        encoding: .utf8) ?? "[]"
                                                } label: { Label("删除", systemImage: "trash") }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        if searching {
                            HStack { ProgressView(); Text("已搜 \(searched)/\(scopedModules.count) 个模块")
                                .font(.caption).foregroundStyle(.secondary) }
                        }
                        ForEach(embyResults, id: \.0.id) { pair in
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Emby · \(pair.0.name)").font(.headline)
                                ForEach(pair.1) { item in
                                    NavigationLink { EmbyDetailView(server: pair.0, item: item) } label: {
                                        Text(item.Name).foregroundStyle(.primary)
                                    }
                                }
                            }
                        }
                        if !mergedResults.isEmpty {
                            Text("共 \(mergedResults.count) 部 · \(results.count) 个源有结果")
                                .font(.caption).foregroundStyle(.secondary)
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                                GridItem(.flexible(), spacing: 12),
                                                GridItem(.flexible(), spacing: 12)], spacing: 14) {
                                ForEach(mergedResults, id: \.title) { group in
                                    if group.entries.count == 1, let first = group.entries.first {
                                        NavigationLink {
                                            DetailView(module: first.0, item: first.1)
                                        } label: {
                                            ItemCard(item: first.1, module: first.0)
                                        }.buttonStyle(.plain)
                                    } else {
                                        NavigationLink {
                                            List(group.entries, id: \.0.id) { entry in
                                                NavigationLink {
                                                    DetailView(module: entry.0, item: entry.1)
                                                } label: {
                                                    HStack(spacing: 12) {
                                                        PosterImage(urlString: entry.1.poster, module: entry.0)
                                                            .frame(width: 46, height: 64)
                                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                                        VStack(alignment: .leading, spacing: 4) {
                                                            Text(entry.0.name).font(.subheadline.bold())
                                                            if let st = entry.1.status, !st.isEmpty {
                                                                Text(st).font(.caption)
                                                                    .foregroundStyle(.secondary)
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                            .navigationTitle(group.title)
                                            .navigationBarTitleDisplayMode(.inline)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 4) {
                                                if let first = group.entries.first {
                                                    ItemCard(item: first.1, module: first.0)
                                                }
                                                Text("\(group.entries.count) 个源")
                                                    .font(.caption2.bold())
                                                    .foregroundStyle(Theme.accent)
                                            }
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        if !searching && searchFailed > 0 {
                            Text("\(searchFailed) 个源搜索失败（超时/报错），其余结果如上")
                                .font(.footnote).foregroundStyle(.orange)
                        }
                        if !searching && results.isEmpty && embyResults.isEmpty && searched > 0 {
                            Text(searchFailed > 0 ? "其余源也没有搜到「\(keyword)」"
                                 : "没有搜到「\(keyword)」").foregroundStyle(.secondary)
                        }
                    }.padding(16)
                }
            }
            .navigationTitle(embedded ? "搜索" : "全局搜索")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(true)
            .onAppear { if !embedded { searchFocused = true } }
            .toolbar {
                if !embedded {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSearchScope = true
                    } label: {
                        Label("搜索范围", systemImage: "slider.horizontal.3")
                    }
                }
            }
            .fullScreenCover(isPresented: $showSearchScope) { SearchScopeView() }
        }
    }
    /// 新搜索先取消旧滑窗（旧版只挡回填，旧搜索继续占源记沉底）
    private func startSearch() {
        searchTask?.cancel()
        searchTask = Task { await search() }
    }

    private func search() async {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        searchGen += 1; let gen = searchGen
        guard !kw.isEmpty else {
            searching = false; results = []; embyResults = []; searched = 0
            return
        }
        var hist = searchHistory.filter { $0 != kw }
        hist.insert(kw, at: 0)
        searchHistoryJSON = String(
            data: (try? JSONEncoder().encode(Array(hist.prefix(20)))) ?? Data("[]".utf8),
            encoding: .utf8) ?? "[]"
        let servers = MatchScope.includesEmby() ? embyStore.servers : []
        let modules = scopedModules
        searching = true; results = []; embyResults = []; searched = 0; searchFailed = 0
        var pendingSearched = 0
        var pendingFailed = 0
        var pendingResults: [(JSModule, [Item])] = []
        // Emby 与模块并行，不串行堵在前面（映匣式全源并发+单源超时）
        let embyTask = Task { @MainActor [servers] in
            await withTaskGroup(of: (EmbyServer, [EmbyItem])?.self) { group in
                for server in servers {
                    group.addTask {
                        guard let items = try? await EmbyClient(server: server).search(kw),
                              !items.isEmpty else { return nil }
                        return (server, items)
                    }
                }
                var out: [(EmbyServer, [EmbyItem])] = []
                for await r in group {
                    if let r {
                        out.append(r)
                        // Emby先到先显，不等全部模块搜完（对照审计）
                        if gen == searchGen { embyResults = out }
                    }
                }
                return out
            }
        }
        await slidingWindowSearch(modules: modules) { module in
            let t0 = Date()
            let host = ModuleHost(module: module)
            let cold = MatchLatency.isCold(module)
            do {
                let r: ListResult = try await host.call(
                    "search", params: ["keyword": kw, "page": 1, "extra": [:]],
                    timeout: MatchLatency.searchTimeout(module))
                MatchLatency.recordSearch(module, seconds: Date().timeIntervalSince(t0),
                                          wasCold: cold, cancelled: Task.isCancelled)
                return r.items.isEmpty ? nil : (module, r.items, false)
            } catch {
                MatchLatency.recordSearch(module, seconds: 12, wasCold: cold,
                                          cancelled: Task.isCancelled)
                return (module, [Item](), true)
            }
        } onResult: { _, result in
            // 批量刷 UI（0.3.120 卡死修）：338 源逐个结果改 @State
            // 全表重渲染+mergedResults 全量重算+排序 firstIndex
            // O(n^2)，搜索中卡死。攒 8 个刷一次，排序用字典查序。
            guard gen == searchGen else { return }
            pendingSearched += 1
            if let result {
                if result.2 { pendingFailed += 1 }
                else { pendingResults.append((result.0, result.1)) }
            }
            if pendingSearched >= 8 {
                searched += pendingSearched; pendingSearched = 0
                searchFailed += pendingFailed; pendingFailed = 0
                if !pendingResults.isEmpty {
                    results.append(contentsOf: pendingResults)
                    pendingResults = []
                    let rank = Dictionary(uniqueKeysWithValues:
                        SearchOrderStore.order.enumerated().map { ($0.element, $0.offset) })
                    if !rank.isEmpty {
                        results.sort { (rank[$0.0.id] ?? 9999) < (rank[$1.0.id] ?? 9999) }
                    }
                }
            }
        }
        if gen == searchGen {
            searched += pendingSearched; searchFailed += pendingFailed
            if !pendingResults.isEmpty {
                results.append(contentsOf: pendingResults)
                let rank = Dictionary(uniqueKeysWithValues:
                    SearchOrderStore.order.enumerated().map { ($0.element, $0.offset) })
                if !rank.isEmpty {
                    results.sort { (rank[$0.0.id] ?? 9999) < (rank[$1.0.id] ?? 9999) }
                }
            }
        }
        if gen == searchGen, !Task.isCancelled {
            embyResults = await embyTask.value
            searching = false
        } else { embyTask.cancel() }
    }
}

// MARK: - 模块配置（configSchema 表单）
struct ModuleConfigView: View {
    let module: JSModule
    @Environment(\.dismiss) var dismiss
    @State private var values: [String: String] = [:]
    @State private var bools: [String: Bool] = [:]
    @State private var runningActionId: String?
    @State private var actionError: String?
    // hawk.actions 自定义按钮（协议 §2.3，导入时已校验 ≤3/id 唯一/handler 存在）
    private struct ActionItem: Identifiable {
        var id: String; var title: String; var handler: String
    }
    private var moduleActions: [ActionItem] {
        guard let json = module.actionsJSON,
              let arr = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]]
        else { return [] }
        return arr.compactMap { o in
            guard let id = o["id"] as? String, let title = o["title"] as? String,
                  let handler = o["handler"] as? String else { return nil }
            return ActionItem(id: id, title: title, handler: handler)
        }
    }
    private struct Field: Identifiable {
        var key: String; var title: String; var type: String
        var placeholder: String?; var options: [String]
        var defaultValue: String?; var required: Bool
        var id: String { key }
    }
    private var fields: [Field] {
        guard let json = module.configSchemaJSON,
              let arr = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]]
        else { return [] }
        return arr.compactMap { o in
            guard let key = o["key"] as? String else { return nil }
            let opts = (o["options"] as? [Any])?.map { "\($0)" } ?? []
            return Field(key: key, title: (o["title"] as? String) ?? key,
                         type: (o["type"] as? String) ?? "string",
                         placeholder: o["placeholder"] as? String, options: opts,
                         defaultValue: o["default"].flatMap { v -> String? in
                             if let str = v as? String { return str }
                             if let data = try? JSONSerialization.data(withJSONObject: v) {
                                 return String(data: data, encoding: .utf8)
                             }
                             return "\(v)"
                         },
                         required: (o["required"] as? Bool) ?? false)
        }
    }
    var body: some View {
        NavigationStack {
            Form {
                if fields.isEmpty && moduleActions.isEmpty {
                    Text("该模块没有可配置项").foregroundStyle(.secondary)
                }
                ForEach(fields) { f in
                    Section(f.title) {
                        switch f.type {
                        case "boolean":
                            Toggle(f.title, isOn: Binding(
                                get: { bools[f.key] ?? false },
                                set: { bools[f.key] = $0 }))
                        case "select":
                            Picker(f.title, selection: Binding(
                                get: { values[f.key] ?? f.options.first ?? "" },
                                set: { values[f.key] = $0 })) {
                                ForEach(f.options, id: \.self) { Text($0).tag($0) }
                            }
                        case "secret":
                            MaskedField(f.placeholder ?? f.title, text: Binding(
                                get: { values[f.key] ?? "" },
                                set: { values[f.key] = $0 }))
                        default:
                            TextField(f.placeholder ?? f.title, text: Binding(
                                get: { values[f.key] ?? "" },
                                set: { values[f.key] = $0 }))
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                        }
                    }
                }
                if module.isEnabled && !moduleActions.isEmpty {
                    Section("模块操作") {
                        ForEach(moduleActions) { action in
                            Button {
                                Task { await runModuleAction(action) }
                            } label: {
                                HStack {
                                    Text(action.title)
                                    Spacer()
                                    if runningActionId == action.id {
                                        ProgressView()
                                    }
                                }
                            }
                            .disabled(runningActionId != nil)
                        }
                        if let actionError {
                            Text(actionError).font(.footnote).foregroundStyle(.red)
                        }
                    }
                }
                if let missing = fields.first(where: {
                    $0.required && $0.type != "boolean"
                        && (values[$0.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
                }) {
                    Text("「\(missing.title)」为必填项").font(.footnote).foregroundStyle(.orange)
                }
                Button("保存配置") { save(); dismiss() }
                    .disabled(fields.contains {
                        $0.required && $0.type != "boolean"
                            && (values[$0.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
                    })
            }
            .navigationTitle("\(module.name) 配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear { load() }
        }
    }
    private func load() {
        let saved = UserDefaults.standard.dictionary(forKey: "moduleConfig.\(module.id)") ?? [:]
        for f in fields {
            if f.type == "boolean" {
                bools[f.key] = (saved[f.key] as? Bool) ?? (f.defaultValue == "true" || f.defaultValue == "1")
            } else if let v = saved[f.key] {
                if f.type == "json", !(v is String),
                   let data = try? JSONSerialization.data(withJSONObject: v),
                   let str = String(data: data, encoding: .utf8) {
                    values[f.key] = str
                } else {
                    values[f.key] = "\(v)"
                }
            } else if let d = f.defaultValue {
                values[f.key] = d
            }
        }
    }
    /// 设置页当前配置（未保存的编辑值也算）：保存与按钮 context.config 共用
    private func currentConfig() -> [String: Any] {
        var out: [String: Any] = [:]
        for f in fields {
            switch f.type {
            case "boolean":
                out[f.key] = bools[f.key] ?? false
            case "number":
                if let v = values[f.key], let n = Double(v) { out[f.key] = n }
            case "json":
                if let v = values[f.key], let data = v.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) {
                    out[f.key] = obj
                }
            default:
                if let v = values[f.key], !v.trimmingCharacters(in: .whitespaces).isEmpty {
                    out[f.key] = v
                }
            }
        }
        return out
    }
    private func save() {
        UserDefaults.standard.set(currentConfig(), forKey: "moduleConfig.\(module.id)")
    }
    @MainActor
    private func runModuleAction(_ action: ActionItem) async {
        runningActionId = action.id
        actionError = nil
        do {
            try await ModuleHost(module: module).runAction(
                handler: action.handler, actionId: action.id, config: currentConfig())
        } catch {
            actionError = "「\(action.title)」执行失败：\(error.localizedDescription)"
        }
        runningActionId = nil
    }
}


struct HomeLayoutView: View {
    static let all = ["电影", "剧集", "动漫", "欧美剧", "热门电影", "热门剧集", "高分电影", "高分剧集",
                      "正在热映", "今日播出", "韩剧", "日剧", "动作电影", "喜剧电影", "爱情电影",
                      "科幻电影", "综艺", "纪录片"]
    @State private var order: [String] = []
    @State private var hidden: Set<String> = []
    var body: some View {
        List {
            ForEach(order, id: \.self) { name in
                HStack {
                    Text(name)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { !hidden.contains(name) },
                        set: { on in
                            if on { hidden.remove(name) } else { hidden.insert(name) }
                            UserDefaults.standard.set(Array(hidden), forKey: "home.hiddenSections")
                        }))
                    .labelsHidden()
                }
            }
            .onMove { from, to in
                order.move(fromOffsets: from, toOffset: to)
                UserDefaults.standard.set(order, forKey: "home.sectionOrder")
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("首页编排")
        .onAppear {
            let saved = UserDefaults.standard.stringArray(forKey: "home.sectionOrder") ?? []
            order = saved + Self.all.filter { !saved.contains($0) }
            hidden = Set(UserDefaults.standard.stringArray(forKey: "home.hiddenSections") ?? [])
        }
    }
}
