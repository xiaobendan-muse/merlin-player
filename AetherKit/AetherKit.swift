@_implementationOnly import AetherEngine
import AVFoundation
import AVKit
import MediaPlayer
import Network
import SwiftUI
import UIKit

// BUG-21 网络切换监听（AetherKit 独立 target，不能引主模块监听器，同口径实现）：
// 断网置 networkDown 抑制回退看门狗，恢复 tick+1 触发视图退避重连/重建。
// 不标 @MainActor：@StateObject 初始化在非隔离上下文，Swift 6 会报
// main actor-isolated initializer 错误（主模块同类 run #277 实锤）。
// @Published 只在 pathUpdateHandler 的 @MainActor hop 里改，start/stop
// 只在视图 onAppear/onDisappear（主线程）调用。
final class AetherNetworkMonitor: ObservableObject, @unchecked Sendable {
    @Published private(set) var isDown = false
    @Published private(set) var restoredTick = 0
    private var monitor: NWPathMonitor?
    func start() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        monitor = m
        m.pathUpdateHandler = { [weak self] path in
            let down = path.status != .satisfied
            Task { @MainActor in
                guard let self, down != self.isDown else { return }
                self.isDown = down
                if !down { self.restoredTick += 1 }
            }
        }
        m.start(queue: DispatchQueue(label: "merlin.aether.pathmonitor"))
    }
    func stop() { monitor?.cancel(); monitor = nil }
}

// PiP 会话持有者：退到首页后视图销毁，controller/engine 必须有人留住小窗才活。
// 只在 PiP 活跃/待启动时持有，didStop/显式关闭时清空并停引擎。
@MainActor
final class AetherPiPSession: NSObject, @preconcurrency AVPictureInPictureControllerDelegate {
    static let shared = AetherPiPSession()
    var controller: AVPictureInPictureController?
    var engine: AetherEngine?
    var sourceID: ObjectIdentifier?
    var pendingStart: DispatchWorkItem?
    var viewAlive = false
    var generation = 0
    // delegate 回调在主线程（AVKit 约定）；nonisolated + assumeIsolated 是 Swift 6 下
    // @MainActor 类满足非隔离协议要求且不跨隔离访问状态的写法。
    // delegate 只认当前 owner 的 controller：旧小窗被新页接管停掉后 didStop/failed
    // 迟到回调若不核身份，会误停新页 engine 或误清新会话。
    // 身份核对只带 ObjectIdentifier（Sendable）进 assumeIsolated 闭包，不捕获
    // 非 Sendable 的 controller 本体——Swift 6 判 sending 'c' risks data races。
    // 回调期间 c 被参数持有、session 的 controller 若已换新也强持有，地址不会复用误判。
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        let cid = ObjectIdentifier(c)
        MainActor.assumeIsolated {
            if let controller, ObjectIdentifier(controller) == cid { engine?.pictureInPictureActive = true }
        }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        let cid = ObjectIdentifier(c)
        MainActor.assumeIsolated {
            // 绑定名不用 controller：同名 let 会遮蔽属性，令下方 controller = nil 赋给 let 常量编译不过
            guard let current = controller, ObjectIdentifier(current) == cid else { return }
            engine?.pictureInPictureActive = false
            if !viewAlive {
                engine?.stop(); controller = nil; engine = nil; sourceID = nil
                PlayerPrefs.releaseOrphanStartMute(source: "aether") { saved in
                    if AVAudioSession.sharedInstance().outputVolume <= 0.01 {
                        AetherSystemVolume.set((saved ?? 0) > 0.01 ? saved! : 0.5)
                    }
                }
            }
        }
    }
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        let cid = ObjectIdentifier(c)
        MainActor.assumeIsolated {
            // 绑定名不用 controller：同名 let 会遮蔽属性，令下方 controller = nil 赋给 let 常量编译不过
            guard let current = controller, ObjectIdentifier(current) == cid else { return }
            engine?.pictureInPictureActive = false
            // 退页后自动小窗启动失败：没人看的 engine 不能留后台播，必须停并清 owner；
            // 页内手动启动失败 viewAlive=true，只清标志，页内播放照常。
            if !viewAlive {
                pendingStart?.cancel(); pendingStart = nil
                engine?.stop(); controller = nil; engine = nil; sourceID = nil
                PlayerPrefs.releaseOrphanStartMute(source: "aether") { saved in
                    if AVAudioSession.sharedInstance().outputVolume <= 0.01 {
                        AetherSystemVolume.set((saved ?? 0) > 0.01 ? saved! : 0.5)
                    }
                }
            }
        }
    }
    func teardown() {
        if !viewAlive {
            PlayerPrefs.releaseOrphanStartMute(source: "aether") { saved in
                if AVAudioSession.sharedInstance().outputVolume <= 0.01 {
                    AetherSystemVolume.set((saved ?? 0) > 0.01 ? saved! : 0.5)
                }
            }
        }
        pendingStart?.cancel(); pendingStart = nil
        controller?.stopPictureInPicture()
        engine?.pictureInPictureActive = false
        engine?.stop()
        controller = nil; engine = nil; sourceID = nil
    }
    // 新播放页接管：旧小窗（owner 不是本页 engine）先停再清，防旧小窗与新页双播。
    // 本页 engine 同一对象重现（页内重现/切集同 engine）不误杀自己的小窗。
    func takeover(currentEngine: AetherEngine?) {
        pendingStart?.cancel(); pendingStart = nil
        if let old = engine, old !== currentEngine {
            teardown()
        } else if engine == nil, controller != nil {
            teardown()
        }
    }
}

// Token 镜像：AetherKit 独立 target 不能引主模块 Theme，镜像同名同值，
// 改值两处同改（grep 门禁核对 Color(red: 只许出现在 token 定义处）。
enum AetherTheme {
    static let accent = Color(red: 0.45, green: 0.35, blue: 0.95)
    static let accentSoft = Color(red: 0.45, green: 0.35, blue: 0.95).opacity(0.12)
    static let live = Color(red: 1, green: 0.23, blue: 0.19)
    enum Radius { static let s: CGFloat = 8; static let m: CGFloat = 12; static let l: CGFloat = 16; static let xl: CGFloat = 20 }
    enum Space { static let xs: CGFloat = 4; static let s: CGFloat = 8; static let m: CGFloat = 12; static let l: CGFloat = 16; static let xl: CGFloat = 24 }
    enum Motion {
        static let fast = Animation.easeOut(duration: 0.16)
        static let base = Animation.spring(response: 0.34, dampingFraction: 0.86)
        static let drawer = Animation.easeOut(duration: 0.28)
    }
    // 直播模糊加载占位渐变（功能性占位，非选中态渐变）
    static let liveBackdrop = LinearGradient(
        colors: [.black, Color(red: 0.16, green: 0.14, blue: 0.28), .black],
        startPoint: .topLeading, endPoint: .bottomTrailing)
}

// 按压反馈：缩放 0.96 + 轻触觉，与主模块 PressableButtonStyle 同参数
struct AetherPressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(AetherTheme.Motion.base, value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { pressed in
                if pressed { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            }
    }
}

public struct AetherExternalSubtitle: Equatable {
    public var url: URL
    public var label: String?
    public var headers: [String: String]?
    public init(url: URL, label: String? = nil, headers: [String: String]? = nil) {
        self.url = url; self.label = label; self.headers = headers
    }
}

