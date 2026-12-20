import SwiftUI
import AVKit

/// AirPlay 路由钮：系统 AVRoutePickerView，小尺寸无底框与顶栏现行风格一致。
/// 原生 AVPlayer 直达投屏；重封装是 127.0.0.1 本地流电视拉不到，顶栏改切原生再投。
struct AirPlayRouteButton: UIViewRepresentable {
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

struct RexOverlay: View {
    @ObservedObject var coordinator: NativePlayerCoordinator
    @Binding var kernel: String
    var onClose: () -> Void
    var onFullscreen: () -> Void
    var onInteract: () -> Void = {}
    // 面板入口：episodes / variants / danmaku / tracks / info / kernel / skip
    var onPanel: (String) -> Void = { _ in }
    var onNext: (() -> Void)? = nil
    var onPrev: (() -> Void)? = nil
    // isLive 单一口径：宿主判定传入，不再用 totalTime==0 自判（点播加载期也为 0 会误判直播）
    var isLive = false
    var inline = false
    // 全屏布局（照图）：标题/喜欢/选集由宿主下传，无收藏身份不显喜欢钮
    var title: String = ""
    var isFavorite: Bool? = nil
    var onFavorite: (() -> Void)? = nil
    var hasEpisodes = false
    // 倍速浮层开合上报宿主：自动隐藏守卫纳入 showSpeed，浮层开时不关控制层
    var onSpeedChange: (Bool) -> Void = { _ in }
    @State private var showSpeed = false
    // 拖动进度条时只更新本地预览值，松手才 seek 一次。
    @State private var scrubTime: Double? = nil
    @AppStorage("seekSeconds") private var seekSeconds = 10
    @AppStorage("settings.longPressRate") private var longPressRate = 2.0
    @State private var rateBeforeLongPress: Float? = nil
    @State private var boostHint = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            LinearGradient(colors: [.black.opacity(0.45), .clear, .clear, .black.opacity(0.45)],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
            if inline {
                VStack(spacing: 0) {
                    topBar
                    Spacer().allowsHitTesting(false)
                    centerControls
                    Spacer().allowsHitTesting(false)
                    bottomBar
                    if !isLive { progressBar }
                }
            } else {
                // 全屏照图布局；内嵌 16:9 小窗保持原样不回归
                FullscreenPlayerChrome(
                    title: title, infoLine: infoLine, isLive: isLive,
                    playing: !coordinator.isPaused, isFavorite: isFavorite,
                    onClose: { onClose() },
                    onRotate: { onFullscreen() },
                    onRefresh: { coordinator.retryPlayback() },
                    onPiP: { coordinator.startPictureInPicture() },
                    onFavorite: onFavorite,
                    onScreenshot: {
                        PlayerScreenshot.save(
                            PlayerScreenshot.frame(from: coordinator.player.currentItem))
                    },
                    onSpeed: { setSpeed(!showSpeed) },
                    onAudio: { onPanel("audio") },
                    onSubtitle: { onPanel("subtitle") },
                    onDanmaku: { onPanel("danmaku") },
                    onMore: { onPanel("settings") },
                    onPrev: onPrev, onNext: onNext,
                    onPlayPause: {
                        if coordinator.isPaused { coordinator.play() }
                        else { coordinator.pause() }
                    },
                    onEpisodes: hasEpisodes ? { onPanel("episodes") } : nil,
                    onInteract: onInteract,
                    airPlay: { airPlayButton },
                    progress: { progressBarWithTimes })
                .padding(.horizontal, 16)
                .padding(.top, topInset)
                .padding(.bottom, 10)
            }
            if showSpeed {
                // 点外关闭层避开顶栏区：浮层开着时叉仍可点（旧版全屏层先吃掉叉的点按）
                VStack(spacing: 0) {
                    Color.clear.frame(height: topInset + 64).allowsHitTesting(false)
                    Color.black.opacity(0.001)
                        .onTapGesture { setSpeed(false) }
                }
                .ignoresSafeArea(edges: inline ? [] : .all)
                speedPopover
                    .padding(.trailing, 16)
                    .padding(.top, inline ? 0 : topInset + 52)
                    .padding(.bottom, inline ? 96 : 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: inline ? .bottomTrailing : .topTrailing)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay(alignment: .top) {
            if boostHint {
                Text("\(String(format: "%g", longPressRate))× 快进中")
                    .font(.headline.monospacedDigit()).foregroundStyle(.white)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .padding(.top, 70).allowsHitTesting(false)
            }
        }
        // 长按临时倍速（照映匣）：按住 2×、松手恢复原倍速；与按钮点按并行不抢
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45)
                .sequenced(before: DragGesture(minimumDistance: 0))
                .onChanged { state in
                    if case .second(_, _) = state, rateBeforeLongPress == nil, !coordinator.isPaused {
                        rateBeforeLongPress = coordinator.rate
                        coordinator.rate = Float(longPressRate)
                        boostHint = true
                    }
                }
                .onEnded { _ in
                    if let r = rateBeforeLongPress { coordinator.rate = r }
                    rateBeforeLongPress = nil; boostHint = false
                })
        .animation(Theme.Motion.base, value: showSpeed)
        .onChange(of: showSpeed) { onSpeedChange($0) }
    }

