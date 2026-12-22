import SwiftUI
import AVFoundation
import AVKit
import AetherKit
import MediaPlayer

// MARK: - 原生 AVPlayer 协调器（替代旧软解内核的 AVPlayer 档与重封装本地 HLS 呈现）
//
// 只做系统硬解呈现：规矩 HLS/MP4 直开、重封装产出的本地 fMP4 HLS、杜比流。
// 怪容器/怪 codec 由上层路由到 Aether 或 RemuxKit，不在这里猜。

// PiP 活跃时持有 coordinator：播放页退场后视图/coordinator 本会被释放，
/// AVPlayer 随之销毁小窗即死（Aether 路已有 AetherPiPSession 同款持有）。
final class NativePiPSession {
    static let shared = NativePiPSession()
    // 退页后强持有（小窗续播靠它）；activeCoordinator 弱引用记当前小窗 owner，
    // 页内手动开小窗、还没退页时也算 owner，新页接管才停得掉。
    var coordinator: NativePlayerCoordinator?
    weak var activeCoordinator: NativePlayerCoordinator?

    // 新播放页/coordinator 接管：旧小窗 owner 不是接管者就先停小窗+拆旧
    // coordinator+清 owner，防旧小窗与新页双播。except=nil 表示 Aether 页接管。
    func takeover(except new: NativePlayerCoordinator?) {
        var olds: [NativePlayerCoordinator] = []
        if let active = activeCoordinator, active !== new { olds.append(active) }
        if let held = coordinator, held !== new, !olds.contains(where: { $0 === held }) {
            olds.append(held)
        }
        if activeCoordinator !== new { activeCoordinator = nil }
        if coordinator !== new { coordinator = nil }
        olds.forEach { $0.stopPiPSession() }
    }
}

