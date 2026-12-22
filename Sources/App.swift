import SwiftUI
import UIKit
import AVFoundation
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
    // 选中态：浅色黑底白字、深色白底黑字
    static let selectedBg = Color(UIColor { $0.userInterfaceStyle == .dark ? .white : .black })
    static let selectedFg = Color(UIColor { $0.userInterfaceStyle == .dark ? .black : .white })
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

// 点阵背景（照映匣加载模糊海报上的点阵纹理）
struct DotGridBackground: View {
    var body: some View {
        Canvas { ctx, size in
            let step: CGFloat = 14
            var y: CGFloat = step / 2
            while y < size.height {
                var x: CGFloat = step / 2
                while x < size.width {
                    ctx.fill(Path(ellipseIn: CGRect(x: x - 1, y: y - 1, width: 2, height: 2)),
                             with: .color(.white.opacity(0.18)))
                    x += step
                }
                y += step
            }
        }
        .allowsHitTesting(false)
    }
}

// 详情骨架：顶部与统一播放窗同形态（黑顶带+16:9窗+海报+中央状态标），
// 加载/匹配中与起播后同一窗位不跳版；窗下标题+简介/选集骨架同位占位。
struct DetailSkeletonView: View {
    var posterURL: String? = nil
    var posterBaseURL: String? = nil
    var module: JSModule? = nil
    var title: String = ""
    var playLabel: String = "加载中…"
    var body: some View {
        GeometryReader { geo in
            let safeTop = max(geo.safeAreaInsets.top,
                UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first?.windows.first?.safeAreaInsets.top ?? 0)
            let playerHeight = geo.size.width * 9 / 16
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    Color.clear.frame(height: max(safeTop - 11, 44) + playerHeight)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            if title.isEmpty { SkeletonBlock(height: 24).frame(width: 180) }
                            else { Text(title).font(.title2.bold()).lineLimit(2) }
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
                        .padding(.horizontal, 20).padding(.top, 16)
                        .frame(width: geo.size.width, alignment: .leading)
                    }
                }
                UnifiedDetailWindow(posterURL: posterURL, posterBaseURL: posterBaseURL,
                                    module: module, playLabel: playLabel, canPlay: false)
                    .frame(width: geo.size.width, height: playerHeight)
                    .padding(.top, max(safeTop - 11, 44))
            }
            .background(alignment: .top) {
                Color.black.frame(height: max(safeTop - 11, 44) + playerHeight)
            }
        }
        .accessibilityLabel(playLabel)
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

// 分离音轨合流（YouTube 4K 等 video-only + audio 分离）：三内核均无
// split 接口，旧版只挂「可能无声」提示从不下传 audio。宿主伴随
// AVPlayer 只播音轨，按视频时钟纠偏同步（漂移>0.45s seek 对齐；宿主
// 时钟约 1 秒一报，1.2s 阈值常态可差近 2 秒才纠，口型明显对不上），
// 播放/暂停跟随；视频本身无音轨不双声。
final class AudioCompanion: ObservableObject {
    private var player: AVPlayer?
    private var loadedURL: String?
    private var loadedHeaders: [String: String] = [:]
    private var lastSeek = Date.distantPast
    private var notReadySince: Date?
    private var statusObservation: NSKeyValueObservation?
    private var failObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?
    /// 音轨加载/播放失败原因（banner 上报，不再恒绿假装合流中）
    @Published private(set) var failure: String?
    /// 真就绪才绿：item readyToPlay 且（视频暂停或音轨真在播）；
    /// 加载/缓冲/卡顿期 banner 橙色「加载中」，不假绿
    @Published private(set) var isReady = false
    func start(urlString: String, headers: [String: String], at time: Double) {
        // 同 URL 同头且没失败才跳过；失败后 task 重跑要能重试，
        // 换头（签名刷新）同 URL 也要重拉，旧版一律 return 卡死
        if loadedURL == urlString, loadedHeaders == headers,
           failure == nil, player != nil { return }
        guard let url = URL(string: urlString), url.host != nil else {
            stop()
            failure = "音轨地址无效"
            return
        }
        stop()
        loadedURL = urlString
        loadedHeaders = headers
        notReadySince = Date()
        failure = nil
        isReady = false
        let asset = AVURLAsset(url: url, options: headers.isEmpty ? nil :
            ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 10
        // 失败上报：item 状态失败/播到一半失败都落 failure，banner 明说
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let status = item.status
            let msg = item.error?.localizedDescription
            Task { @MainActor in
                guard let self, self.loadedURL == urlString else { return }
                if status == .failed {
                    self.failure = msg ?? "音轨加载失败"
                    self.isReady = false
                } else if status == .readyToPlay, self.failure == nil {
                    self.isReady = true
                }
            }
        }
        stallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item,
            queue: .main) { [weak self] _ in
            self?.isReady = false
        }
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item,
            queue: .main) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            self?.failure = err?.localizedDescription ?? "音轨播放中断"
            self?.isReady = false
        }
        player = AVPlayer(playerItem: item)
        player?.automaticallyWaitsToMinimizeStalling = true
        if time > 1 { player?.seek(to: CMTime(seconds: time, preferredTimescale: 600)) }
        // 静音感知：开始静音/手动静音同口径（旧版键名写错
        // settings.startMuted 永不命中，且只在起播看一次，手动静音/
        // 取消都感知不到；Native 手动静音只压自己 player，伴随音轨照响）
        player?.isMuted = PlayerPrefs.currentMuted
        player?.play()
        if let rate = PlayerPrefs.liveRate { player?.rate = rate }
    }
    func sync(time: Double, playing: Bool) {
        guard let player, loadedURL != nil else { return }
        // 每轮同步手动静音态：喇叭钮/开始静音取消都跟随
        let muted = PlayerPrefs.currentMuted
        if player.isMuted != muted { player.isMuted = muted }
        if playing {
            // 倍速直传：三内核 tick 发布实际倍速（含长按），直读不估算
            let rate = PlayerPrefs.liveRate ?? 1
            if player.rate == 0 { player.play() }
            if abs(player.rate - rate) > 0.01 { player.rate = rate }
            // 就绪态每轮复核：卡顿恢复转绿、播中停转橙，不靠一次性 KVO
            let ready = failure == nil
                && player.currentItem?.status == .readyToPlay
                && player.timeControlStatus == .playing
            if isReady != ready { isReady = ready }
            // 加载超时明说：403/挂死常只 stall 不 failed，橙色挂
            // 永远等于假装在加载；20 秒未就绪落 failure 转红
            if ready {
                notReadySince = nil
            } else if failure == nil {
                if notReadySince == nil { notReadySince = Date() }
                if let since = notReadySince,
                   Date().timeIntervalSince(since) > 20 {
                    failure = "音轨加载超时"
                    isReady = false
                }
            }
            let cur = player.currentTime().seconds
            if cur.isFinite, abs(cur - time) > 0.45,
               Date().timeIntervalSince(lastSeek) > 2 {
                lastSeek = Date()
                player.seek(to: CMTime(seconds: time, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero)
            }
        } else {
            if player.rate != 0 { player.pause() }
            // 视频暂停时音轨 ready 即算合流就绪，不因 rate=0 假橙
            let ready = failure == nil
                && player.currentItem?.status == .readyToPlay
            if isReady != ready { isReady = ready }
        }
    }
    func stop() {
        statusObservation?.invalidate(); statusObservation = nil
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        failObserver = nil
        if let stallObserver {
            NotificationCenter.default.removeObserver(stallObserver)
        }
        stallObserver = nil
        player?.pause(); player = nil; loadedURL = nil
        loadedHeaders = [:]; failure = nil; isReady = false
        notReadySince = nil
    }
}

// 详情黑顶带状态栏白字（0.3.117 真修）：旧写法导航栏 .hidden +
// toolbarColorScheme(.dark) 时 SwiftUI 忽略 colorScheme（背景不可见
// 即不生效），浅色外观下黑字黑底、时间/信号/电量全不见（真机截图）。
// 正法：导航栏不隐藏、背景透明且 .visible、colorScheme .dark——
// bar 可见时 barStyle=.black 决定状态栏白字；同时 representable 把
// 空导航栏（无标题无钮）触摸关掉，透明背景层不拦截三钮触摸
// （0.3.115 黑背景 visible 拦截真机实锤，本版不恢复那层）。
// 离页/进全屏恢复 barStyle 与触摸，不污染其他页。子 VC 的
// preferredStatusBarStyle 导航栈不咨询，只作 hosting 转发时兜底，
// 主机制是 barStyle，不靠它。
struct DetailLightStatusBar: UIViewControllerRepresentable {
    var active: Bool
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ vc: Controller, context: Context) {
        vc.active = active
        vc.refresh()
    }
    static func dismantleUIViewController(_ vc: Controller, coordinator: ()) {
        vc.active = false
        vc.refresh()
    }
    final class Controller: UIViewController {
        var active = false
        // 缓存导航栏弱引用：dismantle 时视图可能已脱离层级、
        // navigationController 为 nil，恢复不能只押 viewWillDisappear
        // 转发一条路（0.3.117 审计打回），靠缓存兜底恢复
        private weak var cachedBar: UINavigationBar?
        private weak var cachedNav: UINavigationController?
        private static var activeControllers =
            NSHashTable<Controller>.weakObjects()
        override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
        override var prefersStatusBarHidden: Bool { !active }
        override func viewDidLoad() {
            super.viewDidLoad()
            view.isHidden = true
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
        }
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            refresh()
        }
        override func viewWillDisappear(_ animated: Bool) {
            // 推入下页/切 tab/全屏 cover 时先撤，免空 bar 触摸关闭
            // 污染下页导航栏；同栈详情叠详情靠 activeControllers
            // 计数，顶页撤时底页已 appear 计数不归零不误恢复
            Self.activeControllers.remove(self)
            restoreIfIdle()
            super.viewWillDisappear(animated)
        }
        func refresh() {
            if active {
                Self.activeControllers.add(self)
                apply()
            } else {
                Self.activeControllers.remove(self)
                restoreIfIdle()
            }
        }
        private func pin(_ bar: UINavigationBar) {
            cachedBar = bar
            cachedNav = navigationController
            bar.barStyle = .black
            bar.isUserInteractionEnabled = false
            (navigationController ?? cachedNav)?
                .setNeedsStatusBarAppearanceUpdate()
        }
        private func apply() {
            guard let bar = navigationController?.navigationBar else {
                // 首帧可能还没挂进导航栈：下一 runloop 重试一次，
                // 不只押 viewWillAppear 转发（审计打回同理）
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.active,
                          Self.activeControllers.contains(self),
                          let bar = self.navigationController?.navigationBar
                    else { return }
                    self.pin(bar)
                }
                return
            }
            pin(bar)
            // SwiftUI 本轮更新可能在 representable 之后重写 bar 外观，
            // 下一 runloop 再钉一次；已离页/active 关则不钉
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active,
                      Self.activeControllers.contains(self),
                      let bar = self.navigationController?.navigationBar
                else { return }
                self.pin(bar)
            }
        }
        private func restoreIfIdle() {
            guard Self.activeControllers.count == 0,
                  let bar = navigationController?.navigationBar ?? cachedBar
            else { return }
            bar.barStyle = .default
            bar.isUserInteractionEnabled = true
            (navigationController ?? cachedNav)?
                .setNeedsStatusBarAppearanceUpdate()
        }
    }
}
extension View {
    // active=内嵌小窗（黑顶带在场）；全屏 active=false 状态栏隐藏
    func detailLightStatusBar(active: Bool) -> some View {
        background(DetailLightStatusBar(active: active)
            .frame(width: 0, height: 0))
    }
}

// 小返回钮（全页唯一形态）：只留小箭头、无圆底无描边，深色页白箭头、
// 浅色页深箭头，靠阴影在画面上可辨。旧白圆底份已删净，不与系统
// 玻璃圆底/全屏 chrome 返回重叠成双箭头。
struct FloatingBackButton: View {
    var onDark = false
    // 返回跟控件显隐（用户定版不用常驻）：详情内嵌播放时 followsControls
    // 打开、只认本页 controlsSource 的广播，控件藏返回藏、显返回显；
    // 非播放页/骨架页不跟随常显。藏时 opacity 0 且不吃触摸，点按穿透
    // 到播放器唤控件；显时真 44 热区可点（见下 frame）。
    var followsControls = false
    var controlsSource: UUID? = nil
    let action: () -> Void
    @State private var visible = true
    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left").font(.system(size: 20, weight: .bold))
                .foregroundStyle(onDark ? Color.white : Color.primary)
                .frame(width: 28, height: 28)
                .shadow(color: .black.opacity(onDark ? 0.8 : 0.25), radius: 3, y: 1)
                // 真44 frame热区（contentShape负inset在overlay里扩不出父框，
                // 真机按了没反应）；字形20居中，视觉仍28
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("返回")
        .opacity(followsControls && !visible ? 0 : 1)
        .allowsHitTesting(!followsControls || visible)
        .animation(Theme.Motion.base, value: visible)
        .onChange(of: followsControls) { _, follows in
            if !follows { visible = true }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: PlayerPrefs.controlsVisibleName)) { note in
            guard followsControls,
                  let v = PlayerPrefs.controlsVisible(from: note, source: controlsSource)
            else { return }
            visible = v
        }
    }
}

// 统一详情播放窗（源/豆瓣/TMDB/Emby 同套）：顶部 16:9 窗，未起播显
// 背景图+播放钮，点播/选集/选资源都在本窗内播，不跳另一套播放页。
struct UnifiedDetailWindow: View {
    var posterURL: String? = nil
    var posterBaseURL: String? = nil
    var module: JSModule? = nil
    var playLabel: String = "播放"
    var canPlay = true
    var onPlay: () -> Void = {}
    // 匹配/加载中同形态（源骨架/豆瓣/TMDB/Emby/猫源共用本窗）：
    // 转圈+压暗背景图，不再大海报+沙漏占窗；终态无资源只显空播标
    private var isMatching: Bool { !canPlay && playLabel.hasSuffix("中…") }
    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                PosterImage(urlString: posterURL, module: module, baseURL: posterBaseURL)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .opacity(isMatching ? 0.45 : 1)
                LinearGradient(colors: [.black.opacity(0.18), .clear, .black.opacity(0.42)],
                               startPoint: .top, endPoint: .bottom)
                Button(action: onPlay) {
                    VStack(spacing: 8) {
                        if isMatching {
                            ProgressView()
                                .controlSize(.large)
                                .tint(.white)
                                .frame(height: 58)
                        } else {
                            Image(systemName: canPlay ? "play.circle.fill" : "play.circle")
                                .font(.system(size: 58))
                                .foregroundStyle(.white.opacity(canPlay ? 1 : 0.65))
                                .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
                        }
                        Text(playLabel).font(.subheadline.bold()).foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.45), radius: 6, y: 1)
                    }
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(!canPlay)
                .accessibilityLabel(playLabel)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .background(Color.black)
    }
}