    // 顶栏一行：叉44+标题+LIVE+弹44+更多44，与 Aether 页同位同序。
    // 信息胶囊/时钟仅宽≥700 显示，旋转/字幕音轨/信息/PiP 收进更多菜单。
    private var topBar: some View {
        GeometryReader { geo in
            HStack(spacing: 10) {
                // 内嵌详情已有悬浮返回钮常显，这里再放一个会双箭头重叠，只留悬浮那个
                if !inline {
                    glassButton("chevron.left") { onClose() }
                        .accessibilityLabel("关闭")
                }
                Spacer()
                if isLive {
                    Text("LIVE").font(.caption.bold()).foregroundStyle(.white).lineLimit(1).fixedSize()
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Theme.live, in: Capsule())
                }
                if geo.size.width >= 700 {
                    if let info = infoText {
                        Text(info).font(.caption2.monospacedDigit()).lineLimit(1).fixedSize()
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    Text(clockText).font(.subheadline.monospacedDigit())
                        .foregroundStyle(.white).lineLimit(1).fixedSize()
                }
                airPlayButton
                Button { onInteract(); onPanel("danmaku") } label: {
                    Text("弹").font(.headline.bold()).foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("弹幕")
                // 齿轮开设置面板（竖屏底部弹屏/横屏右侧栏，照映匣），不再弹系统菜单；
                // 内核/画面/清晰度/选集/跳过/字幕/信息/PiP/旋转全收进设置面板
                Button { onInteract(); onPanel("settings") } label: {
                    Image(systemName: "gearshape").font(.headline.bold()).foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("设置")
            }
        }
        .frame(height: 44)
        // 横向安全区与 Aether 页同公式 max(12, safeArea+4)，横屏刘海侧不贴边
        .padding(.leading, max(12, windowSafeArea.left + 4))
        .padding(.trailing, max(12, windowSafeArea.right + 4))
        .padding(.top, topInset)
        .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                                removal: .move(edge: .top).combined(with: .opacity)))
    }

