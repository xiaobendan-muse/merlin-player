import AVFoundation
import MediaPlayer
import SwiftUI
import UIKit
@_implementationOnly import FSPlayer

// FSPlayer 隔离层（同 AetherKit 形态）：App 侧只见工厂函数，
// FSPlayer 的 FFmpeg 与 Aether 改名库分 framework 共存。真机已验看剧AI海外线可播（2026-12-19）。
// 控制层与 Aether 同规格：顶栏一行/中央56/底栏进度+pill固定顺序/五面板同 SidePanel/
// 手势同阈值/自动隐藏同守卫。API 全部对照 FSPlayer 1.1.5 头文件
// （FSMediaPlayback.h/FSPlayer.h/FSMonitor.h，IPA 内 Headers 实查）：
// playbackRate/scalingMode/naturalSize/loadThenActiveSubtitle/loadSubtitlesOnly/
// exchangeSelectedStream/closeCurrentStream/monitor.mediaMeta/PiP 五件套/通知。
public struct FSExternalSubtitle {
    public var url: URL
    public var label: String?
    public var headers: [String: String]?
    public init(url: URL, label: String? = nil, headers: [String: String]? = nil) {
        self.url = url; self.label = label; self.headers = headers
    }
}

@MainActor public func makeFSPlayerTrialView(
    url: URL, headers: [String: String],
    onClose: @escaping () -> Void = {},
    onFullscreen: @escaping () -> Void = {},
    title: String = "",
    episodeNames: [String] = [], currentEpisode: Int = 0,
    onSelectEpisode: ((Int) -> Void)? = nil,
    variantLabels: [String] = [], currentVariant: Int = 0,
    onSelectVariant: ((Int) -> Void)? = nil,
    onNext: (() -> Void)? = nil,
    onPrev: (() -> Void)? = nil,
    isLive: Bool = false, currentKernel: String = "fsplayer",
    danmakuOn: Bool = true, danmakuCount: Int = 0,
    onToggleDanmaku: ((Bool) -> Void)? = nil,
    onOpenDanmakuPanel: (() -> Void)? = nil,
    externalSubtitles: [FSExternalSubtitle] = [],
    onKernel: @escaping (String) -> Void,
    onTime: @escaping (Double) -> Void,
    onPlayingChange: @escaping (Bool) -> Void = { _ in },
    onVideoSize: ((CGSize) -> Void)? = nil,
    startAt: Double = 0,
    onMarkIntro: ((Double) -> Void)? = nil,
    onMarkOutro: ((Double) -> Void)? = nil,
    onResetSkip: (() -> Void)? = nil,
    skipOutro: Double = 0,
    // 自动回退出口：宿主按 URL 防环后才传入；nil 时失败落错误页手动选，不静默换内核
    failedKernels: [String] = [],
    onFailure: ((String) -> Void)? = nil,
    inline: Bool = false,
    closeExitsFullscreenOnly: Bool = false,
    isFavorite: Bool? = nil,
    onToggleFavorite: (() -> Void)? = nil,
    decryptKey: String? = nil
) -> AnyView {
    var v = FSPlayerTrialView(url: url, headers: headers, title: title, isLive: isLive,
                              startAt: startAt, onClose: onClose, onKernel: onKernel, onTime: onTime,
                              onPlayingChange: onPlayingChange)
    v.onFullscreen = onFullscreen
    v.episodeNames = episodeNames; v.currentEpisode = currentEpisode
    v.onSelectEpisode = onSelectEpisode
    v.variantLabels = variantLabels; v.currentVariant = currentVariant
    v.onSelectVariant = onSelectVariant
    v.onNext = onNext; v.onPrev = onPrev; v.currentKernel = currentKernel
    v.danmakuOn = danmakuOn; v.danmakuCount = danmakuCount
    v.onToggleDanmaku = onToggleDanmaku; v.onOpenDanmakuPanel = onOpenDanmakuPanel
    v.externalSubtitles = externalSubtitles
    v.onVideoSize = onVideoSize
    v.onMarkIntro = onMarkIntro; v.onMarkOutro = onMarkOutro; v.onResetSkip = onResetSkip
    v.skipOutro = skipOutro; v.onFailure = onFailure; v.failedKernels = failedKernels; v.inline = inline; v.closeExitsFullscreenOnly = closeExitsFullscreenOnly
    v.isFavorite = isFavorite; v.onToggleFavorite = onToggleFavorite; v.decryptKey = decryptKey
    return AnyView(v)
}

private enum FSTheme {
    static let accent = Color(red: 0.55, green: 0.36, blue: 0.96)
    static let accentSoft = Color(red: 0.55, green: 0.36, blue: 0.96).opacity(0.25)
    static let live = Color.red
    enum Radius { static let m: CGFloat = 12; static let l: CGFloat = 16 }
    enum Space { static let s: CGFloat = 8; static let m: CGFloat = 16 }
    enum Motion {
        static let base = Animation.easeInOut(duration: 0.25)
        static let drawer = Animation.easeInOut(duration: 0.3)
        static let fast = Animation.easeInOut(duration: 0.15)
    }
}

private struct FSPressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct FSTrack: Identifiable {
    var id: Int          // stream_idx，exchangeSelectedStream 入参
    var type: String     // audio / timedtext / video
    var label: String
}

private final class FSPlayerHolder {
    var player: FSPlayer?
    var contentURLString: String?
    func shutdown() {
        player?.stop()
        player?.shutdown()
        player = nil
        contentURLString = nil
    }
}

// PiP 期间视图消失不杀播放器：静态持有，退出 PiP/关闭时释放
private enum FSPiPSession {
    static var holder: FSPlayerHolder?
    // 视图退场后小窗关闭看护：PiP 停了就停播放器+补释放静音，
    // 否则 holder 永久持有、系统音量压 0 无人恢复（2号复核）
    static func watchStop(_ h: FSPlayerHolder) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            guard holder === h else { return }
            if h.player?.isPictureInPictureActive == true {
                watchStop(h); return
            }
            h.shutdown(); holder = nil
            PlayerPrefs.releaseOrphanStartMute(source: "fsplayer") { saved in
                if AVAudioSession.sharedInstance().outputVolume <= 0.01 {
                    FSSystemVolume.set((saved ?? 0) > 0.01 ? saved! : 0.5)
                }
            }
        }
    }
}

private struct FSPlayerTrialView: View {
    let url: URL
    let headers: [String: String]
    let title: String
    let isLive: Bool
    let startAt: Double
    let onClose: () -> Void
    let onKernel: (String) -> Void
    let onTime: (Double) -> Void
    let onPlayingChange: (Bool) -> Void
    var onFullscreen: () -> Void = {}
    var episodeNames: [String] = []
    var currentEpisode: Int = 0
    var onSelectEpisode: ((Int) -> Void)? = nil
    var variantLabels: [String] = []
    var currentVariant: Int = 0
    var onSelectVariant: ((Int) -> Void)? = nil
    var onNext: (() -> Void)? = nil
    var onPrev: (() -> Void)? = nil
    var currentKernel: String = "fsplayer"
    var failedKernels: [String] = []
    // tried/failed 切集重置：同 Aether，上一集失败名单不误标本集内核行
    @State private var ignoredFailedKernels: [String] = []
    private static var lastEpisodeIdentity: String?
    private var episodeIdentity: String {
        "\(title)|\(currentEpisode)|\(url.absoluteString)"
    }
    private var effectiveFailedKernels: [String] {
        failedKernels.filter { !ignoredFailedKernels.contains($0) }
    }
    var danmakuOn: Bool = true
    var danmakuCount: Int = 0
    var onToggleDanmaku: ((Bool) -> Void)? = nil
    var onOpenDanmakuPanel: (() -> Void)? = nil
    var externalSubtitles: [FSExternalSubtitle] = []
    var onVideoSize: ((CGSize) -> Void)? = nil
    var onMarkIntro: ((Double) -> Void)? = nil
    var onMarkOutro: ((Double) -> Void)? = nil
    var onResetSkip: (() -> Void)? = nil
    var skipOutro: Double = 0
    var onFailure: ((String) -> Void)? = nil
    // 内嵌小窗：不扩安全区，顶栏留在窗内
    var inline = false
    var closeExitsFullscreenOnly = false
    var isFavorite: Bool? = nil
    var onToggleFavorite: (() -> Void)? = nil
    var decryptKey: String? = nil