// 豆瓣/TMDB 跨源匹配共用清洗（两条实际渲染数据链同走这一份，
// 不再各写一份只查标题的过滤）：未找到占位、解说/预告等非正片
// 在标题/状态/类型/简介任一处命中即不占卡；同源同剧变体
// （年份/画质/语种/进度后缀不同）归一去重，封顶 3。
enum MatchItemCleaner {
    static func norm(_ t: String) -> String {
        var v = t.lowercased()
        for sep in ["：", ":", "·", "-", "—", "(", "（"] {
            if let r = v.range(of: sep) { v = String(v[..<r.lowerBound]) }
        }
        return v.components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }
    /// 同剧去重键：norm 后再剥年份/画质/语种/进度后缀（季号保留，
    /// 异季不吞），「以他人之名」「以他人之名2025」「以他人之名 国语」
    /// 同键只留排序最靠前一条（旧版只比 norm 原样，三张同名卡刷屏）
    static func dedupeKey(_ title: String) -> String {
        var v = norm(title)
        let strip = [
            "(19|20)[0-9]{2}",
            "更新至[0-9]+集", "全[0-9]+集",
            "国语", "普通话", "粤语", "中字", "中文", "高清", "超清",
            "蓝光", "原盘", "完结", "连载中", "4k", "2160p", "1080p", "720p"
        ]
        for pattern in strip {
            v = v.replacingOccurrences(of: pattern, with: "",
                                       options: .regularExpression)
        }
        return v.isEmpty ? norm(title) : v
    }
    /// 标题相关性（豆瓣/TMDB 共用）：0=正名（容忍前置标签/年份），
    /// 1=正名+已知后缀（年份/季号/集数/画质/语种/版本）或英文别名，
    /// nil=对不上不占卡。旧版子串包含：2 字片名「信号」埋在
    /// 「户外主播直播遭遇突发山…信号…」类长句标题里也算命中，
    /// 89 个资源大半对不上（2026-12-22 真机）。正名必须在标题
    /// 开头（标签后），后缀只认已知词，续作数字/「之…」类异作不放行。
    static func relevance(candidateTitle: String,
                          targetTitle: String) -> Int? {
        let target = norm(targetTitle)
        var nt = norm(candidateTitle)
        guard !target.isEmpty, !nt.isEmpty else { return nil }
        if nt == target { return 0 }
        // 剥前置标签/年份：【韩剧】信号、2016信号、中文信号
        let leadTags = ["国产剧", "电视剧", "纪录片", "韩剧", "美剧",
                        "日剧", "英剧", "港剧", "台剧", "泰剧", "电影",
                        "动漫", "动画", "综艺", "中文", "中字", "国语",
                        "粤语", "高清", "蓝光", "hd", "4k"]
        var stripped = true
        while stripped {
            stripped = false
            if let r = nt.range(of: "^(19|20)[0-9]{2}",
                                options: .regularExpression),
               nt.count > 4 {
                nt = String(nt[r.upperBound...]); stripped = true
            }
            for tag in leadTags where nt.hasPrefix(tag) && nt.count > tag.count {
                nt = String(nt.dropFirst(tag.count)); stripped = true
                break
            }
        }
        if nt == target { return 0 }
        // 英文别名前置：Signal信号
        if nt.hasSuffix(target) {
            let head = String(nt.dropLast(target.count))
            if !head.isEmpty,
               head.allSatisfy({ $0.isASCII && $0.isLetter }) { return 1 }
        }
        // 候选更长：须正名开头，后缀逐段剥已知词，剥净才算
        if nt.hasPrefix(target) {
            var rest = String(nt.dropFirst(target.count))
            let suffixPatterns = [
                "更新至[0-9]+集", "全[0-9]+集", "第[0-9]+集",
                "第[0-9]+季", "第[一二三四五六七八九十]+季",
                "season[0-9]+", "s[0-9]{1,2}",
                "(19|20)[0-9]{2}", "[0-9]{3,4}p",
                "4k", "8k", "fhd", "uhd", "hd",
                "国语", "普通话", "粤语", "中文", "中字", "双语",
                "韩语", "日语", "英语", "泰语",
                "高清", "超清", "蓝光", "原盘",
                "已完结", "完结", "连载中", "全集", "合集",
                "未删减", "导演剪辑版", "剧场版", "特别篇",
                "修复版", "重置版", "tv版", "bd版", "web版", "dvd版"
            ]
            var progress = true
            while progress, !rest.isEmpty {
                progress = false
                for pattern in suffixPatterns {
                    if let r = rest.range(of: "^" + pattern,
                                          options: .regularExpression) {
                        rest = String(rest[r.upperBound...])
                        progress = true
                        break
                    }
                }
            }
            if rest.isEmpty { return 1 }
            // 英文别名后缀：信号signal（纯字母，续作数字不放行）
            if rest.allSatisfy({ $0.isASCII && $0.isLetter }) { return 1 }
            return nil
        }
        // 候选更短：只认长正名少首/尾 1-2 字（有风的地方⊂去有风的地方），
        // 2 字正名不走这条（1 字包含误杀面太大）
        if nt.count >= 3, target.count - nt.count <= 2,
           target.hasPrefix(nt) || target.hasSuffix(nt) { return 1 }
        return nil
    }
    static func isUsable(_ item: Item, targetTitle: String) -> Bool {
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !item.id.trimmingCharacters(in: .whitespaces).isEmpty
        else { return false }
        // 目标正名本身带该词（如片名含「解析」）不误杀
        func hits(_ text: String, _ words: [String]) -> Bool {
            words.contains { text.contains($0) && !targetTitle.contains($0) }
        }
        // 标题/状态/类型：占位与非正片全查（旧版只查标题，
        // YouTube 解说词常在状态/频道简介里，标题干净照样刷屏）
        let head = title + " " + (item.status ?? "")
            + " " + (item.genres ?? []).joined(separator: " ")
        if hits(head, ["未找到", "没有找到", "未搜到", "无结果", "暂无",
                       "解说", "讲解", "说剧", "一口气", "速看", "剧情解析",
                       "预告", "花絮", "先导", "特辑", "导演新作", "幕后",
                       "访谈", "影评", "盘点", "混剪"]) { return false }
        // 简介只认强解说词：正片简介偶提预告/幕后不误杀，
        // 解说频道简介必带解说/讲解/一口气看完类自述
        if hits(item.summary ?? "", ["解说", "讲解", "说剧", "一口气看完",
                                     "剧情解析", "影视解说", "带你看完"]) {
            return false
        }
        return true
    }
    /// 已排序候选同源去重+封顶（默认 3）：同 id 或同去重键只留首条
    static func dedupeCap<T>(_ sorted: [T], cap: Int = 3,
                             item: (T) -> Item) -> [T] {
        var seenIds = Set<String>()
        var seenKeys = Set<String>()
        var out: [T] = []
        for entry in sorted {
            let it = item(entry)
            // 季号可能只在状态里（同名异季），并入键防吞季
            let haystack = it.title + " " + (it.status ?? "")
            let season = haystack
                .range(of: "第[0-9]+季|(?i)season[0-9]+",
                       options: .regularExpression)
                .map { String(haystack[$0]).lowercased() } ?? ""
            guard seenIds.insert(it.id).inserted,
                  seenKeys.insert(dedupeKey(it.title) + "|" + season).inserted
            else { continue }
            out.append(entry)
            if out.count >= cap { break }
        }
        return out
    }
}

// Cover 根页唯一返回：放根页导航栏工具栏左位，不用 overlay 悬浮钮——
// overlay 挂栈/根页都可能穿透到推入的源页/详情页，与系统返回叠成
// 双箭头（夜社源页真机实锤）；工具栏随页面走，推入后根页工具栏被
// 推入页的系统返回/小返回整份替换，结构上不可能同屏两份。
// 页内已有取消/关闭/完成工具栏的 cover 不挂本件，只留那一个出口；
// 旧 FullScreenBackModifier（overlay+藏系统返回）已删净：floating=false
// 时它只剩藏推入页系统返回一个副作用，floating=true 时是双箭头源头。
struct CoverRootBackModifier: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 20, weight: .bold))
                }
                .accessibilityLabel("返回")
            }
        }
    }
}
extension View {
    func coverRootBack() -> some View { modifier(CoverRootBackModifier()) }
}

// 播放页阶段加载：黑底+顶栏小返回立即显可点+中央菊花+阶段文案（不显标题）；
// 超时（默认解析 10 秒）显诊断与重试/取消出口，不干等
struct PlayerLoadingView: View {
    let stage: String
    var timeout: Double = 10
    var onCancel: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var hideClose = false   // 内嵌详情已有小返回，解析阶段藏自带返回防双钮重叠
    var extraActionLabel: String? = nil
    var onExtraAction: (() -> Void)? = nil
    @State private var started = Date()
    @State private var elapsed: Double = 0
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    if let onCancel, !hideClose {
                        // 加载阶段唯一返回：小箭头无圆底，与详情/全屏同形，
                        // 不再留圆底叉旧份与小返回重叠
                        Button { onCancel() } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 20, weight: .bold))
                                .frame(width: 44, height: 44)
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.8), radius: 3, y: 1)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel("返回")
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


// 详情文本清洗：源把元信息+简介糊成一串（年份/时间/简介/语言/地区重复两遍）
// 时拆开——简介只留正文一份，元信息行只留短状态，不原样糊。
enum DetailTextCleaner {
    // 保守清洗（对照映匣审计P0）：裸「剧情」永不作截断标记，实体解码保段落，
    // 只剥确为元信息拼接的「简介：」前缀，删句子级去重防误删有意重复。
    static func summary(_ raw: String) -> String {
        var t = raw
        for _ in 0..<3 { // 实体解码至稳定（治双重转义）
            let decoded = decodeEntities(t)
            if decoded == t { break }
            t = decoded
        }
        t = t.replacingOccurrences(of: "(?i)<br\\s*/?>|</p>|</div>", with: "\n",
                                   options: .regularExpression)
        t = t.replacingOccurrences(of: "<[^>]+>", with: " ",
                                   options: .regularExpression)
        // 展开/收起标记只删整行或尾随形态
        t = t.replacingOccurrences(
            of: "(?m)^\\s*\\[?(展开全部|收起部分)\\]?\\s*$|\\[?(展开全部|收起部分)\\]?\\s*$",
            with: "", options: .regularExpression)
        // 「简介：」前确有元信息拼接（年份/语言/地区/时间/类型）才剥。
        // 取首个「简介：」为界（旧版 backwards 取最后一个，正文里再出现
        // 「简介：」会把前半正文误截掉）
        if let r = t.range(of: "简介[:：]", options: [.regularExpression]) {
            let before = String(t[..<r.lowerBound])
            let metaWords = ["年份", "语言", "地区", "时间", "类型", "导演", "主演"]
            if metaWords.contains(where: { before.contains($0) }) {
                t = String(t[r.upperBound...])
            }
        }
        // 删整行布局标签（线路/画质整行锚定，短行才删）
        let lines = t.components(separatedBy: "\n").filter { line in
            let v = line.trimmingCharacters(in: .whitespaces)
            if v.count <= 12, ["线路", "画质", "清晰度"].contains(where: { v.hasPrefix($0) }) {
                return false
            }
            return true
        }
        t = lines.joined(separator: "\n")
        // 压空格保段落：行内多空格合一，空行最多留一
        t = t.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // 整段自重复（后半与前半相同）只留一份
        if t.count > 40 {
            let half = t.index(t.startIndex, offsetBy: t.count / 2)
            let first = String(t[..<half]).trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasSuffix(first) { return first }
        }
        return t
    }
    private static func decodeEntities(_ s: String) -> String {
        var t = s
        for (entity, ch) in [("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"),
                             ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"),
                             ("&apos;", "'"), ("&hellip;", "…"), ("&mdash;", "—")] {
            t = t.replacingOccurrences(of: entity, with: ch)
        }
        // 数字实体 &#12345; / &#x4e2d;
        if let re = try? NSRegularExpression(pattern: "&#(x[0-9a-fA-F]+|\\d+);") {
            let ns = t as NSString
            var out = ""; var last = 0
            for m in re.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
                out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let code = ns.substring(with: m.range(at: 1))
                let value = code.hasPrefix("x")
                    ? UInt32(code.dropFirst(), radix: 16) : UInt32(code)
                if let value, let scalar = UnicodeScalar(value) {
                    out += String(scalar)
                }
                last = m.range.location + m.range.length
            }
            out += ns.substring(from: last)
            t = out
        }
        return t
    }
    // 元信息行里的状态：长串截断显省略，含简介拼接整段不要
    static func status(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if raw.contains("简介") || raw.contains("时间：") || raw.contains("语言：")
            || raw.contains("地区：") || raw.contains("年份：") { return nil }
        return raw.count > 24 ? String(raw.prefix(24)) + "…" : raw
    }
}

// 简介展开：3 行截断 + 展开/收起，高度动画。TMDB/Emby/猫源/Hamo 详情共用。
struct ExpandableText: View {
    let text: String
    var color: Color = .primary
    @State private var expanded = false
    var body: some View {
        let cleaned = DetailTextCleaner.summary(text)
        VStack(alignment: .leading, spacing: 4) {
            Text(cleaned).font(.subheadline).foregroundStyle(color)
                .lineLimit(expanded ? nil : 3)
            if cleaned.count > 60 {
                Button(expanded ? "收起" : "更多") {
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
    @AppStorage("appearance.mode") private var appearanceMode = "system"
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(appearanceMode == "dark" ? .dark
                                      : appearanceMode == "light" ? .light : nil)
                .task {
                    NowPlayingCenter.shared.install(); CatNode.shared.startIfDownloaded(); NetdiskProvider.migrateAliases()
                    await store.autoUpdateSubscriptionsIfDue()
                }
                .environmentObject(store)
                .environmentObject(embyStore)
                .onChange(of: scenePhase) { phase in
                    // PiP 退页小窗回 App 恢复：播放页已退场时页内
                    // handleScenePhaseActive 不会再跑，App 层补续播；
                    // 只续播不拆小窗（原页已不在导航栈，stop 会 teardown）
                    guard phase == .active,
                          let c = NativePiPSession.shared.coordinator,
                          c.isPiPActive, c.wantsPlayback, c.isPaused else { return }
                    c.play()
                }
        }
    }
}

// LibraryView（媒体库方块网格 + 文件夹，FEAT-08）已移至 LibraryGrid.swift


struct ImportView: View {
    @EnvironmentObject var store: ModuleStore
    @Environment(\.dismiss) var dismiss
    @State private var urlText = ""
    @State private var busy = false
    @State private var error: String?
    @State private var showFile = false
    @State private var pasteText = ""
    @State private var result: String?
    @State private var pendingClipboard: (kind: String, text: String)? = nil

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
                        Label("一键识别剪贴板并导入（链接 / 清单 / 代码）", systemImage: "doc.on.clipboard")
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
            .confirmationDialog("导入剪贴板内容？",
                                isPresented: Binding(get: { pendingClipboard != nil },
                                                     set: { if !$0 { pendingClipboard = nil } }),
                                titleVisibility: .visible) {
                Button("导入") {
                    if let p = pendingClipboard {
                        pendingClipboard = nil
                        Task { await confirmClipboard(p) }
                    }
                }
                Button("取消", role: .cancel) { pendingClipboard = nil }
            } message: {
                Text(pendingClipboard.map { "\($0.kind)：\(String($0.text.prefix(120)))" } ?? "")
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
            if r.hasFailure { result = r.summary } else {
                NotificationCenter.default.post(
                    name: Notification.Name("MerlinToast"), object: r.briefSummary)
                dismiss()
            }
        } catch { self.error = error.localizedDescription }
        busy = false
    }
    private func importClipboard() async {
        // 一键识别：清单/代码判定在链接抽取之前（真实 .hawk 清单里全是链接，
        // 先抽链接会把清单误成首个模块直链）；识别后先预览确认再下载/执行。
        guard let raw = UIPasteboard.general.string,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = "剪贴板是空的，先复制订阅链接或清单再点"
            return
        }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let looksLikeManifest = text.hasPrefix("{") || text.hasPrefix("[")
        let looksLikeCode = text.contains("export default") || text.contains("module.exports")
            || text.contains("apiVersion") || text.contains("class Spider")
        if looksLikeManifest || looksLikeCode {
            pendingClipboard = (looksLikeManifest ? "订阅清单" : "模块代码", raw)
            return
        }
        if let range = raw.range(of: #"https?://[^\s"'<>]+"#, options: .regularExpression) {
            var link = String(raw[range])
            while let last = link.last, ").,，。；;]】".contains(last) { link.removeLast() }
            pendingClipboard = ("链接", link)
            return
        }
        error = "剪贴板里没认出订阅链接、清单或模块代码"
    }
    private func confirmClipboard(_ p: (kind: String, text: String)) async {
        if p.kind == "链接" {
            urlText = p.text
            await importURL()
        } else {
            pasteText = p.text
            await importPaste()
        }
    }
    private func importPaste() async {
        busy = true; error = nil; result = nil
        do {
            let r = try await store.importAnyCode(pasteText)
            if r.hasFailure { result = r.summary } else {
                NotificationCenter.default.post(
                    name: Notification.Name("MerlinToast"), object: r.briefSummary)
                dismiss()
            }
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
            if r.hasFailure { result = r.summary } else {
                NotificationCenter.default.post(
                    name: Notification.Name("MerlinToast"), object: r.briefSummary)
                dismiss()
            }
        } catch { self.error = error.localizedDescription }
        busy = false
    }
}