struct AetherTrialView: View {
    let url: URL
    let headers: [String: String]
    var onClose: () -> Void = {}
    var onFullscreen: () -> Void = {}
    // 内嵌小窗：不扩安全区，顶栏留在窗内（扩了会被 16:9 裁掉）
    var inline = false
    var closeExitsFullscreenOnly = false  // 内嵌全屏X只退全屏不停引擎
    var title: String = ""
    var episodeNames: [String] = []
    var currentEpisode: Int = 0
    var onSelectEpisode: ((Int) -> Void)? = nil
    var variantLabels: [String] = []
    var currentVariant: Int = 0
    var onSelectVariant: ((Int) -> Void)? = nil
    var onNext: (() -> Void)? = nil
    var onPrev: (() -> Void)? = nil
    var onKernel: ((String) -> Void)? = nil
    // 自动失败出口（黑屏/超时/stalled/error）：宿主接 FS 自动切换；nil 时旧路降重封装
    var onAutoFailure: (() -> Void)? = nil
    var onTime: ((Double) -> Void)? = nil
    var onPlayingChange: ((Bool) -> Void)? = nil
    // native 路径 presentationSize 探针：AetherEngine 无公开尺寸 API，宿主据此自动旋转
    var onVideoSize: ((CGSize) -> Void)? = nil
    var startAt: Double = 0
    // 片头/片尾按剧标记：标记入口在控制层，落盘由宿主（App）按剧名存 UserDefaults
    var onMarkIntro: ((Double) -> Void)? = nil
    var onMarkOutro: ((Double) -> Void)? = nil  // 参数为距结尾秒数
    var onResetSkip: (() -> Void)? = nil
    var skipOutro: Double = 0  // >0 时播到距结尾该秒数自动下一集（无下一集 seek 到尾）
    var isLive: Bool = false
    // 当前内核（宿主传入）：菜单勾选与 pill 标签以真实值为准，不硬编码勾 Aether
    var currentKernel: String = "aether"
    var failedKernels: [String] = []
    // tried/failed 切集重置：宿主名单按集维护若未清，上一集失败名单会把
    // 本集内核行误标已试失败。视图复用靠 onChange、视图重建靠静态身份
    // 对比，切集时把当时名单记为忽略集，本集新失败（名单新增）照常生效。
    @State private var ignoredFailedKernels: [String] = []
    private static var lastEpisodeIdentity: String?
    private var episodeIdentity: String {
        "\(title)|\(currentEpisode)|\(url.absoluteString)"
    }
    private var effectiveFailedKernels: [String] {
        failedKernels.filter { !ignoredFailedKernels.contains($0) }
    }
    // 弹幕由宿主 overlay 呈现，状态下传供顶栏「弹」入口与面板开关（同 Native 位）
    var danmakuOn: Bool = true
    var danmakuCount: Int = 0
    var onToggleDanmaku: ((Bool) -> Void)? = nil
    // 弹幕面板收宿主一份（与 Native 同规格）：顶栏「弹」只回调，状态/匹配在宿主 controller
    var onOpenDanmakuPanel: (() -> Void)? = nil
    var externalSubtitles: [AetherExternalSubtitle] = []
    var isFavorite: Bool? = nil
    var onToggleFavorite: (() -> Void)? = nil
    // 详情悬浮返回跟控件显隐来源（详情持有下传）：显隐变化广播，nil 不广播
    var controlsSource: UUID? = nil
    @State private var didStart = false
    @State private var didEnd = false
    @State private var didSkipOutro = false
    @State private var hideTask: Task<Void, Never>? = nil
    @State private var rate: Float = 1
    // 画面模式照映匣双维度：填充三档＋比例三档。native 路走 videoGravity，
    // 软件渲染路无 gravity API，画面盒定形＋缩放变换真生效（见 pictureScale）。
    @State private var fillMode = 0
    @State private var aspectMode = 0
    @State private var videoRotation = 0  // 旋转画面角度，与原生/FS 同口径
    @State private var engine: AetherEngine?
    @State private var failed = false
    @State private var failMsg = ""
    @State private var playing = true
    @State private var showControls = true
    @State private var panel: String? = nil
    // 设置面板：竖屏底部弹屏（sheet 盖详情下半屏，照映匣）、横屏右侧栏
    @State private var showSettingsSheet = false
    @State private var settingsPage: String? = nil
    @State private var timerTick = 0
    @State private var infoOverlayOn = false  // 当前屏会话态，离开即灭
    @State private var probeInfo: InfoStreamProbeInfo?
    @State private var scrubTime: Double? = nil
    @AppStorage("seekSeconds") private var seekSeconds = 10
    // 手势设置（播放设置「手势」区，四内核同键）
    @AppStorage("settings.longPressRate") private var longPressRate = 2.0
    @AppStorage("settings.brightnessVolumeGesture") private var brightnessVolumeGesture = true
    @State private var rateBeforeLongPress: Float? = nil
    @State private var gestureLocked = false
    @State private var dragStartBrightness: CGFloat = 0.5
    @State private var dragStartVolume: Float = 0.5
    @State private var verticalDragActive = false
    @State private var seekHintText: String? = nil
    // 提示代次+手势守卫：同文案连发也重启消失计时（旧 .task(id:文案)
    // 同文案不重启、手指未松 0.8s 消失闪烁）；裸 0.6s 定时器已删，
    // 松手 bump 代次统一走 .task 兜底，不误清新提示。
    @State private var seekHintGen = 0
    @State private var seekHintHeld = false
    @State private var hintOnRight = false  // 手势指示对侧边，不被手指挡
    @State private var entryBrightness: CGFloat? = nil  // 进播放前亮度，退出恢复
    @State private var pos: Double = 0
    @State private var dur: Double = 0
    @State private var scrubbing = false
    @State private var lastSeekEnd = Date.distantPast
    // seek 代次+在飞标志：统一入口防并发 seek 互相覆盖，旧 seek 完成不许
    // 刷新宽限/误播；续播重试在飞时不重复发。
    @State private var seekGeneration = 0
    @State private var seekInFlight = false
    @State private var resumeSeekAnchored = false
    @State private var resumeBlindSeekDone = false
    @State private var loadStart = Date()
    @State private var loadElapsed = 0
    @State private var sawPlaying = false
    @State private var fellBack = false
    @State private var stalledSince: Date? = nil
    @State private var lastWatchPos: Double = 0
    @State private var lastPosAdvance = Date()
    @State private var reportedVideoSize = false
    @State private var videoSize: CGSize = .zero
    @State private var lastSentSecond = -1
    @State private var pollTick = 0
    @State private var closedExplicitly = false
    @State private var pipReady = false
    @State private var myGeneration = 0
    // URL 代次：切集/切档复用同一视图时，旧 load 回包与旧引擎状态不得污染新 URL。
    @State private var loadGeneration = 0
    @State private var loadAttempt = 0
    @State private var loadingURL: URL? = nil
    @State private var readyURL: URL? = nil
    // BUG-21 外界干扰续播：意图与系统暂停分离，快照位置，恢复退避补播/重建
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var networkMonitor = AetherNetworkMonitor()
    @State private var wantsPlayback = true
    @State private var interrupted = false
    @State private var pausedByRouteChange = false
    @State private var resumeSnapshot: (position: Double, wasPlaying: Bool)? = nil
    @State private var resumeStartAt: Double = 0
    @State private var resumeURL: URL? = nil
    @State private var resumeTask: Task<Void, Never>? = nil
    @State private var wasPiPActive = false
    // FEAT-06 字幕 cue 时钟：cue 是源 PTS，须对 engine.sourceTime 绘制（guide 明示），
    // poll 500ms 更新，与进度条同粒度。
    @State private var cueTime: Double = 0
    // FEAT-06/07 选中态本地镜像：engine 是 @State 非 ObservedObject，其 @Published
    // 变化不触发本视图重绘，播放中靠 pos 变化顺带刷新、暂停时勾选不刷新。
    // 点选先写镜像立即重绘，再调 engine；镜像未设时以 engine 真值为准。
    // 切集/切档 resetForLoad 清镜像，防旧集选中串到新集。
    @State private var subtitleMirror: Int? = nil
    @State private var subtitleMirrorSet = false
    // 开始静音：引擎无公开静音 API，走系统音量存/恢复。切内核继承上一
    // 内核静音态不重新静音；恢复时用户已改音量不覆盖（见 PlayerPrefs 交接）。
    @State private var isMuted = false
    @State private var savedVolume: Float? = nil
    @State private var didApplyStartMute = false
    @State private var muteOwner = UUID().uuidString
    @MainActor private func syncMuteSession() {
        PlayerPrefs.updateStartMute(owner: muteOwner, muted: isMuted,
                                    savedVolume: savedVolume, source: "aether")
    }
    @MainActor private func toggleMute() {
        if isMuted {
            isMuted = false
            // 用户已用硬件键/手势把音量拉起来：不拿旧存值覆盖新音量
            if AVAudioSession.sharedInstance().outputVolume <= 0.01 {
                AetherSystemVolume.set((savedVolume ?? 0) > 0.01 ? savedVolume! : 0.5)
            }
            savedVolume = nil
        } else {
            savedVolume = AVAudioSession.sharedInstance().outputVolume
            isMuted = true
            AetherSystemVolume.set(0)
        }
        syncMuteSession()
    }
    @State private var audioMirror: Int? = nil
    @State private var audioMirrorSet = false
    init(url: URL, headers: [String: String]) {
        self.url = url
        self.headers = headers
        // 倍速单键：设置页与播放中改的都是同一键
        // 倍速单键 settings.defaultRate；旧 aether.rate 是播放中最后选择，首次迁移后删除
        let legacy = UserDefaults.standard.object(forKey: "aether.rate") as? Double
        let saved = legacy ?? UserDefaults.standard.object(forKey: "settings.defaultRate") as? Double ?? 1
        if legacy != nil {
            UserDefaults.standard.set(saved, forKey: "settings.defaultRate")
            UserDefaults.standard.removeObject(forKey: "aether.rate")
        }
        _rate = State(initialValue: Float(saved))
        _fillMode = State(initialValue: PictureMode.loadFill())
        _aspectMode = State(initialValue: PictureMode.loadAspect())
    }
    var body: some View {
        GeometryReader { geo in
        // 旋转画面：90/270 宽高互换再转（同原生/FS），缩放按互换盒算；
        // 引擎无旋转 API，但画面层是宿主 SwiftUI 视图，变换真生效。
        let surface = PictureMode.surfaceSize(container: geo.size,
                                              rotation: videoRotation)
        ZStack {
            Color.black
            if let engine {
                AetherPlayerSurface(engine: engine)
                    // 退全屏画面全黑修复：旋转改尺寸后 Metal 层可能失效黑屏
                    // （进度照走、控件照显）。方向/旋转奇偶翻转只重建画面层
                    // 视图、引擎与进度不动，画面层重新挂载恢复出图。
                    .id((geo.size.width > geo.size.height ? "aether-land" : "aether-port") + (inline ? "-inline" : "-full") + "-rot\(videoRotation % 180)")
                    .frame(width: surface.width, height: surface.height)
                    .scaleEffect(x: pictureScale(container: surface, engine: engine).x
                                    * PictureMode.coverScale(container: surface, fill: fillMode, aspect: aspectMode).width,
                                 y: pictureScale(container: surface, engine: engine).y
                                    * PictureMode.coverScale(container: surface, fill: fillMode, aspect: aspectMode).height)
                    .rotationEffect(.degrees(Double(videoRotation)))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .contentShape(Rectangle())
                    // 手势只挂画面层：控制层按钮在上层拦截点按，不再误触发显隐；
                    // 双击优先于单击（exclusively），单击不再闪烁。
                    .gesture(SpatialTapGesture(count: 2).onEnded { value in
                        guard !gestureLocked else { return }
                        handleDoubleTap(x: value.location.x, width: geo.size.width)
                    }.exclusively(before: TapGesture().onEnded {
                            guard !gestureLocked else { return }
                            withAnimation(AetherTheme.Motion.base) { showControls.toggle() }
                            if showControls { scheduleHide() }
                        }))
                    .simultaneousGesture(DragGesture(minimumDistance: 30)
                        .onChanged { v in
                            guard !gestureLocked else { return }
                            // 下半屏上滑 48pt 锁定，先于亮度/音量判定
                            if !inline, v.translation.height < -48,
                               abs(v.translation.height) > abs(v.translation.width),
                               v.startLocation.y > geo.size.height * 0.55 {
                                gestureLocked = true; showControls = false; clearSeekHint()
                                return
                            }
                            // 进度条/底栏区域让行：外层横滑不在底部 150pt 内抢 seek（双 seek/底栏误 seek）
                            guard v.startLocation.y <= geo.size.height - 150 else { return }
                            if abs(v.translation.height) > abs(v.translation.width) {
                                // 竖滑：左亮度右音量（设置可关）
                                guard brightnessVolumeGesture else { return }
                                if !verticalDragActive {
                                    verticalDragActive = true
                                    dragStartBrightness = UIScreen.main.brightness
                                    dragStartVolume = AVAudioSession.sharedInstance().outputVolume
                                }
                                if v.startLocation.x < geo.size.width / 2 {
                                    UIScreen.main.brightness = min(1, max(0, dragStartBrightness - v.translation.height / 300))
                                    hintOnRight = true
                                    showSeekHint("亮度 \(Int(UIScreen.main.brightness * 100))%", held: true)
                                } else {
                                    let vol = min(1, max(0, dragStartVolume - Float(v.translation.height) / 300))
                                    AetherSystemVolume.set(vol)
                                    if vol > 0, isMuted {
                                        // 手势拉起音量即取消静音，退出不拿旧存值覆盖
                                        isMuted = false; savedVolume = nil
                                        syncMuteSession()
                                    }
                                    hintOnRight = false
                                    showSeekHint("音量 \(Int(vol * 100))%", held: true)
                                }
                                return
                            }
                            guard !isLive, dur > 0 else { return }
                            let target = min(max(pos + v.translation.width / 5, 0), dur)
                            let delta = Int(target - pos)
                            showSeekHint("\(delta >= 0 ? "+" : "")\(delta)s  \(fmt(target)) / \(fmt(dur))", held: true)
                        }
                        .onEnded { v in
                            defer { verticalDragActive = false }
                            guard v.startLocation.y <= geo.size.height - 150 else { clearSeekHint(); return }
                            if abs(v.translation.height) > abs(v.translation.width) {
                                releaseSeekHint()
                                return
                            }
                            guard !isLive, dur > 0 else { clearSeekHint(); return }
                            let target = min(max(pos + v.translation.width / 5, 0), dur)
                            seekAndResume(target)
                            releaseSeekHint()
                        })
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.45)
                            .sequenced(before: DragGesture(minimumDistance: 0))
                            .onChanged { state in
                                guard !gestureLocked else { return }
                                if case .second(_, let drag) = state, playing {
                                    if rateBeforeLongPress == nil { rateBeforeLongPress = rate }
                                    rate = PlayerGesturePrefs.adjustedRate(
                                        base: longPressRate, dx: drag?.translation.width ?? 0)
                                    engine.setRate(rate)
                                    showSeekHint(PlayerGesturePrefs.rateText(rate), held: true)
                                }
                            }
                            .onEnded { _ in endLongPress() }
                    )
            }
            if failed {
                // 错误页压过控制层（控制层已隐藏）：按钮不被中央键/pill 压住
                ZStack {
                    Color.black.opacity(0.55).ignoresSafeArea()
                VStack(spacing: 14) {
                    Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                    Text("播放失败").font(.headline).foregroundStyle(.white)
                    if !failMsg.isEmpty {
                        Text(failMsg).font(.footnote).foregroundStyle(.white.opacity(0.85))
                            .multilineTextAlignment(.center).padding(.horizontal, 32)
                    }
                    kernelSwitchRow(current: "aether")
                    HStack(spacing: 14) {
                        Button("重试") {
                            // 真重建续原位置，不从头（BUG-21）
                            resumeStartAt = isLive ? 0 : pos
                            resumeURL = url
                            wantsPlayback = true
                            failed = false; loadAttempt += 1
                        }
                        Button("复制诊断") {
                            let u = url
                            let text = "Fengplayer 播放诊断\n内核: Aether\n错误: \(failMsg)\n地址: \(u.scheme ?? "")://\(u.host ?? "")\(u.path)?\(URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name).joined(separator: "&") ?? "")\nAdSkip: \((UserDefaults.standard.object(forKey: "settings.adSkip") as? Bool ?? true) ? "开" : "关")\n时间: \(Date())"
                            UIPasteboard.general.string = text
                        }
                        Button("关闭") { close() }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20).padding(.vertical, 10)
                    .background(Color.black.opacity(0.22), in: Capsule())
                }
                }
                .zIndex(2)
            } else if !sawPlaying {
                if isLive {
                    // 直播模糊加载：海报未下传到本层，用模糊 material 占位不黑屏等首帧
                    ZStack {
                        AetherTheme.liveBackdrop
                            .blur(radius: 24)
                        Rectangle().fill(.ultraThinMaterial)
                        VStack(spacing: 10) {
                            ProgressView().tint(.white)
                            Text("直播加载中").font(.footnote).foregroundStyle(.white.opacity(0.9))
                        }
                    }
                    .ignoresSafeArea(edges: .all)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                } else {
                    // 点播阶段文案：首帧前黑幕盖住红帧/黑帧闪，续播位也不露
                    ZStack {
                        Color.black.ignoresSafeArea()
                    VStack(spacing: 10) {
                        ProgressView().tint(.white)
                        Text("连接源站 · 缓冲中…").font(.footnote).foregroundStyle(.white.opacity(0.9))
                        // 照映匣加载信息：网速/需要速度/已接收(估算)/连接服务器
                        VStack(spacing: 3) {
                            if let sp = probeInfo?.downloadSpeed, sp > 0 {
                                Text("网速 \(String(format: "%.1f", sp / 1_000_000)) MB/s")
                            }
                            if let br = probeInfo?.bitrate, br > 0 {
                                Text("需要速度 \(String(format: "%.1f", br / 8 / 1_000_000)) MB/s")
                            }
                            if let sp = probeInfo?.downloadSpeed, sp > 0 {
                                Text("已接收约 \(String(format: "%.1f", sp * Double(loadElapsed) / 1_000_000)) MB")
                            }
                            if let host = url.host, host != "127.0.0.1", host != "localhost" { Text("连接服务器 \(host)") }
                        }
                        .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.65))
                        if loadElapsed > 15 {
                            Text("已等待 \(loadElapsed) 秒仍无首帧：源站慢或流形态异常，可切 FSPlayer 或关闭")
                                .font(.footnote).foregroundStyle(.orange)
                                .multilineTextAlignment(.center).padding(.horizontal, 32)
                        }
                    }
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            if let seekHintText {
                HStack(spacing: 8) {
                    Image(systemName: seekHintText.hasPrefix("亮度") ? "sun.max.fill" : seekHintText.hasPrefix("音量") ? "speaker.wave.2.fill" : "forward.fill")
                    Text(seekHintText).font(.subheadline.monospacedDigit())
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.black.opacity(0.45), in: Capsule())
                .foregroundStyle(.white)
                .offset(x: (hintOnRight ? 1 : -1) * min(110, max(0, geo.size.width / 2 - 100)), y: -max(0, geo.size.height / 2 - 34))
                .allowsHitTesting(false)
                .transition(.opacity)
            }
            if infoOverlayOn && !showControls {
                PlaybackInfoOverlay(lines: infoOverlayLines)
                    .task(id: url) {
                        probeInfo = nil  // 切集/切档清旧探流，不拼旧行
                        // 信息开着周期实测刷新码率/下载，不冻结一次估算常显；
                        // 等首帧后再探，不抢起播带宽
                        for _ in 0..<40 where !sawPlaying && !Task.isCancelled {
                            try? await Task.sleep(nanoseconds: 500_000_000)
                        }
                        while sawPlaying && !Task.isCancelled {
                            probeInfo = await InfoStreamProbe.probe(url: url, headers: headers)
                            try? await Task.sleep(nanoseconds: 6_000_000_000)
                        }
                    }
                    .padding(.leading, 12).padding(.top, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: .topLeading)
            }
            if showControls && !gestureLocked && !failed {
                Group {
                    if inline {
                        VStack(spacing: 0) {
                            topBar
                            Spacer()
                            if sawPlaying { centerControls }
                            Spacer()
                            bottomBar
                            if !isLive { progressBar }
                        }
                    } else {
                        FullscreenPlayerChrome(
                            title: title, infoLine: infoLine, isLive: isLive,
                            playing: playing, isFavorite: isFavorite,
                            closeAsBack: closeExitsFullscreenOnly,
                            onClose: { close() },
                            onRotate: { onFullscreen() },
                            onRefresh: {
                                resumeStartAt = isLive ? 0 : pos
                                resumeURL = url
                                failed = false
                                loadAttempt += 1
                            },
                            onPiP: { AetherPiPSession.shared.controller?.startPictureInPicture() },
                            onFavorite: onToggleFavorite,
                            onScreenshot: { captureScreenshot() },
                            onSpeed: { openSettings(page: "speed") },
                            onAudio: { openPanel("audio") },
                            onSubtitle: { openPanel("subtitle") },
                            onDanmaku: (onOpenDanmakuPanel != nil || onToggleDanmaku != nil)
                                ? { openSettings(page: "danmaku") } : nil,
                            onMore: { openSettings() },
                            onPrev: onPrev, onNext: onNext,
                            onPlayPause: { togglePlay() },
                            seekSeconds: seekSeconds,
                            onSeekBack: { seekAndResume(max(pos - Double(seekSeconds), 0)) },
                            onSeekForward: { seekAndResume(pos + Double(seekSeconds)) },
                            onEpisodes: episodeNames.isEmpty ? nil : { openSettings(page: "episodes") },
                            isMuted: isMuted,
                            onMute: { toggleMute() },
                            onInteract: { pokeControls() },
                            airPlay: { AetherAirPlayButton() },
                            progress: { progressBarWithTimes })
                    }
                }
                .task(id: url) {
                    probeInfo = nil  // 切集/切档清旧，控件态也不拼旧行
                    if probeInfo == nil {
                        for _ in 0..<40 where !sawPlaying && !Task.isCancelled {
                            try? await Task.sleep(nanoseconds: 500_000_000)
                        }
                        if sawPlaying && !Task.isCancelled {
                            probeInfo = await InfoStreamProbe.probe(url: url, headers: headers)
                        }
                    }
                }
                .padding(.top, inline ? 8 : max(12, (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.windows.first?.safeAreaInsets.top ?? 0) + 4))
                .padding(.bottom, inline ? 2 : max(12, geo.safeAreaInsets.bottom + 4))
                .padding(.leading, max(12, geo.safeAreaInsets.leading + 4))
                .padding(.trailing, max(12, geo.safeAreaInsets.trailing + 4))
                .background(
                    LinearGradient(colors: [.black.opacity(0.45), .clear, .clear, .black.opacity(0.45)],
                                   startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                )
                .buttonStyle(AetherPressableButtonStyle())
                .simultaneousGesture(TapGesture().onEnded { pokeControls() })
            }
            // 字幕在控件层之上不被遮（距底恒定，控件显隐不顶）
            subtitleOverlay(width: geo.size.width, height: geo.size.height)
                .allowsHitTesting(false)
            if let panel {
                panelView(panel, width: geo.size.width)
                    .zIndex(20)
            }
            if wasPiPActive {
                PiPPlaceholderView {
                    AetherPiPSession.shared.controller?.stopPictureInPicture()
                }
                .zIndex(25)
            }
            if gestureLocked {
                GestureLockOverlay { gestureLocked = false; showControls = true; scheduleHide() }
                    .zIndex(30)
            }
        }
        .animation(AetherTheme.Motion.base, value: showControls)
        .onChange(of: showControls) { _, v in
            PlayerPrefs.postControlsVisible(source: controlsSource, visible: v)
        }
        .animation(AetherTheme.Motion.drawer, value: panel)
        .animation(AetherTheme.Motion.fast, value: seekHintText)
            .task(id: seekHintGen) { // 提示自动消失兜底：手势取消/onEnded 不触发也不停留
                guard seekHintText != nil else { return }
                try? await Task.sleep(nanoseconds: 800_000_000)
                // 手指未松（钳位/慢滑/长按倍速同文案）不消失；上限防手势取消后 held 卡死
                var waits = 0
                while seekHintHeld, waits < 50, !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 200_000_000); waits += 1
                }
                if !Task.isCancelled { seekHintText = nil }
            }
        .ignoresSafeArea(edges: inline ? [] : .all)
        }
        .sheet(isPresented: $showSettingsSheet, onDismiss: { scheduleHide() }) {
            settingsPanel
                .presentationDetents([.fraction(0.62), .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
                .presentationBackground(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
        }
        // 倍速/选集在底部设置面板内（与弹幕/字幕同面板，2026-12-21 定版）：
        // 点图标 openSettings(page:) 打开对应页，不再浮层/sheet 盖播放窗
        .onAppear {
            networkMonitor.start()
            // 万一视图被重建：进度先显续播位，不闪 0:00/连接源站缓冲
            if pos == 0, startAt > 5 { pos = startAt }
            loadStart = Date()
            if engine == nil { do { engine = try AetherEngine() } catch { failed = true; failMsg = String(describing: error) } }
            applyGravity()
            // 新页接管：取消上一视图退场待启动的 PiP，且旧小窗活跃时先停旧
            // engine/controller 再清 owner，防退页小窗与新页双播
            AetherPiPSession.shared.takeover(currentEngine: engine)
            AetherPiPSession.shared.viewAlive = true
            AetherPiPSession.shared.generation += 1
            myGeneration = AetherPiPSession.shared.generation
            scheduleHide()
            // 倍速按剧记忆优先于设置默认（键口径见 PlayerPrefs.showSpeedKey）
            if let saved = PlayerPrefs.savedShowRate(title: title) {
                rate = Float(saved); engine?.setRate(rate)
            }
            if !didApplyStartMute {
                didApplyStartMute = true
                if let inherited = PlayerPrefs.claimStartMute(owner: muteOwner) {
                    // 切内核继承：已取消静音不重新静音；仍静音保持静音，
                    // 来自 Native 时系统音量未压，现压并存原值供恢复。
                    isMuted = inherited.muted
                    savedVolume = inherited.savedVolume
                    if inherited.muted, inherited.source == "native" {
                        savedVolume = AVAudioSession.sharedInstance().outputVolume
                        AetherSystemVolume.set(0)
                    }
                    syncMuteSession()
                } else if PlayerPrefs.startsMuted && !isMuted {
                    toggleMute()
                } else {
                    syncMuteSession()
                }
            }
            // 切集 tried/failed 重置：宿主名单是上一集的，忽略之（见 effectiveFailedKernels）
            if let last = Self.lastEpisodeIdentity, last != episodeIdentity {
                ignoredFailedKernels = failedKernels
            }
            Self.lastEpisodeIdentity = episodeIdentity
        }
        .onAppear {
            PlayerPrefs.postControlsVisible(source: controlsSource, visible: showControls)
            if entryBrightness == nil { entryBrightness = UIScreen.main.brightness }; if didApplyStartMute { PlayerPrefs.touchStartMute(owner: muteOwner) } }
        .onChange(of: inline) { nowInline in
            if nowInline && wantsPlayback && !closedExplicitly {
                engine?.play(); playing = true
            }
        }
        .onDisappear {
            // 退场/切核恢复返回常显，详情海报态不许停在藏返回
            PlayerPrefs.postControlsVisible(source: controlsSource, visible: true)
            // 静音交接：切内核新视图 claim 后旧视图不恢复；真退场延迟恢复，
            // 用户已改音量不覆盖。PiP 活跃不恢复（小窗续播保持静音态）。
            if didApplyStartMute,
               AetherPiPSession.shared.controller?.isPictureInPictureActive != true {
                let muted = isMuted, saved = savedVolume
                PlayerPrefs.releaseStartMute(owner: muteOwner, muted: muted,
                                             savedVolume: saved, source: "aether") {
                    if muted, AVAudioSession.sharedInstance().outputVolume <= 0.01 {
                        AetherSystemVolume.set((saved ?? 0) > 0.01 ? saved! : 0.5)
                    }
                }
            }
            if let b = entryBrightness { UIScreen.main.brightness = b }
            resumeTask?.cancel(); resumeTask = nil
            networkMonitor.stop()
            hideTask?.cancel()
            let session = AetherPiPSession.shared
            if myGeneration == session.generation { session.viewAlive = false }
            let gen = myGeneration
            if closedExplicitly || failed {
                engine?.stop()
            } else if session.controller?.isPictureInPictureActive == true {
                // 已在小窗：不 stop，session 持有 engine/controller 继续播
            } else if pipReady && playing && autoPiPEnabled {
                // 退到首页自动小窗；延迟 0.8s，切集/切档新视图出现会取消
                // 闭包只捕获 Sendable 的 gen，session 在 assumeIsolated 内取：
                // Swift 6 下 @Sendable 闭包捕获 @MainActor 类实例会报并发错误
                let work = DispatchWorkItem {
                    MainActor.assumeIsolated {
                        let session = AetherPiPSession.shared
                        guard session.generation == gen, !session.viewAlive, let c = session.controller,
                              !c.isPictureInPictureActive else { return }
                        c.startPictureInPicture()
                    }
                }
                session.pendingStart = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
            } else {
                engine?.stop()
            }
        }
        .onChange(of: title) { _ in
            if let saved = PlayerPrefs.savedShowRate(title: title) {
                rate = Float(saved); engine?.setRate(rate)
            }
        }
        .onChange(of: episodeIdentity) { _ in
            ignoredFailedKernels = failedKernels
            Self.lastEpisodeIdentity = episodeIdentity
        }
        .task(id: url.absoluteString + "|\(loadAttempt)") { await loadCurrent() }
        .task(id: url) { await pollLoop() }
        .task {
            while !Task.isCancelled {
                checkSleepTimer()
                NowPlayingBridge.post(title: title, pos: pos, dur: dur,
                                      playing: playing, rate: rate)
                timerTick += 1
                if timerTick % 5 == 0, didApplyStartMute {
                    PlayerPrefs.touchStartMute(owner: muteOwner)
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NowPlayingBridge.commandName)) { note in
            handleRemoteCommand(note.userInfo)
        }
        .onChange(of: scenePhase) { phase in
            // BUG-21：切后台/锁屏快照，回前台按意图续播原位置
            switch phase {
            case .background, .inactive:
                // 后台声音开：不暂停、不快照恢复，后台继续出声
                if !PlayerPrefs.backgroundSound {
                    handleInterruptionBegan(pauseNow: false)
                }
            case .active:
                // 回 App 自动恢复内嵌：停画中画回播放窗
                if AetherPiPSession.shared.controller?.isPictureInPictureActive == true {
                    AetherPiPSession.shared.controller?.stopPictureInPicture()
                }
                attemptResume()
            @unknown default: break
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: AVAudioSession.interruptionNotification)) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                handleInterruptionBegan(pauseNow: true)
            case .ended:
                interrupted = false
                let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                if AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume) {
                    attemptResume()
                }
                // 无 shouldResume 不自动播（系统口径，边界）
            @unknown default:
                break
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: AVAudioSession.routeChangeNotification)) { note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            switch reason {
            case .oldDeviceUnavailable:
                pausedByRouteChange = true
                handleInterruptionBegan(pauseNow: true)
            case .newDeviceAvailable:
                if pausedByRouteChange {
                    pausedByRouteChange = false
                    interrupted = false
                    attemptResume()
                }
            default:
                break
            }
        }
        .onChange(of: networkMonitor.isDown) { down in
            if down { handleInterruptionBegan(pauseNow: false) }
        }
        .onChange(of: networkMonitor.restoredTick) { _ in
            attemptResume()
        }
    }
    // 轮询整段 @MainActor：Swift 6 下 .task 闭包非隔离，直接在里面写 @State/调
    // @MainActor 辅助（ensurePiP/fallbackToRemux）会报并发错误，抽函数收口。
    @MainActor private func pollLoop() async {
            while !Task.isCancelled {
                if !sawPlaying {
                    let e = Int(Date().timeIntervalSince(loadStart))
                    if e != loadElapsed { loadElapsed = e }
                    // 无首帧降档等待 20 秒（用户定版，慢源误降保护）；报错立即降、卡死判定不变。
                    // seek 宽限/小窗/后台/断网/中断期间不降（与下方 suppress 同口径，
                    // 旧版顶部判据绕过全部守卫，后台 20 秒就误降杀小窗）。
                    let suppressTop = AetherPiPSession.shared.controller?.isPictureInPictureActive == true
                        || interrupted || networkMonitor.isDown
                        || UIApplication.shared.applicationState != .active
                    if suppressTop { loadStart = Date() }
                    if e >= 20 && wantsPlayback && !failed && !suppressTop
                        && Date().timeIntervalSince(lastSeekEnd) > 20 {
                        fallbackToRemux(); return
                    }
                }
                if let engine, loadingURL == url {
                    // BUG-21 小窗进出：页内关小窗系统可能顺手暂停，按意图续播
                    let pipActive = AetherPiPSession.shared.controller?.isPictureInPictureActive == true
                    if wasPiPActive && !pipActive && wantsPlayback
                        && engine.playbackPhase == .paused && !interrupted {
                        resumeSnapshot = (position: pos, wasPlaying: true)
                        attemptResume()
                    }
                    wasPiPActive = pipActive
                    if isMuted, AVAudioSession.sharedInstance().outputVolume > 0.05 {
                        isMuted = false; savedVolume = nil; syncMuteSession()
                    }
                    let isReady = readyURL == url
                    if isReady && !scrubbing {
                        // 节流：值没变不写 @State（暂停/缓冲时免 2fps 空转重绘）；
                        // onTime 只在整秒变化时回调（宿主弹幕/进度本就按秒用）
                        if didStart || startAt <= 5 {
                            if abs(engine.currentTime - pos) > 0.01 { pos = engine.currentTime }
                        }
                        if abs(engine.sourceTime - cueTime) > 0.01 { cueTime = engine.sourceTime }
                        if abs(engine.duration - dur) > 0.01 { dur = engine.duration }
                        PlayerPrefs.publishLiveRate(rate) // 分离音轨倍速直传
                        // onTime 只报引擎真实位置：定位未落地前 pos 是续播位种子
                        // （显示用），报给宿主会写假进度/假实时位，seek 永远
                        // 被误判已落地（五类继续播放全从 0 播的根因）
                        if didStart || startAt <= 5, Int(pos) != lastSentSecond {
                            lastSentSecond = Int(pos); onTime?(pos)
                        }
                        if !reportedVideoSize,
                           let size = engine.nativePlayerLayer?.player?.currentItem?.presentationSize,
                           size.width > 0, size.height > 0 {
                            reportedVideoSize = true
                            videoSize = size
                            onVideoSize?(size)
                        }
                        if !didStart && dur == 0 && loadElapsed > 15 && wantsPlayback {
                            // 时长久探不到：盲 seek 一次再起播，不放弃续播点；
                            // didStart 不置位，时长到齐后按真实位置复核补 seek
                            let target = (resumeURL == url && resumeStartAt > 5)
                                ? resumeStartAt : startAt
                            if target > 5, resumeBlindSeekDone,
                               engine.currentTime >= target - 2 {
                                didStart = true
                                resumeStartAt = 0; resumeURL = nil
                                if wantsPlayback { engine.play(); playing = true }
                            } else if target > 5, !resumeBlindSeekDone, !seekInFlight {
                                resumeBlindSeekDone = true
                                seekAndResume(target, extendGrace: !resumeSeekAnchored)
                                resumeSeekAnchored = true
                            } else if target <= 5 {
                                didStart = true
                                engine.play(); playing = true
                            }
                        }
                        if !didStart && dur > 0 {
                            // 干扰重建续播位置优先于初始 startAt（同 URL 才认，防切集串位）
                            let effectiveStart = (resumeURL == url && resumeStartAt > 5)
                                ? resumeStartAt : startAt
                            if effectiveStart > 5 && effectiveStart < dur - 10 {
                                // seek 落地只认引擎真实位置：pos 在定位前被种子成
                                // 续播位（resetForLoad），拿它判落地恒真、seek
                                // 从未发出就从 0 起播——继续播放全接不上根因
                                if engine.currentTime >= effectiveStart - 2 {
                                    didStart = true
                                    resumeStartAt = 0
                                    resumeURL = nil
                                    if wantsPlayback { engine.play(); playing = true }
                                } else if !seekInFlight {
                                    // 续播定位走统一入口；宽限只在首次定位锚一次，
                                    // 每轮重试不刷新 deadline 拖长宽限。
                                    seekAndResume(effectiveStart,
                                                  extendGrace: !resumeSeekAnchored)
                                    resumeSeekAnchored = true
                                }
                            } else {
                                didStart = true
                                resumeStartAt = 0
                                resumeURL = nil
                                if wantsPlayback && !playing { engine.play(); playing = true }
                            }
                        }
                        if didStart && !didSkipOutro && !didEnd && skipOutro > 0 && dur > skipOutro + 30 && pos > 5 && pos >= dur - skipOutro {
                            didSkipOutro = true
                            didEnd = true
                            if let onNext, UserDefaults.standard.object(forKey: "settings.autoNextEpisode") as? Bool ?? true { onNext() } else { seekAndResume(dur, resumeOverride: false) }
                        }
                        if didStart && !didEnd && dur > 0 && pos >= dur - 1 {
                            didEnd = true
                            if UserDefaults.standard.object(forKey: "settings.autoNextEpisode") as? Bool ?? true { onNext?() }
                        }
                    }
                    // 回退链（映匣式）：首帧超时/源耗尽/引擎报错自动降重封装，只降一次防环。
                    // 边界：黑屏有声时 phase=playing，本信号抓不到，靠手动切内核。
                    // 未 ready 时只认本 URL 的零进展超时；旧 URL 的 phase/pos 不得触发新 URL 回退或下一集。
                    if isReady {
                        if engine.playbackPhase == .playing { sawPlaying = true }
                        // playing 以引擎 phase 为准同步（缓冲/卡顿仍算播放意图，暂停/结束/出错才 false）
                        switch engine.playbackPhase {
                        case .playing, .loading, .seeking, .rebuffering, .stalled:
                            if !playing { playing = true; onPlayingChange?(true) }
                        case .paused, .ended, .idle, .error:
                            if playing { playing = false; onPlayingChange?(false) }
                        }
                        // PiP 探查节流：未就绪每轮查，就绪后每 4 秒复查 source 是否更换
                        pollTick += 1
                        if !pipReady || pollTick % 8 == 0 { ensurePiP(engine) }
                        applyRemoteBuffer(engine)
                    }
                    if !fellBack {
                        let phase = engine.playbackPhase
                        // 小窗活跃/App 非活跃时不自动降重封装：后台 pos/phase 信号不可靠
                        // （小窗暂停、系统挂起渲染都像冻结），误降会 teardown 杀掉小窗，
                        // 且重封装供字节层在后台拉不到流、mr_open 直接 open_input 失败。
                        // 期间每轮重置看门狗计时，回前台/关小窗后重新给满宽限再判。
                        let suppressFallback = AetherPiPSession.shared.controller?.isPictureInPictureActive == true
                            || interrupted || networkMonitor.isDown
                            || UIApplication.shared.applicationState != .active
                        if suppressFallback {
                            stalledSince = nil
                            lastWatchPos = pos; lastPosAdvance = Date()
                            if !sawPlaying { loadStart = Date() }
                        }
                        // 无首帧20秒降档在pollLoop顶部统一判，此处不再设第二判据
                        // seek 后 20 秒宽限全判据生效：stalled/error 同样不降档；
                        // stalled 计时宽限内不清零累积、也不起算，宽限过后连续
                        // 8 秒仍 stalled 才降（旧版宽限内累积，宽限一过立即降）。
                        let inSeekGrace = Date().timeIntervalSince(lastSeekEnd) <= 20
                        if !suppressFallback && !inSeekGrace && isReady
                            && phase == .stalled(reconnecting: false) {
                            if stalledSince == nil { stalledSince = Date() }
                        } else { stalledSince = nil }
                        let dead = !inSeekGrace
                            && (stalledSince.map { Date().timeIntervalSince($0) > 8 } ?? false)
                        var isError = false
                        if isReady, case .error = phase { isError = !inSeekGrace }
                        // pos 看门狗：已起播后进度冻结 15 秒（phase=playing/rebuffering/
                        // stalled(reconnecting:true) 旧链全抓不到）自动降重封装。
                        // 暂停/seek/片尾不计；黑屏有声 pos 照常推进仍抓不到（边界，靠预探/手动切）。
                        var posFrozen = false
                        // 直播 dur 是已产出量、pos 常贴 dur-2 内，片尾排除会让直播看门狗永不触发
                        if isReady && sawPlaying && playing && !scrubbing && !inSeekGrace && (isLive || !(dur > 0 && pos >= dur - 2)) {
                            switch phase {
                            case .paused, .ended, .idle, .seeking:
                                lastWatchPos = pos; lastPosAdvance = Date()
                            default:
                                if abs(pos - lastWatchPos) > 0.1 {
                                    lastWatchPos = pos; lastPosAdvance = Date()
                                } else if Date().timeIntervalSince(lastPosAdvance) > (isLive ? 8 : 15) {
                                    posFrozen = true
                                }
                            }
                        } else if inSeekGrace {
                            // 宽限内冻结计时锚 seek 落地时刻，不每轮清零拖到 35 秒
                            lastWatchPos = pos; lastPosAdvance = lastSeekEnd
                        } else {
                            lastWatchPos = pos; lastPosAdvance = Date()
                        }
                        if !suppressFallback && (dead || isError || posFrozen) {
                            fallbackToRemux()
                        }
                    }
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
    }
    // MARK: - 控制层（与 Native 页像素/行为对齐：顶栏一行、中央 56、底栏图标钮固定顺序）
    // 顶栏：叉44+标题+LIVE(直播，只此一处)+弹44+更多44；第二行菜单已取消，
    // 选集/清晰度/内核/跳过/倍速/下一集/PiP/填充全部进底栏或更多，与 Native 同位同序。
    // FEAT-06/07：AetherEngine 7.83.1 有 audioTracks/subtitleTracks/select*/clearSubtitle
    // 公开 API（源码实锤），字幕/音轨进更多菜单 tracks 面板；旋转画面走宿主画面层变换（宽高互换+rotationEffect），不靠引擎 API。
    private var topBar: some View {
        GeometryReader { geo in
        HStack(spacing: PlayerChromeLayout.inlineTopBarSpacing) /*右上间距唯一定义见Shared*/  {
            // 顶栏不放返回：内嵌详情小返回/全屏 chrome 返回二选一，
            // 内核旧返回份已删净，不与小返回重叠成双箭头
                Spacer()
            if isLive {
                Text("LIVE").font(.caption.bold()).foregroundStyle(.white).lineLimit(1).fixedSize()
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(AetherTheme.live, in: Capsule())
            }
            if geo.size.width >= 700 {
                if let info = infoText {
                    Text(info).font(.caption2.monospacedDigit()).lineLimit(1).fixedSize()
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                }
                Text(clockText).font(.subheadline.monospacedDigit())
                    .foregroundStyle(.white).lineLimit(1).fixedSize()
                    .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
            }
            // 全详情页统一（原生/Aether/FS）：弹幕左投屏右、小尺寸、
            // offset-17 进黑顶带（三钮28视觉44热区中心同61pt，坐标见 RexOverlay）
            // 弹幕—投屏子行：负间距只作用这一对，整行 spacing 8 不压 LIVE/时钟
            HStack(spacing: PlayerChromeLayout.inlineTopPairSpacing) {
            if (onOpenDanmakuPanel != nil || onToggleDanmaku != nil),
               PlayerPrefs.buttonVisible("danmaku") {
                Button {
                    pokeControls()
                    openSettings(page: "danmaku")
                } label: {
                    PlayerChromeDanmakuLabel(layoutSize: 44)
                }
                .accessibilityLabel("弹幕")
                .offset(y: -17) /*再下移3pt与返回中心61平齐*/
            }
            if PlayerPrefs.buttonVisible("airplay") {
                AetherAirPlayButton()
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("AirPlay 投屏")
                    .offset(y: -17) /*再下移3pt与返回中心61平齐*/
            }
            }
            // 设置只留底栏 … 一个入口，顶栏齿轮已撤（重复）
        }
        .frame(width: geo.size.width, height: 44)
        }
        .frame(height: 44)
        .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                                removal: .move(edge: .top).combined(with: .opacity)))
    }

    private var infoLine: String? {
        var parts: [String] = []
        if let c = PlaybackInfoFormat.codecDisplay(probeInfo?.videoCodec) { parts.append(c) }
        if videoSize.height > 0 { parts.append("\(Int(videoSize.height))p") }
        if let fps = probeInfo?.frameRate, fps > 0 {
            parts.append(String(format: "%.0fFPS", fps))
        }
        if let br = probeInfo?.bitrate, br > 0 {
            parts.append(String(format: "%.1fmbps", br / 1_000_000))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "  ")
    }

    private var progressBarWithTimes: some View {
        HStack(spacing: 10) {
            PlayerChromeTimeLabel(text: dur > 0 ? fmt(scrubTime ?? pos) : "--:--")
            progressBar
            PlayerChromeTimeLabel(text: dur > 0 ? fmt(dur) : "--:--")
        }
    }

    // 截图真帧：native 路 VideoOutput；软件路藏控制层截画面层，黑帧再走流抽帧
    @MainActor private func captureScreenshot() {
        if let img = PlayerScreenshot.frame(
            from: engine?.nativePlayerLayer?.player?.currentItem),
           !PlayerScreenshot.isBlack(img) {
            PlayerScreenshot.save(img)
            return
        }
        showControls = false
        let at = pos
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            let shot = PlayerScreenshot.windowSnapshot()
            showControls = true
            scheduleHide()
            if let shot, !PlayerScreenshot.isBlack(shot) {
                PlayerScreenshot.save(shot)
            } else {
                PlayerScreenshot.save(
                    await PlayerScreenshot.frameFromAsset(url: url, headers: headers, at: at))
            }
        }
    }


    private var centerControls: some View {
        HStack(spacing: 22) {
            if !isLive {
                glassButton([5,10,15,30,60].contains(seekSeconds) ? "gobackward.\(seekSeconds)" : "gobackward") {
                    pokeControls()
                    seekAndResume(max(pos - Double(seekSeconds), 0))
                }
            }
            Button { togglePlay(); pokeControls() } label: {
                PlayerChromeIconLabel(icon: playing ? "pause.fill" : "play.fill")
            }
            .accessibilityLabel(playing ? "暂停" : "播放")
            if !isLive {
                glassButton([5,10,15,30,60].contains(seekSeconds) ? "goforward.\(seekSeconds)" : "goforward") {
                    pokeControls()
                    seekAndResume(pos + Double(seekSeconds))
                }
            }
        }
        .transition(.opacity)
    }

    // 进度条：44 热区自绘（替 Slider 紫轨），拖动气泡定宽 140 跟圆点比例钳制，松手才 seek
    private var progressBar: some View {
        HStack(spacing: 10) {
            GeometryReader { geo in
                let total = max(1, dur)
                let frac = dur > 0 ? min(1, max(0, (scrubTime ?? pos) / total)) : 0
                let knobX = min(max(geo.size.width * frac, 6), max(6, geo.size.width - 6))
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.35)).frame(height: 3)
                    Capsule().fill(.white).frame(width: geo.size.width * frac, height: 3)
                    Circle().fill(.white).frame(width: 12, height: 12)
                        .offset(x: knobX - 6)
                }
                .frame(height: inline ? 30 : 44)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        scrubbing = true
                        hideTask?.cancel()
                        scrubTime = min(total, max(0, Double(v.location.x / max(geo.size.width, 1)) * total))
                    }
                    .onEnded { _ in
                        if let target = scrubTime { seekAndResume(target) }
                        scrubTime = nil
                        scrubbing = false
                        scheduleHide()
                    })
                .overlay(alignment: .topLeading) {
                    if let s = scrubTime {
                        PlayerChromeTimeLabel(text: "\(fmt(s)) / \(fmt(dur))")
                            .frame(width: 140)
                            .offset(x: min(max(knobX - 70, 0), max(0, geo.size.width - 140)), y: -30)
                    }
                }
            }
            .frame(height: 44)
        }
        .padding(.horizontal, inline ? 4 : 16) // 外层已12，内嵌合计16与原生同边距
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .move(edge: .bottom).combined(with: .opacity)))
    }

    // 底栏：左时间无底、右倍速/选集图标无底（唯一定义 PlayerChrome*）；其余进顶栏更多菜单
    private var bottomBar: some View {
        HStack(spacing: 10) {
            PlayerChromeTimeLabel(text: dur > 0 ? "\(fmt(scrubTime ?? pos)) / \(fmt(dur))" : "--:-- / --:--")
            Spacer()
            if !isLive, PlayerPrefs.buttonVisible("speed") {
                Button { pokeControls(); openSettings(page: "speed") } label: {
                    PlayerChromeIconLabel(icon: PlayerChromeIcon.speed,
                        badge: rate == 1 ? nil : String(format: "%.2gx", rate))
                }
                .accessibilityLabel("倍速")
            }
            if !episodeNames.isEmpty && !isLive, PlayerPrefs.buttonVisible("episodes") {
                Button { pokeControls(); openSettings(page: "episodes") } label: {
                    PlayerChromeIconLabel(icon: PlayerChromeIcon.episodes)
                }
                .accessibilityLabel("选集")
            }
            if PlayerPrefs.buttonVisible("pip") {
                glassButton("pip.enter") { pokeControls(); AetherPiPSession.shared.controller?.startPictureInPicture() }
                    .accessibilityLabel("画中画")
            }
            glassButton("ellipsis") { pokeControls(); openSettings() }
                .accessibilityLabel("更多")
            glassButton("arrow.up.left.and.arrow.down.right") { pokeControls(); onFullscreen() }
                .accessibilityLabel("全屏")
        }
        .padding(.horizontal, 4) // 外层已12，合计16与原生同边距
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .move(edge: .bottom).combined(with: .opacity)))
    }

    private var clockText: String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return f.string(from: Date())
    }
    // 信息胶囊：分辨率档位（探针尺寸，拿不到就不显示，不编；码率 Aether 无公开 API 不显）
    private var infoText: String? {
        guard videoSize.width > 0 else { return nil }
        if videoSize.width >= 3500 || videoSize.height >= 2000 { return "4K" }
        if videoSize.width >= 1900 || videoSize.height >= 1000 { return "1080P" }
        if videoSize.width >= 1200 || videoSize.height >= 700 { return "720P" }
        return "\(Int(videoSize.width))×\(Int(videoSize.height))"
    }

    private var kernelLabel: String {
        switch currentKernel {
        case "auto": return "自动"
        case "aether": return "Aether"
        case "fsplayer": return "FSPlayer"
        case "remux": return "自动"
        case "avplayer": return "系统原生"
        case "": return "内核"
        default: return currentKernel
        }
    }

    // 倍速浮层：3×3 网格防横屏溢出，选中纯 accent，点外关闭（与 Native 同规格）
    private var speedGrid: some View {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(PlayerPrefs.rateSteps, id: \.self) { r in
                    Button {
                        rate = r
                        PlayerPrefs.rememberShowRate(title: title, rate: r)
                        engine?.setRate(r)
                        pokeControls()
                    } label: {
                        HStack(spacing: 2) {
                            Text(String(format: "%.2gx", r)).monospacedDigit()
                            if rate == r {
                                Image(systemName: "checkmark").font(.caption.bold())
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(rate == r ? .white : .primary)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(rate == r ? AetherTheme.accent : AetherTheme.accentSoft,
                                    in: RoundedRectangle(cornerRadius: AetherTheme.Radius.m))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(AetherPressableButtonStyle())
                }
            }
    }

    @MainActor private func openPanel(_ kind: String) {
        hideTask?.cancel()
        withAnimation(AetherTheme.Motion.drawer) { panel = kind }
    }

    @MainActor private func closePanel() {
        withAnimation(AetherTheme.Motion.drawer) { panel = nil }
        showSettingsSheet = false
        scheduleHide()
    }

    // 设置入口：竖屏底部弹屏（内嵌小窗也盖到详情下半屏，与映匣同形态），
    // 横屏走右侧栏。判向看屏幕不看播放窗（内嵌窗恒横向 16:9）。
    @MainActor private func openSettings(page: String? = nil) {
        hideTask?.cancel()
        settingsPage = page
        if UIScreen.main.bounds.width < UIScreen.main.bounds.height {
            showSettingsSheet = true
        } else {
            withAnimation(AetherTheme.Motion.drawer) { panel = "settings" }
        }
    }

    private var settingsPanel: some View {
        _ = timerTick
        let showKey = title.components(separatedBy: "·").first?
            .trimmingCharacters(in: .whitespaces) ?? title
        let skipSet = UserDefaults.standard.integer(forKey: "skipIntro." + showKey) > 0
            || UserDefaults.standard.integer(forKey: "skipOutro." + showKey) > 0
        let variantName = variantLabels.count > 1 && variantLabels.indices.contains(currentVariant)
            ? variantLabels[currentVariant] : nil
        let activeSubtitle = subtitleMirrorSet ? subtitleMirror : engine?.activeSubtitleTrackIndex
        let subtitleName = engine?.subtitleTracks.first(where: { $0.id == activeSubtitle })
            .map { trackLabel($0) }
        return PlayerSettingsPanel(
            state: PlayerSettingsState(
                fillMode: fillMode,
                aspectMode: aspectMode,
                sourceText: [kernelLabel, variantName].compactMap { $0 }.joined(separator: " · "),
                subtitleText: subtitleName ?? "关",
                audioText: engine?.audioTracks.first(where: { $0.id == (audioMirrorSet ? audioMirror : engine?.activeAudioTrackIndex) }).map { trackLabel($0) } ?? "默认",
                danmakuText: (onOpenDanmakuPanel != nil || onToggleDanmaku != nil)
                    ? (danmakuOn ? "开" : "关") : nil,
                skipText: isLive ? nil : (skipSet ? "已设置" : "未设置"),
                timerMode: SleepTimerStore.mode,
                timerText: SleepTimerStore.text,
                hasEpisodes: !episodeNames.isEmpty && !isLive,
                episodeText: episodeNames.isEmpty ? "" : "\(currentEpisode + 1) / \(episodeNames.count)",
                currentEpisodeIndex: episodeNames.isEmpty ? nil : currentEpisode,
                speedText: String(format: "%g×", rate),
                rotation: videoRotation, infoOn: infoOverlayOn),
            actions: PlayerSettingsActions(
                setFillMode: { mode in
                    fillMode = mode
                    PictureMode.save(fill: mode, aspect: aspectMode)
                    applyGravity()
                },
                setAspectMode: { mode in
                    aspectMode = mode
                    PictureMode.save(fill: fillMode, aspect: mode)
                    applyGravity()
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
            // 倍速与弹幕/字幕同面板；选档后留在面板可继续调，点关闭回播放
            speedGrid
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
        default:
            panelContent(page)
        }
    }

    @MainActor private func setSleepTimer(_ mode: Int) {
        SleepTimerStore.set(mode)
        timerTick += 1
    }

    @MainActor private func pauseForSleepTimer() {
        wantsPlayback = false
        resumeTask?.cancel()
        engine?.pause()
        playing = false
    }

    private func checkSleepTimer() {
        let due = SleepTimerStore.expired
            || (!isLive && SleepTimerStore.episodeShouldStop(pos: pos, dur: dur))
        guard due, SleepTimerStore.mode != 0 else { return }
        SleepTimerStore.clear()
        pauseForSleepTimer()
        NotificationCenter.default.post(
            name: Notification.Name("MerlinToast"),
            object: "定时关闭：已暂停播放")
    }

    /// 用户 seek 统一入口：seek 后按 wantsPlayback 恢复播放
    /// （旧版只有进度条拖动补了恢复，手势/快进/遥控/跳片头 seek 后定住）
    // 全部 seek 唯一入口（手势/快进/遥控/跳片头/双击/拖动/续播/恢复/片尾）：
    // extendGrace=false 为续播重试，宽限 deadline 不每轮刷新；
    // 代次校验挡旧 seek 完成刷新宽限/误播。
    private func seekAndResume(_ target: Double, extendGrace: Bool = true,
                               resumeOverride: Bool? = nil) {
        guard let engine else { return }
        let resume = resumeOverride ?? wantsPlayback
        seekGeneration += 1
        let generation = seekGeneration
        seekInFlight = true
        if extendGrace { lastSeekEnd = Date() }
        Task { @MainActor in
            await engine.seek(to: target)
            guard generation == seekGeneration else { return }
            seekInFlight = false
            if extendGrace { lastSeekEnd = Date() }  // 宽限从定位落地起算
            if resume, wantsPlayback { engine.play(); playing = true }
        }
    }

    private func handleRemoteCommand(_ info: [AnyHashable: Any]?) {
        switch info?["command"] as? String {
        case "play": wantsPlayback = true; engine?.play(); playing = true
        case "pause": pauseForSleepTimer()
        case "toggle":
            if playing { pauseForSleepTimer() }
            else { wantsPlayback = true; engine?.play(); playing = true }
        case "forward": seekAndResume(pos + 15)
        case "backward": seekAndResume(max(0, pos - 15))
        case "seek": seekAndResume(info?["value"] as? Double ?? 0)
        case "next": onNext?()
        case "prev": onPrev?()
        default: break
        }
    }

    // SidePanel：宽 min(320, 屏宽-48)，与 Native 面板同规格同动画（drawer）
    @ViewBuilder
    private func panelView(_ kind: String, width: CGFloat) -> some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.35).ignoresSafeArea()
                .onTapGesture { closePanel() }
            if kind == "settings" {
                settingsPanel
                    .frame(width: max(0, min(360, width - 48)))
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
            .frame(width: max(0, min(320, width - 48)))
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
                                                ? AnyShapeStyle(AetherTheme.accent)
                                                : AnyShapeStyle(Color.white.opacity(0.15)),
                                                in: RoundedRectangle(cornerRadius: AetherTheme.Radius.m))
                                    .foregroundStyle(.white)
                                    .id("ep-\(idx)")
                                }
                            }
                        case "variants":
                            ForEach(Array(variantLabels.enumerated()), id: \.offset) { idx, label in
                                panelRow(label, selected: idx == currentVariant) {
                                    closePanel()
                                    onSelectVariant?(idx)
                                }
                            }
                        case "kernel":
                            ForEach([("auto", "自动"), ("aether", "Aether"), ("fsplayer", "FSPlayer"), ("avplayer", "系统原生")], id: \.0) { value, label in
                                panelRow(label, selected: currentKernel == value) {
                                    closePanel()
                                    // 同值不上报不 stop：宿主 kernel 不变视图不重建，停引擎画面死住；
                                    // auto 态 currentKernel=="auto"，点 Aether 非同值仍上报钉回
                                    if value != currentKernel { switchKernel(value) }
                                }
                            }
                        case "skip":
                            let showKey = title.components(separatedBy: "·").first?
                                .trimmingCharacters(in: .whitespaces) ?? title
                            let introMark = UserDefaults.standard.integer(forKey: "skipIntro." + showKey)
                            if introMark > 0 {
                                Button("立即跳过片头（跳到 \(introMark / 60):\(String(format: "%02d", introMark % 60))）") {
                                    seekAndResume(Double(introMark))
                                    closePanel()
                                }.foregroundStyle(.white)
                            }
                            Button("片头（记当前帧）") { onMarkIntro?(pos); closePanel() }
                                .foregroundStyle(.white)
                            Button("片尾（记当前帧）") { onMarkOutro?(max(dur - pos, 0)); closePanel() }
                                .foregroundStyle(.white)
                            Button("重置") { onResetSkip?(); closePanel() }
                                .foregroundStyle(.white)
                        case "tracks":
                            tracksPanel(section: "all")
                        case "audio":
                            tracksPanel(section: "audio")
                        case "subtitle":
                            tracksPanel(section: "subtitle")
                        case "danmaku":
                            Toggle("弹幕开关", isOn: Binding(get: { danmakuOn },
                                                            set: { onToggleDanmaku?($0) }))
                                .foregroundStyle(.white)
                            Text("当前弹幕 \(danmakuCount) 条").font(.caption)
                                .foregroundStyle(.white.opacity(0.7))
                            Text("字号/搜索/导入在宿主弹幕面板；本页开关与宿主同状态。")
                                .font(.caption).foregroundStyle(.white.opacity(0.6))
                        default:
                            tracksPanel(section: "all")
        }
    }


    // FEAT-06/07 tracks 面板：与 Native TracksPanel 同规格（SidePanel 内列表+勾选）。
    // 轨列表直读 engine 公开属性；勾选读本地镜像（暂停时也立即刷新，见镜像声明处），
    // 选中调 select*/clearSubtitle 真生效。
    // remoteBypass（远程 HLS 直开）音轨由 AVPlayer 持有、selectAudioTrack 被引擎忽略，
    // 该形态音轨只列不选并明说，纯 Text 行不加假按钮；字幕在 bypass 走 media selection 照常可选。
    @ViewBuilder
    private func tracksPanel(section: String) -> some View {
        if let engine {
            let activeSubtitle = subtitleMirrorSet ? subtitleMirror : engine.activeSubtitleTrackIndex
            let activeAudio = audioMirrorSet ? audioMirror : engine.activeAudioTrackIndex
            if section != "audio" {
            Text("字幕").font(.subheadline.bold()).foregroundStyle(.white)
            if engine.subtitleTracks.isEmpty {
                Text(externalSubtitles.isEmpty
                     ? "源文件无内嵌字幕轨，模块也未提供外挂字幕"
                     : "外挂字幕已提供 \(externalSubtitles.count) 条，引擎尚未列出（加载中或地址不可达）")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            panelRow("关闭字幕", selected: activeSubtitle == nil
                     && (subtitleMirrorSet || !engine.isSubtitleActive)) {
                subtitleMirror = nil
                subtitleMirrorSet = true
                engine.clearSubtitle()
            }
            ForEach(engine.subtitleTracks, id: \.id) { track in
                panelRow(trackLabel(track), selected: activeSubtitle == track.id) {
                    subtitleMirror = track.id
                    subtitleMirrorSet = true
                    engine.selectSubtitleTrack(index: track.id)
                }
            }
            if engine.isLoadingSubtitles {
                Text("字幕加载中…").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            }
            if section != "subtitle" {
            Text("音轨").font(.subheadline.bold()).foregroundStyle(.white)
                .padding(.top, section == "all" ? 8 : 0)
            if engine.audioTracks.isEmpty {
                Text("无可选音轨").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            if engine.videoRoute == .remoteBypass {
                ForEach(engine.audioTracks, id: \.id) { track in
                    panelInfoRow(trackLabel(track), selected: activeAudio == track.id)
                }
                Text("远程 HLS 直开形态音轨由系统选择，此处仅显示。")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
            } else {
                ForEach(engine.audioTracks, id: \.id) { track in
                    panelRow(trackLabel(track), selected: activeAudio == track.id) {
                        audioMirror = track.id
                        audioMirrorSet = true
                        engine.selectAudioTrack(index: track.id)
                    }
                }
            }
            }
        } else {
            Text("引擎未就绪").font(.caption).foregroundStyle(.white.opacity(0.6))
        }
    }

    // 只读行（remoteBypass 音轨）：纯 Text 无 Button，不冒充可点。
    private func panelInfoRow(_ label: String, selected: Bool) -> some View {
        HStack {
            Text(label).foregroundStyle(.white.opacity(0.75))
            Spacer()
            if selected {
                Image(systemName: "checkmark").foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(12)
        .background(selected ? AetherTheme.accent.opacity(0.55) : Color.white.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: AetherTheme.Radius.m))
    }

    private func trackLabel(_ track: TrackInfo) -> String {
        var parts = [track.name]
        if let language = track.language, !language.isEmpty,
           !track.name.localizedCaseInsensitiveContains(language) {
            parts.append(language)
        }
        if !track.codec.isEmpty { parts.append(track.codec) }
        if track.channels > 0 { parts.append("\(track.channels)ch") }
        if track.isForced { parts.append("强制") }
        if track.isExternal { parts.append("外挂") }
        return parts.joined(separator: " · ")
    }

    // FEAT-06 cue overlay：宿主绘制责任（Examples/README 明示 host paints）。
    // 文本 cue 底部居中黑底白字；位图 cue 按 position 归一化坐标贴图。
    // isNativelyRenderedSubtitle 轨由 AVPlayer 自己画，cue 不进 subtitleCues，不会双画。
    @ViewBuilder
    private func subtitleOverlay(width: CGFloat, height: CGFloat) -> some View {
        if let engine, engine.isSubtitleActive {
            let active = engine.subtitleCues.filter { cueTime >= $0.startTime && cueTime < $0.endTime }
            ZStack {
                ForEach(active) { cue in
                    switch cue.body {
                    case .text, .richText:
                        if let text = cue.text, !text.isEmpty {
                            VStack {
                                Spacer()
                                Text(text)
                                    .font(.system(size: PlayerPrefs.subtitleFontSize, weight: .semibold))
                                    .foregroundStyle(PlayerPrefs.subtitleColor)
                                    .shadow(color: PlayerPrefs.subtitleOutline ? .black : .clear, radius: 2)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 10).padding(.vertical, 4)
                                    .background(Color.black.opacity(PlayerPrefs.subtitleBackground),
                                                in: RoundedRectangle(cornerRadius: AetherTheme.Radius.s))
                                    .padding(.horizontal, 24)
                                    .padding(.bottom, PlayerPrefs.subtitleBottom)
                            }
                            .frame(width: width, height: height, alignment: .bottom)
                        }
                    case .image(let image):
                        Image(decorative: image.cgImage, scale: 1)
                            .resizable()
                            .frame(width: max(1, image.position.width * width),
                                   height: max(1, image.position.height * height))
                            .position(x: image.position.midX * width,
                                      y: image.position.midY * height)
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }

    private func panelRow(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label).foregroundStyle(.white)
                Spacer()
                if selected {
                    Image(systemName: "checkmark").foregroundStyle(.white)
                }
            }
            .padding(12)
            .background(selected ? AetherTheme.accent : Color.white.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: AetherTheme.Radius.m))
        }
    }

    // 视频信息 overlay（照映匣）：引擎只暴露分辨率与音轨 codec/声道，
    // 帧率/码率/下载拿不到就不显示那一行/那一项，不编
    private var infoOverlayLines: [(icon: String, text: String)] {
        // 照映匣三行：编码·分辨率·帧率 / 音频·采样·声道 / 码率·下载
        // 引擎只给分辨率与音轨 codec/声道，其余旁路探流补（StreamProbe）
        var lines: [(icon: String, text: String)] = []
        if let v = PlaybackInfoFormat.join([
            PlaybackInfoFormat.codecDisplay(probeInfo?.videoCodec),
            PlaybackInfoFormat.resolution(videoSize),
            probeInfo?.frameRate.map { String(format: "%.0f fps", $0) },
        ]) { lines.append((icon: "film", text: v)) }
        if let engine {
            let activeAudio = audioMirrorSet ? audioMirror : engine.activeAudioTrackIndex
            if let track = engine.audioTracks.first(where: { $0.id == activeAudio }),
               let v = PlaybackInfoFormat.join([
                   PlaybackInfoFormat.codecDisplay(track.codec),
                   probeInfo?.audioSampleRate.map { String(format: "%.1f kHz", $0 / 1000) },
                   PlaybackInfoFormat.channels(track.channels),
               ]) {
                lines.append((icon: "waveform", text: v))
            }
        }
        if let probeInfo,
           let v = PlaybackInfoFormat.join([
               PlaybackInfoFormat.bitrate(probeInfo.bitrate).map { "码率 \($0)" },
               PlaybackInfoFormat.speed(probeInfo.downloadSpeed).map { "下载 \($0)" },
           ]) { lines.append((icon: "gauge.with.dots.needle.33percent", text: v)) }
        return lines
    }


    private func panelTitle(_ kind: String) -> String {
        switch kind {
        case "episodes": return "选集"
        case "variants": return "清晰度"
        case "kernel": return "内核"
        case "skip": return "跳过片头 / 片尾"
        case "audio": return "音轨"
        case "subtitle": return "字幕"
        case "danmaku": return "弹幕"
        case "tracks": return "字幕 / 音轨"
        case "settings": return "设置"
        default: return "播放信息"
        }
    }

    private func glassButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            PlayerChromeIconLabel(icon: icon)
        }
    }

    @MainActor private func loadCurrent() async {
        let gen = resetForLoad(url)
        if engine == nil {
            do { engine = try AetherEngine() } catch {
                // 引擎 init 失败与 phase error 同口径：自动降重封装，不困死失败页
                if onKernel != nil { fallbackToRemux() }
                else { failed = true; failMsg = String(describing: error) }
                return
            }
        }
        guard let engine else { return }
        let bufSec = UserDefaults.standard.object(forKey: "settings.bufferSeconds") as? Double ?? 60
        // PiP/后台音频前提：playback 类别（Info.plist 已有 UIBackgroundModes audio）
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        do {
            let extSubs = externalSubtitles.map { sub in
                ExternalSubtitleTrack(url: sub.url, name: sub.label,
                                      httpHeaders: sub.headers,
                                      formatHint: ["srt", "ass", "ssa", "vtt"].contains(sub.url.pathExtension.lowercased())
                                          ? sub.url.pathExtension.lowercased() : nil)
            }
            try await engine.load(url: url, options: .init(httpHeaders: headers, isLive: isLive,
                                                            externalSubtitles: extSubs,
                                                            forwardBufferSegments: max(1, Int(bufSec / 4))))
            guard gen == loadGeneration, loadingURL == url else { return }
            readyURL = url
            engine.setRate(rate)
            // 有续播点先定位再出声：pollLoop seek 落地后才 play，
            // 旧版这里立即 play，0 秒先播一点再跳（大老板截图 0:00→0:51）
            let resumeTarget = (resumeURL == url && resumeStartAt > 5) ? resumeStartAt : startAt
            if isLive || resumeTarget <= 5 {
                engine.play()
            } else {
                playing = false
            }
            applyGravity()
            applyRemoteBuffer(engine)
        } catch {
            guard gen == loadGeneration else { return }
            // load 抛错与 phase error 同口径：自动降重封装（只降一次），无回调才显失败页
            if onKernel != nil && !fellBack { fallbackToRemux() }
            else { failed = true; failMsg = String(describing: error) }
        }
    }
    // 自动回退统一入口：超时/stalled/error/load 抛错/init 失败都走这里，只降一次防环
    // 自动回退：Aether 黑屏/失败直达 FSPlayer（怪封装真机已验，含直播 FLV）；
    // 宿主 onAutoFailure 按 URL 防环（FS 已失败过则改降重封装/AV），
    // 未接宿主时旧路降重封装、直播落错误页（片A P0 不自动进重封装）。
    @MainActor private func fallbackToRemux() {
        guard !fellBack else { return }
        fellBack = true
        if let onAutoFailure {
            invalidateLoad()
            closedExplicitly = true
            AetherPiPSession.shared.teardown()
            engine?.stop()
            onAutoFailure()
            return
        }
        if isLive {
            invalidateLoad()
            engine?.stop()
            failed = true
            failMsg = "直播播放中断，可重试或手动切 FSPlayer/原生"
            return
        }
        invalidateLoad()
        closedExplicitly = true
        AetherPiPSession.shared.teardown()
        engine?.stop()
        onKernel?("fsplayer")
    }
    // 缓冲替代路（BUG-12，上游 7.83.1 源码核实）：远程 HLS 点播被引擎 reroute 到
    // nativeRemoteHLS bypass（PlayerState.swift nativeRemoteHLS 注释 AE#154），
    // forwardBufferSegments 在该路被忽略（同文件 forwardBufferSegments 注释明说），
    // LoadOptions 也没有映射 preferredForwardBufferDuration 的字段（bypass 内部传 0
    // 系统自适应，AetherEngine+Loading.swift）。替代路：videoRoute 公开可判，
    // 只在 .remoteBypass 时经公开 nativePlayerLayer 给当前 AVPlayerItem 设
    // preferredForwardBufferDuration=设置秒数；loopback 路不动上游 4 秒 cadence
    // （其缓冲由 forwardBufferSegments 管），直播不动（大缓冲会追直播边缘，见上游注释）。
    @MainActor private func applyRemoteBuffer(_ engine: AetherEngine) {
        guard !isLive, engine.videoRoute == .remoteBypass,
              let item = engine.nativePlayerLayer?.player?.currentItem else { return }
        let bufSec = UserDefaults.standard.object(forKey: "settings.bufferSeconds") as? Double ?? 60
        let target = max(0, min(bufSec, 15)) // 起播低缓冲，防等满设置秒数
        if item.preferredForwardBufferDuration != target {
            item.preferredForwardBufferDuration = target
            item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        }
    }
    @MainActor private func applyGravity() {
        // 照映匣：显式比例拉伸进盒；原始比例按填充档（适应/填满/拉伸）
        engine?.nativePlayerLayer?.videoGravity = aspectMode != 0 ? .resize
            : fillMode == 1 ? .resizeAspectFill : fillMode == 2 ? .resize : .resizeAspect
    }
    // 软件渲染路缩放变换：画面内容默认按比例适配进盒。
    // 填满=等比放大裁切；拉伸/显式比例=非等比拉满盒。native 路 gravity 已做，不叠加。
    // 视频尺寸未知时按 16:9 估。
    private func pictureScale(container: CGSize, engine: AetherEngine) -> (x: CGFloat, y: CGFloat) {
        guard engine.nativePlayerLayer == nil, container.width > 0, container.height > 0
        else { return (1, 1) }
        let videoAspect: CGFloat = videoSize.width > 0 && videoSize.height > 0
            ? videoSize.width / videoSize.height : 16.0 / 9.0
        // 内容适配进容器后的尺寸（显式比例的 cover 放大由 coverScale 另乘）
        var cw = container.width, ch = cw / videoAspect
        if ch > container.height { ch = container.height; cw = ch * videoAspect }
        guard cw > 0, ch > 0 else { return (1, 1) }
        if aspectMode != 0 || fillMode == 2 {
            return (container.width / cw, container.height / ch)
        }
        if fillMode == 1 {
            let s = min(2, max(container.width / cw, container.height / ch))
            return (s, s)
        }
        return (1, 1)
    }
    private var autoPiPEnabled: Bool {
        // 后台声音与自动 PiP 互斥
        (UserDefaults.standard.object(forKey: "settings.autoPiP") as? Bool ?? true)
            && !PlayerPrefs.backgroundSound
    }
    // 每个 URL 一套播放状态；倍速是用户偏好，不随 URL 重置。
    @MainActor private func resetForLoad(_ target: URL) -> Int {
        loadGeneration += 1
        loadingURL = target
        readyURL = nil
        didStart = false
        didEnd = false
        didSkipOutro = false
        failed = false
        failMsg = ""
        playing = true
        wantsPlayback = true
        showControls = true
        panel = nil
        scrubTime = nil
        pos = startAt > 5 ? startAt : 0
        dur = 0
        scrubbing = false; lastSeekEnd = Date()
        seekGeneration += 1; seekInFlight = false; resumeSeekAnchored = false; resumeBlindSeekDone = false
        loadStart = Date()
        sawPlaying = false
        fellBack = false
        stalledSince = nil
        lastWatchPos = 0
        lastPosAdvance = Date()
        reportedVideoSize = false
        videoSize = .zero
        lastSentSecond = -1
        pollTick = 0
        closedExplicitly = false
        pipReady = false
        subtitleMirror = nil
        subtitleMirrorSet = false
        audioMirror = nil
        audioMirrorSet = false
        scheduleHide()
        return loadGeneration
    }
    @MainActor private func invalidateLoad() {
        loadGeneration += 1
        loadingURL = nil
        readyURL = nil
    }
    @MainActor private func close() {
        // 内嵌全屏点X：只退回内嵌继续播，不停引擎/不拆PiP/不释放静音
        if closeExitsFullscreenOnly { onClose(); return }
        invalidateLoad()
        closedExplicitly = true
        AetherPiPSession.shared.teardown()
        engine?.stop()
        onClose()
    }
    // 双击分区自定义（左<33%/中/右>67%）
    private func handleDoubleTap(x: CGFloat, width: CGFloat) {
        switch PlayerGesturePrefs.doubleTapAction(x: x, width: width) {
        case "seekBack", "seekForward":
            guard !isLive, dur > 0, let engine else { return }
            let back = PlayerGesturePrefs.doubleTapAction(x: x, width: width) == "seekBack"
            let target = min(max(pos + Double(back ? -seekSeconds : seekSeconds), 0), dur)
            seekAndResume(target)
            showSeekHint("\(back ? "-" : "+")\(seekSeconds)s  \(fmt(target)) / \(fmt(dur))", held: false)
        case "fullscreen":
            onFullscreen()
        case "off":
            break
        default:
            togglePlay()
        }
    }

    private func endLongPress() {
        guard let prev = rateBeforeLongPress else { return }
        rateBeforeLongPress = nil
        rate = prev
        engine?.setRate(prev)
        clearSeekHint()
    }
    private func showSeekHint(_ text: String, held: Bool) {
        seekHintText = text; seekHintHeld = held; seekHintGen += 1
    }
    private func clearSeekHint() {
        seekHintText = nil; seekHintHeld = false; seekHintGen += 1
    }
    /// 松手：重启消失计时（替代旧裸 0.6s 定时器，无 token 会误清新提示）
    private func releaseSeekHint() {
        seekHintHeld = false; seekHintGen += 1
    }

    @MainActor private func togglePlay() {
        if playing { wantsPlayback = false; resumeTask?.cancel(); engine?.pause(); playing = false }
        else {
            wantsPlayback = true
            // 失败态点播放真重建（旧版只 engine.play()，死引擎静默无响应）
            var isError = false
            if let engine, case .error = engine.playbackPhase { isError = true }
            if isError || failed {
                failed = false
                resumeStartAt = isLive ? 0 : pos
                resumeURL = url
                loadAttempt += 1
            } else { engine?.play() }
            playing = true; scheduleHide()
        }
    }
    // MARK: 外界干扰恢复（BUG-21）
    @MainActor private func handleInterruptionBegan(pauseNow: Bool) {
        interrupted = true
        if resumeSnapshot == nil {
            resumeSnapshot = (position: pos, wasPlaying: wantsPlayback)
        }
        // 来电/拔耳机真暂停；切后台/断网不强制停（PiP/后台音频不能杀）
        if pauseNow { engine?.pause(); playing = false }
    }
    @MainActor private func attemptResume() {
        interrupted = false
        guard wantsPlayback, let snapshot = resumeSnapshot, snapshot.wasPlaying else {
            resumeSnapshot = nil
            return
        }
        resumeSnapshot = nil
        resumeTask?.cancel()
        resumeTask = Task { @MainActor in
            // 退避：立刻/1s/2s/4s，每轮查 phase，播起来停；
            // 引擎已死/error 走 loadAttempt 真重建（同 URL 同头，位置续快照）。
            // 现铸新 URL 需宿主 resolve 回调，现行接线没有——令牌真过期重建
            // 仍失败时错误页重试/切重封装兜底，不假装能现铸（边界）。
            for delay in [0.0, 1.0, 2.0, 4.0] {
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                if Task.isCancelled || !wantsPlayback { return }
                guard let engine else { return }
                if engine.playbackPhase == .playing {
                    // 黑屏假阳性：phase=playing 但进度不推进（切后台 Metal 层失效），
                    // 验 2.5 秒推进，不推进走下面 seek+play/重建，不直接 return
                    let before = engine.currentTime
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    if Task.isCancelled || !wantsPlayback { return }
                    if engine.playbackPhase == .playing && abs(engine.currentTime - before) > 0.5 {
                        playing = true; return
                    }
                }
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try? AVAudioSession.sharedInstance().setActive(true)
                var isError = false
                if case .error = engine.playbackPhase { isError = true }
                if isError || failed {
                    failed = false
                    resumeStartAt = isLive ? 0 : snapshot.position
                    resumeURL = url
                    loadAttempt += 1
                } else {
                    if !isLive && pos < snapshot.position - 2 {
                        seekAndResume(snapshot.position)
                    } else {
                        engine.play()
                        playing = true
                    }
                }
                let beforePlay = engine.currentTime
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if Task.isCancelled { return }
                // loading/rebuffering/stalled/黑屏假 playing 不算恢复成功，继续退避
                if engine.playbackPhase == .playing && abs(engine.currentTime - beforePlay) > 0.5 { return }
                if engine.playbackPhase == .playing {
                    // 仍黑屏冻结：真重建续快照位
                    resumeStartAt = isLive ? 0 : snapshot.position
                    resumeURL = url
                    loadAttempt += 1
                    return
                }
            }
            if wantsPlayback && engine?.playbackPhase != .playing {
                failed = true
                failMsg = "恢复播放失败，可重试或切 FSPlayer"
                playing = false
            }
        }
    }

    // 失败页全内核切换：当前标明、已试失败标灰不可点、其余逐个可切
    @ViewBuilder private func kernelSwitchRow(current: String) -> some View {
        VStack(spacing: 6) {
            Text("切换内核").font(.caption).foregroundStyle(.white.opacity(0.7))
            HStack(spacing: 8) {
                ForEach([("aether", "Aether"), ("fsplayer", "FSPlayer"),
                         ("avplayer", "系统原生")], id: \.0) { value, label in
                    let isCurrent = value == current
                    let triedFailed = effectiveFailedKernels.contains(value) || isCurrent
                    Button {
                        if !triedFailed { switchKernel(value) }
                    } label: {
                        VStack(spacing: 2) {
                            Text(label).font(.footnote.bold())
                            Text(isCurrent ? "当前·失败" : (triedFailed ? "已试失败" : "切换"))
                                .font(.caption2)
                        }
                        .foregroundStyle(triedFailed ? .white.opacity(0.35) : .white)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(triedFailed ? Color.white.opacity(0.06)
                                                : Color.white.opacity(0.18),
                                    in: RoundedRectangle(cornerRadius: 10))
                    }
                    .disabled(triedFailed)
                }
            }
        }
    }

    @MainActor private func switchKernel(_ k: String) {
        guard k != currentKernel else { return }
        invalidateLoad()
        closedExplicitly = true
        AetherPiPSession.shared.teardown()
        engine?.stop()
        onKernel?(k)
    }
    @MainActor private func pokeControls() {
        if showControls { scheduleHide() }
    }
    @MainActor private func scheduleHide() {
        hideTask?.cancel()
        // 自动隐藏秒数读设置 controlHide（与 Native 同 key 同默认 5，旧版写死 4 秒）
        let seconds = UserDefaults.standard.object(forKey: "controlHide") as? Int ?? 5
        hideTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(2, seconds)) * 1_000_000_000)
            // 暂停/拖动/面板/倍速浮层打开时不自动隐藏（两页同守卫）
            if !Task.isCancelled && playing && !scrubbing && panel == nil && !showSettingsSheet {
                withAnimation(AetherTheme.Motion.base) { showControls = false }
            }
        }
    }
    // PiP 双路：软件路径用 softwarePiPSource 造 controller，native 路径用 nativePlayerLayer。
    // source/layer 换了（切集重载）就重建；canStartAutomatically 覆盖切后台自动小窗。
    @MainActor private func ensurePiP(_ engine: AetherEngine) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { pipReady = false; return }
        let session = AetherPiPSession.shared
        // 活跃小窗属于别的 engine（旧页）不能当本页 PiP 就绪直接返回：先接管停旧，
        // 再为本页 engine 重建 controller；同 engine 活跃小窗照常保留。
        if let owner = session.engine, owner !== engine { session.teardown() }
        if session.controller?.isPictureInPictureActive == true { pipReady = true; return }
        if let source = engine.softwarePiPSource {
            let id = ObjectIdentifier(source)
            if session.sourceID != id || session.controller == nil {
                session.controller = source.makePictureInPictureController()
                session.sourceID = id
                session.engine = engine
                session.controller?.delegate = session
                session.controller?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
            }
        } else if let layer = engine.nativePlayerLayer {
            let id = ObjectIdentifier(layer)
            if session.sourceID != id || session.controller == nil {
                session.controller = AVPictureInPictureController(playerLayer: layer)
                session.sourceID = id
                session.engine = engine
                session.controller?.delegate = session
                session.controller?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
            }
        }
        // source/layer 都没了时旧 controller 是死的，不显 PiP 入口（不加假按钮）
        pipReady = session.controller != nil && (engine.softwarePiPSource != nil || engine.nativePlayerLayer != nil)
        session.controller?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
        applyGravity()  // nativePlayerLayer 可能 load 后才出现，轮询 ensurePiP 时补设
    }
    private func fmt(_ s: Double) -> String {
        let t = Int(s.isFinite ? max(s, 0) : 0)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

// 跨内核接管：Native/重封装新页开播前停 Aether 旧小窗，防两内核双播。
// 调用方在主线程（播放页 onAppear/load）同步停；非主线程转主队列异步停。
public func stopAetherPiPSession() {
    if Thread.isMainThread {
        MainActor.assumeIsolated { AetherPiPSession.shared.teardown() }
    } else {
        DispatchQueue.main.async { MainActor.assumeIsolated { AetherPiPSession.shared.teardown() } }
    }
}

@MainActor public func makeAetherTrialView(url: URL, headers: [String: String], onClose: @escaping () -> Void = {}, onFullscreen: @escaping () -> Void = {},
                                title: String = "", episodeNames: [String] = [], currentEpisode: Int = 0,
                                onSelectEpisode: ((Int) -> Void)? = nil, variantLabels: [String] = [],
                                currentVariant: Int = 0, onSelectVariant: ((Int) -> Void)? = nil,
                                onNext: (() -> Void)? = nil, onPrev: (() -> Void)? = nil, isLive: Bool = false, currentKernel: String = "aether",
                                danmakuOn: Bool = true, danmakuCount: Int = 0, onToggleDanmaku: ((Bool) -> Void)? = nil,
                                onOpenDanmakuPanel: (() -> Void)? = nil,
                                externalSubtitles: [AetherExternalSubtitle] = [],
                                onKernel: ((String) -> Void)? = nil, onAutoFailure: (() -> Void)? = nil, onTime: ((Double) -> Void)? = nil, onPlayingChange: ((Bool) -> Void)? = nil, onVideoSize: ((CGSize) -> Void)? = nil, startAt: Double = 0,
                                onMarkIntro: ((Double) -> Void)? = nil, onMarkOutro: ((Double) -> Void)? = nil, onResetSkip: (() -> Void)? = nil, skipOutro: Double = 0, failedKernels: [String] = [], inline: Bool = false, closeExitsFullscreenOnly: Bool = false,
                                isFavorite: Bool? = nil, onToggleFavorite: (() -> Void)? = nil,
                                controlsSource: UUID? = nil) -> AnyView {
    var v = AetherTrialView(url: url, headers: headers)
    v.onClose = onClose
    v.onFullscreen = onFullscreen
    v.title = title
    v.episodeNames = episodeNames
    v.currentEpisode = currentEpisode
    v.onSelectEpisode = onSelectEpisode
    v.variantLabels = variantLabels
    v.currentVariant = currentVariant
    v.onSelectVariant = onSelectVariant
    v.onNext = onNext
    v.onPrev = onPrev
    v.isLive = isLive
    v.currentKernel = currentKernel
    v.danmakuOn = danmakuOn
    v.danmakuCount = danmakuCount
    v.onToggleDanmaku = onToggleDanmaku
    v.onOpenDanmakuPanel = onOpenDanmakuPanel
    v.externalSubtitles = externalSubtitles
    v.onKernel = onKernel
    v.onAutoFailure = onAutoFailure
    v.onTime = onTime
    v.onPlayingChange = onPlayingChange
    v.onVideoSize = onVideoSize
    v.startAt = startAt
    v.onMarkIntro = onMarkIntro
    v.onMarkOutro = onMarkOutro
    v.onResetSkip = onResetSkip
    v.skipOutro = skipOutro
    v.failedKernels = failedKernels
    v.inline = inline
    v.closeExitsFullscreenOnly = closeExitsFullscreenOnly
    v.isFavorite = isFavorite
    v.onToggleFavorite = onToggleFavorite
    v.controlsSource = controlsSource
    return AnyView(v)
}


// 系统音量（引擎无音量 API）：MPVolumeView 隐藏挂窗，滑杆设系统音量
@MainActor enum AetherSystemVolume {
    private static var volumeView: MPVolumeView?
    static func set(_ value: Float) {
            if volumeView == nil {
                let v = MPVolumeView(frame: CGRect(x: -200, y: -200, width: 120, height: 24))
                v.alpha = 0.01
                v.isUserInteractionEnabled = false
                UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first?.windows.first?.addSubview(v)
                volumeView = v
            }
            volumeView?.layoutIfNeeded()
            let apply = {
                if let slider = volumeView?.subviews.compactMap({ $0 as? UISlider }).first {
                    slider.value = value
                    slider.sendActions(for: .valueChanged)
                }
            }
            apply()
            // 首挂时滑杆子视图可能未建，稍后补设一次
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 80_000_000)
                apply()
            }
    }
}

/// AirPlay 路由钮（Aether 独立 framework，自带一份）：小尺寸无底框。
/// Aether remoteBypass 路是 AVPlayer 可投；软解渲染路只有音频路由，真机验。
struct AetherAirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.activeTintColor = .systemBlue
        v.prioritizesVideoDevices = true
        v.backgroundColor = .clear
        return v
    }
    func updateUIView(_ v: AVRoutePickerView, context: Context) {}
}