    @State private var holder = FSPlayerHolder()
    @State private var playing = true
    @State private var wantsPlayback = true
    @Environment(\.scenePhase) private var scenePhase
    @State private var resumeSnapshot: Double? = nil
    @State private var resumeTask: Task<Void, Never>? = nil
    @State private var pos: Double = 0
    @State private var dur: Double = 0
    @State private var showControls = true
    // 控件显隐广播来源（本实例唯一，接收方按此隔离）
    @State private var controlsSource = UUID()
    @State private var panel: String? = nil
    // 设置面板：竖屏底部弹屏（sheet 盖详情下半屏，照映匣）、横屏右侧栏
    @State private var showSettingsSheet = false
    @State private var settingsPage: String? = nil
    @State private var timerTick = 0
    @State private var infoOverlayOn = false  // 当前屏会话态，离开即灭
    @State private var scrubTime: Double? = nil
    @State private var scrubbing = false
    @State private var lastSeekEnd = Date.distantPast
    @State private var loadStart = Date()
    // 续播定位宽限只锚首次发 seek，每轮重试不刷新 deadline
    @State private var resumeSeekAnchorTarget: Double? = nil
    @State private var lastResumeSeekAt = Date.distantPast
    @State private var seekHintText: String? = nil
    @State private var hintOnRight = false  // 手势指示对侧边，不被手指挡
    @State private var entryBrightness: CGFloat? = nil  // 进播放前亮度，退出恢复
    @State private var rate: Float = 1
    @State private var fillMode = 0
    @State private var aspectMode = 0
    @State private var failed = false
    @State private var failMsg = ""
    @State private var sawPlaying = false
    @State private var loadElapsed = 0
    @State private var reloadTick = 0
    @State private var didSeekStart = false
    @State private var didSkipOutro = false
    @State private var didEnd = false
    @State private var fellBack = false
    @State private var closedExplicitly = false
    @State private var hideTask: Task<Void, Never>? = nil
    @State private var lastPosAdvance = Date()
    @State private var lastWatchPos: Double = 0
    @State private var videoSize: CGSize = .zero
    @State private var pipSupported = false
    @State private var pipActive = false
    @State private var tracks: [FSTrack] = []
    @State private var selectedAudio: Int? = nil
    @State private var selectedSubtitle: Int? = nil
    @State private var selectedExternal: Int? = nil
    @State private var mountedExternal = false
    @AppStorage("seekSeconds") private var seekSeconds = 10
    // 手势设置（播放设置「手势」区，四内核同键）
    @AppStorage("settings.longPressRate") private var longPressRate = 2.0
    @AppStorage("settings.brightnessVolumeGesture") private var brightnessVolumeGesture = true
    @State private var rateBeforeLongPress: Float? = nil
    @State private var gestureLocked = false
    @State private var dragStartBrightness: CGFloat = 0.5
    @State private var dragStartVolume: Float = 0.5
    // 开始静音：FS 无公开静音 API，走系统音量存/恢复。切内核继承上一
    // 内核静音态不重新静音；恢复时用户已改音量不覆盖（PlayerPrefs 交接）。
    @State private var isMuted = false
    @State private var savedVolume: Float? = nil
    @State private var didApplyStartMute = false
    @State private var muteOwner = UUID().uuidString
    private func syncMuteSession() {
        PlayerPrefs.updateStartMute(owner: muteOwner, muted: isMuted,
                                    savedVolume: savedVolume, source: "fsplayer")
    }
    private func toggleMute() {
        if isMuted {
            isMuted = false
            if AVAudioSession.sharedInstance().outputVolume <= 0.01 {
                FSSystemVolume.set((savedVolume ?? 0) > 0.01 ? savedVolume! : 0.5)
            }
            savedVolume = nil
        } else {
            savedVolume = AVAudioSession.sharedInstance().outputVolume
            isMuted = true
            FSSystemVolume.set(0)
        }
        syncMuteSession()
    }
    @State private var verticalDragActive = false