// MARK: - 模块首页
extension Category {
    /// 严格推荐判定：只认名字（推荐/首页/精选）或 id=recommend(ed)。
    /// id=home/index 常是普通分类（电影/电视剧）的站方 id，旧口径误判
    /// 为推荐、落地落错分类且 chip 误标，故此处收紧（Models 旧口径不用）。
    var isRecommendedStrict: Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.contains("推荐") || n == "首页" || n == "精选" { return true }
        let i = id.lowercased()
        return i == "recommend" || i == "recommended"
    }
    static func landingStrict(in categories: [Category]) -> (Category, Category?)? {
        if let top = categories.first(where: { $0.isRecommendedStrict }) {
            return (top, nil)
        }
        for parent in categories {
            if let child = parent.children?.first(where: { $0.isRecommendedStrict }) {
                return (parent, child)
            }
        }
        return categories.first.map { ($0, nil) }
    }
}
/// capabilities 声明了且无 search 时不显搜索框（点了必报错的死入口）
struct SearchableGate: ViewModifier {
    let enabled: Bool
    @Binding var keyword: String
    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $keyword, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索")
        } else {
            content
        }
    }
}

struct ModuleHomeView: View {
    @EnvironmentObject var store: ModuleStore
    @State private var switchModule: JSModule?
    let module: JSModule
    var initialKeyword: String = ""
    var header: AnyView? = nil
    // header 只在推荐态（继续观看不跟进分类页）；发现页胶囊已提
    // 根层单实例，不再经 AnyView 塞本页（0.3.117）
    // 外部重拉令牌（发现页豆瓣胶囊同值点按）：变化即按当前态重拉
    var reloadToken: Int = 0
    // 发现页内嵌面（0.3.121）：根页已藏导航栏自绘头，本页不许再挂
    // navigationTitle/toolbar/searchable——内层修饰会把导航栏层带回来
    // 盖住根层胶囊（首帧点不了、切后台回来恢复）。搜索改页内搜索行。
    var embeddedDiscover: Bool = false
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
    @State private var filterExpanded = false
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
    @State private var homeSections: [HomeSection] = []
    @Namespace private var chipNS

    private var host: ModuleHost { ModuleHost(module: module) }
    /// 落地态与选后态一致：筛选默认值必须真发给模块，不能只在 chip 上显选中、请求却发空
    private func seedFilterDefaults() {
        var seeded: [String: String] = [:]
        for f in effectiveFilters {
            if let d = f.defaultValue, !d.isEmpty { seeded[f.key] = d }
        }
        filters = seeded
    }

    private func submitKeyword() {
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

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                if embeddedDiscover,
                   module.capabilities == nil
                    || module.capabilities?.contains("search") == true {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("搜索", text: $keyword)
                            .submitLabel(.search)
                            .onSubmit { submitKeyword() }
                        if !keyword.isEmpty {
                            Button {
                                keyword = ""
                                if searching {
                                    searching = false
                                    Task { await loadHome() }
                                }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清空搜索")
                        }
                    }
                    .padding(.horizontal, 12).frame(height: 40)
                    .background(Theme.card, in: Capsule())
                    .overlay(Capsule().stroke(Theme.separator, lineWidth: 1))
                    .padding(.horizontal, 16).padding(.bottom, 8)
                }
                if (!categories.isEmpty || !effectiveFilters.isEmpty) && !searching {
                    if !categories.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            chip("推荐", active: homeMode, slideId: "chip-cat") {
                                // 回推荐归一：重置筛选/子分类/落地分类，
                                // 不保留上个分类的筛选态串到推荐
                                Task { await loadHome(resetToLanding: true) }
                            }
                            // 去重：壳自带「推荐」chip，站方推荐类分类不再重复出
                            ForEach(categories.filter { !$0.isRecommendedStrict }) { c in
                                chip(c.name, active: !homeMode && selected?.id == c.id, slideId: "chip-cat") {
                                    selected = c
                                    selectedChild = nil
                                    seedFilterDefaults()
                                    topFilters = []
                                    filterExpanded = false
                                    Task { await loadCategory(reset: true) }
                                }
                            }
                        }
                        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 4)
                    }
                    .background(Theme.card)
                    }
                    if let kids = selected?.children, !kids.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                chip("全部", active: selectedChild == nil, slideId: "chip-subcat") {
                                    selectedChild = nil
                                    seedFilterDefaults()
                                    filterExpanded = false
                                    Task { await loadCategory(reset: true) }
                                }
                                ForEach(kids) { c in
                                    chip(c.name, active: selectedChild?.id == c.id, slideId: "chip-subcat") {
                                        selectedChild = c
                                        seedFilterDefaults()
                                        filterExpanded = false
                                        Task { await loadCategory(reset: true) }
                                    }
                                }
                            }
                            .padding(.horizontal, 16).padding(.bottom, 4)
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
                        .padding(.horizontal, 16).padding(.bottom, 4)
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
                        if homeMode && !searching, let header { header }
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
                        if items.isEmpty && homeSections.isEmpty && !loading {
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
                        if homeMode && !searching {
                            ForEach(homeSections) { section in
                                if let secItems = section.items, !secItems.isEmpty {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Text(section.title).font(.title3.bold())
                                            .padding(.horizontal, 16)
                                        ScrollView(.horizontal, showsIndicators: false) {
                                            LazyHStack(alignment: .top, spacing: 12) {
                                                ForEach(secItems) { item in
                                                    NavigationLink {
                                                        DetailView(module: module, item: item)
                                                    } label: {
                                                        ItemCard(item: item, module: module)
                                                            .frame(width: 118)
                                                    }.buttonStyle(.plain)
                                                }
                                            }.padding(.horizontal, 16)
                                        }
                                    }
                                    .padding(.top, 4)
                                }
                            }
                        }
                        if !items.isEmpty {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(searching ? "搜索结果" : (homeMode ? "推荐" : (effectiveCategory?.name ?? "推荐")))
                                    .font(.title3.bold())
                                Text("\(items.count)").font(.subheadline).foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 16).padding(.top, 4)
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
                        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 16)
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
        .onChange(of: reloadToken) { _ in
            // 胶囊同值重拉：home/分类/搜索哪态就重拉哪态，空/报错同路
            Task { await refreshCurrent() }
        }
        .animation(Theme.Motion.base, value: items.count)
        .onChange(of: items.map(\.id)) { _ in
            PosterImage.prefetch(items.map { $0.poster }, moduleId: module.id)
        }
        .navigationTitle(embeddedDiscover ? "" : module.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // 源内换源：同订阅同组其他源，顶部直接切换
            let siblings = store.enabledModules.filter {
                $0.id != module.id
                    && module.subscriptionId != nil
                    && $0.subscriptionId == module.subscriptionId
            }
            if !embeddedDiscover, !siblings.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        ForEach(siblings) { other in
                            Button(other.name) { switchModule = other }
                        }
                    } label: {
                        Label("换源", systemImage: "arrow.left.arrow.right")
                    }
                }
            }
        }
        .navigationDestination(item: $switchModule) { other in
            ModuleHomeView(module: other)
        }
        .modifier(SearchableGate(enabled: !embeddedDiscover
                                && (module.capabilities == nil
                                || module.capabilities?.contains("search") == true),
                                keyword: $keyword))
        .onChange(of: keyword) { newValue in
            if newValue.isEmpty && searching {
                searching = false
                Task { await loadHome() }
            }
        }
        .onSubmit(of: .search) { submitKeyword() }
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
    private func loadHome(resetToLanding: Bool = false) async {
        generation += 1; let gen = generation
        loading = true; error = nil; searching = false; homeMode = true
        if resetToLanding {
            filters = [:]; filterExpanded = false; selectedChild = nil
        }
        do {
            // 协议 1.2.0 栏目布局：supportSections 模块以 scene=home 取 sections
            let r: HomeResult = try await host.call("home", params: [
                "scene": module.supportSections == true ? "home" : "library", // 协议1.2.0字面 home/library
                "extra": [:]])
            guard gen == generation else { return }
            categories = r.categories
            homeSections = r.sections ?? []
            // sections 未带 items 的栏目按 categoryId 补第一页（豆瓣栏目已在
            // JS 内并行预填，这里只补预填失败的单栏，如日/英/港/动画等）
            for i in homeSections.indices
            where (homeSections[i].items ?? []).isEmpty {
                guard let cid = homeSections[i].categoryId else { continue }
                if let list: ListResult = try? await host.call("category", params: [
                    "categoryId": cid, "page": 1, "filters": [:], "extra": [:]]) {
                    let limit = homeSections[i].limit ?? 20
                    homeSections[i].items = Array(list.items.prefix(limit))
                }
            }
            guard gen == generation else { return }
            topFilters = r.filters ?? []
            pageCount = nil
            items = dedupe(r.items)
            page = 1
            // 每次刷新按 id 重绑选中分类：旧对象 filters/children 过时会导致筛选行消失
            // 落地统一推荐优先、无推荐首分类（五类宿主同口径，严格判定）：
            // 旧版恒选首分类，久久网打开落日本无码、续拉也接错分类。
            // keep 不以 items 非空为条件：手动选的冷门分类刷新时 home
            // 条目为空也不弹回推荐；只有点推荐 chip（resetToLanding）
            // 或首次落地才选 landing。
            if !resetToLanding,
               let keep = r.categories.first(where: { $0.id == selected?.id }) {
                selected = keep
                selectedChild = keep.children?.first { $0.id == selectedChild?.id }
            } else if let landing = Category.landingStrict(in: r.categories) {
                selected = landing.0
                selectedChild = landing.1
            } else {
                selected = nil; selectedChild = nil
            }
            if resetToLanding { seedFilterDefaults() }
            else if filters.isEmpty { seedFilterDefaults() }
            // home 按协议无 page（只回推荐第一批，如半糖 home 恒 50 条），
            // 有分类时首页可续拉：滚到底/页脚走 continueHome 接首分类分页；
            // 无分类的模块 home 即全部，协议无分页入口，hasMore=false 明说边界
            hasMore = !items.isEmpty && selected != nil
            if items.isEmpty, selected != nil, homeSections.isEmpty {
                // home 无条目：落推荐分类（无推荐才首分类，landing 已选好）；
                // 落推荐分类时保持 homeMode，推荐 chip 高亮不丢
                let landingIsRec = (selectedChild ?? selected)?.isRecommendedStrict == true
                loading = false
                await loadCategory(reset: true, keepHomeMode: landingIsRec)
                return
            }
        } catch { if gen == generation { self.error = error.localizedDescription } }
        if gen == generation { loading = false }
    }
    private func dedupe(_ list: [Item]) -> [Item] {
        var seen = Set<String>(); return list.filter { seen.insert($0.id).inserted }
    }
    private func loadCategory(reset: Bool, keepHomeMode: Bool = false) async {
        guard let c = effectiveCategory else { return }
        if reset { page = 1; generation += 1; homeMode = keepHomeMode }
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


// 选集 50 集分组（Marco 形态，只借思路）：长剧才出分组条，
// 默认落在当前集所在组，点组只显该组；正倒序在组内生效。
struct EpisodeRangeBar: View {
    let total: Int
    let current: Int
    @Binding var selected: Int?
    var body: some View {
        if total > 50 {
            let groups = (total + 49) / 50
            let effective = min(max(selected ?? current / 50, 0), groups - 1)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(0..<groups, id: \.self) { g in
                        let lo = g * 50 + 1
                        let hi = min(total, (g + 1) * 50)
                        Button("\(lo)-\(hi)") { selected = g }
                            .font(.subheadline.weight(g == effective ? .bold : .regular))
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(g == effective ? AnyShapeStyle(Theme.selectedBg) : AnyShapeStyle(Theme.card), in: Capsule())
                            .foregroundStyle(g == effective ? Theme.selectedFg : .primary)
                            .buttonStyle(PressableButtonStyle())
                    }
                }
                .padding(.trailing, 4)
            }
        }
    }
    static func contains(index: Int, total: Int, current: Int, selected: Int?) -> Bool {
        guard total > 50 else { return true }
        let groups = (total + 49) / 50
        let g = min(max(selected ?? current / 50, 0), groups - 1)
        return index >= g * 50 && index < min(total, (g + 1) * 50)
    }
}