    @ViewBuilder private var airPlayButton: some View {
        if kernel == "remux" {
            // 重封装本地流投不了：点 AirPlay 切原生（分离音轨切原生无声，toast 明说）
            Button {
                onInteract()
                NotificationCenter.default.post(
                    name: Notification.Name("MerlinToast"),
                    object: "重封装本地流不能投屏，已切系统原生，再点 AirPlay 选电视")
                kernel = "avplayer"
            } label: {
                Image(systemName: "airplayvideo").font(.system(size: 19)).foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("AirPlay 投屏（切原生）")
        } else {
            AirPlayRouteButton()
                .frame(width: 36, height: 36)
                .accessibilityLabel("AirPlay 投屏")
        }
    }

    // 全屏左下一行真数据：编码 高度p 帧率 码率，拿不到的项不编
    private var infoLine: String? {
        var parts: [String] = []
        if let c = coordinator.videoCodec { parts.append(c) }
        if coordinator.naturalSize.height > 0 {
            parts.append("\(Int(coordinator.naturalSize.height))p")
        }
        if let fps = coordinator.frameRate, fps > 0 {
            parts.append(String(format: "%.0fFPS", fps))
        }
        if coordinator.videoBitrate > 0 {
            parts.append(String(format: "%.1fmbps", coordinator.videoBitrate / 1_000_000))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "  ")
    }

    private var progressBarWithTimes: some View {
        HStack(spacing: 10) {
            Text(fmt(Int(scrubTime ?? Double(coordinator.currentTime))))
                .font(.footnote.monospacedDigit()).foregroundStyle(.white)
                .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
            progressBar
            Text(coordinator.totalTime > 0 ? fmt(coordinator.totalTime) : "--:--")
                .font(.footnote.monospacedDigit()).foregroundStyle(.white)
                .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
        }
    }

    private var centerControls: some View {
        HStack(spacing: 22) {
            if let onPrev, !isLive {
                glassButton("backward.end.fill") { onInteract(); onPrev() }
                    .accessibilityLabel("上一集")
            }
            if !isLive {
                glassButton("gobackward") {
                    onInteract()
                    coordinator.seek(time: TimeInterval(max(0, coordinator.currentTime - seekSeconds)))
                }
            }
            Button {
                onInteract()
                if coordinator.isPaused { coordinator.play() }
                else { coordinator.pause() }
            } label: {
                Image(systemName: coordinator.isPaused ? "play.fill" : "pause.fill")
                    .font(.title2).foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(coordinator.isPaused ? "播放" : "暂停")
            if !isLive {
                glassButton("goforward") {
                    onInteract()
                    coordinator.seek(time: TimeInterval(coordinator.currentTime + seekSeconds))
                }
            }
            if let onNext, !isLive {
                glassButton("forward.end.fill") { onInteract(); onNext() }
                    .accessibilityLabel("下一集")
            }
        }
        .transition(.opacity)
    }

    // 进度条：44 热区，拖动气泡定宽 140 跟随圆点并按实测宽钳制不出界，松手才 seek
    private var progressBar: some View {
        HStack(spacing: 10) {
            GeometryReader { geo in
                // 总时长未知（demuxer 也没探到）不许拉满冒充播完：比例 0、
                // 右侧显 --:-- 明说拿不到；已知时按真实总时长算比例
                let knownTotal = Double(coordinator.totalTime)
                let total = max(1, knownTotal)
                let frac = knownTotal > 0
                    ? min(1, max(0, (scrubTime ?? Double(coordinator.currentTime)) / total))
                    : 0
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
                        onInteract()
                        guard knownTotal > 0 else { return }
                        // 预览与松手落点同钳已产出范围：旧版预览可拖到
                        // totalTime、松手被 seek 钳回已产出边缘，预览骗人
                        let end = coordinator.seekableEnd
                        let cap = end > 0 ? min(total, max(0, end - 1)) : total
                        scrubTime = min(cap, max(0, Double(v.location.x / max(geo.size.width, 1)) * total))
                    }
                    .onEnded { _ in
                        if let target = scrubTime {
                            coordinator.seek(time: target)
                            scrubTime = nil
                        }
                    })
                .overlay(alignment: .topLeading) {
                    if let s = scrubTime {
                        Text("\(fmt(Int(s))) / \(coordinator.totalTime > 0 ? fmt(coordinator.totalTime) : "--:--")")
                            .font(.caption.bold().monospacedDigit())
                            .foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.8)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .frame(width: 140)
                            .background(.regularMaterial, in: Capsule())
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

    // 底栏照映匣：左时间胶囊、右倍速+全屏；内核/填充/清晰度/选集/下一集/跳过进顶栏更多菜单
    private var bottomBar: some View {
        HStack(spacing: 10) {
            Text("\(fmt(Int(coordinator.currentTime))) / \(coordinator.totalTime > 0 ? fmt(coordinator.totalTime) : "--:--")")
                .font(.footnote.monospacedDigit()).foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
            Spacer()
            if !isLive {
                Button { onInteract(); setSpeed(!showSpeed) } label: {
                    pill(coordinator.rate == 1 ? "倍速" : String(format: "%.2gx", coordinator.rate))
                }
            }
            if hasEpisodes && !isLive {
                Button { onInteract(); onPanel("episodes") } label: { pill("选集") }
            }
            glassButton("pip.enter") { onInteract(); coordinator.startPictureInPicture() }
                .accessibilityLabel("画中画")
            glassButton("ellipsis") { onInteract(); onPanel("settings") }
                .accessibilityLabel("更多")
            glassButton("arrow.up.left.and.arrow.down.right") { onInteract(); onFullscreen() }
                .accessibilityLabel("全屏")
        }
        .padding(.horizontal, 16)
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .move(edge: .bottom).combined(with: .opacity)))
    }

    // 倍速浮层：3×3 网格防横屏溢出（旧版 9 行竖列高约 400pt，横屏裁档位）；
    // 选中纯 accent，点外关闭。倍速读写 coordinator 真实值，无本地副本脱节。
    private var speedPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("倍速").font(.footnote.bold()).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.fixed(72)), GridItem(.fixed(72)), GridItem(.fixed(72))], spacing: 8) {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3], id: \.self) { r in
                    Button {
                        onInteract()
                        coordinator.rate = r
                        UserDefaults.standard.set(Double(r), forKey: SettingsKey.defaultRate)
                        setSpeed(false)
                    } label: {
                        HStack(spacing: 2) {
                            Text(String(format: "%.2gx", r)).monospacedDigit()
                            if coordinator.rate == r {
                                Image(systemName: "checkmark").font(.caption.bold())
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(coordinator.rate == r ? .white : .primary)
                        .frame(width: 72, height: 40)
                        .background(coordinator.rate == r ? Theme.accent : Theme.accentSoft,
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
        .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
    }

    private func setSpeed(_ open: Bool) {
        withAnimation(Theme.Motion.base) { showSpeed = open }
    }

    private var windowSafeArea: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first?.windows.first?.safeAreaInsets ?? .zero
    }
    // 内嵌竖屏小窗在状态栏下方，顶栏只需小边距；按全屏安全区加会把按钮顶出窗外被裁
    private var topInset: CGFloat { inline ? 8 : max(12, windowSafeArea.top + 4) }
    private var clockText: String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return f.string(from: Date())
    }
    // 信息胶囊：分辨率档位 + 实时视频码率（拿不到就不显示，不编）
    private var infoText: String? {
        guard UserDefaults.standard.object(forKey: "settings.showVideoInfo") as? Bool ?? true
        else { return nil }
        let size = coordinator.naturalSize
        guard size.width > 0 else { return nil }
        var parts: [String] = []
        // 按宽判档：4K 宽银幕 3840×1608 高只有 1608，按高会误标 1080P
        if size.width >= 3500 || size.height >= 2000 { parts.append("4K") }
        else if size.width >= 1900 || size.height >= 1000 { parts.append("1080P") }
        else if size.width >= 1200 || size.height >= 700 { parts.append("720P") }
        else { parts.append("\(Int(size.width))×\(Int(size.height))") }
        if coordinator.videoBitrate > 0 {
            parts.append(String(format: "%.1f Mbps", coordinator.videoBitrate / 1_000_000))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func fmt(_ s: Int) -> String {
        s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                  : String(format: "%d:%02d", s / 60, s % 60)
    }
    private func pill(_ text: String) -> some View {
        Text(text).font(.footnote.bold()).foregroundStyle(.white).lineLimit(1).fixedSize()
            .padding(.horizontal, 10).padding(.vertical, 5)
            .frame(minHeight: 30)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 0.5))
            .contentShape(Rectangle())
    }

    private func glassButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.footnote).foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                .contentShape(Rectangle())
        }
    }
}


/// 失败页全内核切换行（主模块版）：当前标明、已试失败标灰、其余可切
struct KernelSwitchRow: View {
    let current: String
    var failedKernels: [String] = []
    let onSwitch: (String) -> Void

    var body: some View {
        VStack(spacing: 6) {
            Text("切换内核").font(.caption).foregroundStyle(.white.opacity(0.7))
            HStack(spacing: 8) {
                ForEach([("aether", "Aether"), ("fsplayer", "FSPlayer"),
                         ("avplayer", "系统原生"), ("remux", "封装")], id: \.0) { value, label in
                    let isCurrent = value == current
                    let triedFailed = failedKernels.contains(value) || isCurrent
                    Button {
                        if !triedFailed { onSwitch(value) }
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
}