    init(url: URL, headers: [String: String], title: String, isLive: Bool, startAt: Double,
         onClose: @escaping () -> Void, onKernel: @escaping (String) -> Void,
         onTime: @escaping (Double) -> Void, onPlayingChange: @escaping (Bool) -> Void) {
        self.url = url; self.headers = headers; self.title = title
        self.isLive = isLive; self.startAt = startAt
        self.onClose = onClose; self.onKernel = onKernel
        self.onTime = onTime; self.onPlayingChange = onPlayingChange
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
        // 万一视图被重建：进度先显续播位，不闪 0:00/连接源站缓冲
        _pos = State(initialValue: startAt > 5 ? startAt : 0)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                surfaceLayer(width: geo.size.width, height: geo.size.height)
                if failed { errorLayer }
                else if !sawPlaying { loadingLayer }
                if let seekHintText { seekHintLayer(seekHintText, width: geo.size.width) }
                if infoOverlayOn && !showControls {
                    PlaybackInfoOverlay(lines: infoOverlayLines)
                        .padding(.leading, 12).padding(.top, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: .topLeading)
                }
                if showControls && !gestureLocked && !failed { controlsLayer(geo: geo) }
                if pipActive {
                    PiPPlaceholderView { holder.player?.stopPictureInPicture() }
                        .zIndex(25)
                }
                if gestureLocked {
                    GestureLockOverlay { gestureLocked = false; showControls = true; scheduleHide() }
                        .zIndex(30)
                }
                if let panel {
                    panelView(panel, width: geo.size.width)
                        .zIndex(20)
                }
            }
            .animation(FSTheme.Motion.base, value: showControls)
            .onChange(of: showControls) { _, v in
                PlayerPrefs.postControlsVisible(source: controlsSource, visible: v)
            }
            .animation(FSTheme.Motion.drawer, value: panel)
            .animation(FSTheme.Motion.fast, value: seekHintText)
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
        // 倍速/选集在底部设置面板内（与弹幕/字幕同面板，2026-12-21 定版）
        .onAppear {
            scheduleHide()
            if let saved = PlayerPrefs.savedShowRate(title: title) {
                rate = Float(saved)
            }
            if !didApplyStartMute {
                didApplyStartMute = true
                if let inherited = PlayerPrefs.claimStartMute(owner: muteOwner) {
                    isMuted = inherited.muted
                    savedVolume = inherited.savedVolume
                    if inherited.muted, inherited.source == "native" {
                        savedVolume = AVAudioSession.sharedInstance().outputVolume
                        FSSystemVolume.set(0)
                    }
                    syncMuteSession()
                } else if PlayerPrefs.startsMuted && !isMuted {
                    toggleMute()
                } else {
                    syncMuteSession()
                }
            }
            if let last = Self.lastEpisodeIdentity, last != episodeIdentity {
                ignoredFailedKernels = failedKernels
            }
            Self.lastEpisodeIdentity = episodeIdentity
        }
        .onChange(of: title) { _ in
            if let saved = PlayerPrefs.savedShowRate(title: title) {
                rate = Float(saved)
                holder.player?.playbackRate = rate
            }
        }
        .onChange(of: episodeIdentity) { _ in
            // 切集（视图复用）：tried/回退/首帧/续播状态全重置，
            // 旧版 fellBack/sawPlaying/didSeekStart 残留，本集失败不再
            // 自动回退、续播定位不再发、看门狗拿上一集计时误判。
            ignoredFailedKernels = failedKernels
            Self.lastEpisodeIdentity = episodeIdentity
            fellBack = false
            sawPlaying = false
            failed = false
            failMsg = ""
            didSeekStart = false
            didEnd = false
            didSkipOutro = false
            retryResumeAt = 0
            resumeSeekAnchorTarget = nil
            loadStart = Date()
            loadElapsed = 0
            lastSeekEnd = Date()
            lastWatchPos = 0
            lastPosAdvance = Date()
            tracks = []
            selectedAudio = nil
            selectedSubtitle = nil
            selectedExternal = nil
            mountedExternal = false
            pos = startAt > 5 ? startAt : 0
            dur = 0
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .background, .inactive:
                // 后台声音开：不快照暂停，后台继续出声
                if !PlayerPrefs.backgroundSound, resumeSnapshot == nil {
                    resumeSnapshot = pos
                }
            case .active:
                // 回 App 自动恢复内嵌：停画中画回播放窗
                if holder.player?.isPictureInPictureActive == true {
                    holder.player?.stopPictureInPicture()
                }
                attemptResume()
            @unknown default: break
            }
        }
        .onAppear {
            PlayerPrefs.postControlsVisible(source: controlsSource, visible: showControls)
            if entryBrightness == nil { entryBrightness = UIScreen.main.brightness }; if didApplyStartMute { PlayerPrefs.touchStartMute(owner: muteOwner) } }
        .onChange(of: inline) { nowInline in
            if nowInline && wantsPlayback && !closedExplicitly {
                holder.player?.play(); playing = true; onPlayingChange(true)
            }
        }
        .onDisappear {
            PlayerPrefs.postControlsVisible(source: controlsSource, visible: true)
            if didApplyStartMute, holder.player?.isPictureInPictureActive != true {
                let muted = isMuted, saved = savedVolume
                PlayerPrefs.releaseStartMute(owner: muteOwner, muted: muted,
                                             savedVolume: saved, source: "fsplayer") {
                    if muted, AVAudioSession.sharedInstance().outputVolume <= 0.01 {
                        FSSystemVolume.set((saved ?? 0) > 0.01 ? saved! : 0.5)
                    }
                }
            }
            if let b = entryBrightness { UIScreen.main.brightness = b }
            hideTask?.cancel()
            // PiP 活跃时保留播放器（静态持有），其余退出即停，防退页双播/后台出声
            if holder.player?.isPictureInPictureActive == true && !closedExplicitly {
                FSPiPSession.holder = holder
                FSPiPSession.watchStop(holder)
            } else {
                holder.shutdown()
                if FSPiPSession.holder === holder { FSPiPSession.holder = nil }
                // PiP 曾活跃跳过 release 的补释放（视图已退场才到这里）
                PlayerPrefs.releaseOrphanStartMute(source: "fsplayer") { saved in
                    if AVAudioSession.sharedInstance().outputVolume <= 0.01 {
                        FSSystemVolume.set((saved ?? 0) > 0.01 ? saved! : 0.5)
                    }
                }
            }
        }
        .task { await pollLoop() }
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
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name(rawValue: NSNotification.Name.FSPlayerDidFinish.rawValue))) { note in
            handleFinish(note)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name(rawValue: NSNotification.Name.FSPlayerIsPreparedToPlay.rawValue))) { _ in
            onPrepared()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name(rawValue: NSNotification.Name.FSPlayerFirstVideoFrameRendered.rawValue))) { _ in
            sawPlaying = true
            preparePiP()
            refreshTracks()
        }
    }

    private func surfaceLayer(width: CGFloat, height: CGFloat) -> some View {
        FSPlayerSurface(holder: holder, url: url, headers: headers, isLive: isLive, startAt: startAt,
                        size: CGSize(width: width, height: height), decryptKey: decryptKey)
            .id("\(reloadTick)-\(inline)")
            .frame(width: width, height: height)
            .scaleEffect(x: PictureMode.coverScale(container: CGSize(width: width, height: height), fill: fillMode, aspect: aspectMode).width,
                         y: PictureMode.coverScale(container: CGSize(width: width, height: height), fill: fillMode, aspect: aspectMode).height)
            .position(x: width / 2, y: height / 2)
            .frame(width: width, height: height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture(count: 2).onEnded { value in
                guard !gestureLocked else { return }
                handleDoubleTap(x: value.location.x, width: width)
            }.exclusively(before: TapGesture().onEnded {
                    guard !gestureLocked else { return }
                    withAnimation(FSTheme.Motion.base) { showControls.toggle() }
                    if showControls { scheduleHide() }
                }))
            .simultaneousGesture(DragGesture(minimumDistance: 30)
                .onChanged { v in
                    guard !gestureLocked else { return }
                    // 下半屏上滑 48pt 锁定，先于亮度/音量判定
                    if !inline, v.translation.height < -48,
                       abs(v.translation.height) > abs(v.translation.width),
                       v.startLocation.y > height * 0.55 {
                        gestureLocked = true; showControls = false; seekHintText = nil
                        return
                    }
                    guard v.startLocation.y <= height - 150 else { return }
                    if abs(v.translation.height) > abs(v.translation.width) {
                        // 竖滑：左亮度右音量（设置可关）
                        guard brightnessVolumeGesture else { return }
                        if !verticalDragActive {
                            verticalDragActive = true
                            dragStartBrightness = UIScreen.main.brightness
                            dragStartVolume = AVAudioSession.sharedInstance().outputVolume
                        }
                        if v.startLocation.x < width / 2 {
                            UIScreen.main.brightness = min(1, max(0, dragStartBrightness - v.translation.height / 300))
                            hintOnRight = true
                            seekHintText = "亮度 \(Int(UIScreen.main.brightness * 100))%"
                        } else {
                            let vol = min(1, max(0, dragStartVolume - Float(v.translation.height) / 300))
                            FSSystemVolume.set(vol)
                            if vol > 0, isMuted {
                                isMuted = false; savedVolume = nil
                                syncMuteSession()
                            }
                            hintOnRight = false
                            seekHintText = "音量 \(Int(vol * 100))%"
                        }
                        return
                    }
                    guard !isLive, dur > 0 else { return }
                    let target = min(max(pos + v.translation.width / 5, 0), dur)
                    let delta = Int(target - pos)
                    seekHintText = "\(delta >= 0 ? "+" : "")\(delta)s  \(fmt(target)) / \(fmt(dur))"
                }
                .onEnded { v in
                    defer { verticalDragActive = false }
                    guard v.startLocation.y <= height - 150 else { seekHintText = nil; return }
                    if abs(v.translation.height) > abs(v.translation.width) {
                        Task { try? await Task.sleep(nanoseconds: 600_000_000); seekHintText = nil }
                        return
                    }
                    guard !isLive, dur > 0 else { seekHintText = nil; return }
                    seek(to: min(max(pos + v.translation.width / 5, 0), dur))
                    Task { try? await Task.sleep(nanoseconds: 600_000_000); seekHintText = nil }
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
                            holder.player?.playbackRate = rate
                            seekHintText = PlayerGesturePrefs.rateText(rate)
                        }
                    }
                    .onEnded { _ in endLongPress() }
            )
    }

    private var errorLayer: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                Text("播放失败").font(.headline).foregroundStyle(.white)
                if !failMsg.isEmpty {
                    Text(failMsg).font(.footnote).foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center).padding(.horizontal, 32)
                }
                kernelSwitchRow(current: "fsplayer")
                HStack(spacing: 14) {
                    Button("重试") { retry() }
                    Button("复制诊断") {
                            let u = url
                            let text = "Fengplayer 播放诊断\n内核: FSPlayer\n错误: \(failMsg)\n地址: \(u.scheme ?? "")://\(u.host ?? "")\(u.path)?\(URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name).joined(separator: "&") ?? "")\nAdSkip: \((UserDefaults.standard.object(forKey: "settings.adSkip") as? Bool ?? true) ? "开" : "关")\n时间: \(Date())"
                            UIPasteboard.general.string = text
                        }
                    Button("关闭") { close() }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Color.black.opacity(0.22), in: Capsule())
            }
        }
        .zIndex(2)
    }

    private var loadingLayer: some View {
        ZStack {
            Color.black.ignoresSafeArea()
        VStack(spacing: 10) {
            ProgressView().tint(.white)
            Text(isLive ? "直播加载中" : "连接源站 · 缓冲中…")
                .font(.footnote).foregroundStyle(.white.opacity(0.9))
            if loadElapsed > 15 {
                Text("已等待 \(loadElapsed) 秒仍无首帧：源站慢或流形态异常，可切内核或关闭")
                    .font(.footnote).foregroundStyle(.orange)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            }
        }
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func seekHintLayer(_ text: String, width: CGFloat) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "forward.fill")
            Text(text).font(.headline.monospacedDigit())
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: FSTheme.Radius.l))
        .foregroundStyle(.white)
        .offset(x: (hintOnRight ? 1 : -1) * min(110, max(0, width / 2 - 100)), y: -110)
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func controlsLayer(geo: GeometryProxy) -> some View {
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
                    title: title, infoLine: nil, isLive: isLive,
                    playing: playing, isFavorite: isFavorite,
                    closeAsBack: closeExitsFullscreenOnly,
                    onClose: { close() },
                    onRotate: { onFullscreen() },
                    onRefresh: { retryFromCurrent() },
                    onPiP: { if pipSupported { startPiP() } else { onKernel("avplayer") } },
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
                    onSeekBack: { seek(to: max(pos - Double(seekSeconds), 0)) },
                    onSeekForward: { seek(to: dur > 0 ? min(pos + Double(seekSeconds), dur) : pos + Double(seekSeconds)) },
                    onEpisodes: episodeNames.isEmpty ? nil : { openSettings(page: "episodes") },
                    isMuted: isMuted,
                    onMute: { toggleMute() },
                    onInteract: { pokeControls() },
                    airPlay: {
                        Button {
                            pokeControls()
                            NotificationCenter.default.post(
                                name: Notification.Name("MerlinToast"),
                                object: "FS 内核不能投屏，已切系统原生，再点 AirPlay 选电视")
                            onKernel("avplayer")
                        } label: {
                            Image(systemName: "airplayvideo")
                                .font(.system(size: 20)).foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                                .contentShape(Rectangle().inset(by: -8))
                        }
                        .accessibilityLabel("AirPlay 投屏（切原生）")
                    },
                    progress: { progressBarWithTimes })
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
        .buttonStyle(FSPressableButtonStyle())
        .simultaneousGesture(TapGesture().onEnded { pokeControls() })
    }

    // MARK: - 顶栏/中央/进度/底栏（与 Aether 同位同序）

    private var topBar: some View {
        GeometryReader { geo in
            HStack(spacing: 12) /*右上两钮收窄统一间距防误触*/  {
                // 内嵌详情已有悬浮返回常显，这里再放会双钮重叠，只留悬浮那个
                if !inline {
                    glassButton("chevron.left") { close() }
                        .accessibilityLabel("关闭")
                }
                Spacer()
                if isLive {
                    Text("LIVE").font(.caption.bold()).foregroundStyle(.white).lineLimit(1).fixedSize()
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(FSTheme.live, in: Capsule())
                }
                if geo.size.width >= 700 {
                    if let info = infoText {
                        Text(info).font(.caption2.monospacedDigit()).lineLimit(1).fixedSize()
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Color.black.opacity(0.22), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    Text(clockText).font(.subheadline.monospacedDigit())
                        .foregroundStyle(.white).lineLimit(1).fixedSize()
                }
                // 全详情页统一（原生/Aether/FS）：弹幕左投屏右、小尺寸、
                // offset-26 进黑顶带（三钮28视觉44热区中心同52pt，坐标见 RexOverlay）
                if (onOpenDanmakuPanel != nil || onToggleDanmaku != nil),
                   PlayerPrefs.buttonVisible("danmaku") {
                    Button {
                        pokeControls()
                        openSettings(page: "danmaku")
                    } label: {
                        Text("D").font(.footnote.bold())
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(.white.opacity(0.9), lineWidth: 1.5).frame(width: 20, height: 20)).foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("弹幕")
                    .offset(y: -20) /*真下移6pt与返回中心58平齐*/
                }
                if PlayerPrefs.buttonVisible("airplay") {
                Button {
                    // FS 是 FFmpeg 本地渲染，无外部播放：点 AirPlay 切原生再投，不假装能投
                    pokeControls()
                    NotificationCenter.default.post(
                        name: Notification.Name("MerlinToast"),
                        object: "FS 内核不能投屏，已切系统原生，再点 AirPlay 选电视")
                    onKernel("avplayer")
                } label: {
                    Image(systemName: "airplayvideo").font(.system(size: 15)).foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("AirPlay 投屏（切原生）")
                .offset(y: -20) /*真下移6pt与返回中心58平齐*/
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
        let m = holder.player?.monitor
        if let c = PlaybackInfoFormat.codecDisplay(m?.vcodec) { parts.append(c) }
        if videoSize.height > 0 { parts.append("\(Int(videoSize.height))p") }
        let streams = m?.mediaMeta?["streams"] as? [[String: Any]] ?? []
        let video = streams.first { ($0["type"] as? String) == "video" }
        if let fps = (video?["fps"] as? NSNumber)?.doubleValue, fps > 0 {
            parts.append(String(format: "%.0fFPS", fps))
        }
        if let br = m?.bitrate, br > 0 {
            parts.append(String(format: "%.1fmbps", Double(br) / 1_000_000))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "  ")
    }

    private var progressBarWithTimes: some View {
        HStack(spacing: 10) {
            Text(dur > 0 ? fmt(scrubTime ?? pos) : "--:--")
                .font(.footnote.monospacedDigit()).foregroundStyle(.white)
                .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
            progressBar
            Text(dur > 0 ? fmt(dur) : "--:--")
                .font(.footnote.monospacedDigit()).foregroundStyle(.white)
                .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
        }
    }

    // 截图真帧：藏控制层截画面层，黑帧再走流抽帧，不存黑图
    private func captureScreenshot() {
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
                    seek(to: max(pos - Double(seekSeconds), 0))
                }
            }
            Button { togglePlay(); pokeControls() } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 20)).foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                    .contentShape(Rectangle().inset(by: -8))
            }
            .accessibilityLabel(playing ? "暂停" : "播放")
            if !isLive {
                glassButton([5,10,15,30,60].contains(seekSeconds) ? "goforward.\(seekSeconds)" : "goforward") {
                    pokeControls()
                    seek(to: dur > 0 ? min(pos + Double(seekSeconds), dur) : pos + Double(seekSeconds))
                }
            }
        }
        .transition(.opacity)
    }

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
                        if let target = scrubTime { seek(to: target) }
                        scrubTime = nil
                        scrubbing = false
                        scheduleHide()
                    })
                .overlay(alignment: .topLeading) {
                    if let s = scrubTime {
                        Text("\(fmt(s)) / \(fmt(dur))")
                            .font(.caption.bold().monospacedDigit())
                            .foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.8)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .frame(width: 140)
                            .background(Color.black.opacity(0.22), in: Capsule())
                            .offset(x: min(max(knobX - 70, 0), max(0, geo.size.width - 140)), y: -30)
                    }
                }
            }
            .frame(height: 44)
        }
        .padding(.horizontal, 16)
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .move(edge: .bottom).combined(with: .opacity)))
    }

    // 底栏照映匣：左时间胶囊、右倍速+全屏；其余进顶栏更多菜单
    private var bottomBar: some View {
        HStack(spacing: 10) {
            Text(dur > 0 ? "\(fmt(scrubTime ?? pos)) / \(fmt(dur))" : "--:-- / --:--")
                .font(.footnote.monospacedDigit()).foregroundStyle(.white)
                .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
            Spacer()
            if !isLive, PlayerPrefs.buttonVisible("speed") {
                Button { pokeControls(); openSettings(page: "speed") } label: {
                    pill(rate == 1 ? "倍速" : String(format: "%.2gx", rate))
                }
            }
            if !episodeNames.isEmpty && !isLive, PlayerPrefs.buttonVisible("episodes") {
                Button { pokeControls(); openSettings(page: "episodes") } label: { pill("选集") }
            }
            if PlayerPrefs.buttonVisible("pip") {
                glassButton("pip.enter") { pokeControls(); if pipSupported { startPiP() } else { onKernel("avplayer") } }
                    .accessibilityLabel("画中画")
            }
            glassButton("ellipsis") { pokeControls(); openSettings() }
                .accessibilityLabel("更多")
            glassButton("arrow.up.left.and.arrow.down.right") { pokeControls(); onFullscreen() }
                .accessibilityLabel("全屏")
        }
        .padding(.horizontal, 16)
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .move(edge: .bottom).combined(with: .opacity)))
    }

    private var clockText: String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return f.string(from: Date())
    }

    private var infoText: String? {
        guard videoSize.width > 0 else { return nil }
        if videoSize.width >= 3500 || videoSize.height >= 2000 { return "4K" }
        if videoSize.width >= 1900 || videoSize.height >= 1000 { return "1080P" }
        if videoSize.width >= 1200 || videoSize.height >= 700 { return "720P" }
        return "\(Int(videoSize.width))×\(Int(videoSize.height))"
    }

    private var speedGrid: some View {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(PlayerPrefs.rateSteps, id: \.self) { r in
                    Button {
                        rate = r
                        PlayerPrefs.rememberShowRate(title: title, rate: r)
                        holder.player?.playbackRate = r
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
                        .background(rate == r ? FSTheme.accent : FSTheme.accentSoft,
                                    in: RoundedRectangle(cornerRadius: FSTheme.Radius.m))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(FSPressableButtonStyle())
                }
            }
    }

    // MARK: - 面板（SidePanel 同规格）

    private func panelTitle(_ kind: String) -> String {
        switch kind {
        case "episodes": return "选集"
        case "variants": return "清晰度"
        case "kernel": return "内核"
        case "skip": return "跳过片头 / 片尾"
        case "tracks": return "字幕 / 音轨"
        case "audio": return "音轨"
        case "subtitle": return "字幕"
        case "danmaku": return "弹幕"
        case "settings": return "设置"
        default: return "播放信息"
        }
    }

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
                                ? AnyShapeStyle(FSTheme.accent)
                                : AnyShapeStyle(Color.white.opacity(0.15)),
                                in: RoundedRectangle(cornerRadius: FSTheme.Radius.m))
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
            ForEach([("auto", "自动"), ("aether", "Aether"), ("fsplayer", "FSPlayer"),
                     ("avplayer", "系统原生")], id: \.0) { value, label in
                panelRow(label, selected: value == currentKernel) {
                    closePanel()
                    if value != currentKernel { switchKernel(value) }
                }
            }
        case "skip":
            let showKey = title.components(separatedBy: "·").first?
                .trimmingCharacters(in: .whitespaces) ?? title
            let introMark = UserDefaults.standard.integer(forKey: "skipIntro." + showKey)
            if introMark > 0 {
                Button("立即跳过片头（跳到 \(introMark / 60):\(String(format: "%02d", introMark % 60))）") {
                    seek(to: Double(introMark))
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

    @ViewBuilder
    private func tracksPanel(section: String) -> some View {
        let subs = tracks.filter { $0.type == "timedtext" }
        let audios = tracks.filter { $0.type == "audio" }
        if section != "audio" {
        Text("字幕").font(.subheadline.bold()).foregroundStyle(.white)
        if subs.isEmpty && externalSubtitles.isEmpty {
            Text("源文件无内嵌字幕轨，模块也未提供外挂字幕")
                .font(.caption).foregroundStyle(.white.opacity(0.6))
        }
        panelRow("关闭字幕", selected: selectedSubtitle == nil && selectedExternal == nil) {
            selectedSubtitle = nil
            selectedExternal = nil
            holder.player?.closeCurrentStream("timedtext")
        }
        ForEach(subs) { track in
            panelRow(track.label, selected: selectedSubtitle == track.id) {
                selectedSubtitle = track.id
                selectedExternal = nil
                holder.player?.exchangeSelectedStream(Int32(track.id))
            }
        }
        ForEach(Array(externalSubtitles.enumerated()), id: \.offset) { idx, sub in
            panelRow((sub.label ?? "外挂字幕") + " · 外挂", selected: selectedExternal == idx) {
                if holder.player?.loadThenActiveSubtitle(sub.url) == true {
                    selectedExternal = idx
                    selectedSubtitle = nil
                }
            }
        }
        if externalSubtitles.contains(where: { !($0.headers ?? [:]).isEmpty }) {
            Text("外挂字幕带请求头时 FSPlayer 无法透传，地址需可直达。")
                .font(.caption).foregroundStyle(.white.opacity(0.6))
        }
        }
        if section != "subtitle" {
        Text("音轨").font(.subheadline.bold()).foregroundStyle(.white)
            .padding(.top, section == "all" ? 8 : 0)
        if audios.isEmpty {
            Text(tracks.isEmpty ? "轨信息加载中…" : "无可选音轨")
                .font(.caption).foregroundStyle(.white.opacity(0.6))
        }
        ForEach(audios) { track in
            panelRow(track.label, selected: selectedAudio == track.id) {
                selectedAudio = track.id
                holder.player?.exchangeSelectedStream(Int32(track.id))
            }
        }
        }
    }

    // 视频信息 overlay 三行（照映匣）：monitor 直读，帧率/采样/声道从
    // mediaMeta streams 防御式取，字段不在就不显示，不编
    private var infoOverlayLines: [(icon: String, text: String)] {
        var lines: [(icon: String, text: String)] = []
        let m = holder.player?.monitor
        let streams = m?.mediaMeta?["streams"] as? [[String: Any]] ?? []
        let video = streams.first { ($0["type"] as? String) == "video" }
        let audio = streams.first { ($0["type"] as? String) == "audio" }
        func num(_ dict: [String: Any]?, _ keys: [String]) -> Double? {
            for k in keys {
                if let n = dict?[k] as? NSNumber, n.doubleValue > 0 { return n.doubleValue }
                if let str = dict?[k] as? String, let v = Double(str), v > 0 { return v }
            }
            return nil
        }
        if let v = PlaybackInfoFormat.join([
            PlaybackInfoFormat.codecDisplay(m?.vcodec),
            PlaybackInfoFormat.resolution(videoSize),
            num(video, ["fps", "avg_frame_rate", "r_frame_rate"])
                .map { String(format: "%.0f fps", $0) },
        ]) { lines.append((icon: "film", text: v)) }
        if let v = PlaybackInfoFormat.join([
            PlaybackInfoFormat.codecDisplay(m?.acodec),
            num(audio, ["sample_rate"]).map { String(format: "%.1f kHz", $0 / 1000) },
            num(audio, ["channels"]).flatMap { PlaybackInfoFormat.channels(Int($0)) },
        ]) { lines.append((icon: "waveform", text: v)) }
        if let v = PlaybackInfoFormat.join([
            m.flatMap { PlaybackInfoFormat.bitrate(Double($0.bitrate)) }.map { "码率 \($0)" },
            holder.player.flatMap {
                PlaybackInfoFormat.speed(Double($0.currentDownloadSpeed()))
            }.map { "下载 \($0)" },
        ]) { lines.append((icon: "gauge.with.dots.needle.33percent", text: v)) }
        return lines
    }

    private func panelRow(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label).foregroundStyle(.white).lineLimit(2)
                Spacer()
                if selected {
                    Image(systemName: "checkmark").foregroundStyle(.white)
                }
            }
            .padding(12)
            .background(selected ? FSTheme.accent : Color.white.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: FSTheme.Radius.m))
            .contentShape(Rectangle())
        }
    }


    private func pill(_ text: String) -> some View {
        // 图标无底小透明：倍速=仪表、选集=列表；非1倍速附小字
        HStack(spacing: 2) {
            Image(systemName: text == "选集"
                  ? "list.bullet.rectangle"
                  : "gauge.with.dots.needle.33percent")
                .font(.system(size: 20))
            if text != "选集" && text != "倍速" {
                Text(text).font(.caption2.bold())
            }
        }
        .foregroundStyle(.white)
        .frame(minWidth: 28, minHeight: 28)
        .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
        .contentShape(Rectangle().inset(by: -8))
    }

    private func glassButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 20)).foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                // 全播放钮统一：视觉28、热区44
                .contentShape(Rectangle().inset(by: -8))
        }
    }

    private func fmt(_ t: Double) -> String {
        guard t.isFinite, t > 0 else { return "0:00" }
        let s = Int(t)
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: - 播放控制/回退/轮询

    // 双击分区自定义（左<33%/中/右>67%）
    private func handleDoubleTap(x: CGFloat, width: CGFloat) {
        switch PlayerGesturePrefs.doubleTapAction(x: x, width: width) {
        case "seekBack", "seekForward":
            guard !isLive, dur > 0 else { return }
            let back = PlayerGesturePrefs.doubleTapAction(x: x, width: width) == "seekBack"
            let target = min(max(pos + Double(back ? -seekSeconds : seekSeconds), 0), dur)
            seek(to: target)
            seekHintText = "\(back ? "-" : "+")\(seekSeconds)s  \(fmt(target)) / \(fmt(dur))"
            Task { try? await Task.sleep(nanoseconds: 600_000_000); seekHintText = nil }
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
        holder.player?.playbackRate = prev
        seekHintText = nil
    }

    // 切App回来恢复：快照位置，play 后验进度真推进；黑屏/冻结（isPlaying 假阳性）真重建续位
    private func attemptResume() {
        lastPosAdvance = Date(); lastWatchPos = pos
        guard wantsPlayback, let snapshot = resumeSnapshot else { resumeSnapshot = nil; return }
        resumeSnapshot = nil
        resumeTask?.cancel()
        resumeTask = Task { @MainActor in
            for delay in [0.0, 1.0, 2.0] {
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                if Task.isCancelled || !wantsPlayback || closedExplicitly { return }
                guard let p = holder.player else { retryFromCurrent(); return }
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try? AVAudioSession.sharedInstance().setActive(true)
                let before = p.currentPlaybackTime
                if !isLive && before < snapshot - 2 { seek(to: snapshot) }
                p.play(); playing = true; onPlayingChange(true)
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if Task.isCancelled { return }
                if let p2 = holder.player, p2.isPlaying(), abs(p2.currentPlaybackTime - before) > 0.5 {
                    lastPosAdvance = Date(); lastWatchPos = p2.currentPlaybackTime; return
                }
            }
            if wantsPlayback && !closedExplicitly { retryFromCurrent() }
        }
    }

    private func togglePlay() {
        guard let p = holder.player else { return }
        if p.isPlaying() {
            wantsPlayback = false
            p.pause()
            playing = false
        } else {
            wantsPlayback = true
            // 失败/冻结态点播放真重建续当前位（旧版只 p.play() 静默死）
            if failed || (sawPlaying && Date().timeIntervalSince(lastPosAdvance) > 15) {
                retryFromCurrent()
            } else {
                p.play()
            }
            playing = true
        }
        onPlayingChange(playing)
    }

    private func seek(to target: Double) {
        guard !isLive else { return }
        resumeSeekAnchorTarget = nil
        lastSeekEnd = Date()  // seek 宽限锚点，看门狗真读
        holder.player?.currentPlaybackTime = max(0, target)
        // 拖后恢复播放，不定在暂停帧
        if wantsPlayback { holder.player?.play(); playing = true; onPlayingChange(true) }
        pos = max(0, target)
        lastWatchPos = pos
        lastPosAdvance = Date()
    }

    private func close() {
        if closeExitsFullscreenOnly { onClose(); return }
        closedExplicitly = true
        if holder.player?.isPictureInPictureActive == true {
            holder.player?.stopPictureInPicture()
        }
        holder.shutdown()
        if FSPiPSession.holder === holder { FSPiPSession.holder = nil }
        onClose()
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

    private func switchKernel(_ k: String) {
        closedExplicitly = true
        if holder.player?.isPictureInPictureActive == true {
            holder.player?.stopPictureInPicture()
        }
        holder.shutdown()
        if FSPiPSession.holder === holder { FSPiPSession.holder = nil }
        onKernel(k)
    }

    // 重建续当前位：retry() 用 startAt prop 会回旧续播位，先把当前 pos 记为待 seek 目标
    @State private var retryResumeAt: Double = 0
    private func retryFromCurrent() {
        retryResumeAt = isLive ? 0 : pos
        retry()
    }
    private func retry() {
        holder.shutdown()
        fellBack = false
        loadStart = Date()
        resumeSeekAnchorTarget = nil
        lastSeekEnd = Date()
        failed = false
        failMsg = ""
        sawPlaying = false
        loadElapsed = 0
        didSeekStart = false
        didEnd = false
        didSkipOutro = false
        mountedExternal = false
        tracks = []
        wantsPlayback = true
        reloadTick += 1
    }

    // 自动回退只走一次：宿主传 onFailure 才自动换，防 Aether↔FS 互踢成环
    private func autoFail(_ reason: String) {
        guard !fellBack, !closedExplicitly else { return }
        if let onFailure {
            fellBack = true
            closedExplicitly = true
            holder.shutdown()
            onFailure(reason)
        } else {
            failed = true
            failMsg = reason
            playing = false
            onPlayingChange(false)
        }
    }

    private func handleFinish(_ note: Notification) {
        // 只认本播放器的通知，旧实例退场通知不误伤新页
        guard let obj = note.object as? FSPlayer, obj === holder.player else { return }
        let reason = (note.userInfo?[FSPlayerDidFinishReasonUserInfoKey] as? NSNumber)?.intValue ?? 0
        if reason == 1 {   // FSFinishReasonPlaybackError
            autoFail("FSPlayer 播放出错，可重试或切内核")
        } else if reason == 0 && !isLive {   // 播完
            if let onNext, !didEnd,
               UserDefaults.standard.object(forKey: "settings.autoNextEpisode") as? Bool ?? true {
                didEnd = true
                onNext()
            } else {
                playing = false
                wantsPlayback = false
                onPlayingChange(false)
                withAnimation(FSTheme.Motion.base) { showControls = true }
            }
        }
    }

    private func onPrepared() {
        guard let p = holder.player else { return }
        p.playbackRate = rate
        applyScaling()
        pipSupported = p.isPictureInPictureSupported()
        mountExternalSubtitles()
        refreshTracks()
        seekStartIfNeeded()
    }

    private func seekStartIfNeeded() {
        let target = retryResumeAt > 5 ? retryResumeAt : startAt
        guard !didSeekStart, !isLive, target > 5, let p = holder.player else { return }
        // 时长未知时先等轮询拿到 dur 再 seek；落地（真实 pos 进目标±2s）才清，
        // 未落地每轮重试（旧版先置 didSeekStart，赋值被吞永不重试、从 0 覆盖进度）
        if dur > 0 || p.isPreparedToPlay {
            if abs(p.currentPlaybackTime - target) <= 2 {
                didSeekStart = true
                retryResumeAt = 0
                resumeSeekAnchorTarget = nil
                if wantsPlayback { p.play(); playing = true; onPlayingChange(true) }
            } else if dur > 0 && target >= dur - 10 {
                // 续播点接近结尾不误跳：放弃定位正常起播
                didSeekStart = true
                retryResumeAt = 0
                resumeSeekAnchorTarget = nil
                if wantsPlayback { p.play(); playing = true; onPlayingChange(true) }
            } else {
                // 续播定位计 seek 宽限（旧版绕过 seek 入口，看门狗无首帧
                // 20 秒会在定位中误降）；只锚首次，重试不刷新 deadline。
                if resumeSeekAnchorTarget != target {
                    resumeSeekAnchorTarget = target
                    lastSeekEnd = Date()
                    lastResumeSeekAt = .distantPast
                }
                // 重试节流 2 秒：旧版 poll 每 0.5 秒重发 seek，缓冲被
                // 反复打断、定位永远落不了地（续播卡死）
                if Date().timeIntervalSince(lastResumeSeekAt) >= 2 {
                    lastResumeSeekAt = Date()
                    p.currentPlaybackTime = target
                }
            }
        }
    }

    private func mountExternalSubtitles() {
        guard !mountedExternal, !externalSubtitles.isEmpty, let p = holder.player else { return }
        mountedExternal = true
        _ = p.loadSubtitlesOnly(externalSubtitles.map { $0.url })
    }

    private func applyScaling() {
        // 照映匣：显式比例拉伸进盒；原始比例按填充档（适应/填满/拉伸）
        holder.player?.scalingMode = aspectMode != 0 ? .fill
            : fillMode == 1 ? .aspectFill : fillMode == 2 ? .fill : .aspectFit
    }

    private func preparePiP() {
        guard let p = holder.player else { return }
        pipSupported = p.isPictureInPictureSupported()
        if pipSupported { _ = p.preparePictureInPictureController() }
    }

    private func startPiP() {
        guard let p = holder.player else { return }
        if !p.startPictureInPicture() {
            failMsg = "画中画启动失败"
        }
    }

    // 轨列表：monitor.mediaMeta["streams"]（FS_KEY_STREAMS），字段 type/stream_idx/
    // codec_name/title/language/describe；选中态读 audioMeta/subtitleMeta 的 stream_idx，
    // 读不到时音频默认首轨、字幕默认未选（面板点选后本地镜像为准）
    private func refreshTracks() {
        guard let m = holder.player?.monitor,
              let streams = m.mediaMeta?["streams"] as? [[String: Any]], !streams.isEmpty else { return }
        var parsed: [FSTrack] = []
        for s in streams {
            guard let type = s["type"] as? String, type == "audio" || type == "timedtext" else { continue }
            let idx = (s["stream_idx"] as? NSNumber)?.intValue ?? parsed.count
            let title = (s["title"] as? String) ?? ""
            let lang = (s["language"] as? String) ?? ""
            let codec = (s["codec_name"] as? String) ?? ""
            let desc = (s["describe"] as? String) ?? ""
            let parts = [title, lang, desc, codec].filter { !$0.isEmpty }
            let fallback = type == "audio" ? "音轨 \(idx)" : "字幕 \(idx)"
            parsed.append(FSTrack(id: idx, type: type,
                                  label: parts.isEmpty ? fallback : parts.joined(separator: " · ")))
        }
        guard !parsed.isEmpty else { return }
        tracks = parsed
        if selectedAudio == nil {
            selectedAudio = (m.audioMeta?["stream_idx"] as? NSNumber)?.intValue
                ?? parsed.first { $0.type == "audio" }?.id
        }
        if selectedSubtitle == nil && selectedExternal == nil {
            selectedSubtitle = (m.subtitleMeta?["stream_idx"] as? NSNumber)?.intValue
        }
    }

    private func openPanel(_ kind: String) {
        hideTask?.cancel()
        withAnimation(FSTheme.Motion.drawer) { panel = kind }
    }

    private func closePanel() {
        withAnimation(FSTheme.Motion.drawer) { panel = nil }
        showSettingsSheet = false
        scheduleHide()
    }

    // 设置入口：竖屏底部弹屏（内嵌小窗也盖到详情下半屏，与映匣同形态），
    // 横屏走右侧栏。判向看屏幕不看播放窗（内嵌窗恒横向 16:9）。
    private func openSettings(page: String? = nil) {
        hideTask?.cancel()
        refreshTracks()
        settingsPage = page
        if UIScreen.main.bounds.width < UIScreen.main.bounds.height {
            showSettingsSheet = true
        } else {
            withAnimation(FSTheme.Motion.drawer) { panel = "settings" }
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
        let subtitleName: String? = {
            if let idx = selectedExternal, externalSubtitles.indices.contains(idx) {
                return (externalSubtitles[idx].label ?? "外挂字幕") + " · 外挂"
            }
            if let id = selectedSubtitle {
                return tracks.first(where: { $0.id == id })?.label
            }
            return nil
        }()
        return PlayerSettingsPanel(
            state: PlayerSettingsState(
                fillMode: fillMode,
                aspectMode: aspectMode,
                sourceText: ["FSPlayer", variantName].compactMap { $0 }.joined(separator: " · "),
                subtitleText: subtitleName ?? "关",
                audioText: tracks.first(where: { $0.id == selectedAudio })?.label ?? "默认",
                danmakuText: (onOpenDanmakuPanel != nil || onToggleDanmaku != nil)
                    ? (danmakuOn ? "开" : "关") : nil,
                skipText: isLive ? nil : (skipSet ? "已设置" : "未设置"),
                timerMode: SleepTimerStore.mode,
                timerText: SleepTimerStore.text,
                hasEpisodes: !episodeNames.isEmpty && !isLive,
                episodeText: episodeNames.isEmpty ? "" : "\(currentEpisode + 1) / \(episodeNames.count)",
                currentEpisodeIndex: episodeNames.isEmpty ? nil : currentEpisode,
                speedText: String(format: "%g×", rate),
                hasNext: onNext != nil && !isLive,
                hasPiP: pipSupported,
                hasRotate: false, infoOn: infoOverlayOn),
            actions: PlayerSettingsActions(
                setFillMode: { mode in
                    fillMode = mode
                    PictureMode.save(fill: mode, aspect: aspectMode)
                    applyScaling()
                },
                setAspectMode: { mode in
                    aspectMode = mode
                    PictureMode.save(fill: fillMode, aspect: mode)
                    applyScaling()
                },
                setTimer: { minutes in setSleepTimer(minutes) },
                openDanmaku: onOpenDanmakuPanel.map { open in
                    { showSettingsSheet = false; panel = nil; open() }
                },
                next: onNext.map { next in { closePanel(); next() } },
                pip: { closePanel(); startPiP() },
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

    private func setSleepTimer(_ mode: Int) {
        SleepTimerStore.set(mode)
        timerTick += 1
    }

    private func pauseForSleepTimer() {
        wantsPlayback = false
        holder.player?.pause()
        playing = false
        onPlayingChange(false)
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

    private func handleRemoteCommand(_ info: [AnyHashable: Any]?) {
        switch info?["command"] as? String {
        case "play":
            wantsPlayback = true; holder.player?.play(); playing = true; onPlayingChange(true)
        case "pause": pauseForSleepTimer()
        case "toggle":
            if playing { pauseForSleepTimer() }
            else { wantsPlayback = true; holder.player?.play(); playing = true; onPlayingChange(true) }
        case "forward": seek(to: pos + 15)
        case "backward": seek(to: max(0, pos - 15))
        case "seek": seek(to: info?["value"] as? Double ?? 0)
        case "next": onNext?()
        case "prev": onPrev?()
        default: break
        }
    }

    private func pokeControls() {
        if showControls { scheduleHide() }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        let seconds = UserDefaults.standard.object(forKey: "controlHide") as? Int ?? 5
        hideTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(2, seconds)) * 1_000_000_000)
            if !Task.isCancelled && playing && !scrubbing && panel == nil && !showSettingsSheet {
                withAnimation(FSTheme.Motion.base) { showControls = false }
            }
        }
    }

    // FS 字幕距底（分核）：Aether/宿主 overlay 字幕已用 subtitleBottom，
    // FS 内嵌/外挂字幕由 FSPlayer 自渲染、设置从未下传，距底滑杆对 FS
    // 无效。FS 无公开字幕边距 API（头文件实查只有 loadThenActiveSubtitle
    // 等），只能对画面层内下半区的字幕 UILabel 按设置相对默认 28 偏移；
    // 找不到 label（GL 绘制形态）则无-op，不编造 option 键。poll 每轮
    // 重apply，FS relayout/换行后不丢；默认 28 时偏移 0 不动原位。
    private func applySubtitleBottom() {
        guard let root = holder.player?.view, root.bounds.height > 0 else { return }
        let dy = CGFloat(28 - PlayerPrefs.subtitleBottom)
        func walk(_ v: UIView) {
            for sub in v.subviews {
                if let label = sub as? UILabel, !(label.text ?? "").isEmpty {
                    let f = label.convert(label.bounds, to: root)
                    if f.minY > root.bounds.height * 0.45,
                       f.height < root.bounds.height * 0.4 {
                        let t = CGAffineTransform(translationX: 0, y: dy)
                        if label.transform != t { label.transform = t }
                    }
                }
                walk(sub)
            }
        }
        walk(root)
    }

    @MainActor private func pollLoop() async {
        var tick = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { return }
            tick += 1
            guard let p = holder.player, !failed, !closedExplicitly else { continue }
            if !sawPlaying { loadElapsed = Int(Date().timeIntervalSince(loadStart)) }
            if isMuted, AVAudioSession.sharedInstance().outputVolume > 0.05 {
                isMuted = false; savedVolume = nil; syncMuteSession()
            }
            // duration 头文件注释单位 ms、playableDuration 为 s；真机形态未定版，
            // 超 10 小时秒数按 ms 归一，正常片长两种口径都落对
            var d = p.duration
            if d > 36_000 { d /= 1000 }
            if d > 0 { dur = d }
            if !scrubbing {
                // 未定位完成前进度显示保持续播位，不闪 0:00
                let seekTarget = retryResumeAt > 5 ? retryResumeAt : startAt
                pos = (!didSeekStart && !isLive && seekTarget > 5)
                    ? seekTarget : p.currentPlaybackTime
            }
            let pipNow = p.isPictureInPictureActive
            if pipNow != pipActive { pipActive = pipNow }
            let nowPlaying = p.isPlaying()
            if nowPlaying != playing {
                playing = nowPlaying
                onPlayingChange(nowPlaying)
            }
            if nowPlaying && pos > 0 { sawPlaying = true }
            PlayerPrefs.publishLiveRate(rate) // 分离音轨倍速直传
            onTime(pos)
            applySubtitleBottom()
            let size = p.naturalSize
            if size.width > 0 && size != videoSize {
                videoSize = size
                onVideoSize?(size)
            }
            if tick % 4 == 0 && tracks.isEmpty { refreshTracks() }
            seekStartIfNeeded()
            // 片尾自动下一集（与 Aether 同口径）
            if !isLive, skipOutro > 0, dur > 0, pos >= dur - skipOutro, !didSkipOutro {
                didSkipOutro = true
                if let onNext, UserDefaults.standard.object(forKey: "settings.autoNextEpisode") as? Bool ?? true { onNext() } else { seek(to: dur) }
            }
            // 看门狗：无首帧 20 秒降档（用户定版） / 起播后进度冻结（点播 15 秒、直播 8 秒）自动回退
            // seek 后 20 秒宽限真读：冻结/无首帧判据不触发，冻结计时锚
            // seek 时刻（deadline 语义）不每轮清零拖长。
            // PiP/后台信号不可靠：抑制判据并重置计时，回前台重新给满宽限。
            let suppressWatchdog = pipActive
                || UIApplication.shared.applicationState != .active
            if suppressWatchdog {
                loadStart = Date()
                lastWatchPos = pos
                lastPosAdvance = Date()
            }
            let inSeekGrace = Date().timeIntervalSince(lastSeekEnd) <= 20
            if wantsPlayback && !scrubbing && !suppressWatchdog {
                if !sawPlaying && loadElapsed >= 20 && !inSeekGrace {
                    autoFail("FSPlayer 20 秒无首帧，自动降档")
                    return
                }
                if sawPlaying {
                    if inSeekGrace && abs(pos - lastWatchPos) <= 0.5 {
                        lastPosAdvance = lastSeekEnd
                    }
                    if abs(pos - lastWatchPos) > 0.5 {
                        lastWatchPos = pos
                        lastPosAdvance = Date()
                    } else if !inSeekGrace
                        && Date().timeIntervalSince(lastPosAdvance) > (isLive ? 8 : 15) {
                        autoFail(isLive ? "FSPlayer 直播冻结，可重试或切内核"
                                        : "FSPlayer 进度冻结，可重试或切内核")
                        return
                    }
                }
            } else {
                lastWatchPos = pos
                lastPosAdvance = Date()
            }
        }
    }
}

private struct FSPlayerSurface: UIViewRepresentable {
    let holder: FSPlayerHolder
    let url: URL
    let headers: [String: String]
    let isLive: Bool
    var startAt: Double = 0
    var size: CGSize = .zero  // 尺寸进 props：旋转翻转必触发 updateUIView 重排重绘
    var decryptKey: String? = nil

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        // 切全屏/切回重挂画面层：已有播放器只把它的画面 view 摘下重挂新容器，
        // 不重建不重连，进度原样（retry 已先 shutdown 清 player，不会误复用）。
        // 复用必须比对 content URL：换集/换源 URL 变了不许复用旧播放器
        if let existing = holder.player, holder.contentURLString == url.absoluteString,
           let videoView = existing.view {
            videoView.removeFromSuperview()
            videoView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(videoView)
            NSLayoutConstraint.activate([
                videoView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                videoView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                videoView.topAnchor.constraint(equalTo: container.topAnchor),
                videoView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            container.setNeedsLayout()
            container.layoutIfNeeded()
            return container
        }
        let options = FSOptions.byDefault()
        // 伪装分片（.png 等）放行：研究实锤默认不支持，必须三项全开
        options.setFormatOptionValue("ALL", forKey: "allowed_extensions")
        options.setFormatOptionValue("ALL", forKey: "allowed_segment_extensions")
        options.setFormatOptionIntValue(0, forKey: "extension_picky")
        options.setPlayerOptionIntValue(1, forKey: "videotoolbox_hwaccel")
        options.setPlayerOptionIntValue(1, forKey: "enable-accurate-seek")
        // CENC AES-CTR（红果加密流）：FFmpeg mov decryption_key，沙盒实测解帧通过
        if let decryptKey, !decryptKey.isEmpty {
            options.setFormatOptionValue(decryptKey, forKey: "decryption_key")
        }
        if isLive {
            options.setPlayerOptionIntValue(1, forKey: "infbuf")
        }
        // PiP 接口开关须创建播放器前设置（FSOptions.h 明示，默认 NO 时 prepare/start 均 NO）
        options.pictureInPictureEnabled = true
        if !headers.isEmpty {
            let joined = headers.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n") + "\r\n"
            options.setFormatOptionValue(joined, forKey: "headers")
            if let ua = headers.first(where: { $0.key.lowercased() == "user-agent" })?.value {
                options.setFormatOptionValue(ua, forKey: "user_agent")
            }
            if let cookie = headers.first(where: { $0.key.lowercased() == "cookie" })?.value {
                options.setFormatOptionValue(cookie, forKey: "cookies")
            }
        }
        holder.shutdown()
        let player = FSPlayer(content: url.absoluteString, options: options)
        holder.player = player
        holder.contentURLString = url.absoluteString
        if let videoView = player.view {
            videoView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(videoView)
            NSLayoutConstraint.activate([
                videoView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                videoView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                videoView.topAnchor.constraint(equalTo: container.topAnchor),
                videoView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
        }
        // 有续播点先定位再出声：关 autoplay，seekStartIfNeeded 落地后 play
        player.shouldAutoplay = isLive || startAt <= 5
        // autoResumeOnForeground 头文件协议有声明但 Swift 导入不存在（CI 实锤），删之；回前台续播走宿主中断恢复链
        player.prepareToPlay()
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        // 退全屏画面全黑修复：尺寸翻转后强制整棵画面层重排重绘，
        // 不重建播放器（重建会重连、进度归0）。约束已钉满容器，
        // 这里补 layoutIfNeeded+setNeedsDisplay 唤醒渲染层按新尺寸出图。
        uiView.setNeedsLayout()
        uiView.layoutIfNeeded()
        func redraw(_ v: UIView) {
            v.setNeedsDisplay()
            v.layer.setNeedsDisplay()
            v.subviews.forEach(redraw)
        }
        redraw(uiView)
    }
    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {}
}


// 系统音量（播放器无音量 API 暴露）：MPVolumeView 隐藏挂窗，滑杆设系统音量
@MainActor enum FSSystemVolume {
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