struct DetailView: View {
    let module: JSModule
    let item: Item
    // 继续观看入口带入：原 progressKey+秒数，详情定位原线路/集并种子进度，
    // 不靠 detail.id 对账（id 变了就回第1集重头播）
    var resumeKey: String? = nil
    var resumeSeconds: Int = 0
    @State private var detail: DetailResult?
    @State private var error: String?
    // 初始即 loading：转场首帧出骨架，不先白屏等 .task 置位（BUG-22）
    @State private var loading = true
    @State private var sourceIndex = 0
    @State private var episodeIndex = 0
    @ObservedObject var watchlist = WatchlistStore.shared
    @EnvironmentObject var store: ModuleStore
    @Environment(\.dismiss) private var dismissDetail
    @State private var showSwitchSource = false
    @State private var episodeReversed = false
    @State private var forceInlinePlay = false
    // 继续观看定位到的线路/集：force 秒数只套这一集，手动换集不串
    @State private var resumeSelection: (Int, Int)? = nil
    // 历史 exact 秒数并入 force 通道（继续观看带入秒数与它取大）
    @State private var seededResumeSeconds = 0
    @State private var detailGen = 0
    // 内嵌播放器全屏态：宿主只扩外框，播放器同一实例不重建（进出全屏不重连不归0）
    @State private var playerFullscreen = false
    // 本页控件显隐来源：下传内嵌播放器三核，悬浮返回只认这份广播
    @State private var controlsSource = UUID()
    // 无播放源详情（豆瓣发现）：自动匹配其他源同名条目，点开即播
    @State private var matchResults: [(JSModule, [Item])] = []
    @State private var matchLoading = false
    @State private var matchDone = false
    @State private var doubanFetched: Double? = nil
    @State private var seasonFilter: Int? = nil  // nil=全部
    @State private var episodeGroup: Int? = nil  // nil=当前集所在 50 集组
    // 豆瓣等无源详情匹配到其他源后在本页窗内播，不再跳源详情页
    @State private var matchedPlayback: (module: JSModule, item: Item, detail: DetailResult,
        source: DetailResult.Source, episode: DetailResult.Episode, forceSeconds: Int)? = nil
    @State private var matchedLoadingId: String? = nil
    // 自动播已起播锁存：中途关自动播开关不拆正在播的窗
    @State private var inlinePlayStarted = false
    @State private var matchTask: Task<Void, Never>? = nil
    @State private var didAutoMatchPlay = false

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if loading {
                // 骨架与转场同帧：顶部即统一播放窗（豆瓣无源详情标匹配中），
                // 海报/标题用列表已有数据，内容到齐原位替换不跳版
                DetailSkeletonView(posterURL: item.backdrop ?? item.poster, module: module,
                                   title: item.title,
                                   playLabel: module.id == "lab.douban-discover"
                                       ? "匹配资源中…" : "加载中…")
                    .ignoresSafeArea(edges: .top)
                    .overlay(alignment: .topLeading) {
                        FloatingBackButton(onDark: true) { dismissDetail() }
                            .padding(.leading, 4).padding(.top, 39) /*三钮再下移3pt中心61*/.zIndex(20)
                    }
            } else if let detail {
                // 尺寸一律由 GeometryReader 驱动，不用 UIScreen.main.bounds：
                // bounds 不是可观察量，旋转后 DetailView body 不重算，外框停在
                // 旋转前尺寸——横屏全屏只占中间一块、详情露四周；退回竖屏又
                // 按横屏宽排版，播放窗过高、简介左右裁字（0.3.57 真机截图）。
                // geo 随旋转实时更新；ignoresSafeArea 后 geo 即整屏，
                // 内嵌小窗手动让出状态栏高度，全屏则整屏铺满。
                GeometryReader { geo in
                    // 内嵌播放窗下移到状态栏下方（照映匣留状态栏区）
                    let safeTop = max(geo.safeAreaInsets.top,
                        UIApplication.shared.connectedScenes
                            .compactMap { $0 as? UIWindowScene }
                            .first?.windows.first?.safeAreaInsets.top ?? 0)
                    let playerHeight = playerFullscreen
                        ? geo.size.height
                        : geo.size.width * 9 / 16
                    ZStack(alignment: .top) {
                        // 结构常驻不增删：进出全屏只改 opacity/高度，不许条件
                        // 插入/移除视图——播放器宿主结构一变，内核视图被重建
                        // 重连、进度归0缓冲（0.3.58 退全屏真机截图）。
                        Color.black.opacity(playerFullscreen ? 1 : 0)
                        VStack(spacing: 0) {
                            Color.clear.frame(height: !playerFullscreen
                                              ? max(safeTop - 11, 44) + playerHeight : 0)
                            ScrollView {
                                VStack(alignment: .leading, spacing: 20) {
                                    VStack(alignment: .leading, spacing: 20) {
                                        titleBlock(detail)
                                        actionRow(detail)
                                        if let summary = cleanedSummary(detail), !summary.isEmpty {
                                            ExpandableText(text: summary, color: .secondary)
                                        }
                                        // 豆瓣详情评分只一行：站方分与豆瓣分同源同值，
                                        // 只显豆瓣一处，不双标；其余源双分照旧一行
                                        DetailRatingRow(
                                            primaryLabel: module.id == "lab.douban-discover"
                                                ? "豆瓣" : "站方评分",
                                            primaryValue: module.id == "lab.douban-discover"
                                                ? (detail.doubanRating ?? detail.rating ?? doubanFetched)
                                                : detail.rating,
                                            doubanValue: module.id == "lab.douban-discover"
                                                ? nil : (detail.doubanRating ?? doubanFetched))
                                        episodesSection(detail)
                                        castSection(detail)
                                        genreSection(detail)
                                        stillsSection(detail)
                                    }
                                    .padding(.horizontal, 20)
                                    .padding(.top, 16)
                                    .padding(.bottom, 32 + geo.safeAreaInsets.bottom)
                                    // 内容宽锁容器宽（含左右边距），简介不裁字
                                    .frame(width: geo.size.width, alignment: .leading)
                                }
                                .frame(width: geo.size.width, alignment: .leading)
                            }
                            .refreshable { episodeGroup = nil; seasonFilter = nil; await load() }
                            // 全屏时详情层藏干净：不露选集/线路，不吃触摸
                            .opacity(playerFullscreen ? 0 : 1)
                            .allowsHitTesting(!playerFullscreen)
                        }
                        Group {
                            header(detail, containerSize: geo.size)
                                // 贴边全宽；全屏外框即整屏，同一实例只改 frame
                                .frame(width: geo.size.width, height: playerHeight)
                                .padding(.top, playerFullscreen ? 0 : max(safeTop - 11, 44))
                        }
                    }
                    .background(alignment: .top) {
                        Color.black.frame(height: !playerFullscreen
                                          ? max(safeTop - 11, 44) + playerHeight : 0)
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
                .ignoresSafeArea()
            } else if let error {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    Button("重试") { Task { await load() } }
                }
                .padding(.top, 80)
                // 错误态补黑顶带与骨架/详情同口径（0.3.120 修 4 号复核漏态：
                // 旧版 active 只认 loading/detail，报错终态关白字回深色字，
                // 与猫/TMDB/Emby 无条件不一致）；黑带在场白字才成立，
                // 不只改条件免白字落浅底看不见
                .background(alignment: .top) {
                    Color.black.frame(height: 110)
                        .ignoresSafeArea(edges: .top)
                }
                // 错误态也只留一个小返回（旧版此分支无可见返回，
                // 系统返回又被藏，只剩边缘右滑）
                .overlay(alignment: .topLeading) {
                    FloatingBackButton(onDark: true) { dismissDetail() }
                        .padding(.leading, 4).padding(.top, 39) /*三钮再下移3pt中心61*/.zIndex(20)
                }
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .tabBar)
        // 黑顶带状态栏白字真修（0.3.117）：导航栏不隐藏+透明背景
        // visible+dark scheme，barStyle=.black 定白字；空 bar 触摸
        // 由 detailLightStatusBar 关掉，不拦截三钮（见 App.swift 定义）。
        // 全屏/非内嵌 bar 隐藏、状态栏随全屏隐藏。
        .toolbar((!playerFullscreen) ? .visible : .hidden, for: .navigationBar)
        .toolbarBackground(Color.clear, for: .navigationBar)
        .toolbarBackground((!playerFullscreen) ? .visible : .hidden, for: .navigationBar)
        .toolbarColorScheme((!playerFullscreen) ? .dark : nil, for: .navigationBar)
        .detailLightStatusBar(active: (!playerFullscreen))
        .statusBarHidden(playerFullscreen)
        .edgeSwipeBack(enabled: !playerFullscreen)
        .task { if detail == nil { await load() } }
        .task(id: detail?.title) {
            // 豆瓣评分+匹配条目：源没给豆瓣分时按标题查豆瓣建议接口
            guard let d = detail, d.doubanRating == nil, doubanFetched == nil else { return }
            // 详情先出、豆瓣后查：延迟 2 秒不抢解析带宽
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { return }
            var comps = URLComponents(string: "https://movie.douban.com/j/subject_suggest")!
            comps.queryItems = [URLQueryItem(name: "q", value: d.title)]
            var req = URLRequest(url: comps.url!)
            req.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
            struct Sug: Decodable { var title: String?; var year: String? }
            // suggest 无评分，再用 search_subjects 按标题匹配拿 rate
            var c2 = URLComponents(string: "https://movie.douban.com/j/search_subjects")!
            c2.queryItems = [URLQueryItem(name: "type", value: "tv"),
                             URLQueryItem(name: "tag", value: d.title),
                             URLQueryItem(name: "page_limit", value: "20"),
                             URLQueryItem(name: "page_start", value: "0")]
            var r2 = URLRequest(url: c2.url!)
            r2.timeoutInterval = 5
            r2.setValue("https://movie.douban.com/explore", forHTTPHeaderField: "Referer")
            r2.setValue(req.value(forHTTPHeaderField: "User-Agent") ?? "", forHTTPHeaderField: "User-Agent")
            struct Resp: Decodable { struct Sub: Decodable { var title: String?; var rate: String? }
                var subjects: [Sub]? }
            if let (data, _) = try? await URLSession.shared.data(for: r2),
               let resp = try? JSONDecoder().decode(Resp.self, from: data),
               let hit = resp.subjects?.first(where: { $0.title == d.title })
                    ?? resp.subjects?.first,
               let rate = hit.rate.flatMap(Double.init), rate > 0 {
                doubanFetched = rate
            }
            _ = req
        }
    }

    static func seasonNumber(in name: String) -> Int? {
        if let r = name.range(of: #"(?i)S(\d{1,2})"#, options: .regularExpression) {
            return Int(name[r].dropFirst())
        }
        if let r = name.range(of: #"第(\d{1,2})季"#, options: .regularExpression) {
            return Int(name[r].dropFirst().dropLast())
        }
        return nil
    }
    private func isAutoPlay(_ d: DetailResult) -> Bool {
        // 都自动播不分单集剧集（用户定版）：episodeIndex 已由
        // restoreSelection 定位续播集、无历史为第1集。
        // inlinePlayStarted 锁存：已起播后关自动播开关不拆正在播的窗。
        (forceInlinePlay || inlinePlayStarted || AutoPlayPref.enabled)
            && d.sources.indices.contains(sourceIndex)
            && d.sources[sourceIndex].episodes.indices.contains(episodeIndex)
    }

    /// 选中线路/集归一：首线路集空换第一条有集线路，集下标钳进范围
    private func normalizeSelection(_ d: DetailResult) {
        if d.sources.indices.contains(sourceIndex),
           !d.sources[sourceIndex].episodes.isEmpty {
            episodeIndex = min(max(episodeIndex, 0),
                               d.sources[sourceIndex].episodes.count - 1)
            return
        }
        if let si = d.sources.firstIndex(where: { !$0.episodes.isEmpty }) {
            sourceIndex = si
            episodeIndex = min(max(episodeIndex, 0),
                               d.sources[si].episodes.count - 1)
        }
    }

    private func header(_ d: DetailResult, containerSize: CGSize) -> some View {
        // 豆瓣匹配源在本窗播；源详情自动播放/点播也在本窗，同一套形态
        if let matched = matchedPlayback {
            return AnyView(
                PlayerPage(module: matched.module, detail: matched.detail,
                           source: matched.source, episode: matched.episode,
                           sourceItem: matched.item, inlineEmbedded: true,
                           controlsSource: controlsSource,
                           forceResumeSeconds: matched.forceSeconds,
                           historyOrigin: module.id == "lab.douban-discover"
                               ? HistoryOrigin(kind: "douban", id: item.id, title: item.title,
                                               poster: item.poster, ref: item.ref)
                               : nil,
                           onFullscreenChange: { playerFullscreen = $0 })
                    .id("matched|" + matched.module.id + "|" + matched.detail.id
                        + "|" + matched.source.id + "|" + matched.episode.id)
                    .frame(width: containerSize.width,
                           height: playerFullscreen
                               ? containerSize.height
                               : containerSize.width * 9 / 16)
                    // 不 clipped：顶栏投屏/弹幕 offset 进黑顶带与返回平齐，裁了看不见点不到
                    .background(Color.black)
            )
        }
        if isAutoPlay(d) {
            return AnyView(
                PlayerPage(module: module, detail: d,
                           source: d.sources[sourceIndex],
                           episode: d.sources[sourceIndex].episodes[episodeIndex],
                           sourceItem: item, inlineEmbedded: true,
                           controlsSource: controlsSource,
                           forceResumeSeconds: (resumeSelection?.0 == sourceIndex
                               && resumeSelection?.1 == episodeIndex)
                               ? max(resumeSeconds, seededResumeSeconds) : 0,
                           onFullscreenChange: { playerFullscreen = $0 },
                           onEpisodeChange: { src, ep in
                               if let si = d.sources.firstIndex(where: { $0.id == src.id }),
                                  let ei = d.sources[si].episodes.firstIndex(where: { $0.id == ep.id && $0.name == ep.name }) {
                                   if sourceIndex != si { sourceIndex = si }
                                   if episodeIndex != ei { episodeIndex = ei }
                               }
                           })
                    .id("detail|" + d.id)
                    .frame(width: containerSize.width,
                           height: playerFullscreen
                               ? containerSize.height
                               : containerSize.width * 9 / 16)
                    // 不 clipped：顶栏投屏/弹幕 offset 进黑顶带与返回平齐，裁了看不见点不到
                    .background(Color.black)
            )
        }
        let hasPlayable = d.sources.contains { !$0.episodes.isEmpty }
        return AnyView(
            UnifiedDetailWindow(
                posterURL: item.backdrop ?? d.backdrop ?? d.poster ?? item.poster,
                module: module,
                playLabel: matchedPlayback.map { "正在播放 · \($0.module.name)" }
                    ?? (hasPlayable ? "播放 · \(module.name)"
                        : ((matchLoading || matchedLoadingId != nil) ? "匹配资源中…"
                           : (!matchResults.isEmpty ? "选择下方资源播放" : "暂无播放源"))),
                canPlay: hasPlayable,
                onPlay: { forceInlinePlay = true })
        )
    }

    // 简介剥评分前缀（豆瓣 8.5·/豆瓣评分：8.5/评分★8.5 等形态），
    // 评分只在评分行显一行，简介里不重复；剥完为空整段隐藏
    private func cleanedSummary(_ d: DetailResult) -> String? {
        guard let raw = d.summary else { return nil }
        let t = raw.replacingOccurrences(
            of: #"^\s*(豆瓣(评分)?|评分)\s*[★:：]?\s*[0-9]+(\.[0-9]+)?\s*分?\s*([·|/]\s*)?"#,
            with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
    private func isRatingOnly(_ v: String) -> Bool {
        v.range(of: #"^\s*(豆瓣(评分)?|评分)?\s*[★:：]?\s*[0-9]+(\.[0-9]+)?\s*分?\s*$"#,
                options: .regularExpression) != nil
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
            }
        }
    }

    private func metaLine(_ d: DetailResult) -> String {
        var parts: [String] = []
        if let year = d.year, !year.isEmpty { parts.append(year) }
        let genres = (d.genres?.isEmpty == false ? d.genres : item.genres) ?? []
        if !genres.isEmpty { parts.append(genres.prefix(3).joined(separator: " / ")) }
        if let status = DetailTextCleaner.status(d.status), !isRatingOnly(status) {
            parts.append(status)
        }
        // 来源：模块名（如 CN影院），标题下明示从哪个源来
        if !module.name.isEmpty { parts.append(module.name) }
        return parts.joined(separator: " · ")
    }