final class NativePlayerCoordinator: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published var currentTime = 0
    @Published var totalTime = 0
    // 宿主已知的真实总时长（重封装 demuxer 探到）：本地 EVENT 清单无 ENDLIST，
    // AVPlayerItem.duration 为 indefinite，UI 只读它总时长恒 0、进度条拉满
    // （真机 0:13/0:00 实锤）。knownDuration > 0 时 totalTime 取两者最大。
    var knownDuration: Double = 0 {
        didSet { refreshTotalTime() }
    }
    @Published var isPaused = true
    // AVPlayer 等数据（贴直播边缘/断流）与用户暂停区分：看门狗靠它判卡死，
    // 只看 isPaused 时 waiting 状态永不触发回退，UI 像冻住。
    @Published var isWaiting = false
    @Published var fillMode = 0 { didSet { playerLayer?.videoGravity = gravity } }
    @Published var aspectMode = 0 { didSet { playerLayer?.videoGravity = gravity } }
    // 照映匣：显式比例时画面盒定形、视频拉伸进盒；原始比例按填充档
    var gravity: AVLayerVideoGravity {
        if aspectMode != 0 { return .resize }
        return fillMode == 1 ? .resizeAspectFill : fillMode == 2 ? .resize : .resizeAspect
    }
    @Published var naturalSize = CGSize.zero
    @Published var videoBitrate: Double = 0
    @Published var downloadSpeed: Double = 0  // bytes/s，accessLog observedBitrate 换算
    @Published var errorText: String?
    @Published var rate: Float = 1 {
        didSet {
            if !isPaused { player.rate = rate }
            PlayerPrefs.publishLiveRate(rate) // 分离音轨倍速直传
        }
    }
    @Published var volume: Float = 1 {
        didSet {
            player.volume = volume
            if volume > 0, isMutedUser {
                isMutedUser = false
                restoreInheritedSystemVolume()
                syncMuteSession()
            }
            applyMute()
        }
    }
    // 开始静音：会话首载读一次，换集/重建不重读；喇叭钮/音量手势取消。
    // 切内核继承上一内核静音态（PlayerPrefs 交接），不重新静音。
    @Published var isMutedUser = false
    private var didApplyStartMute = false
    private let muteOwner = UUID().uuidString
    // 从 Aether/FS 切来时系统音量已被压 0：记原音量，取消静音/退场时恢复，
    // 否则 player 解静音了系统仍 0，永久无声。
    private var inheritedSavedVolume: Float?
    // 静音时系统音量基线：硬件键拉高超基线即取消静音（FS/Aether 已有
    // 此感知，Native 旧版没有，开始/手动静音后按音量键仍无声像卡死）
    private var mutedBaselineVolume: Float?
    // 有效静音 = 用户静音 或 续播定位未落地；所有解静音路径都走这里，
    // 定位中点喇叭/调音量/点播放都不许提前出 0 秒声。
    private func applyMute() {
        player.isMuted = isMutedUser || pendingStartAt > 5 || resumeSeekInFlight
    }
    private func syncMuteSession() {
        PlayerPrefs.updateStartMute(owner: muteOwner, muted: isMutedUser,
                                    savedVolume: inheritedSavedVolume,
                                    source: "native")
    }
    private func restoreInheritedSystemVolume() {
        guard let saved = inheritedSavedVolume else { return }
        inheritedSavedVolume = nil
        // 用户已用硬件键把音量拉起来：不覆盖用户新音量
        if AVAudioSession.sharedInstance().outputVolume <= 0.01 {
            MainActor.assumeIsolated { NativeSystemVolume.set(saved > 0.01 ? saved : 0.5) }
        }
    }
    func toggleMute() {
        isMutedUser.toggle()
        mutedBaselineVolume = isMutedUser
            ? AVAudioSession.sharedInstance().outputVolume : nil
        if !isMutedUser { restoreInheritedSystemVolume() }
        applyMute()
        syncMuteSession()
    }

    let player: AVPlayer = {
        let p = AVPlayer()
        p.allowsExternalPlayback = true
        p.usesExternalPlaybackWhileExternalScreenIsActive = true
        return p
    }()
    private(set) var playerLayer: AVPlayerLayer?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var pipController: AVPictureInPictureController?
    private var loadedURL: URL?
    private var loadedHeaders: [String: String] = [:]
    var onFailure: (() -> Void)?
    private var failureFired = false
    private var pendingStartAt: Double = 0
    private var resumeSeekInFlight = false  // 续播定位中：play() 不许提前解静音出0秒声
    private var resumeSeekSince: Date? = nil
    private var pendingStartSince: Date? = nil
    private var resumeWatchdogTask: Task<Void, Never>?
    // 续播定位代次：同 item 多次定位/用户 seek/换 item 后，旧 seek 回调
    // 不许清新标志、解静音、误播、覆盖进度显示。
    private var resumeSeekGeneration = 0
    private func cancelResumeSeek() {
        resumeWatchdogTask?.cancel(); resumeWatchdogTask = nil
        resumeSeekGeneration += 1
        resumeSeekInFlight = false
        resumeSeekSince = nil; pendingStartSince = nil
        pendingStartAt = 0
        applyMute()
    }
    private var updateTick = 0
    // BUG-21 外界干扰续播：用户意图与系统暂停分离。play()/pause() 改意图；
    // 系统中断/切后台只改真实状态，恢复时按意图+快照补播，不从头不报错。
    private(set) var wantsPlayback = false
    private var isLivePlayback = false
    var progressKey = ""
    /// 续播定位未落地（等产出/seek 在飞）：宿主 onTime 与进度落盘
    /// 不许用种子 currentTime 冒充真实位置
    var resumePending: Bool { pendingStartAt > 5 || resumeSeekInFlight }
    private var lastBufferSeconds: Double = 60
    private let interruptionMonitor = MainActor.assumeIsolated { PlaybackInterruptionMonitor() }
    private var resumeSnapshot: (position: Double, wasPlaying: Bool)?
    private var resumeAttempts = 0
    private var resumeTask: Task<Void, Never>?
    // 断网/中断期间 item.failed 不立刻触发回退降档：等恢复先重建，
    // 重建仍失败才走 onFailure。否则切个网就被降内核/错误页困死。
    private var pendingFailureDuringInterruption = false
    var isInterruptionSuppressed: Bool { MainActor.assumeIsolated { interruptionMonitor.suppressesWatchdog } }

    var pipSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    // 看门狗抑制判据：小窗活跃时进度冻结多半是小窗里暂停/系统挂起，不许误判卡死切内核
    var isPictureInPictureActive: Bool { pipController?.isPictureInPictureActive == true }
    @Published var isPiPActive = false
    // 回到 App 自动恢复内嵌：停画中画，画面回播放层（didStop 按意图续播）
    func restoreFromPiPIfNeeded() {
        guard pipController?.isPictureInPictureActive == true else { return }
        pipController?.stopPictureInPicture()
    }
    private weak var pipLayer: AVPlayerLayer?

    func attach(layer: AVPlayerLayer) {
        playerLayer = layer
        layer.videoGravity = gravity
        guard pipSupported else { return }
        // layer 换了（视图重建）必须重绑，旧 controller 绑死旧 layer 是假入口
        if pipController == nil || pipLayer !== layer {
            pipController = AVPictureInPictureController(playerLayer: layer)
            pipController?.delegate = self
            pipLayer = layer
        }
        // 后台声音与自动 PiP 互斥：开后台声音则离开不自动起小窗
        pipController?.canStartPictureInPictureAutomaticallyFromInline =
            (UserDefaults.standard.object(forKey: SettingsKey.autoPiP) as? Bool ?? true)
            && !PlayerPrefs.backgroundSound
        player.audiovisualBackgroundPlaybackPolicy =
            PlayerPrefs.backgroundSound ? .continuesIfPossible : .automatic
    }

    func load(url: URL, headers: [String: String], startAt: Double, bufferSeconds: Double, isLive: Bool = false, knownDuration: Double = 0) {
        self.knownDuration = knownDuration
        isLivePlayback = isLive
        lastBufferSeconds = bufferSeconds
        wantsPlayback = true
        startInterruptionMonitor()
        // 新页接管：先停旧 Native 小窗与旧 Aether 小窗，再开播，防跨页/跨内核双播。
        // 同 coordinator 切集 except=self 不误杀自己的小窗。
        NativePiPSession.shared.takeover(except: self)
        // 回到播放页 load 说明视图已接管 coordinator，回收退页时 session 的强持有：
        // 否则页内关小窗 didStop 会误判「页已退场」forceTeardown 杀掉页内播放。
        // activeCoordinator 弱引用保留（小窗仍活跃时 owner 不丢）；退页 teardown
        // 若小窗还活跃会重新强持有。
        if NativePiPSession.shared.coordinator === self {
            NativePiPSession.shared.coordinator = nil
        }
        stopAetherPiPSession()
        // 同 URL 换 headers（令牌续期/Cookie 变更）必须重载,旧版只比 URL 会拿旧头播到失败
        if loadedURL == url && loadedHeaders == headers {
            // 同 URL 重入：不重载，但 startAt 要生效（旧版直接 return 丢续播点）。
            // 无论哪支都先作废旧定位代次：旧回调不清新标志、不解新静音；
            // startAt<=5 或已在目标附近则取消待定位并解续播静音，防永久无声。
            let targetChanged = pendingStartAt != startAt
            cancelResumeSeek()
            if player.currentItem?.status != .failed { failureFired = false }
            if startAt > 5, abs(player.currentTime().seconds - startAt) > 3 {
                pendingStartAt = startAt; pendingStartSince = Date(); startResumeWatchdog()
                if targetChanged { lastSeekAt = Date() }
                applyMute()  // 同URL重入续播同样先静音定位
                applyPendingStartAt()
            }
            if player.currentItem?.status == .failed { retryPlayback() } else { play() }
            return
        }
        loadedURL = url
        loadedHeaders = headers
        failureFired = false
        // 换 item 清续播标志并作废旧回调代次：旧 seek 回调 item 不符直接
        // return 不清标志，新集无续播点时标志残留会让 play() 永不解静音。
        resumeSeekGeneration += 1
        resumeSeekInFlight = false
        pendingStartAt = startAt; pendingStartSince = Date(); startResumeWatchdog()
        // 续播定位从 load 起计 seek 宽限（等产出/等 ready 期间看门狗不误降），
        // 只在 load 记一次，updateTimes 重试不每轮刷新拖长宽限。
        if startAt > 5 { lastSeekAt = Date() }
        errorText = nil
        // 进度显示先种子续播位，不闪 0:00（照映匣起播先定位）
        currentTime = startAt > 5 ? Int(startAt) : 0
        totalTime = knownDuration > 0 ? Int(knownDuration) : 0
        naturalSize = .zero
        let asset: AVURLAsset
        if headers.isEmpty {
            asset = AVURLAsset(url: url)
        } else {
            asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }
        let item = AVPlayerItem(asset: asset)
        // 起播快（借映匣原理重写）：先低缓冲出首帧，ready 后再爬升到设置值；
        // 旧版一上来等满 60 秒缓冲才播，起播慢。automaticallyWaits 关掉同理。
        item.preferredForwardBufferDuration = max(0, min(bufferSeconds, 5))
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        // PiP/后台音频前提：playback 类别（Info.plist 已有 UIBackgroundModes audio）
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        player.replaceCurrentItem(with: item)
        player.volume = volume
        if !didApplyStartMute {
            didApplyStartMute = true
            if let inherited = PlayerPrefs.claimStartMute(owner: muteOwner) {
                // 切内核继承：用户已取消静音不重新静音；仍静音保持静音
                isMutedUser = inherited.muted
                if inherited.muted, inherited.source != "native" {
                    inheritedSavedVolume = inherited.savedVolume
                }
            } else {
                isMutedUser = PlayerPrefs.startsMuted
            }
            if isMutedUser {
                mutedBaselineVolume = AVAudioSession.sharedInstance().outputVolume
            }
            syncMuteSession()
        }
        // 开始静音或续播 seek 落地前静音，防先出 0 秒声
        applyMute()
        player.automaticallyWaitsToMinimizeStalling = false

        statusObservation?.invalidate()
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    item.preferredForwardBufferDuration = max(0, min(self.lastBufferSeconds, 120))
                    self.resumeAttempts = 0
                    self.pendingFailureDuringInterruption = false
                    self.updateTimes()
                    self.applyPendingStartAt()
                case .failed:
                    self.isPaused = true
                    // 失败作废续播定位并解续播静音：seek 回调可能永不来，
                    // 标志残留会让重试/切内核后永久无声。
                    self.resumeSeekGeneration += 1
                    self.resumeSeekInFlight = false
                    self.pendingStartAt = 0
                    self.applyMute()
                    if self.interruptionMonitor.suppressesWatchdog {
                        // 干扰/断网中失败先记账，恢复时退避重建，不立刻降档/困死
                        self.pendingFailureDuringInterruption = true
                    } else {
                        let err = item.error as NSError?
                        let logTail = item.errorLog()?.events.last.map {
                            " [\($0.errorDomain) \($0.errorStatusCode)]"
                        } ?? ""
                        self.errorText = (err.map {
                            "\($0.localizedDescription)（\($0.domain) \($0.code)）"
                        } ?? "播放失败") + logTail
                        if !self.failureFired {
                            self.failureFired = true
                            self.onFailure?()
                        }
                    }
                default:
                    break
                }
            }
        }
        sizeObservation?.invalidate()
        sizeObservation = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                if item.presentationSize.width > 0 {
                    self.naturalSize = item.presentationSize
                }
            }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.isPaused = true }
        }
        if timeObserver == nil {
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
                Task { @MainActor in self?.updateTimes() }
            }
        }
        // 有续播点：先定位再出声（旧版立即 play，0 秒先播一点再跳续播位）；
        // applyPendingStartAt 在 ready/updateTimes 里 seek 落地后才 play。
        // 无续播点正常从 0 起播。
        if pendingStartAt > 5 {
            isPaused = true
            applyPendingStartAt()
        } else {
            play()
        }
    }

    // 已产出可 seek 末端（EVENT 清单随产出增长）；规矩 VOD 回总时长，
    // 探不到回 0。预览钳制/续播重试/跳片头判定共用同一口径。
    var seekableEnd: Double {
        guard let item = player.currentItem else { return 0 }
        let total = item.duration.seconds
        if total.isFinite && total > 0 { return total }
        if let lastRange = item.seekableTimeRanges.last?.timeRangeValue {
            let end = (lastRange.start + lastRange.duration).seconds
            if end.isFinite && end > 0 { return end }
        }
        return 0
    }

    // 目标是否已在可 seek 范围内（未知范围时不拦，交给 seek 钳制）
    func canSeek(to target: Double) -> Bool {
        let end = seekableEnd
        return end <= 0 || target <= max(0, end - 1)
    }

    // 重封装 EVENT 清单时长随产出增长：续播等产出超过目标再 seek，不落空。
    // 旧版 item.duration 非有限就立即 seek 并清 pendingStartAt，seek 被钳到
    // 已产出边缘后永不重试，续播落在边缘。现产出未追上目标就保留 pending，
    // updateTimes 每 0.5 秒重试，追上才 seek 并清。
    private func applyPendingStartAt() {
        guard pendingStartAt > 5, player.currentItem != nil else { return }
        let itemTotal = player.currentItem?.duration.seconds ?? 0
        // EVENT 清单 item 时长 indefinite，近结尾判定须并入 demuxer 已知
        // 总时长，否则续播点永远等不到 seekable 追上、静音暂停困死。
        let total = max(itemTotal.isFinite ? itemTotal : 0, knownDuration)
        // 续播点接近结尾不误跳：放弃定位正常起播
        if total > 0, pendingStartAt >= total - 10 {
            pendingStartAt = 0
            applyMute()  // 近结尾放弃定位也须解续播静音
            if wantsPlayback { play() }
            return
        }
        let end = seekableEnd
        if end > 0 && pendingStartAt > max(0, end - 1) { return }
        let target = pendingStartAt
        pendingStartAt = 0
        resumeSeekInFlight = true
        resumeSeekSince = Date(); startResumeWatchdog()
        pendingStartSince = nil
        resumeSeekGeneration += 1
        let generation = resumeSeekGeneration
        lastSeekAt = Date()  // 续播定位同样计 seek 宽限，看门狗不误降
        let item = player.currentItem
        applyMute()
        // seek 完成才 play，定位前不出 0 秒画面/声音；代次校验挡旧回调
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.player.currentItem === item,
                      generation == self.resumeSeekGeneration else { return }
                self.resumeSeekInFlight = false
                self.lastSeekAt = Date()  // 宽限从定位落地起算，长 seek 不吃宽限
                // finished=false（seek 被打断/失败）：不冒充已定位，
                // 进度显示以播放器真实位置为准，解静音照常防永久无声
                if finished { self.currentTime = Int(target) }
                // 用户定位期间暂停：不误播，但必须解静音，之后 play 不永久无声
                self.applyMute()
                if self.wantsPlayback { self.play() }
            }
        }
    }

    private func refreshTotalTime() {
        let itemTotal: Int = {
            guard let item = player.currentItem else { return 0 }
            let total = item.duration.seconds
            return total.isFinite && total > 0 ? Int(total) : 0
        }()
        let newTotal = max(itemTotal, knownDuration > 0 ? Int(knownDuration) : 0)
        if newTotal != totalTime { totalTime = newTotal }
    }

    // 墙钟驱动续播超时：暂停/时间冻结时周期观察者不回调，独立 Task
    // 每秒查 8/20 秒超时（2号复核关键残口），无待定位即自停
    private func startResumeWatchdog() {
        guard resumeWatchdogTask == nil else { return }
        resumeWatchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                // 墙钟也驱动重试定位（seekable 追上即 seek），不只驱动放弃
                self.applyPendingStartAt()
                self.checkResumeTimeouts()
                if !self.resumeSeekInFlight && self.pendingStartAt <= 5 {
                    self.resumeWatchdogTask = nil; return
                }
            }
        }
    }
    private func checkResumeTimeouts() {
        // 用户暂停中不放弃续播点：墙钟清点后点播放从 0 播、进度永久丢。
        // 暂停期间顺延截止，恢复播放后才计超时放弃。
        if !wantsPlayback {
            if pendingStartAt > 5 { pendingStartSince = Date() }
            if resumeSeekInFlight { resumeSeekSince = Date() }
            return
        }
        if resumeSeekInFlight, let since = resumeSeekSince,
           Date().timeIntervalSince(since) > 8 {
            resumeSeekGeneration += 1
            resumeSeekInFlight = false
            resumeSeekSince = nil
            applyMute()
            if wantsPlayback { play() }
        }
        if pendingStartAt > 5, let since = pendingStartSince,
           Date().timeIntervalSince(since) > 20 {
            pendingStartAt = 0
            pendingStartSince = nil
            applyMute()
            if wantsPlayback { play() }
        }
    }
    private func updateTimes() {
        guard let item = player.currentItem else { return }
        // 硬件音量键取消静音感知（同 FS/Aether）：静音中系统音量被拉高
        // 超基线 0.05 即解静音；基线为 nil（旧路径）时以 0.05 为界
        if isMutedUser,
           AVAudioSession.sharedInstance().outputVolume
               > (mutedBaselineVolume ?? 0) + 0.05 {
            isMutedUser = false
            mutedBaselineVolume = nil
            restoreInheritedSystemVolume()
            applyMute()
            syncMuteSession()
        }
        // 节流：0.5 秒周期回调只在值真变时写 @Published，免控制层 2fps 空转重绘；
        // accessLog 较贵，降到约 4 秒查一次码率
        let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if waiting != isWaiting { isWaiting = waiting }
        // isPaused 以播放器真实状态为准同步：小窗里系统暂停只改 timeControlStatus，
        // 不走本类 pause()，旧版 isPaused 恒 false，看门狗把小窗暂停误判冻结切内核
        let paused = player.timeControlStatus == .paused
        if paused != isPaused { isPaused = paused }
        let cur = player.currentTime().seconds
        if cur.isFinite, max(0, Int(cur)) != currentTime { currentTime = max(0, Int(cur)) }
        let total = item.duration.seconds
        let itemTotal = total.isFinite && total > 0 ? Int(total) : 0
        // EVENT 清单 itemTotal 为 0，靠 demuxer knownDuration 显示真实总时长；
        // 产出完成 ENDLIST 后 itemTotal 追平，取最大不回退
        let newTotal = max(itemTotal, knownDuration > 0 ? Int(knownDuration) : 0)
        if newTotal != totalTime { totalTime = newTotal }
        if item.presentationSize.width > 0, item.presentationSize != naturalSize {
            naturalSize = item.presentationSize
        }
        PlayerPrefs.publishLiveRate(rate) // 分离音轨倍速直传（tick 保鲜）
        updateTick += 1
        if updateTick % 8 == 0, let event = item.accessLog()?.events.last {
            if event.indicatedBitrate > 0, event.indicatedBitrate != videoBitrate {
                videoBitrate = event.indicatedBitrate
            }
            let speed = event.observedBitrate > 0 ? event.observedBitrate / 8 : 0
            if speed != downloadSpeed { downloadSpeed = speed }
        }
        checkResumeTimeouts()
        applyPendingStartAt()
        // 降档切原生后自动续播兜底：意图在播、已ready、却暂停且无待定位
        // （seek完成回调丢失等）时补play；用户主动暂停wantsPlayback=false不误播
        if wantsPlayback, pendingStartAt <= 5, !resumeSeekInFlight,
           item.status == .readyToPlay,
           player.timeControlStatus == .paused, errorText == nil {
            play()
        }
        if updateTick % 10 == 0, didApplyStartMute {
            PlayerPrefs.touchStartMute(owner: muteOwner)
        }
        // PiP/退页后视图 task 已取消，进度由 coordinator 自己落盘（每约 5 秒）
        if updateTick % 10 == 0, !isLivePlayback, !progressKey.isEmpty, !resumePending,
           currentTime > 5,
           UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true {
            var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
            if ProgressGate.shouldWrite(key: progressKey, t: currentTime) {
                dict[progressKey] = currentTime
            }
            UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
            let total = player.currentItem?.duration.seconds ?? 0
            if total.isFinite, total > 0 {
                var durs = UserDefaults.standard.dictionary(forKey: "progress.durations") as? [String: Int] ?? [:]
                durs[progressKey] = Int(total)
                UserDefaults.standard.set(durs, forKey: "progress.durations")
            }
        }
    }

    // 播放信息真数据：当前 item 轨格式描述直读，探不到回 nil 不编
    var videoCodec: String? { codecName(for: .video) }
    var audioCodec: String? { codecName(for: .audio) }
    var frameRate: Double? {
        guard let track = player.currentItem?.asset.tracks(withMediaType: .video).first,
              track.nominalFrameRate > 0 else { return nil }
        return Double(track.nominalFrameRate)
    }
    var audioFormatText: String? {
        guard let track = player.currentItem?.asset.tracks(withMediaType: .audio).first,
              let desc = track.formatDescriptions.first,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc as! CMAudioFormatDescription)?.pointee
        else { return nil }
        var parts: [String] = []
        if asbd.mSampleRate > 0 { parts.append(String(format: "%.1f kHz", asbd.mSampleRate / 1000)) }
        if let ch = PlaybackInfoFormat.channels(Int(asbd.mChannelsPerFrame)) { parts.append(ch) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    private func codecName(for media: AVMediaType) -> String? {
        guard let track = player.currentItem?.asset.tracks(withMediaType: media).first,
              let desc = track.formatDescriptions.first else { return nil }
        let type = CMFormatDescriptionGetMediaSubType(desc as! CMFormatDescription)
        let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((type >> $0) & 0xff))) }
        let raw = String(chars).trimmingCharacters(in: .whitespaces)
        let names = ["avc1": "H.264", "hvc1": "HEVC", "hev1": "HEVC", "mp4a": "AAC",
                     "ac-3": "AC-3", "ec-3": "E-AC-3", "vp09": "VP9", "av01": "AV1"]
        return names[raw] ?? (raw.isEmpty ? nil : raw)
    }

    func play() {
        wantsPlayback = true
        // 死 item 点播放真重建（旧版只 playImmediately，failed item 永远无响应静默死）
        if player.currentItem == nil || player.currentItem?.status == .failed
            || pendingFailureDuringInterruption || errorText != nil {
            retryPlayback()
            return
        }
        // 续播定位未落地：只记意图不真起播，防 0 秒画面/声音先出；
        // seek 落地回调按 wantsPlayback 补播。待定位（等产出）同理。
        if pendingStartAt > 5 || resumeSeekInFlight {
            applyMute()
            applyPendingStartAt()
            return
        }
        isPaused = false
        applyMute()
        player.playImmediately(atRate: rate)
    }

    func pause() {
        wantsPlayback = false
        resumeTask?.cancel(); resumeTask = nil
        isPaused = true
        isWaiting = false
        player.pause()
    }

    // MARK: 外界干扰恢复（BUG-21）

    private func startInterruptionMonitor() {
        MainActor.assumeIsolated {
            interruptionMonitor.onBegan = { [weak self] reason in
                self?.handleInterruptionBegan(reason)
            }
            interruptionMonitor.onResume = { [weak self] reason in
                self?.handleInterruptionResume(reason)
            }
            interruptionMonitor.start()
        }
    }

    private func handleInterruptionBegan(_ reason: PlaybackInterruptionReason) {
        // 快照只记第一次：resign+background+中断连发不许把位置覆盖成暂停后读数
        if resumeSnapshot == nil {
            let pos = player.currentTime().seconds
            resumeSnapshot = (position: pos.isFinite ? max(0, pos) : Double(currentTime),
                              wasPlaying: wantsPlayback)
        }
        // 来电/拔耳机真暂停（系统也会停，显式停保位置）；切后台/断网不强制停：
        // PiP/后台音频正播不能杀，断网让 AVPlayer 自己等数据，恢复时自查补播。
        if reason == .audioInterruption || reason == .routeChange {
            player.pause()
            isPaused = true
        }
    }

    private func handleInterruptionResume(_ reason: PlaybackInterruptionReason) {
        attemptResume(reason: reason)
    }

    // scenePhase 驱动（Views2 .onChange）：与通知同口径，幂等
    func handleScenePhaseBackground() { handleInterruptionBegan(.appBackground) }
    func handleScenePhaseActive() {
        restoreFromPiPIfNeeded()  // 回 App 自动恢复内嵌，不留小窗飘着
        attemptResume(reason: .appBackground)
    }

    private func attemptResume(reason: PlaybackInterruptionReason) {
        guard wantsPlayback, let snapshot = resumeSnapshot, snapshot.wasPlaying else {
            resumeSnapshot = nil
            return
        }
        resumeSnapshot = nil
        resumeTask?.cancel()
        resumeTask = Task { @MainActor [weak self] in
            // 退避重连：立刻/1s/2s/4s 共 4 轮，每轮查真实状态，
            // 播起来就停；全失败显错误+重试按钮（真重建），不静默困死。
            for delay in [0.0, 1.0, 2.0, 4.0] {
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                guard let self, !Task.isCancelled, self.wantsPlayback else { return }
                if self.player.timeControlStatus == .playing {
                    let before = self.player.currentTime().seconds
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    if Task.isCancelled || !self.wantsPlayback { return }
                    let after = self.player.currentTime().seconds
                    if self.player.timeControlStatus == .playing && after.isFinite && before.isFinite && abs(after - before) > 0.5 { return }
                    // 黑屏假 playing：重建续快照位
                    self.rebuildCurrentItem(startAt: self.isLivePlayback ? 0 : snapshot.position)
                    return
                }
                self.resumeAttempts += 1
                self.performResume(snapshot: snapshot)
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled else { return }
                // waiting 不算恢复成功（死 item 也停 waiting），继续退避到落错误页
                if self.player.timeControlStatus == .playing {
                    return
                }
            }
            guard let self, self.wantsPlayback else { return }
            if self.player.timeControlStatus != .playing {
                self.errorText = "恢复播放失败，可重试或切内核"
                self.isPaused = true
                if !self.failureFired {
                    self.failureFired = true
                    self.onFailure?()
                }
            }
        }
    }

    private func performResume(snapshot: (position: Double, wasPlaying: Bool)) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let item = player.currentItem
        let itemDead = item == nil || item?.status == .failed || pendingFailureDuringInterruption
        if itemDead {
            // 会话已死/URL 可能过期：真重建（同 URL 同头重新 load）。
            // 现铸新 URL 需宿主 resolve 回调，现行接线没有——边界：令牌真过期
            // 时重建仍会失败，错误页重试/切内核兜底，不假装能现铸。
            rebuildCurrentItem(startAt: isLivePlayback ? 0 : snapshot.position)
            return
        }
        if !isLivePlayback {
            let cur = player.currentTime().seconds
            // 位置被系统重置/倒退才 seek 回快照；正常推进中不打断
            if !cur.isFinite || cur < snapshot.position - 2 {
                seek(time: snapshot.position)
            }
        }
        errorText = nil
        // 走 play() 统一查续播定位标志，不直调 playImmediately 绕静音兜底
        play()
    }

    // 错误页「重试」真重建：同 URL 强制重载，位置取快照/当前进度，不从头
    func retryPlayback() {
        let pos = resumeSnapshot?.position ?? Double(currentTime)
        resumeSnapshot = nil
        wantsPlayback = true
        failureFired = false
        rebuildCurrentItem(startAt: isLivePlayback ? 0 : pos)
    }

    private func rebuildCurrentItem(startAt: Double) {
        guard let url = loadedURL else { return }
        let headers = loadedHeaders
        loadedURL = nil
        loadedHeaders = [:]
        pendingFailureDuringInterruption = false
        load(url: url, headers: headers, startAt: startAt,
             bufferSeconds: lastBufferSeconds, isLive: isLivePlayback,
             knownDuration: knownDuration)
    }

    var lastSeekAt = Date.distantPast
    func seek(time: TimeInterval) {
        // 用户 seek 作废续播定位：旧续播回调不许覆盖用户位置/解静音误播；
        // 暂停中 seek 同理，之后 play 不被旧回调带回续播点。
        cancelResumeSeek()
        resumeSeekGeneration += 1
        let generation = resumeSeekGeneration
        lastSeekAt = Date()
        var clamped = max(0, time)
        if knownDuration > 0 { clamped = min(clamped, knownDuration) }
        // 重封装 EVENT 清单：只能 seek 到已产出分片范围内，拖到未产出处
        // AVPlayer 会贴边缘等数据像冻住；按 seekableTimeRanges 末端钳制，
        // 产出追上后范围自然变大。规矩 VOD 全范围不受影响。
        // 不以 knownDuration>0 为门：总时长未知（demuxer 没探到）时横滑/
        // 快进/跳片头同样不许 seek 到未产出处。
        if let item = player.currentItem, !item.duration.seconds.isFinite {
            let end = seekableEnd
            if end > 0 { clamped = min(clamped, max(0, end - 1)) }
        }
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        // seek 前加大前向缓冲（至少 60 秒），拖后不因缓冲不足定住
        if let item = player.currentItem {
            item.preferredForwardBufferDuration = min(120, max(item.preferredForwardBufferDuration, 60))
        }
        // 容差 0.5 秒:零容差在 HLS 上要等关键帧精确落点,拖动/快进明显卡顿;0.5 秒内误差无感
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        let resume = wantsPlayback
        let item = player.currentItem
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item,
                      generation == self.resumeSeekGeneration else { return }
                // 宽限从定位落地起算，长 seek 不吃宽限（与续播定位同口径）
                self.lastSeekAt = Date()
                // 拖后恢复播放：seek 落地后若原本在播就 play，不定在暂停帧
                if resume, self.wantsPlayback { self.play() }
            }
        }
        currentTime = max(0, Int(clamped))
    }

    func startPictureInPicture() {
        guard let pipController, pipController.isPictureInPicturePossible else { return }
        pipController.startPictureInPicture()
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        isPiPActive = true
        // 页内开小窗即登记 owner，新页接管时才停得掉（不必等退页 teardown）
        NativePiPSession.shared.activeCoordinator = self
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        isPiPActive = false
        if NativePiPSession.shared.activeCoordinator === self {
            NativePiPSession.shared.activeCoordinator = nil
        }
        // 小窗关掉且播放页已退场（被 session 持有）才真正拆；页内关小窗不拆播放
        if NativePiPSession.shared.coordinator === self {
            NativePiPSession.shared.coordinator = nil
            forceTeardown()
        } else if wantsPlayback && player.timeControlStatus == .paused {
            // 页内关小窗系统可能顺手暂停：按意图续播原位置（BUG-21 小窗进出）
            let pos = player.currentTime().seconds
            resumeSnapshot = (position: pos.isFinite ? max(0, pos) : Double(currentTime),
                              wasPlaying: true)
            attemptResume(reason: .appBackground)
        }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                     failedToStartPictureInPictureWithError error: Error) {
        if NativePiPSession.shared.activeCoordinator === self {
            NativePiPSession.shared.activeCoordinator = nil
        }
        // 退页后小窗启动失败：session 强持有的 coordinator 没人看，不能后台续播；
        // 页内手动启动失败 session 未持有，不拆页内播放。
        if NativePiPSession.shared.coordinator === self {
            NativePiPSession.shared.coordinator = nil
            forceTeardown()
        }
    }

    // 被新页接管时停本会话：停小窗+拆播放；先清 session owner 再拆，
    // 迟到的 didStop 回调核不到 owner 不会误拆新页。
    func stopPiPSession() {
        if NativePiPSession.shared.activeCoordinator === self {
            NativePiPSession.shared.activeCoordinator = nil
        }
        if NativePiPSession.shared.coordinator === self {
            NativePiPSession.shared.coordinator = nil
        }
        pipController?.stopPictureInPicture()
        forceTeardown()
    }

    func teardown() {
        // PiP 活跃时退页不杀小窗：session 持有 coordinator 继续播，didStop 再拆
        if pipController?.isPictureInPictureActive == true {
            NativePiPSession.shared.coordinator = self
            NativePiPSession.shared.activeCoordinator = self
            return
        }
        forceTeardown()
    }

    private func forceTeardown() {
        if NativePiPSession.shared.activeCoordinator === self {
            NativePiPSession.shared.activeCoordinator = nil
        }
        if NativePiPSession.shared.coordinator === self {
            NativePiPSession.shared.coordinator = nil
        }
        pause()
        resumeSeekGeneration += 1
        resumeSeekInFlight = false
        pendingStartAt = 0
        if didApplyStartMute {
            // 切内核交接静音态；真退场且继承了系统静音才恢复系统音量，
            // 被新内核 claim 则不恢复（新内核接管恢复职责）。
            let saved = inheritedSavedVolume
            PlayerPrefs.releaseStartMute(owner: muteOwner, muted: isMutedUser,
                                         savedVolume: saved, source: "native") {
                if let saved,
                   AVAudioSession.sharedInstance().outputVolume <= 0.01 {
                    MainActor.assumeIsolated { NativeSystemVolume.set(saved > 0.01 ? saved : 0.5) }
                }
            }
        }
        resumeTask?.cancel(); resumeTask = nil
        resumeSnapshot = nil
        MainActor.assumeIsolated { interruptionMonitor.stop() }
        pipController?.delegate = nil
        pipController = nil
        pipLayer = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        statusObservation?.invalidate(); statusObservation = nil
        sizeObservation?.invalidate(); sizeObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player.replaceCurrentItem(with: nil)
        loadedURL = nil
        loadedHeaders = [:]
    }

    // MARK: 字幕 / 音轨（AVMediaSelectionGroup）

    func selectionGroup(_ characteristic: AVMediaCharacteristic) -> AVMediaSelectionGroup? {
        player.currentItem?.asset.mediaSelectionGroup(forMediaCharacteristic: characteristic)
    }

    func selectedOption(_ characteristic: AVMediaCharacteristic) -> AVMediaSelectionOption? {
        guard let item = player.currentItem, let group = selectionGroup(characteristic) else { return nil }
        return item.currentMediaSelection.selectedMediaOption(in: group)
    }

    func select(option: AVMediaSelectionOption?, characteristic: AVMediaCharacteristic) {
        guard let item = player.currentItem, let group = selectionGroup(characteristic) else { return }
        item.select(option, in: group)
        objectWillChange.send()
    }
}

// 系统音量（继承 Aether/FS 静音恢复用；MPVolumeView 隐藏挂窗同法）
@MainActor enum NativeSystemVolume {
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
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 80_000_000)
            apply()
        }
    }
}

struct NativePlayerLayerView: UIViewRepresentable {
    @ObservedObject var coordinator: NativePlayerCoordinator

    func makeUIView(context: Context) -> PlayerLayerHostView {
        let view = PlayerLayerHostView()
        view.playerLayer.player = coordinator.player
        view.playerLayer.videoGravity = coordinator.gravity
        coordinator.attach(layer: view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: PlayerLayerHostView, context: Context) {
        uiView.playerLayer.videoGravity = coordinator.gravity
        // 退全屏画面全黑修复：旋转缩回小窗后强制画面层按新尺寸重排重绘；
        // player 被摘掉时重新挂上（进度在 coordinator，不重连不归0）。
        if uiView.playerLayer.player !== coordinator.player {
            uiView.playerLayer.player = coordinator.player
        }
        uiView.setNeedsLayout()
        uiView.layoutIfNeeded()
        uiView.layer.setNeedsDisplay()
    }
}

final class PlayerLayerHostView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