    // 缓存/收藏/换源三圆钮（借映匣形态）：收藏真切换，换源跳同剧其他模块搜索，
    // 缓存（离线下载）底板无播放链路，点了明说未做不假装
    private func actionRow(_ d: DetailResult) -> some View {
        HStack(spacing: 22) {
            circleAction(icon: "arrow.down.circle", title: "缓存") {
                NotificationCenter.default.post(
                    name: Notification.Name("MerlinToast"),
                    object: "离线缓存还没做，列下一版")
            }
            circleAction(icon: watchlist.containsModule(moduleId: module.id, item: item)
                         ? "heart.fill" : "heart", title: "收藏") {
                watchlist.toggleModule(moduleId: module.id, item: item)
            }
            circleAction(icon: "magnifyingglass", title: "换源") {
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
                        ForEach(store.enabledModules.filter { $0.id != module.id }) { other in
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
                // 根页返回进工具栏：推入源页后只剩源页系统返回，不双箭头
                .coverRootBack()
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func circleAction(icon: String, title: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.subheadline)
                    .frame(width: 38, height: 38)
                    .background(Theme.card, in: Circle())
                Text(title).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(PressableButtonStyle())
    }

    // 线路胶囊 chip：选中浅黑底白字/深白底黑字+勾，替代重复名列表
    private func sourceChips(_ d: DetailResult) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(d.sources.enumerated()), id: \.offset) { idx, source in
                    Button {
                        // 换线按集名/集号对位，不只沿用 index（线路起始集
                        // 偏移时 index 对位会错集）；对不上才钳 index
                        let cur = d.sources.indices.contains(sourceIndex)
                            && d.sources[sourceIndex].episodes.indices.contains(episodeIndex)
                            ? d.sources[sourceIndex].episodes[episodeIndex] : nil
                        sourceIndex = idx
                        if let cur, !source.episodes.isEmpty {
                            if let ei = source.episodes.firstIndex(where: {
                                $0.name == cur.name
                            }) {
                                episodeIndex = ei
                            } else if let n = DanmakuTitle.episodeNumber(in: cur.name),
                                      let ei = source.episodes.firstIndex(where: {
                                          DanmakuTitle.episodeNumber(in: $0.name) == n
                                      }) {
                                episodeIndex = ei
                            } else {
                                episodeIndex = min(episodeIndex,
                                                   source.episodes.count - 1)
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if idx == sourceIndex {
                                Image(systemName: "checkmark").font(.caption.bold())
                            }
                            Text(source.name.isEmpty ? "线路\(idx + 1)" : source.name)
                        }
                        .font(.subheadline.weight(idx == sourceIndex ? .bold : .regular))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(idx == sourceIndex ? Theme.selectedBg : Theme.card,
                                    in: Capsule())
                        .foregroundStyle(idx == sourceIndex ? Theme.selectedFg : .primary)
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }
            .padding(.trailing, 4)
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
            if epCount > 0 {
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
            // 选季/全部入口：集名带季号(S02/第2季)才出季 chips，全部为默认
            let seasons = Set(d.sources.flatMap { $0.episodes }.compactMap {
                Self.seasonNumber(in: $0.name) }).sorted()
            if seasons.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Button("全部") { seasonFilter = nil; episodeGroup = nil }
                            .font(.subheadline.weight(seasonFilter == nil ? .bold : .regular))
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(seasonFilter == nil ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.card), in: Capsule())
                            .foregroundStyle(seasonFilter == nil ? .white : .primary)
                        ForEach(seasons, id: \.self) { sn in
                            Button("第\(sn)季") { seasonFilter = sn; episodeGroup = nil }
                                .font(.subheadline.weight(seasonFilter == sn ? .bold : .regular))
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                .background(seasonFilter == sn ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.card), in: Capsule())
                                .foregroundStyle(seasonFilter == sn ? .white : .primary)
                        }
                    }
                }
            }
            EpisodeRangeBar(total: epCount, current: episodeIndex, selected: $episodeGroup)
                .onChange(of: sourceIndex) { _, _ in episodeGroup = nil }
                .onChange(of: item.id) { _, _ in episodeGroup = nil; seasonFilter = nil }
            if d.sources.count > 1 {
                sourceChips(d)
            }
            if epCount > 0 {
                ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach((episodeReversed ? Array((0..<epCount).reversed()) : Array(0..<epCount)).filter { i in
                            guard EpisodeRangeBar.contains(index: i, total: epCount,
                                                           current: episodeIndex, selected: episodeGroup)
                            else { return false }
                            guard let sf = seasonFilter else { return true }
                            let n = d.sources.first { $0.episodes.indices.contains(i) }?.episodes[i].name ?? ""
                            return Self.seasonNumber(in: n) == sf
                        }, id: \.self) { i in
                            let name = d.sources.first { $0.episodes.indices.contains(i) }?.episodes[i].name ?? "第\(i + 1)集"
                            Button {
                                // 点选集直接在详情窗换集播（旧版只换选中态、窗里还是旧集）
                                if !d.sources[sourceIndex].episodes.indices.contains(i),
                                   let si = d.sources.firstIndex(where: { $0.episodes.indices.contains(i) }) {
                                    sourceIndex = si
                                }
                                episodeIndex = i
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
                                    if let dur = d.sources.lazy.compactMap({
                                        $0.episodes.indices.contains(i) ? $0.episodes[i].duration : nil
                                    }).first, dur > 0 {
                                        Text(dur > 600 ? "\(Int(dur / 60)) 分钟" : "\(Int(dur)) 分钟")
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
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
            }
            if d.sources.isEmpty || epCount == 0 {
                matchSection(d)
            }
        }
    }

    /// 匹配源选集：继续观看带入（resumeKey）或该匹配源历史记录定位原集
    /// （源 id/集 id/集名/集号逐级对位，电影单集直接认），exact 秒数经
    /// force 通道带入；旧版恒播首线路第 1 集，豆瓣续播永远接不上。
    private func makeMatched(_ mod: JSModule, _ it: Item, _ detail: DetailResult)
        -> (module: JSModule, item: Item, detail: DetailResult,
            source: DetailResult.Source, episode: DetailResult.Episode, forceSeconds: Int)? {
        let playable = detail.sources.filter { !$0.episodes.isEmpty }
        guard let first = playable.first, let firstEp = first.episodes.first else { return nil }
        var key = resumeKey
        var seconds = resumeSeconds
        if key == nil, let entry = HistoryStore.shared.entries.first(
            where: { $0.id == "\(mod.id)|\(detail.id)" }), let k = entry.progressKey {
            key = k
            seconds = (UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true)
                ? HistoryStore.shared.exactProgressSeconds(entry) : 0
        }
        guard let key else { return (mod, it, detail, first, firstEp, 0) }
        let parts = key.split(separator: "|", maxSplits: 4).map(String.init)
        let epName = parts.count == 5 ? parts[4] : (key.split(separator: "|").last.map(String.init) ?? "")
        let epNum = DanmakuTitle.episodeNumber(in: epName)
        // 原线路优先，其余线路按集 id/集名/集号对位
        let ordered = playable.sorted {
            (parts.count == 5 && $0.id == parts[2]) && !(parts.count == 5 && $1.id == parts[2])
        }
        for src in ordered {
            if let ep = src.episodes.first(where: {
                (parts.count == 5 && $0.id == parts[3]) || $0.name == epName
                    || (epNum != nil && DanmakuTitle.episodeNumber(in: $0.name) == epNum)
            }) { return (mod, it, detail, src, ep, seconds) }
        }
        // 电影/单集：集名变了也认唯一可播集，秒数照带
        if (epNum ?? 0) <= 1, playable.allSatisfy({ $0.episodes.count == 1 }) {
            return (mod, it, detail, first, firstEp, seconds)
        }
        return (mod, it, detail, first, firstEp, 0)
    }

    // 无源（豆瓣等）资源区：与 TMDB/Emby/猫源同一形态——「资源 N个」
    // 头+横滚 DetailResourceCard，同名源（CN影院两份模块）合并一张卡，
    // 点卡在本窗依次试该源封顶 3 条候选，首条可播即播。不再
    // 「在其他源播放」+两列竖排每条目一张卡的另一套（重复/刷屏根因）。
    private func matchSection(_ d: DetailResult) -> some View {
        // 按源名合并：同名不同 id 模块只出一张卡，候选并池封顶 3
        var grouped: [(name: String, entries: [(JSModule, Item)])] = []
        for pair in matchResults where !pair.1.isEmpty {
            let entries = pair.1.prefix(3).map { (pair.0, $0) }
            if let i = grouped.firstIndex(where: { $0.name == pair.0.name }) {
                grouped[i].entries = Array((grouped[i].entries + entries).prefix(3))
            } else {
                grouped.append((pair.0.name, Array(entries)))
            }
        }
        // 卡序：正名在前、年份近在前（旧版按源名字母排，
        // 对得上的可能埋在几十张卡后面，第一眼全是对不上的）
        let targetYear = d.year.flatMap(Int.init)
        func groupRank(_ g: (name: String,
                             entries: [(JSModule, Item)])) -> (Int, Int, String) {
            let first = g.entries[0].1
            let rel = MatchItemCleaner.relevance(
                candidateTitle: first.title, targetTitle: d.title) ?? 2
            let text = first.title + " " + (first.status ?? "")
            let iy = text.range(of: "(19|20)[0-9]{2}",
                                options: .regularExpression)
                .flatMap { Int(text[$0]) }
            let yr: Int
            if let y = targetYear, let iy {
                yr = abs(iy - y) <= 1 ? 0 : 2
            } else { yr = 1 }
            return (rel, yr, g.name)
        }
        grouped.sort { groupRank($0) < groupRank($1) }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("资源").font(.title3.bold())
                Text("\(grouped.count)个").font(.caption).foregroundStyle(.secondary)
                if matchLoading { ProgressView().controlSize(.small) }
            }
            if matchLoading && grouped.isEmpty {
                EpisodeGridSkeleton()
            } else if grouped.isEmpty && matchDone {
                HStack(spacing: 12) {
                    Text("没有模块匹配到《\(d.title)》")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button("重试匹配") {
                        matchTask?.cancel()
                        matchDone = false
                        matchTask = Task { await runMatch(d) }
                    }
                    .font(.subheadline.bold())
                }
            }
            if !grouped.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(grouped, id: \.name) { group in
                            let first = group.entries[0]
                            Button {
                                didAutoMatchPlay = true
                                matchedLoadingId = group.name
                                Task {
                                    var played = false
                                    for (mod, it) in group.entries {
                                        var params: [String: Any] = ["itemId": it.id, "extra": [:]]
                                        params["ref"] = it.ref?.foundation ?? [:]
                                        if let detail: DetailResult = try? await ModuleHost(module: mod)
                                            .call("detail", params: params, timeout: 15),
                                           detail.sources.contains(where: { !$0.episodes.isEmpty }),
                                           let made = makeMatched(mod, it, detail) {
                                            matchedPlayback = made
                                            played = true
                                            break
                                        }
                                    }
                                    if !played {
                                        NotificationCenter.default.post(
                                            name: Notification.Name("MerlinToast"),
                                            object: "该源暂无可播集数，换一个试试")
                                    }
                                    matchedLoadingId = nil
                                }
                            } label: {
                                DetailResourceCard(
                                    title: group.name,
                                    subtitle: first.1.title,
                                    detail: first.1.status ?? "",
                                    badgeText: first.1.title + " " + (first.1.status ?? ""),
                                    isPlaying: matchedPlayback?.module.name == group.name,
                                    isLoading: matchedLoadingId == group.name)
                            }
                            .buttonStyle(PressableButtonStyle())
                        }
                    }
                    .padding(.trailing, 4)
                }
            }
        }
        .task(id: d.id + d.title) { await runMatch(d) }
        .onDisappear { matchTask?.cancel() }
    }

    /// 无源（豆瓣等）匹配：走滑窗（旧版 4 个一批屏障等最慢者），
    /// nt 长度守卫（空挡、1 字 exact 不误杀、loose 两侧 >=2）、
    /// 年份排序；匹配全完成后才自动播，exact 超 3 条继续试下一条
    /// （封顶 12 防无上限串行 detail），手动选定后不抢。
    private func runMatch(_ d: DetailResult) async {
        guard !matchDone, !matchLoading else { return }
        let title = d.title.trimmingCharacters(in: .whitespaces)
        func norm(_ t: String) -> String {
            var v = t.lowercased()
            for sep in ["：", ":", "·", "-", "—", "(", "（"] {
                if let r = v.range(of: sep) { v = String(v[..<r.lowerBound]) }
            }
            return v.components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        }
        let target = norm(title)
        guard !title.isEmpty, !target.isEmpty else {
            matchDone = true
            return
        }
        matchLoading = true
        let modules = store.enabledModules.filter {
            $0.id != module.id && $0.supportSearch != false
                && ($0.capabilities == nil || $0.capabilities?.contains("search") == true)
        }
        let year = d.year.flatMap(Int.init)
        func yearRank(_ it: Item) -> Int {
            let text = it.title + " " + (it.status ?? "") + " " + (it.summary ?? "")
            let iy = text.range(of: #"(19|20)\d{2}"#, options: .regularExpression)
                .flatMap { Int(text[$0]) }
            guard let y = year, let iy else { return 1 }
            return abs(iy - y) <= 1 ? 0 : 2
        }
        // 候选池：(模块, 条目, 是否 exact, 年份档)
        var candidates: [(JSModule, Item, Bool, Int)] = []
        await slidingWindowSearch(modules: modules) { m in
            let t0 = Date()
            let cold = MatchLatency.isCold(m)
            if Task.isCancelled { return nil as (JSModule, [Item], [(Item, Bool, Int)])? }
            guard let r: ListResult = try? await ModuleHost(module: m).call(
                "search", params: ["keyword": title, "page": 1, "extra": [:]],
                timeout: MatchLatency.searchTimeout(m))
            else {
                MatchLatency.recordSearch(m, seconds: 12, wasCold: cold,
                                          cancelled: Task.isCancelled)
                return nil
            }
            MatchLatency.recordSearch(m,
                seconds: Date().timeIntervalSince(t0), wasCold: cold,
                cancelled: Task.isCancelled)
            if Task.isCancelled { return nil }
            var scored: [(Item, Bool, Int)] = []
            for it in r.items {
                // 共用清洗：未找到占位/解说预告等非正片不占卡
                // （标题/状态/类型/简介全查，目标正名自带词不误杀）
                guard MatchItemCleaner.isUsable(it, targetTitle: title)
                else { continue }
                // 相关性共用判定：正名开头才算，长句埋词对不上不占卡
                if let rel = MatchItemCleaner.relevance(
                    candidateTitle: it.title, targetTitle: title) {
                    scored.append((it, rel == 0, yearRank(it)))
                }
            }
            scored.sort {
                if $0.1 != $1.1 { return $0.1 && !$1.1 }
                if $0.2 != $1.2 { return $0.2 < $1.2 }
                return abs(norm($0.0.title).count - target.count)
                    < abs(norm($1.0.title).count - target.count)
            }
            // 排序后同源去重封顶 3：渲染卡与自动播候选同吃这一份，
            // 同剧变体不再占满三张卡/连试三次
            let capped = MatchItemCleaner.dedupeCap(scored) { $0.0 }
            return capped.isEmpty ? nil : (m, capped.map { $0.0 }, capped)
        } onResult: { _, result in
            guard let result else { return }
            if !matchResults.contains(where: { $0.0.id == result.0.id }) {
                matchResults.append((result.0, result.1))
                matchResults.sort { $0.0.name < $1.0.name }
            }
            for s in result.2 { candidates.append((result.0, s.0, s.1, s.2)) }
        }
        matchLoading = false
        if Task.isCancelled { return }
        matchDone = true
        // 等匹配完成才自动播（都自动播不分单集剧集）；exact 先、年份近先，
        // exact 超 3 条续试（封顶 12），再试 loose 封顶 6
        // 继续观看 force 起播不受自动播开关门控（豆瓣原详情回跳同口径）
        guard AutoPlayPref.enabled || resumeKey != nil, !didAutoMatchPlay,
              matchedPlayback == nil, matchedLoadingId == nil else { return }
        let ordered = candidates.sorted {
            if $0.2 != $1.2 { return $0.2 && !$1.2 }
            if $0.3 != $1.3 { return $0.3 < $1.3 }
            return $0.0.name < $1.0.name
        }
        // 同名源（两份 CN影院）同剧候选只试一份，不连撞同一条
        var seenCand = Set<String>()
        let dedupedOrdered = ordered.filter {
            seenCand.insert($0.0.name + "|"
                + MatchItemCleaner.dedupeKey($0.1.title)).inserted
        }
        var exactTried = 0, looseTried = 0
        var fallbackMade: (module: JSModule, item: Item, detail: DetailResult,
            source: DetailResult.Source, episode: DetailResult.Episode, forceSeconds: Int)? = nil
        let resumeEpNum = resumeKey.flatMap {
            DanmakuTitle.episodeNumber(in: $0.split(separator: "|").last.map(String.init) ?? "")
        }
        for cand in dedupedOrdered {
            if Task.isCancelled || didAutoMatchPlay { return }
            if cand.2 { exactTried += 1; if exactTried > 12 { continue } }
            else { looseTried += 1; if looseTried > 6 { continue } }
            var params: [String: Any] = ["itemId": cand.1.id, "extra": [:]]
            params["ref"] = cand.1.ref?.foundation ?? [:]
            if let detail: DetailResult = try? await ModuleHost(module: cand.0)
                .call("detail", params: params, timeout: 15),
               detail.sources.contains(where: { !$0.episodes.isEmpty }),
               let made = makeMatched(cand.0, cand.1, detail) {
                // 续播集不在这个候选里：记兜底继续试下一候选，不先播错集
                if let resumeEpNum, resumeEpNum > 1,
                   DanmakuTitle.episodeNumber(in: made.episode.name) != resumeEpNum {
                    if fallbackMade == nil { fallbackMade = made }
                    continue
                }
                didAutoMatchPlay = true
                matchedPlayback = made
                return
            }
        }
        if let fallbackMade {
            didAutoMatchPlay = true
            matchedPlayback = fallbackMade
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
            let host = ModuleHost(module: module)
            var params: [String: Any] = ["itemId": item.id, "extra": [:]]
            params["ref"] = item.ref?.foundation ?? [:]
            do {
                let fresh: DetailResult = try await host.call("detail", params: params)
                guard gen == detailGen else { return }
                detail = fresh
            } catch {
                // 旧历史记录没存 ref（聚合模块靠 ref.pluginId 路由）或继续观看
                // 带入的 ref 已失效：按标题搜回原条目，带新 ref 重试详情，
                // 不停在错误页让续播接不上
                guard item.ref == nil || resumeKey != nil else { throw error }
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
            normalizeSelection(detail)
            // 显式点继续观看：秒数小/线路集已变也强制起播选中集，
            // 不受自动播开关门控（秒数由 seedResume/forceResumeSeconds 带）
            if resumeKey != nil { forceInlinePlay = true }
            if AutoPlayPref.enabled || forceInlinePlay,
               detail.sources.indices.contains(sourceIndex),
               detail.sources[sourceIndex].episodes.indices.contains(episodeIndex) {
                inlinePlayStarted = true
            }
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
        // 关「记住进度」不自动定位；但显式点继续观看（resumeKey）不受门控
        guard resumeKey != nil
            || (UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true)
        else { return }
        // 先认继续观看/历史 progressKey（最近观看那集）；对不上扫落盘进度，
        // 按集号从大到小定位，不按秒数抢位——第1集看3000秒、第10集刚看
        // 100秒应回第10集。定位逐级：原线路集 id/集名 → 全线路集名 →
        // 集号（集名形态 第10集/EP10/10 互变时旧版全对不上回第1集）→
        // 电影单集认唯一可播集。
        let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress)
            as? [String: Int] ?? [:]
        // (key, exact 秒数, 是否继续观看带入)；历史条 exact 秒数同样经
        // force 种子带入，详情 id 变了落盘扫描对不上也不丢秒数
        var candidates: [(String, Int, Bool)] = []
        if let resumeKey { candidates.append((resumeKey, resumeSeconds, true)) }
        if let entry = HistoryStore.shared.entries.first(
            where: { $0.id == "\(module.id)|\(d.id)" }), let key = entry.progressKey,
           key != resumeKey {
            candidates.append((key, HistoryStore.shared.exactProgressSeconds(entry), false))
        }
        func epNum(_ key: String) -> Int {
            let name = key.split(separator: "|").last.map(String.init) ?? ""
            if let n = DanmakuTitle.episodeNumber(in: name) { return n }
            let groups = name.split(whereSeparator: { !$0.isNumber })
            return groups.last.flatMap { Int($0) } ?? 0
        }
        candidates += dict.filter { $0.key.hasPrefix("\(module.id)|\(d.id)|") && $0.value > 5 }
            .sorted { epNum($0.key) > epNum($1.key) }
            .map { ($0.key, $0.value, false) }
        let resumeEpNum = resumeKey.map(epNum) ?? 0
        for (key, seconds, isResume) in candidates {
            let parts = key.split(separator: "|", maxSplits: 4).map(String.init)
            let epName = parts.count == 5 ? parts[4]
                : (key.split(separator: "|").last.map(String.init) ?? "")
            let num = epNum(key)
            // 种子秒数只套同集：继续观看 key 本身、或与它同集号的
            // 历史/扫描 key；扫描命中的别的集不许被 resumeSeconds 污染
            let seedSeconds = (isResume || resumeKey == nil
                || (num > 0 && num == resumeEpNum)) ? seconds : 0
            func locate(_ si: Int, _ ei: Int) {
                sourceIndex = si; episodeIndex = ei
                if seedSeconds > 5 || isResume {
                    seedResume(d, si: si, ei: ei, seconds: seedSeconds, force: isResume)
                }
            }
            if parts.count == 5,
               let si = d.sources.firstIndex(where: { $0.id == parts[2] }),
               let ei = d.sources[si].episodes.firstIndex(
                   where: { $0.id == parts[3] || $0.name == epName }) {
                locate(si, ei); return
            }
            for (si, src) in d.sources.enumerated() {
                if let ei = src.episodes.firstIndex(where: { $0.name == epName }) {
                    locate(si, ei); return
                }
            }
            if num > 0 {
                for (si, src) in d.sources.enumerated() {
                    if let ei = src.episodes.firstIndex(where: {
                        DanmakuTitle.episodeNumber(in: $0.name) == num
                    }) { locate(si, ei); return }
                }
            }
            // 电影/单集：集名全变也认唯一可播集，秒数照带
            let playable = d.sources.enumerated().filter { !$0.element.episodes.isEmpty }
            if num <= 1, !playable.isEmpty, playable.allSatisfy({ $0.element.episodes.count == 1 }),
               let first = playable.first {
                locate(first.offset, 0); return
            }
        }
    }
    private func seedResume(_ d: DetailResult, si: Int, ei: Int, seconds: Int, force: Bool) {
        resumeSelection = (si, ei)
        // force 秒数与定位集绑定：header 只对 resumeSelection 套
        // resumeSeconds，历史 exact 秒数在此并入同一通道
        if seconds > seededResumeSeconds { seededResumeSeconds = seconds }
        if seconds > 5 {
            let src = d.sources[si], ep = src.episodes[ei]
            let key = "\(module.id)|\(d.id)|\(src.id)|\(ep.id)|\(ep.name)"
            var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
            if (dict[key] ?? 0) < seconds {
                dict[key] = seconds
                UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
            }
        }
        // 只有继续观看带入才强制起播；普通进详情定位+种子不抢自动播开关
        if force { forceInlinePlay = true }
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
    // 全屏态上报宿主（详情页）：同一播放器原地扩满，宿主只改外框高度不重建
    var onFullscreenChange: ((Bool) -> Void)? = nil
    var onEpisodeChange: ((DetailResult.Source, DetailResult.Episode) -> Void)? = nil
    // 详情悬浮返回跟控件显隐的来源：详情持有、下传三核广播；
    // 独立页（无详情宿主）用自有来源，页内小返回照样跟控件显隐
    var controlsSource: UUID? = nil
    @State private var ownControlsSource = UUID()
    private var effectiveControlsSource: UUID { controlsSource ?? ownControlsSource }
    // 继续观看强制续播秒数：不受「记住进度」门控，只对带入集生效
    var forceResumeSeconds: Int = 0
    // 来源详情身份（豆瓣/TMDB 匹配播放）：历史带 origin，点卡回原详情
    var historyOrigin: HistoryOrigin? = nil
    init(module: JSModule, detail: DetailResult, source: DetailResult.Source,
         episode: DetailResult.Episode, sourceItem: Item? = nil, inlineEmbedded: Bool = false,
         controlsSource: UUID? = nil,
         forceResumeSeconds: Int = 0,
         historyOrigin: HistoryOrigin? = nil,
         onFullscreenChange: ((Bool) -> Void)? = nil,
         onEpisodeChange: ((DetailResult.Source, DetailResult.Episode) -> Void)? = nil) {
        self.module = module; self.detail = detail
        self.externalSource = source; self.externalEpisode = episode
        _source = State(initialValue: source)
        _episode = State(initialValue: episode)
        self.sourceItem = sourceItem; self.inlineEmbedded = inlineEmbedded
        self.controlsSource = controlsSource
        self.forceResumeSeconds = forceResumeSeconds
        self.historyOrigin = historyOrigin
        self.onFullscreenChange = onFullscreenChange
        self.onEpisodeChange = onEpisodeChange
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
        return d == "remux" ? "auto" : (["auto", "aether", "fsplayer", "avplayer"].contains(d) ? d : "auto")  // 重封装不作默认首选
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
        if nativeFallbackURL == cur { list.append("avplayer") }
        return list
    }
    @State private var probeDoneURL: String? = nil
    // AV 直连失败自动降档只降一次（按 URL 记，防环）
    @State private var nativeFallbackURL: String? = nil
    @State private var aetherFailedURL: String? = nil
    @State private var triedSourceIds: Set<String> = []
    @State private var triedVariantIdx: Set<Int> = []
    @State private var terminalError: String? = nil
    // 重封装失败回退状态位（按 URL 记）：压过分离音轨强制重封装条件，
    // 否则失败只改 kernel、useRemux 仍 true，停在 spinner 假出口。手动再选重封装时清除重试
    @State private var resolveGen = 0
    // 预加载下一集：当前集起播后后台 resolve 下一集缓存，切集直接用
    // （签名地址会过期，缓存只活 10 分钟）
    // 静态缓存：切集重建播放页 @State 会清，预加载白做；key 含 module/detail 不串剧
    private static var preloadStore: [String: (result: ResolveResult, at: Date)] = [:]
    private var preloadCache: [String: (result: ResolveResult, at: Date)] {
        get { Self.preloadStore } nonmutating set { Self.preloadStore = newValue }
    }
    @State private var lastResolveUsedPreload = false
    @State private var showFullscreen = false
    @State private var didStartFullscreen = false
    @State private var currentVariant = 0
    @State private var subtitleCues: [(start: Double, end: Double, text: String)] = []
    @State private var subtitleCueKey = ""
    @Environment(\.dismiss) private var dismissPage
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    // 横屏（iPhone 高度 compact）：播放窗铺满全屏，不被下方选集区挤成小窗
    private var isLandscape: Bool { verticalSizeClass == .compact }
    // 弹幕时钟三内核共用；状态/匹配/面板收宿主 controller 一份
    @State private var aetherTime: Double = 0
    // aetherTime 属于哪一集：切集后旧集实时进度不得串进新集续播位
    @State private var aetherTimeKey = ""
    @State private var historyRecordedKey = ""
    /// 历史只在真播出时间后记（旧版进页/切集即记：定位错集或播不了
    /// 也覆盖继续观看，续播集被冲掉）。onTime 三核只报真实位置。
    private func recordHistoryIfPlaying(_ t: Double) {
        guard t > 1, historyRecordedKey != progressKey else { return }
        historyRecordedKey = progressKey
        HistoryStore.shared.record(
            id: "\(module.id)|\(detail.id)",
            title: "\(detail.title) · \(episode.name)",
            poster: (detail.poster?.isEmpty == false ? detail.poster : sourceItem?.poster),
            progressKey: progressKey, moduleId: module.id,
            itemId: sourceItem?.id ?? detail.id, itemRef: sourceItem?.ref,
            origin: historyOrigin, clearOrigin: historyOrigin == nil)
    }
    private var liveResumeAt: Double {
        (!isLiveStream && aetherTimeKey == progressKey && aetherTime > 5) ? aetherTime : 0
    }
    @State private var danmakuPlaying = true
    @StateObject private var danmaku = DanmakuController()
    @StateObject private var audioCompanion = AudioCompanion()
    // 字幕样式实时生效：@AppStorage 变更触发 overlay 重绘（暂停时也生效）
    @AppStorage("subtitle.fontSize") private var subFontSize = 17.0
    @AppStorage("subtitle.bottom") private var subBottom = 28.0
    @AppStorage("subtitle.color") private var subColor = "white"
    @AppStorage("subtitle.background") private var subBackground = 0.0
    @AppStorage("subtitle.outline") private var subOutline = true
    @State private var showDanmakuPanel = false
    @ObservedObject private var watchlist = WatchlistStore.shared
    // 全屏喜欢与详情收藏同一份：同 module+item 切换，详情钮同步亮灭
    private var favoriteItem: Item {
        sourceItem ?? Item(id: detail.id, title: detail.title, poster: detail.poster)
    }
    private var isFavorite: Bool {
        watchlist.contains(detail.title)
    }
    private func toggleFavorite() {
        watchlist.toggleModule(moduleId: module.id, item: favoriteItem)
    }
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
        // CENC 加密流只有 FS 带 decryption_key 能解，自动路由直达 FS
        (kernel == "fsplayer" || probeRoutedFS
         || resolved?.decryptKey?.isEmpty == false)
            
    }
    private var probePending: Bool {
        // 探测与起播并行：默认直达内核，探测后台跑，怪流且未起播才切 FS
        false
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
        let dict = defaults.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        let remember = defaults.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true
        var saved = remember ? Double(dict[progressKey] ?? 0) : 0
        if remember && saved <= 5 {
            // exact key 对不上（集名/id 变）扫同剧同集落盘进度兜底；
            // 按 | 分段整段比对，短 id 不串段；多线路取中位不取最大防超集长
            let prefix = "\(module.id)|\(detail.id)|"
            let vals = dict.filter { kv in
                guard kv.key.hasPrefix(prefix) else { return false }
                let parts = kv.key.split(separator: "|", maxSplits: 4).map(String.init)
                return parts.count == 5 && (parts[3] == episode.id || parts[4] == episode.name)
            }.values.sorted()
            saved = vals.isEmpty ? 0 : Double(vals[vals.count / 2])
        }
        // 本会话实时位是真相（onTime 只报真实位置）：手动拖回后切内核/
        // 视图重建不许被落盘旧大值/force 秒数拽回旧位置
        if liveResumeAt > 5 { return liveResumeAt }
        // 只按本剧标记跳片头，不用全局默认秒数（用户定版）；续播位置更靠后时以续播为准。
        // force 秒数只套带入的线路/集，播放器内切集不串秒数
        let forced = (source.id == externalSource.id && episode.id == externalEpisode.id
                      && episode.name == externalEpisode.name)
            ? Double(max(forceResumeSeconds, 0)) : 0
        return max(saved, forced,
                   Double(defaults.integer(forKey: "skipIntro." + detail.title)))
    }

    var body: some View { AnyView(playerPageContent) }
    private var playerPageContent: AnyView { AnyView(
        GeometryReader { geo in
        // 顶对齐：旧版 ZStack 默认居中，内嵌小窗被撑到屏幕中段、上下留白
        ZStack(alignment: .top) {
            if inlineEmbedded { Color.black } else { Color.black.ignoresSafeArea() }
            VStack(spacing: 0) {
                // 单实例播放器：小窗与全屏是同一份视图原地扩满/缩回，只改 frame 与方向。
                // 旧版全屏走 fullScreenCover 新建第二份播放器，进出全屏必重连源站、
                // 进度先归0再缓冲续回（真机录屏 0:39→0:00→缓冲→0:39）。
                kernelPlayerContent(inline: !showFullscreen)
                    .id("kernelPlayerSingleInstance")
                    // 固定显式尺寸：aspectRatio fit 会随安全区/控件显隐的
                    // proposed size 变化重算，画面大小跳
                    .frame(width: geo.size.width,
                           height: (showFullscreen || isLandscape)
                               ? geo.size.height : geo.size.width * 9 / 16)
                    // 不 clipped：顶栏投屏/弹幕 offset 进黑顶带与返回平齐，裁了看不见点不到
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
                                Button(ep.name) { switchEpisode(to: ep) }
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
                // 常驻不增删（同上）：全屏/横屏/内嵌只压高度藏起，
                // 不许条件移除再插入，免得播放器宿主结构翻转重建内核。
                .frame(height: (inlineEmbedded || showFullscreen || isLandscape) ? 0 : nil)
                .opacity((inlineEmbedded || showFullscreen || isLandscape) ? 0 : 1)
                .clipped()
                .background(Theme.bg)
            }
            // 内嵌小窗高度锁 16:9，不再被 GeometryReader 撑满详情页上半截留白；
            // 加载/报错时只留加载页自带小返回，外层不再叠一个返回钮重复
            .frame(height: inlineEmbedded && !showFullscreen && !isLandscape
                       ? geo.size.width * 9 / 16 : nil)
        }
        .overlay(alignment: .topLeading) {
            // 独立播放页唯一小返回跟控件显隐；内嵌详情时详情那份负责，
            // 全屏时全屏 chrome 那份负责，此处不叠第二份
            if !inlineEmbedded && !showFullscreen {
                FloatingBackButton(onDark: true, followsControls: true,
                                   controlsSource: effectiveControlsSource) {
                    closePlayerPage()
                }
                .padding(.leading, 4).padding(.top, 39).zIndex(20)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .tabBar)
        // 黑顶带状态栏白字真修（0.3.117）：导航栏不隐藏+透明背景
        // visible+dark scheme，barStyle=.black 定白字；空 bar 触摸
        // 由 detailLightStatusBar 关掉，不拦截三钮（见 App.swift 定义）。
        // 全屏/非内嵌 bar 隐藏、状态栏随全屏隐藏。
        .toolbar((inlineEmbedded && !showFullscreen) ? .visible : .hidden, for: .navigationBar)
        .toolbarBackground(Color.clear, for: .navigationBar)
        .toolbarBackground((inlineEmbedded && !showFullscreen) ? .visible : .hidden, for: .navigationBar)
        .toolbarColorScheme((inlineEmbedded && !showFullscreen) ? .dark : nil, for: .navigationBar)
        .detailLightStatusBar(active: (inlineEmbedded && !showFullscreen))
        .statusBarHidden(showFullscreen) // 内嵌全显时间/信号/电量，只有全屏隐藏
        .task {
            if let poster = (detail.poster?.isEmpty == false ? detail.poster : sourceItem?.poster) {
                UserDefaults.standard.set(poster, forKey: "nowPlaying.artworkURL")
            }
            await resolve()
        }
        .onChange(of: externalEpisode) { _, newEp in
            guard newEp.id != episode.id || newEp.name != episode.name else { return }
            switchEpisode(to: newEp)
        }
        .onChange(of: externalSource) { _, newSource in
            guard newSource.id != source.id else { return }
            switchEpisode(to: externalEpisode, source: newSource)
        }
        .onAppear {
            // 卡顿记忆：本线路某内核卡过，下次直达替代内核跳过卡顿档；
            // kernelManuallySet 置位防 resolve 模块钉内核覆盖（手动菜单切回清除记忆）
            if !kernelManuallySet, kernel != "auto", let pref = StallMemory.preferredKernel(line: stallLine) {
                kernel = pref
                kernelManuallySet = true
            }
            // 默认小窗竖屏播；开「开始全屏」则首载自动扩满，只转一次，
            // 后续换集/退回小窗不再强转（照映匣开始全屏口径）
            if PlayerPrefs.startFullscreen && inlineEmbedded && !didStartFullscreen {
                didStartFullscreen = true
                showFullscreen = true
            }
            OrientationResolver.inlineMode = !showFullscreen
            if !showFullscreen { OrientationResolver.exitPlayer() }
        }
        .onChange(of: showFullscreen) { shown in
            // 切屏瞬间落盘实时进度：万一宿主重建，续播位是当前秒不是旧落盘值
            if !isLiveStream && aetherTime > 5 && aetherTimeKey == progressKey {
                var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
                dict[progressKey] = Int(aetherTime)
                UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
            }
            // 退全屏回小窗竖屏继续播（映匣形态），不退出页面、不重建播放器；
            // 全屏态才允许按全屏方向自动旋转，小窗绝不自动横屏
            onFullscreenChange?(shown)
            OrientationResolver.inlineMode = !shown
            OrientationResolver.setFullscreenCover(shown)
            if !shown { OrientationResolver.exitPlayer() }
        }
        .onChange(of: scenePhase) { _, phase in
            // 回前台黑屏/连不上 CDN(-11828)：自动现铸重连续原位，不停失败层
            if phase == .active, terminalError != nil || error != nil {
                if aetherTime > 5, aetherTimeKey == progressKey {
                    var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
                    dict[progressKey] = Int(aetherTime)
                    UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
                }
                terminalError = nil; error = nil
                triedSourceIds = []; triedVariantIdx = []
                fsFailedURL = nil; nativeFallbackURL = nil; aetherFailedURL = nil
                // 回前台不切内核：原核原进度续，只现铸地址
                Task { await resolve(forceFresh: true) }
            }
        }
        .onDisappear {
            audioCompanion.stop()
            // 离开详情时若还挂着全屏态，宿主外框与方向一起复位，防回来是全屏框/横屏
            if showFullscreen {
                onFullscreenChange?(false)
                OrientationResolver.setFullscreenCover(false)
                OrientationResolver.exitPlayer()
            }
        }
        }
    ) }

    // 切屏：内嵌进全屏；已全屏横竖互切留在全屏，返回箭头才回详情
    private func togglePlayerFullscreen() {
        if inlineEmbedded && !showFullscreen {
            showFullscreen = true
            onFullscreenChange?(true)
        } else if showFullscreen {
            OrientationResolver.togglePortraitFullscreen()
        } else {
            showFullscreen = true
        }
    }
    // 内核返回钮：全屏退回小窗，小窗退页面（详情内嵌则退详情），不叠外层返回钮
    private func closePlayerPage() {
        if showFullscreen {
            showFullscreen = false
        } else {
            OrientationResolver.exitPlayer()
            dismissPage()
        }
    }

    @ViewBuilder private func audioBanner(inline: Bool) -> some View {
            // 分离音轨三内核都提示（旧版只挂原生，默认 Aether/FS 无声无提示）
            if resolved?.audio != nil && terminalError == nil {
                VStack {
                    // 音轨三档：失败红、真就绪绿、加载/卡顿橙（旧版
                    // failure=nil 即绿，加载中/403 前/卡顿全假绿）
                    Text(audioCompanion.failure.map { "分离音轨失败：\($0)" }
                         ?? (audioCompanion.isReady
                             ? "分离音轨合流中" : "分离音轨加载中…"))
                        .font(.caption.bold()).foregroundStyle(.white)
                        .lineLimit(2).multilineTextAlignment(.center)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background((audioCompanion.failure != nil
                                     ? Color.red
                                     : (audioCompanion.isReady
                                        ? Color.green : Color.orange))
                                        .opacity(0.85),
                                    in: Capsule())
                    Spacer()
                }
                .padding(.top, inline ? 44 : 16)
                .allowsHitTesting(false)
            }
    }
    @ViewBuilder private var terminalOverlay: some View {
            if let terminalError {
                VStack(spacing: 14) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.largeTitle).foregroundStyle(.orange)
                    Text(terminalError).font(.footnote)
                        .foregroundStyle(.white.opacity(0.9))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    HStack(spacing: 12) {
                        Button("重试") {
                            self.terminalError = nil
                            triedSourceIds = []; triedVariantIdx = []
                            fsFailedURL = nil; nativeFallbackURL = nil
                            aetherFailedURL = nil
                            kernel = "auto"; kernelManuallySet = false
                            Task { await resolve() }
                        }
                        if detail.sources.count > 1 {
                            Button("换线") {
                                self.terminalError = nil
                                triedSourceIds = [source.id]
                                fsFailedURL = nil; nativeFallbackURL = nil
                                aetherFailedURL = nil
                                if let cur = currentURL {
                                    advanceAfterAllKernelsFailed(url: cur)
                                }
                            }
                        }
                        Button("取消") { closePlayerPage() }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18).padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: Capsule())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black) // 失败只一层：不透明盖住内核失败UI/诊断重叠
            }
    }

    // 内核播放区：小窗与全屏同一份实例，探测/弹幕都在区内，不黑屏全屏等
    // 全屏钮统一切换 showFullscreen：进全屏原地扩满+按方向旋转，退全屏缩回小窗
    private func kernelPlayerContent(inline: Bool) -> AnyView {
        AnyView(playerStack(inline: inline))
    }

    // 拆分防 type-check 超时：ZStack 本体、task 闭包体、id 表达式全部分开（Intel CI 实证 2846 行超时）
    @ViewBuilder
    private func playerStack(inline: Bool) -> some View {
        ZStack(alignment: .center) {
            Color.black.ignoresSafeArea(edges: inline ? [] : .all)
            kernelBranch(inline: inline)
            audioBanner(inline: inline)
            subtitleOverlay
            danmakuLayer(inline: inline)
            if showDanmakuPanel {
                DanmakuPanel(controller: danmaku) { showDanmakuPanel = false }
            }
            terminalOverlay
        }
        .animation(Theme.Motion.drawer, value: showDanmakuPanel)
        .statusBarHidden(!inline)
        .task(id: subtitleTaskID) { await loadSubtitleCues() }
        .task(id: danmakuTaskID) { prepareDanmaku() }
        .task(id: audioTaskID) { startAudioCompanion() }
        .onChange(of: aetherTime) { _, t in syncAudio(time: t, playing: danmakuPlaying) }
        .onChange(of: danmakuPlaying) { _, playing in syncAudio(time: aetherTime, playing: playing) }
        .task(id: probeTaskID) { await probeStream() }
    }

    @ViewBuilder
    private func danmakuLayer(inline: Bool) -> some View {
        if currentURL != nil && terminalError == nil {
            DanmakuOverlay(controller: danmaku, currentTime: aetherTime, isPlaying: danmakuPlaying)
                .ignoresSafeArea(edges: inline ? [] : .all)
        }
    }

    private var subtitleTaskID: String {
        (UserDefaults.standard.string(forKey: "subtitle.customURL") ?? "") + "|" + (resolved?.subtitles?.first?.url ?? "")
    }
    private var audioTaskID: String {
        (resolved?.audio?.url ?? "") + "|" + (currentURL?.absoluteString ?? "")
    }
    private var probeTaskID: String {
        (currentURL?.absoluteString ?? "") + (autoRouteEligible ? "|probe" : "")
    }

    private func syncAudio(time: Double, playing: Bool) {
        if resolved?.audio != nil { audioCompanion.sync(time: time, playing: playing) }
    }

    private func startAudioCompanion() {
        if let audio = resolved?.audio, currentURL != nil {
            audioCompanion.start(urlString: audio.url,
                                 headers: audio.headers ?? currentHeaders,
                                 at: aetherStartAt)
        } else {
            audioCompanion.stop()
        }
    }

    private func prepareDanmaku() {
        guard resolved != nil else { return }
        let epNum = DanmakuTitle.episodeNumber(in: episode.name)
            ?? ((source.episodes.firstIndex { $0.id == episode.id } ?? 0) + 1)
        danmaku.prepare(title: detail.title, episodeIndex: epNum - 1,
                        isLive: isLiveStream, providedURL: resolved?.danmaku,
                        identity: progressKey)
    }

    private func loadSubtitleCues() async {
        let custom = PlayerPrefs.subtitleSourceManual ? (UserDefaults.standard.string(forKey: "subtitle.customURL") ?? "") : ""
        let subURLString = custom.isEmpty ? (sortedModuleSubtitles.first?.url ?? "") : custom
        guard let subURL = URL(string: subURLString), subURL.host != nil
        else { subtitleCues = []; return }
        guard subtitleCueKey != subURLString else { return }
        subtitleCueKey = subURLString
        var req = URLRequest(url: subURL)
        req.timeoutInterval = 10
        (sortedModuleSubtitles.first?.headers ?? [:]).forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              data.count <= 4 * 1024 * 1024,
              let text = String(data: data, encoding: .utf8)
                  ?? String(data: data, encoding: .isoLatin1) else { return }
        guard subtitleCueKey == subURLString else { return }
        subtitleCues = DirectPlayerPage.parseSubtitleCues(text)
    }

    private func probeStream() async {
        guard !isLiveStream, resolved?.audio == nil, autoRouteEligible, let url = currentURL else { return }
        let r = await StreamProbe.probe(url: url, headers: currentHeaders, isLive: isLiveStream)
        guard currentURL == url, probeDoneURL != url.absoluteString else { return }
        if let size = r.videoSize {
            OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLiveStream)
        }
        if r.weirdStream && aetherTime < 2 { autoFSURL = url.absoluteString }
        probeDoneURL = url.absoluteString
    }

    // 内核分支单独成函数：整段塞 ZStack 时编译器 type-check 超时（CI 实证）
    @ViewBuilder
    private func kernelBranch(inline: Bool) -> some View {
                if let url = currentURL {
                    if probePending {
                        PlayerLoadingView(stage: "探测流形态…", timeout: 8,
                                          onCancel: { closePlayerPage() },
                                          hideClose: inline,
                                          extraActionLabel: "跳过探测直接播",
                                          onExtraAction: { probeDoneURL = url.absoluteString })
                    } else if useFS {
                        makeFSPlayerTrialView(
                            url: url, headers: currentHeaders,
                            onClose: { closePlayerPage() },
                            onFullscreen: { togglePlayerFullscreen() },
                            title: "\(detail.title) · \(episode.name)",
                            episodeNames: source.episodes.map { $0.name },
                            currentEpisode: source.episodes.firstIndex { $0.id == episode.id } ?? 0,
                            onSelectEpisode: { idx in
                                guard source.episodes.indices.contains(idx) else { return }
                                switchEpisode(to: source.episodes[idx])
                            },
                            variantLabels: (resolved?.variants ?? []).map { $0.label },
                            currentVariant: currentVariant,
                            onSelectVariant: { idx in selectVariant(idx) },
                            onNext: nextEpisodeAction, onPrev: prevEpisodeAction,
                            isLive: isLiveStream, currentKernel: kernel == "auto" ? "auto" : "fsplayer",
                            danmakuOn: danmaku.isOn, danmakuCount: danmaku.items.count,
                            onToggleDanmaku: { danmaku.isOn = $0 },
                            onOpenDanmakuPanel: { showDanmakuPanel = true },
                            externalSubtitles: sortedModuleSubtitles.compactMap { sub in
                                URL(string: sub.url).map { FSExternalSubtitle(url: $0, label: sub.label, headers: sub.headers) }
                            },
                            onKernel: { k in
                                kernelManuallySet = true
                                StallMemory.clear(line: stallLine, ifBadKernel: k)
                                if k == "fsplayer" { fsFailedURL = nil }
                                kernel = k
                            },
                            onTime: { [key = progressKey, live = isLiveStream] t in
                                aetherTimeKey = key
                                recordHistoryIfPlaying(t)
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
                                fsFailedURL = url.absoluteString
                                StallMemory.record(line: stallLine, badKernel: "fsplayer")
                                if resolved?.decryptKey?.isEmpty == false {
                                    // 加密流只有 FS 能解，降 AV/Aether 必黑屏：直接换档/换线重解析
                                    advanceAfterAllKernelsFailed(url: url)
                                } else if aetherFailedURL == url.absoluteString
                                    && nativeFallbackURL == url.absoluteString {
                                    advanceAfterAllKernelsFailed(url: url)
                                } else {
                                    kernelManuallySet = true
                                    kernel = "avplayer"
                                }
                            }, inline: inline,
                            closeExitsFullscreenOnly: inlineEmbedded && showFullscreen,
                            isFavorite: isFavorite, onToggleFavorite: { toggleFavorite() },
                            decryptKey: resolved?.decryptKey,
                            controlsSource: effectiveControlsSource)
                            .ignoresSafeArea(edges: inline ? [] : .all)
                            .id("fsplayer" + url.absoluteString + episode.id)
                            .onAppear { NativePiPSession.shared.takeover(except: nil) }
                            .playerOrientation(isLive: isLiveStream)
                    } else if kernel == "aether" || kernel == "auto" {
                        makeAetherTrialView(url: url, headers: currentHeaders,
                                            onClose: { closePlayerPage() },
                                            onFullscreen: { togglePlayerFullscreen() },
                                            title: "\(detail.title) · \(episode.name)",
                                            episodeNames: source.episodes.map { $0.name },
                                            currentEpisode: source.episodes.firstIndex { $0.id == episode.id } ?? 0,
                                            onSelectEpisode: { idx in
                                                guard source.episodes.indices.contains(idx) else { return }
                                                switchEpisode(to: source.episodes[idx])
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
                                            externalSubtitles: sortedModuleSubtitles.compactMap { sub in
                                                URL(string: sub.url).map { AetherExternalSubtitle(url: $0, label: sub.label, headers: sub.headers) }
                                            },
                                            onKernel: { k in
                                                kernelManuallySet = true
                                                // 手动切离 Aether 记坏内核下次跳过；切回清记忆可选回
                                                if k == "fsplayer" {
                                                    StallMemory.record(line: stallLine, badKernel: "aether")
                                                    if k == "fsplayer" { fsFailedURL = nil }
                                                } else {
                                                    StallMemory.clear(line: stallLine, ifBadKernel: k)
                                                }
                                                kernel = k
                                            },
                                            onAutoFailure: {
                                                aetherFailedURL = url.absoluteString
                                                StallMemory.record(line: stallLine, badKernel: "aether")
                                                if fsFailedURL == url.absoluteString
                                                    && nativeFallbackURL == url.absoluteString {
                                                    advanceAfterAllKernelsFailed(url: url)
                                                } else {
                                                    kernelManuallySet = true
                                                    kernel = fsFailedURL == url.absoluteString ? "avplayer" : "fsplayer"
                                                }
                                            },
                                            onTime: { [key = progressKey, live = isLiveStream] t in
                                                aetherTimeKey = key
                                                recordHistoryIfPlaying(t)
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
                                            failedKernels: failedKernelList, inline: inline,
                                            closeExitsFullscreenOnly: inlineEmbedded && showFullscreen,
                                            isFavorite: isFavorite, onToggleFavorite: { toggleFavorite() },
                                            controlsSource: effectiveControlsSource)
                            .ignoresSafeArea(edges: inline ? [] : .all)
                            .id("aether" + url.absoluteString + kernel + episode.id)
                            // Aether 页接管：停旧 Native 小窗，防跨内核双播
                            .onAppear { NativePiPSession.shared.takeover(except: nil) }
                            .playerOrientation(isLive: isLiveStream)
                    } else {
                    MerlinPlayerView(url: url, headers: currentHeaders,
                                      title: "\(detail.title) · \(episode.name)",
                                      danmakuInfoText: danmakuInfoText,
                                      danmakuOn: danmaku.isOn,
                                      onToggleDanmaku: { danmaku.isOn = $0 },
                                      onOpenDanmakuPanel: { showDanmakuPanel = true },
                                      onTime: { [key = progressKey] t in aetherTime = t; aetherTimeKey = key; recordHistoryIfPlaying(t) },
                                        onPlayingChange: { danmakuPlaying = $0 },
                                      kernel: Binding(get: { kernel }, set: {
                                          kernelManuallySet = true
                                          StallMemory.clear(line: stallLine, ifBadKernel: $0)
                                          kernel = $0
                                      }),
                                      progressKey: progressKey,
                                      onPlaybackFailure: {
                                          guard nativeFallbackURL != url.absoluteString else {
                                              // 原生再败且 FS/Aether 都试过：换档/换线，不停失败页
                                              if fsFailedURL == url.absoluteString
                                                  && aetherFailedURL == url.absoluteString {
                                                  advanceAfterAllKernelsFailed(url: url)
                                              }
                                              return
                                          }
                                          nativeFallbackURL = url.absoluteString
                                          StallMemory.record(line: stallLine, badKernel: "avplayer")
                                          if fsFailedURL == url.absoluteString
                                              && aetherFailedURL == url.absoluteString {
                                              advanceAfterAllKernelsFailed(url: url)
                                          } else {
                                              kernelManuallySet = true
                                              kernel = "aether"
                                          }
                                      },
                                      episodeNames: source.episodes.map { $0.name },
                                      currentEpisode: source.episodes.firstIndex { $0.id == episode.id } ?? 0,
                                      onSelectEpisode: { idx in
                                          guard source.episodes.indices.contains(idx) else { return }
                                          switchEpisode(to: source.episodes[idx])
                                      },
                                      variantLabels: (resolved?.variants ?? []).map { $0.label },
                                      currentVariant: currentVariant,
                                      onSelectVariant: { idx in selectVariant(idx) },
                                      onNext: nextEpisodeAction, onPrev: prevEpisodeAction, isLive: isLiveStream,
                                      notice: nil, // 分离音轨提示已上提三内核 overlay
                                      // 错误页手动出口与自动降档同路：分离音轨切重封装合流
                                      // （切 Aether 会被强制路由顶回重封装，是假出口），其余切 Aether；
                                      // 手动点击不走 nativeFallbackURL 一次守卫，自动降过也能再选
                                      fallbackLabel: "切 Aether 播放",
                                      failedKernels: failedKernelList,
                                      onErrorFallback: {
                                          kernelManuallySet = true
                                          StallMemory.clear(line: stallLine, ifBadKernel: "aether")
                                          kernel = "aether"
                                      },
                                      resumeAt: aetherStartAt,
                                      onFullscreenTap: { togglePlayerFullscreen() }, inline: inline,
                                      closeExitsFullscreenOnly: inlineEmbedded && showFullscreen,
                                      onCloseTap: { closePlayerPage() },
                                      controlsSource: effectiveControlsSource,
                                      isFavorite: isFavorite, onToggleFavorite: { toggleFavorite() })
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
                                      onRetry: { Task { await resolve() } },
                                      hideClose: !showFullscreen)  // 小窗/独立页已有小返回，只全屏加载自带
                }
    }

    // 外挂字幕来源开关+首选语言排序：关模块来源则不下传，排序后首条即默认
    private var sortedModuleSubtitles: [(url: String, label: String?, headers: [String: String]?)] {
        guard PlayerPrefs.subtitleSourceModule else { return [] }
        return (resolved?.subtitles ?? [])
            .map { (url: $0.url, label: $0.label, headers: $0.headers) }
            .sorted { PlayerPrefs.subtitleRank(label: $0.label)
                    < PlayerPrefs.subtitleRank(label: $1.label) }
    }

    @ViewBuilder private var subtitleOverlay: some View {
                // 外挂字幕 overlay：原生/重封装无外挂接口，宿主按时钟渲染，切内核不丢
                if kernel == "avplayer",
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
                    // 满高贴底：无 frame 时 VStack 收缩到内容高，Spacer 塌陷字幕居中
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .allowsHitTesting(false)
                }
    }

    /// 手动切集/切线统一入口：tried 账清零（旧集试过的线路/档位
    /// 不许带到新集，否则新集还没试就被判全败），再 resolve
    private func switchEpisode(to ep: DetailResult.Episode,
                               source newSource: DetailResult.Source? = nil) {
        if let newSource { source = newSource }
        episode = ep
        // 历史等新集真播出时间再同步（recordHistoryIfPlaying），
        // 切集失败不冲掉继续观看的原集
        triedSourceIds = []
        triedVariantIdx = []
        terminalError = nil
        fsFailedURL = nil; aetherFailedURL = nil; nativeFallbackURL = nil
        onEpisodeChange?(source, episode)
        Task { await resolve() }
    }

    /// 换线对位：集名 exact > 集号 > index 钳制，不只用 index
    private func alignedEpisode(in newSource: DetailResult.Source)
        -> DetailResult.Episode? {
        if let hit = newSource.episodes.first(where: { $0.name == episode.name }) {
            return hit
        }
        if let n = DanmakuTitle.episodeNumber(in: episode.name),
           let hit = newSource.episodes.first(where: {
               DanmakuTitle.episodeNumber(in: $0.name) == n
           }) {
            return hit
        }
        let idx = source.episodes.firstIndex { $0.id == episode.id } ?? 0
        return newSource.episodes.indices.contains(idx)
            ? newSource.episodes[idx]
            : newSource.episodes.last
    }

    private var prevEpisodeAction: (() -> Void)? {
        guard let idx = source.episodes.firstIndex(where: { $0.id == episode.id }),
              idx > 0 else { return nil }
        return { switchEpisode(to: source.episodes[idx - 1]) }
    }

    private var nextEpisodeAction: (() -> Void)? {
        // 手动下一集恒可用；自动连播开关只管播完自动跳（各内核触发处查）
        guard let idx = source.episodes.firstIndex(where: { $0.id == episode.id }),
              idx + 1 < source.episodes.count else { return nil }
        return { switchEpisode(to: source.episodes[idx + 1]) }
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
        PlayerPrefs.rememberQualityLabel(v[idx].label)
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
    // 三内核全败不许停失败页（花千色 -1004：FS/原生都连不上）：先自动
    // 换未试清晰度档，再换未试线路同集续播，全试完才显形终局错误
    // （带主机名）给重试/换线出口。
    private func advanceAfterAllKernelsFailed(url: URL) {
        // 预加载签名链过期死链：先清缓存重 resolve 一次，不直接换线
        if lastResolveUsedPreload {
            lastResolveUsedPreload = false
            preloadCache.removeValue(forKey: preloadKey(sourceId: source.id, episodeId: episode.id))
            Task { await resolve(forceFresh: true) }
            return
        }
        if let variants = resolved?.variants, variants.count > 1 {
            triedVariantIdx.insert(currentVariant)
            if let next = variants.indices.first(where: { !triedVariantIdx.contains($0) }) {
                fsFailedURL = nil; nativeFallbackURL = nil; aetherFailedURL = nil
                kernel = "auto"; kernelManuallySet = false
                NotificationCenter.default.post(
                    name: Notification.Name("MerlinToast"),
                    object: "当前档连不上，自动换档：\(variants[next].label)")
                selectVariant(next)
                return
            }
        }
        advanceToNextSource(reason: "三内核都连不上\(url.host.map { "（\($0)）" } ?? "")")
    }

    /// 换下一条未试线路（集名对位）；全试完显终局错误并清 tried 账，
    /// 重试/手动换线从干净账开始。resolve 失败与三内核全败共用。
    private func advanceToNextSource(reason: String) {
        triedSourceIds.insert(source.id)
        if let next = detail.sources.first(where: {
            !triedSourceIds.contains($0.id) && !$0.episodes.isEmpty
        }), let ep = alignedEpisode(in: next) {
            source = next
            episode = ep
            fsFailedURL = nil; nativeFallbackURL = nil; aetherFailedURL = nil
            triedVariantIdx = []
            kernel = "auto"; kernelManuallySet = false
            NotificationCenter.default.post(
                name: Notification.Name("MerlinToast"),
                object: "当前线路\(reason)，自动换线：\(next.name)")
            Task { await resolve() }
            return
        }
        terminalError = "播放失败：\(reason)，"
            + "已试 \(triedSourceIds.count) 条线路。可重试或手动换线。"
        triedSourceIds = []
        triedVariantIdx = []
    }

    private var isNetdiskModule: Bool {
        let hay = (module.id + " " + module.name).lowercased()
        let marks = ["网盘", "115", "夸克", "quark", "百度", "baidu", "阿里", "aliyun",
                     "蜗牛", "woniu", "pikpak", "天翼", "迅雷", "uc网盘", "pan115"]
        if marks.contains(where: { hay.contains($0) }) { return true }
        // 代码引用网盘 Cookie 键即网盘源：预 resolve 会转存落盘费配额
        let code = module.code
        return ["pan115", "quark_cookie", "baidu_cookie", "woniu_cookie",
                "ali_cookie", "uc_cookie"].contains { code.contains($0) }
    }
    private func preloadKey(sourceId: String, episodeId: String) -> String {
        "\(module.id)|\(detail.id)|\(sourceId)|\(episodeId)"
    }
    private func resolve(forceFresh: Bool = false) async {
        resolveGen += 1; let gen = resolveGen
        // 预加载命中不先清屏闪「解析地址」，旧集画面留到新流就绪
        let peekKey = preloadKey(sourceId: source.id, episodeId: episode.id)
        let preloadHit = !forceFresh && preloadCache[peekKey].map {
            Date().timeIntervalSince($0.at) < 600 } == true
        loading = true; error = nil
        if !preloadHit { currentURL = nil; resolved = nil }
        aetherTime = 0
        do {
            let cacheKey = preloadKey(sourceId: source.id, episodeId: episode.id)
            let r: ResolveResult
            var usedPreload = false
            lastResolveUsedPreload = false
            if !forceFresh, let hit = preloadCache[cacheKey],
               Date().timeIntervalSince(hit.at) < 600 {
                r = hit.result
                usedPreload = true
                lastResolveUsedPreload = true
                preloadCache.removeValue(forKey: cacheKey)
            } else {
                var params: [String: Any] = [
                    "itemId": detail.id, "sourceId": source.id, "episodeId": episode.id,
                    "mediaTitle": detail.title, "episodeName": episode.name, "extra": [:]]
                params["ref"] = episode.ref?.foundation ?? [:]
                r = try await ModuleHost(module: module).call("resolve", params: params)
            }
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
                else if k == "aether" || k == "auto" || k == "fsplayer" { kernel = k }
                else if k == "remux" { kernel = "auto" }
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
                // 默认画质：上次选档标签/第一条/最高档（设置「默认画质」）
                currentVariant = PlayerPrefs.qualityIndex(
                    labels: variants.map { $0.label },
                    scores: variants.map { totalScore($0.label) })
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
                } else if usedPreload {
                    await resolve(forceFresh: true); return
                } else {
                    error = "网页嗅探未找到播放地址"
                    advanceToNextSource(reason: "网页嗅探未找到播放地址")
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
            } else if usedPreload {
                await resolve(forceFresh: true); return
            } else {
                error = "播放地址无效"
                advanceToNextSource(reason: "播放地址无效")
            }
        } catch {
            if gen == resolveGen {
                self.error = error.localizedDescription
                // 换线后 resolve 仍失败继续推进下一线，不停在失败线
                advanceToNextSource(reason: "解析失败")
            }
        }
        if gen == resolveGen {
            loading = false
            if currentURL != nil { preloadNextEpisode() }
        }
    }

    /// 后台预解析下一集（同线路）：只 resolve 拿地址不下载媒体，
    /// 不抢当前播放带宽；失败静默，切集时正常 resolve。
    private func preloadNextEpisode() {
        guard let idx = source.episodes.firstIndex(where: { $0.id == episode.id }),
              idx + 1 < source.episodes.count else { return }
        let next = source.episodes[idx + 1]
        guard !isNetdiskModule else { return }
        let key = preloadKey(sourceId: source.id, episodeId: next.id)
        if let hit = preloadCache[key],
           Date().timeIntervalSince(hit.at) < 600 { return }
        let module = self.module, detail = self.detail, source = self.source
        Task.detached(priority: .background) {
            var params: [String: Any] = [
                "itemId": detail.id, "sourceId": source.id, "episodeId": next.id,
                "mediaTitle": detail.title, "episodeName": next.name, "extra": [:]]
            params["ref"] = next.ref?.foundation ?? [:]
            if let r: ResolveResult = try? await ModuleHost(module: module)
                .call("resolve", params: params) {
                await MainActor.run {
                    preloadCache[key] = (r, Date())
                }
            }
        }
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
