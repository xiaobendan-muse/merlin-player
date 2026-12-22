import SwiftUI
import AVFoundation
import UIKit
import Photos

// 播放设置面板（照映匣形态）：竖屏底部弹屏、横屏右侧栏，共用同一份内容。
// 本文件同时编进 MerlinPlayer / AetherKit / FSKit 三个 target，三内核同貌；
// 只放呈现与状态回显，真实动作全走 actions 回调、子页内容由各内核注入
// （内核/清晰度/字幕音轨/播放信息/跳过标记/选集复用各内核原面板内容）。
// 不放假按钮：智能补帧（底板无能力）、截图（未逐内核验真帧）、喜欢（播放页
// 无收藏状态下传）不照搬，网格只排真能生效的项。

// 画面模式照映匣双维度（源码 PictureTaps.swift / PlayerPanel.swift 核实）：
// 第一钮填充循环 适应屏幕→填满屏幕→拉伸；第二钮比例循环 原始比例→16:9→4:3。
// 两钮各自点按循环、非默认档白底黑字，「画面」行显示填充档。
enum PictureMode {
    static let fillTitles = ["适应屏幕", "填满屏幕", "拉伸"]
    static let aspectTitles = ["原始比例", "16:9", "4:3"]
    static func ratio(_ aspect: Int) -> CGFloat? {
        aspect == 1 ? 16.0 / 9.0 : aspect == 2 ? 4.0 / 3.0 : nil
    }
    static func loadFill() -> Int {
        if let v = UserDefaults.standard.object(forKey: "settings.fillMode") as? Int { return min(2, max(0, v)) }
        return UserDefaults.standard.bool(forKey: "settings.aspectFill") ? 1 : 0
    }
    // 默认原始比例（用户改定，不固定 16:9）：v3 键无值一律原始，
    // 不带 v2 时期默认 16:9 的残留；手动选 16:9/4:3 后写 v3 持久化。
    static func loadAspect() -> Int {
        guard let v = UserDefaults.standard.object(forKey: "settings.aspectMode.v3") as? Int
        else { return 0 }
        return min(2, max(0, v))
    }
    static func save(fill: Int, aspect: Int) {
        UserDefaults.standard.set(fill, forKey: "settings.fillMode")
        UserDefaults.standard.set(aspect, forKey: "settings.aspectMode.v3")
    }
    // 画面盒：原始比例=整个容器；显式比例（16:9/4:3）真生效填满窗：
    // 按所选比例放大到盖满容器（cover），溢出部分由宿主裁掉、上下左右不留黑边。
    // 旧版 fit 进容器，选 16:9 仍填不满（真机反馈）。
    static func box(container: CGSize, fill: Int, aspect: Int) -> CGSize {
        guard let r = ratio(aspect), container.width > 0, container.height > 0 else { return container }
        if fill == 2 { return container } // 拉伸：直接满窗
        let w = max(container.width, container.height * r)
        return CGSize(width: w, height: w / r)
    }
    // 渲染缩放：宿主画面层先铺满容器，再按 cover 盒/容器比放大裁切。
    // 只给画面层设超大 frame 在部分内核表面（Metal/FS）会被内部布局钳回，
    // 选 16:9 看着没生效；scaleEffect 是真变换，三内核同口径必生效。
    // 旋转画面（三核统一）：90/270 时画面层宽高互换再 rotationEffect，
    // 旋转后包围盒恰回容器尺寸不裁切；填充/比例缩放按互换后的盒算。
    // 只转画面层，控件/弹幕/手势层不转。引擎无旋转 API 也能真生效，
    // 因为三核画面层都是宿主 SwiftUI 视图（AVPlayerLayer/Metal/FS view）。
    static func surfaceSize(container: CGSize, rotation: Int) -> CGSize {
        rotation % 180 == 0 ? container
            : CGSize(width: container.height, height: container.width)
    }
    static func coverScale(container: CGSize, fill: Int, aspect: Int) -> CGSize {
        guard container.width > 0, container.height > 0 else { return CGSize(width: 1, height: 1) }
        let b = box(container: container, fill: fill, aspect: aspect)
        return CGSize(width: b.width / container.width, height: b.height / container.height)
    }
}

// Marco 手势状态机（只借形态）：双击左/中/右分区自定义、长按横滑调档、上滑锁定。
// 三内核共用同一套键与档位，宿主只负责把动作落到各自播放器。
enum PlayerGesturePrefs {
    static func doubleTapAction(x: CGFloat, width: CGFloat) -> String {
        let zone = width > 0 && x < width / 3 ? "Left"
            : width > 0 && x > width * 2 / 3 ? "Right" : "Center"
        let fallback = zone == "Left" ? "seekBack" : zone == "Right" ? "seekForward" : "playPause"
        return UserDefaults.standard.string(forKey: "settings.doubleTap" + zone) ?? fallback
    }
    // 长按基速横滑调档：每 60pt 一档，钳 1.25–3×（Marco 档位）
    static func adjustedRate(base: Double, dx: CGFloat) -> Float {
        let steps = [1.25, 1.5, 1.75, 2.0, 2.5, 3.0]
        let start = steps.enumerated().min { abs($0.element - base) < abs($1.element - base) }?.offset ?? 3
        let idx = min(steps.count - 1, max(0, start + Int((dx / 60).rounded())))
        return Float(steps[idx])
    }
    static func rateText(_ rate: Float) -> String {
        String(format: "%g× 快进中 · 横滑调档", rate)
    }
}

// 播放设置第一档统一偏好层（2026-12-21 照映匣思路、只借分层不抄代码）：
// 设置页与三内核播放面板共用同一份 UserDefaults 键，不各存一份。
// 键名不用带点新段以外的形态问题：沿用 settings.* 既有口径，读时直读
// UserDefaults（不靠 @AppStorage 子视图刷新），写时设置页即时落盘。
enum PlayerPrefs {
    static var startsMuted: Bool {
        UserDefaults.standard.object(forKey: "settings.startsMuted") as? Bool ?? false
    }
    // 倍速按剧键：只认「 · 」集名分隔，剧名内含裸「·」不截断（旧版按裸·
    // 截首段，不同剧同首段串速）；空标题/空剧名回 nil，读写都不落盘。
    static func showSpeedKey(title: String) -> String? {
        let head = title.components(separatedBy: " · ").first ?? title
        let key = head.trimmingCharacters(in: .whitespaces)
        return key.isEmpty ? nil : key
    }
    static func savedShowRate(title: String) -> Double? {
        guard let key = showSpeedKey(title: title) else { return nil }
        if let v = UserDefaults.standard.object(forKey: "speed." + key) as? Double {
            return v
        }
        // 旧键迁移读：旧版按裸·截首段存的，同键不重复查
        let legacy = title.components(separatedBy: "·").first?
            .trimmingCharacters(in: .whitespaces) ?? ""
        if !legacy.isEmpty, legacy != key {
            return UserDefaults.standard.object(forKey: "speed." + legacy) as? Double
        }
        return nil
    }
    static func rememberShowRate(title: String, rate: Float) {
        guard let key = showSpeedKey(title: title) else { return }
        UserDefaults.standard.set(Double(rate), forKey: "speed." + key)
    }
    // 实时倍速直传（分离音轨合流用）：三内核时钟 tick 发布当前实际倍速
    // （含长按临时倍速），伴随音轨直读，不再靠时钟差估算。带时间戳，
    // 超 15 秒无发布视为无活内核，读方回落按剧/默认倍速。
    static func publishLiveRate(_ rate: Float) {
        let ud = UserDefaults.standard
        ud.set(Double(rate), forKey: "liveRate.value")
        ud.set(Date().timeIntervalSince1970, forKey: "liveRate.at")
    }
    static var liveRate: Float? {
        let ud = UserDefaults.standard
        let at = ud.double(forKey: "liveRate.at")
        guard at > 0, Date().timeIntervalSince1970 - at < 15,
              let v = ud.object(forKey: "liveRate.value") as? Double,
              v >= 0.25, v <= 4 else { return nil }
        return Float(v)
    }
    // 当前有效静音（分离音轨合流用）：活会话的 muteSession 为准
    // （手动静音/取消都经 syncMuteSession 落盘）；无活会话回开始静音设置。
    // 陈旧会话（alive=false）不认，防上一会话静音残留把伴随音轨永久压死。
    static var currentMuted: Bool {
        let ud = UserDefaults.standard
        if ud.bool(forKey: "muteSession.alive"),
           ud.string(forKey: "muteSession.owner") != nil {
            return ud.bool(forKey: "muteSession.muted")
        }
        return startsMuted
    }
    // 开始静音会话交接（三内核共用 UserDefaults，本文件编进三个 target，
    // 静态变量跨 framework 不共享，只能落盘交接）：切内核/切集新视图先 claim
    // 上一视图的静音态（用户已取消静音不重新静音、仍静音则继承），退场视图
    // 延迟恢复系统音量，新视图 claim 后旧视图不再恢复，防恢复覆盖新会话。
    struct StartMuteState {
        var muted: Bool
        var savedVolume: Float?
        var source: String
    }
    private static let muteOwnerKey = "muteSession.owner"
    private static let muteAtKey = "muteSession.at"
    private static let muteAliveKey = "muteSession.alive"
    private static let muteMutedKey = "muteSession.muted"
    private static let muteSavedKey = "muteSession.savedVolume"
    private static let muteSourceKey = "muteSession.source"
    static func claimStartMute(owner: String) -> StartMuteState? {
        let ud = UserDefaults.standard
        let prevOwner = ud.string(forKey: muteOwnerKey)
        let at = ud.double(forKey: muteAtKey)
        let age = Date().timeIntervalSince1970 - at
        // 上一视图还活着（切集/切内核新旧视图重叠）或刚退场 3 秒内：继承
        let inherit = prevOwner != nil && prevOwner != owner
            && ((ud.bool(forKey: muteAliveKey) && age < 15) || age < 3)
        let state = inherit ? StartMuteState(
            muted: ud.bool(forKey: muteMutedKey),
            savedVolume: ud.object(forKey: muteSavedKey) as? Double != nil
                ? Float(ud.double(forKey: muteSavedKey)) : nil,
            source: ud.string(forKey: muteSourceKey) ?? "") : nil
        ud.set(owner, forKey: muteOwnerKey)
        ud.removeObject(forKey: "muteSession.orphanRetry")
        ud.set(true, forKey: muteAliveKey)
        ud.set(Date().timeIntervalSince1970, forKey: muteAtKey)
        if state == nil {
            ud.set(false, forKey: muteMutedKey)
            ud.removeObject(forKey: muteSavedKey)
        }
        return state
    }
    static func updateStartMute(owner: String, muted: Bool,
                                savedVolume: Float?, source: String) {
        let ud = UserDefaults.standard
        guard ud.string(forKey: muteOwnerKey) == owner else { return }
        ud.set(muted, forKey: muteMutedKey)
        if let savedVolume {
            ud.set(Double(savedVolume), forKey: muteSavedKey)
        } else {
            ud.removeObject(forKey: muteSavedKey)
        }
        ud.set(source, forKey: muteSourceKey)
        ud.set(Date().timeIntervalSince1970, forKey: muteAtKey)
    }
    static func touchStartMute(owner: String) {
        let ud = UserDefaults.standard
        guard ud.string(forKey: muteOwnerKey) == owner else { return }
        // 回页/存活心跳：alive 置真+刷新 muteAt，orphan 重试据此放弃
        ud.set(true, forKey: muteAliveKey)
        ud.set(Date().timeIntervalSince1970, forKey: muteAtKey)
    }
    // 退场：先登记交接态，1.2 秒内无新视图 claim 才真恢复（restore 由调用方
    // 做，内含「用户已改音量不覆盖」判定）；被 claim 则旧视图什么都不做。
    static func releaseStartMute(owner: String, muted: Bool,
                                 savedVolume: Float?, source: String,
                                 restore: @escaping @MainActor () -> Void) {
        let ud = UserDefaults.standard
        guard ud.string(forKey: muteOwnerKey) == owner else { return }
        updateStartMute(owner: owner, muted: muted,
                        savedVolume: savedVolume, source: source)
        ud.set(false, forKey: muteAliveKey)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            let ud = UserDefaults.standard
            guard ud.string(forKey: muteOwnerKey) == owner,
                  !ud.bool(forKey: muteAliveKey) else { return }
            MainActor.assumeIsolated { restore() }
            ud.removeObject(forKey: muteOwnerKey)
            ud.removeObject(forKey: muteAtKey)
        }
    }
    // PiP 退场补释放：视图退场时 PiP 活跃跳过 release，didStop/teardown
    // 时若无新视图 claim（owner 仍旧、alive 残留），恢复系统音量防永久无声。
    // restore 由调用方做（各内核 SystemVolume 不同）；被新页 claim 则不动。
    static func releaseOrphanStartMute(source: String,
                                       restore: @escaping @MainActor (Float?) -> Void) {
        let ud = UserDefaults.standard
        guard ud.string(forKey: muteSourceKey) == source,
              let owner = ud.string(forKey: muteOwnerKey),
              ud.bool(forKey: muteMutedKey) else { return }
        let age = Date().timeIntervalSince1970 - ud.double(forKey: muteAtKey)
        // age 守卫挡回必须延迟重试（退页马上关小窗 age 恒≤5 秒，旧版
        // 挡回无人重试=永久无声）；重试核 owner，新页 claim 后不误放
        guard age > 6 else {
            // 去重键带 scheduledAt：回页再退 muteAt 已变，第二次 release
            // 不被首个重试的去重挡住（丢失唤醒=永久无声）
            let scheduledAt = ud.double(forKey: muteAtKey)
            let retryKey = owner + "|" + String(scheduledAt)
            guard ud.string(forKey: "muteSession.orphanRetry") != retryKey
            else { return }
            ud.set(retryKey, forKey: "muteSession.orphanRetry")
            DispatchQueue.main.asyncAfter(
                deadline: .now() + max(1, 7 - age)) {
                if UserDefaults.standard.string(
                    forKey: "muteSession.orphanRetry") == retryKey {
                    UserDefaults.standard.removeObject(
                        forKey: "muteSession.orphanRetry")
                }
                guard UserDefaults.standard.string(forKey: muteOwnerKey)
                        == owner,
                      UserDefaults.standard.double(forKey: muteAtKey)
                        == scheduledAt else { return }
                releaseOrphanStartMute(source: source, restore: restore)
            }
            return
        }
        ud.removeObject(forKey: "muteSession.orphanRetry")
        let saved = ud.object(forKey: muteSavedKey) as? Double != nil
            ? Float(ud.double(forKey: muteSavedKey)) : nil
        ud.removeObject(forKey: muteOwnerKey)
        ud.removeObject(forKey: muteAtKey)
        ud.set(false, forKey: muteAliveKey)
        ud.set(false, forKey: muteMutedKey)
        MainActor.assumeIsolated { restore(saved) }
    }
    // 后台声音：开=进后台不暂停、不自动 PiP；关=维持原自动 PiP/暂停口径
    static var backgroundSound: Bool {
        UserDefaults.standard.object(forKey: "settings.backgroundSound") as? Bool ?? false
    }
    static var startFullscreen: Bool {
        UserDefaults.standard.object(forKey: "settings.startFullscreen") as? Bool ?? false
    }
    static var fineSpeed: Bool {
        UserDefaults.standard.object(forKey: "settings.fineSpeed") as? Bool ?? false
    }
    // 精细倍速：开=0.5–2.0 每 0.1 一档+2.5/3 两端；关=原粗档
    static var rateSteps: [Float] {
        fineSpeed
            ? (5...20).map { Float($0) / 10 } + [2.5, 3]
            : [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    }
    // 默认画质：last 上次选择（按标签记忆）/ first 第一条 / highest 最高档
    static var qualityDefault: String {
        UserDefaults.standard.string(forKey: "settings.qualityDefault") ?? "last"
    }
    static var lastQualityLabel: String? {
        UserDefaults.standard.string(forKey: "settings.qualityLastLabel")
    }
    static func rememberQualityLabel(_ label: String) {
        let v = label.trimmingCharacters(in: .whitespaces)
        if !v.isEmpty {
            UserDefaults.standard.set(v, forKey: "settings.qualityLastLabel")
        }
    }
    // 按默认画质从标签表选下标；highest 由调用方给分数（标签解析在宿主）
    static func qualityIndex(labels: [String], scores: [Int]) -> Int {
        guard !labels.isEmpty else { return 0 }
        switch qualityDefault {
        case "first":
            return 0
        case "highest":
            return scores.indices.max { scores[$0] < scores[$1] } ?? 0
        default: // last：标签精确匹配，找不到回最高档（旧行为不回归）
            if let last = lastQualityLabel,
               let idx = labels.firstIndex(of: last) { return idx }
            return scores.indices.max { scores[$0] < scores[$1] } ?? 0
        }
    }
    // 控件显隐广播：详情悬浮返回跟本页播放器控件一起显隐（用户定版
    // 不常驻）。来源 UUID 由详情持有、下传三核，接收方只认自家来源，
    // 别页/别内核显隐不串；无来源（独立播放页）不广播不接收。
    static let controlsVisibleName = Notification.Name("MerlinControlsVisible")
    static func postControlsVisible(source: UUID?, visible: Bool) {
        guard let source else { return }
        NotificationCenter.default.post(
            name: controlsVisibleName, object: visible,
            userInfo: ["source": source.uuidString, "visible": visible])
    }
    static func controlsVisible(from note: Notification, source: UUID?) -> Bool? {
        guard let source,
              let src = note.userInfo?["source"] as? String,
              src == source.uuidString,
              let visible = note.userInfo?["visible"] as? Bool else { return nil }
        return visible
    }
    // 按钮显隐：藏按钮≠禁用功能，设置面板里仍有入口；默认全显不回归
    static func buttonVisible(_ name: String) -> Bool {
        UserDefaults.standard.object(forKey: "settings.button." + name) as? Bool ?? true
    }
    static let buttonNames: [(String, String)] = [
        ("airplay", "隔空投送"), ("rotate", "旋转"), ("refresh", "刷新"),
        ("pip", "画中画"), ("favorite", "收藏"), ("screenshot", "截图"),
        ("speed", "倍速"), ("audio", "音轨"), ("subtitle", "字幕"),
        ("danmaku", "弹幕"), ("episodes", "选集"), ("mute", "静音"),
    ]
    // 字幕样式一份数据：自绘 overlay 三处同读；引擎内嵌轨样式由引擎绘制，
    // 不在此假装能改（设置页明示）。
    static var subtitleFontSize: Double {
        min(30, max(11, UserDefaults.standard.object(forKey: "subtitle.fontSize") as? Double ?? 17))
    }
    static var subtitleOutline: Bool {
        UserDefaults.standard.object(forKey: "subtitle.outline") as? Bool ?? true
    }
    static var subtitleColor: Color {
        (UserDefaults.standard.string(forKey: "subtitle.color") ?? "white") == "yellow"
            ? .yellow : .white
    }
    static var subtitleBackground: Double {
        min(0.8, max(0, UserDefaults.standard.object(forKey: "subtitle.background") as? Double ?? 0))
    }
    static var subtitleBottom: Double {
        min(120, max(8, UserDefaults.standard.object(forKey: "subtitle.bottom") as? Double ?? 28))
    }
    // 字幕来源/语言：来源开关（模块外挂/手动添加）+ 首选语言排序
    static var subtitleSourceModule: Bool {
        UserDefaults.standard.object(forKey: "subtitle.sourceModule") as? Bool ?? true
    }
    static var subtitleSourceManual: Bool {
        UserDefaults.standard.object(forKey: "subtitle.sourceManual") as? Bool ?? true
    }
    static var subtitleLanguage: String {
        UserDefaults.standard.string(forKey: "subtitle.language") ?? "zh-Hans"
    }
    // 外挂字幕按首选语言标签排序（简/繁/英关键词），同档保原序
    static func subtitleRank(label: String?) -> Int {
        let t = (label ?? "").lowercased()
        let hans = ["简", "chs", "zh-cn", "zh-hans", "简体", "中文"]
        let hant = ["繁", "cht", "zh-tw", "zh-hant", "繁体"]
        let eng = ["英", "eng", "english", "en"]
        func hit(_ keys: [String]) -> Bool { keys.contains { t.contains($0) } }
        switch subtitleLanguage {
        case "zh-Hant": return hit(hant) ? 0 : hit(hans) ? 1 : hit(eng) ? 2 : 3
        case "en": return hit(eng) ? 0 : hit(hans) || hit(hant) ? 1 : 2
        case "off": return 0
        default: return hit(hans) && !hit(hant) ? 0 : hit(hant) ? 1 : hit(eng) ? 2 : 3
        }
    }
}

// 上滑锁定后整层吃手势，只剩左下解锁钮（与全屏锁钮同貌）
struct GestureLockOverlay: View {
    let onUnlock: () -> Void
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black.opacity(0.001).contentShape(Rectangle())
                .onTapGesture {}
            Button(action: onUnlock) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 19)).foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("解锁")
            .padding(.leading, 16).padding(.bottom, 18)
        }
    }
}

struct PlayerSettingsState {
    var fillMode: Int
    var aspectMode: Int
    var sourceText: String          // 片源与画质行状态：内核 · 清晰度
    var subtitleText: String        // 字幕行状态：关 / 轨名
    var audioText: String = "默认"  // 音频行状态：当前音轨名
    var danmakuText: String?        // nil 不显示弹幕行
    var skipText: String?           // nil 不显示（直播）；未设置 / 已设置
    var timerMode: Int              // 0 关 / -1 播完本集 / >0 分钟（全局单例口径）
    var timerText: String           // 定时瓷砖回显：定时关闭 / 剩 X 分 / 播完本集
    var hasEpisodes: Bool
    var episodeText: String
    var currentEpisodeIndex: Int? = nil // 选集面板打开滚到当前集
    var speedText: String = "1×"    // 倍速行状态：当前倍速
    var rotation: Int = 0           // 旋转画面当前角度 0/90/180/270（三核都有）
    var infoOn: Bool = false  // 视频信息只作用当前屏（会话态，不落盘）
}

struct PlayerSettingsActions {
    var setFillMode: (Int) -> Void
    var setAspectMode: (Int) -> Void
    var setTimer: (Int) -> Void     // 0 关 / -1 播完本集 / >0 分钟
    // 宿主弹幕面板入口；nil 时弹幕行进本面板 danmaku 子页（开关）
    var openDanmaku: (() -> Void)? = nil
    // 旋转/视频信息瓷砖无条件显示，回调必填：漏接编译期就报错，不留假开关
    var rotate: () -> Void
    var toggleInfo: () -> Void
}

struct PlayerSettingsPanel<Subpage: View>: View {
    let state: PlayerSettingsState
    let actions: PlayerSettingsActions
    @Binding var page: String?
    let onClose: () -> Void
    // 视频信息照映匣：只作用当前屏，离开/切屏不带到别屏；
    // 控件出来信息藏、控件隐藏才显（宿主 overlay 判 showControls）
    @ViewBuilder let subpage: (String) -> Subpage

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let page {
                        pageContent(page)
                    } else {
                        rootContent
                    }
                }
                // 底部留安全区：滑杆太靠底拖动触发切App手势，内容上移
                .padding(.bottom, 56)
            }
            // 选集面板打开滚到当前集（旧版长剧集恒停顶部，当前集要手滑找）
            .onChange(of: page) { _, newPage in
                if newPage == "episodes", let idx = state.currentEpisodeIndex {
                    DispatchQueue.main.async {
                        proxy.scrollTo("ep-\(idx)", anchor: .center)
                    }
                }
            }
            .onAppear {
                if page == "episodes", let idx = state.currentEpisodeIndex {
                    DispatchQueue.main.async {
                        proxy.scrollTo("ep-\(idx)", anchor: .center)
                    }
                }
            }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 34) // 底部面板统一上移留安全区，滑杆不触发切App
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // 毛玻璃菜单（Marco 形态，实用优先）：ultraThinMaterial 透出画面，
        // 再压一层深色保证白字在亮画面/浅色外观下都看得清，不做纯透。
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.45))
        .environment(\.colorScheme, .dark)
    }

    private var header: some View {
        HStack(spacing: 10) {
            if page != nil {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { page = nil }
                } label: {
                    // 小返回无圆底，与全页小返回同形
                    Image(systemName: "chevron.left")
                        .font(.system(size: 20, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("返回设置")
            }
            Text(pageTitle).font(.title3.bold()).foregroundStyle(.white)
            Spacer()
            Button { onClose() } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.bold()).foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("关闭设置")
        }
    }

    private var pageTitle: String {
        switch page {
        case "source": return "片源与画质"
        case "tracks", "subtitle": return "字幕"
        case "audio": return "音频"
        case "danmaku": return "弹幕"
        case "aspect": return "画面"
        case "skip": return "跳过片头片尾"
        case "timer": return "定时关闭"
        case "episodes": return "选集"
        case "speed": return "倍速"
        default: return "设置"
        }
    }

    // MARK: - 根页：网格 + 行（倍速/选集与弹幕/字幕同面板，2026-12-21 定版）

    private var rootContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4),
                      spacing: 12) {
                tile(icon: "rectangle.inset.filled", tint: .purple,
                     label: PictureMode.fillTitles[state.fillMode],
                     selected: state.fillMode != 0) {
                    actions.setFillMode((state.fillMode + 1) % 3)
                }
                tile(icon: "aspectratio", tint: .indigo,
                     label: PictureMode.aspectTitles[state.aspectMode],
                     selected: state.aspectMode != 0) {
                    actions.setAspectMode((state.aspectMode + 1) % 3)
                }
                tile(icon: "moon.fill", tint: .cyan, label: state.timerText,
                     selected: state.timerMode != 0) { go("timer") }
                tile(icon: "info.circle.fill", tint: .blue, label: "视频信息",
                     selected: state.infoOn) {
                    actions.toggleInfo()
                    onClose()
                }
                tile(icon: "rotate.right", tint: .mint,
                     label: state.rotation == 0 ? "旋转画面" : "旋转 \(state.rotation)°",
                     selected: state.rotation != 0) { actions.rotate() }
            }
            VStack(spacing: 0) {
                row(icon: "photo.fill", tint: .blue, title: "画面",
                    value: PictureMode.fillTitles[state.fillMode]) { go("aspect") }
                divider
                row(icon: "play.tv.fill", tint: .purple, title: "片源与画质",
                    value: state.sourceText) { go("source") }
                divider
                row(icon: "waveform", tint: .green, title: "音频",
                    value: state.audioText) { go("audio") }
                divider
                row(icon: "captions.bubble.fill", tint: .orange, title: "字幕",
                    value: state.subtitleText) { go("subtitle") }
                divider
                row(icon: "gauge.with.dots.needle.50percent", tint: .teal, title: "倍速",
                    value: state.speedText) { go("speed") }
                if state.hasEpisodes {
                    divider
                    row(icon: "list.bullet", tint: .indigo, title: "选集",
                        value: state.episodeText) { go("episodes") }
                }
                if let danmakuText = state.danmakuText {
                    divider
                    row(icon: "text.bubble.fill", tint: .cyan, title: "弹幕",
                        value: danmakuText) { go("danmaku") }
                }
                if let skipText = state.skipText {
                    divider
                    row(icon: "forward.frame.fill", tint: .green, title: "跳过片头片尾",
                        value: skipText) { go("skip") }
                }
            }
            .background(Color.white.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 20))
        }
    }

    private func go(_ target: String) {
        withAnimation(.easeInOut(duration: 0.2)) { page = target }
    }

    private func tile(icon: String, tint: Color, label: String, selected: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(selected ? tint : tint.opacity(0.95))
                Text(label).font(.subheadline)
                    .foregroundStyle(selected ? .black : .white)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 76)
            .background(selected ? Color.white : Color.white.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 18))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func row(icon: String, tint: Color, title: String, value: String,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.title3).foregroundStyle(tint)
                    .frame(width: 30)
                Text(title).font(.body).foregroundStyle(.white)
                Spacer()
                Text(value).font(.body).foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.footnote.bold()).foregroundStyle(.white.opacity(0.4))
            }
            .padding(.horizontal, 16)
            .frame(height: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var divider: some View {
        Divider().overlay(Color.white.opacity(0.12)).padding(.leading, 60)
    }

    // MARK: - 子页：timer/aspect 本组件自理，其余注入各内核原面板内容

    @ViewBuilder
    private func pageContent(_ page: String) -> some View {
        switch page {
        case "timer":
            VStack(spacing: 0) {
                checkRow("关闭", selected: state.timerMode == 0) {
                    actions.setTimer(0)
                }
                divider
                checkRow("播完本集后暂停", selected: state.timerMode == -1) {
                    actions.setTimer(-1)
                }
                ForEach([15, 30, 45, 60], id: \.self) { minutes in
                    divider
                    checkRow("\(minutes) 分钟后暂停",
                             selected: state.timerMode == minutes) {
                        actions.setTimer(minutes)
                    }
                }
            }
            .background(Color.white.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 20))
            Text("到时自动暂停播放；跨集、跨内核都有效。当前：\(state.timerText)。")
                .font(.caption).foregroundStyle(.white.opacity(0.55))
        case "aspect":
            VStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { i in
                    if i > 0 { divider }
                    checkRow(PictureMode.fillTitles[i], selected: state.fillMode == i) {
                        actions.setFillMode(i)
                    }
                }
                divider
                ForEach(0..<3, id: \.self) { i in
                    if i > 0 { divider }
                    checkRow(PictureMode.aspectTitles[i], selected: state.aspectMode == i) {
                        actions.setAspectMode(i)
                    }
                }
            }
            .background(Color.white.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 20))
        case "subtitle":
            subpage(page)
            SubtitleStyleControls()
        case "danmaku":
            subpage(page)
            DanmakuStyleControls(openHost: actions.openDanmaku)
        default:
            subpage(page)
        }
    }

    private func checkRow(_ label: String, selected: Bool,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label).font(.body).foregroundStyle(.white)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.body.bold()).foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 全局定时关闭（照映匣 SleepTimer 行为）
// 本文件编进三个 target 各一份，单例靠 UserDefaults 存档位+截止时间共享：
// 任一内核设的定时，切集/切内核后新视图每秒自查同一截止时间，到时暂停。
// 档位：0 关 / -1 播完本集 / >0 分钟。
enum SleepTimerStore {
    private static let modeKey = "sleepTimer.mode"
    private static let deadlineKey = "sleepTimer.deadline"
    static var mode: Int { UserDefaults.standard.integer(forKey: modeKey) }
    static func set(_ mode: Int) {
        UserDefaults.standard.set(mode, forKey: modeKey)
        if mode > 0 {
            UserDefaults.standard.set(Date().timeIntervalSince1970 + Double(mode) * 60,
                                      forKey: deadlineKey)
        } else {
            UserDefaults.standard.removeObject(forKey: deadlineKey)
        }
    }
    static func clear() { set(0) }
    static var remaining: TimeInterval? {
        guard mode > 0 else { return nil }
        let deadline = UserDefaults.standard.double(forKey: deadlineKey)
        guard deadline > 0 else { return nil }
        return deadline - Date().timeIntervalSince1970
    }
    static var expired: Bool { (remaining ?? 1) <= 0 }
    // 播完本集：距结尾 3 秒内停（赶在自动下一集触发前），直播不适用
    static func episodeShouldStop(pos: Double, dur: Double) -> Bool {
        mode == -1 && dur > 60 && pos > 5 && pos >= dur - 3
    }
    static var text: String {
        switch mode {
        case -1: return "播完本集"
        case 1...:
            if let r = remaining, r > 0 {
                return r >= 60 ? "剩 \(Int(ceil(r / 60))) 分" : "剩 \(Int(r)) 秒"
            }
            return "定时关闭"
        default: return "定时关闭"
        }
    }
}

// MARK: - 视频信息 overlay（照映匣形态）
// 面板里是开关：点开播放窗左上角常显三行真数据（视频/音频/码率下载），
// 关掉不显示；拿不到的行不生成、不编。数据由各内核每秒刷新重算。
struct PlaybackInfoOverlay: View {
    let lines: [(icon: String, text: String)]
    var body: some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    HStack(spacing: 6) {
                        Image(systemName: line.icon)
                            .font(.caption2).frame(width: 14)
                        Text(line.text).font(.caption.monospacedDigit())
                    }
                }
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 1)
            .allowsHitTesting(false)
        }
    }
}

enum PlaybackInfoFormat {
    static func join(_ parts: [String?]) -> String? {
        let kept = parts.compactMap { $0 }.filter { !$0.isEmpty }
        return kept.isEmpty ? nil : kept.joined(separator: " · ")
    }
    static func bitrate(_ bps: Double) -> String? {
        guard bps > 0 else { return nil }
        return bps >= 1_000_000
            ? String(format: "%.1f Mb/s", bps / 1_000_000)
            : String(format: "%.0f Kb/s", bps / 1_000)
    }
    static func speed(_ bytesPerSecond: Double) -> String? {
        guard bytesPerSecond > 0 else { return nil }
        return bytesPerSecond >= 1_000_000
            ? String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
            : String(format: "%.0f KB/s", bytesPerSecond / 1_000)
    }
    static func resolution(_ size: CGSize) -> String? {
        guard size.width > 0, size.height > 0 else { return nil }
        return "\(Int(size.width))×\(Int(size.height))"
    }
    static func channels(_ n: Int) -> String? {
        switch n {
        case 1: return "1.0"
        case 2: return "2.0"
        case 6: return "5.1"
        case 8: return "7.1"
        case 3...: return "\(n).0"
        default: return nil
        }
    }
    static func codecDisplay(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let names = ["h264": "H.264", "avc1": "H.264", "hevc": "HEVC",
                     "h265": "HEVC", "hvc1": "HEVC", "aac": "AAC",
                     "mp4a": "AAC", "mp3": "MP3", "ac3": "AC-3",
                     "eac3": "E-AC-3", "vp9": "VP9", "av1": "AV1"]
        return names[raw.lowercased()] ?? raw
    }
}

// MARK: - 画中画中文占位（三内核共用，盖系统英文占位）
struct PiPPlaceholderView: View {
    var onRestore: () -> Void
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "pip.fill").font(.largeTitle).foregroundStyle(.white)
            Text("正在画中画播放").font(.headline).foregroundStyle(.white)
            Text("回到应用将自动恢复到播放窗")
                .font(.footnote).foregroundStyle(.white.opacity(0.75))
            Button("立即恢复") { onRestore() }
                .font(.subheadline.bold()).foregroundStyle(.white)
                .padding(.horizontal, 20).padding(.vertical, 9)
                .background(.ultraThinMaterial, in: Capsule())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }
}

// MARK: - 锁屏 Now Playing 桥（照映匣行为）
// 各内核每秒上报状态（通知），主 App 统一写 MPNowPlayingInfoCenter 并注册
// 远程命令，命令再以通知转发回当前内核视图执行。四内核同貌、切集自动更新。
enum NowPlayingBridge {
    static let updateName = Notification.Name("FengNowPlayingUpdate")
    static let commandName = Notification.Name("FengNowPlayingCommand")
    static func post(title: String, pos: Double, dur: Double, playing: Bool, rate: Float) {
        NotificationCenter.default.post(name: updateName, object: nil, userInfo: [
            "title": title, "pos": pos, "dur": dur,
            "playing": playing, "rate": Double(rate),
        ])
    }
}

// MARK: - 旁路探流（视频信息补齐）
// Aether 引擎不暴露 codec/fps/码率/下载速度：起播后旁路探一次——
// HLS 清单解析 CODECS/BANDWIDTH/FRAME-RATE，AVAsset 读轨道格式，
// 分片 Range 拉取计时估下载速度。拿不到的字段留空不编。
struct InfoStreamProbeInfo {
    var videoCodec: String?
    var frameRate: Double?
    var audioSampleRate: Double?
    var bitrate: Double = 0
    var downloadSpeed: Double = 0
}

enum InfoStreamProbe {
    static func probe(url: URL, headers: [String: String]) async -> InfoStreamProbeInfo {
        var info = InfoStreamProbeInfo()
        // 1) 拉首段字节计时（清单或直链头），顺带解析 HLS
        if let (data, speed) = await fetch(url, headers: headers, rangeBytes: 262_144) {
            info.downloadSpeed = speed
            if let text = String(data: data, encoding: .utf8),
               text.contains("#EXTM3U") {
                await parsePlaylist(text, base: url, headers: headers, info: &info)
            }
        }
        // 2) AVAsset 轨道格式补 codec/fps/采样率/码率
        let asset = AVURLAsset(url: url, options: headers.isEmpty ? nil
            : ["AVURLAssetHTTPHeaderFieldsKey": headers])
        if let tracks = try? await asset.load(.tracks) {
            for track in tracks {
                let descs = (try? await track.load(.formatDescriptions)) ?? []
                guard let desc = descs.first else { continue }
                let fourcc = CMFormatDescriptionGetMediaSubType(desc)
                let codec = String(bytes: [UInt8((fourcc >> 24) & 0xff),
                                           UInt8((fourcc >> 16) & 0xff),
                                           UInt8((fourcc >> 8) & 0xff),
                                           UInt8(fourcc & 0xff)], encoding: .ascii)?
                    .trimmingCharacters(in: .whitespaces)
                if track.mediaType == .video {
                    if info.videoCodec == nil { info.videoCodec = codec }
                    if info.frameRate == nil,
                       let fps = try? await track.load(.nominalFrameRate), fps > 0 {
                        info.frameRate = Double(fps)
                    }
                    if info.bitrate <= 0,
                       let rate = try? await track.load(.estimatedDataRate), rate > 0 {
                        info.bitrate = Double(rate)
                    }
                } else if track.mediaType == .audio {
                    if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
                       asbd.mSampleRate > 0 {
                        info.audioSampleRate = asbd.mSampleRate
                    }
                    if info.bitrate <= 0,
                       let rate = try? await track.load(.estimatedDataRate), rate > 0 {
                        info.bitrate = Double(rate)
                    }
                }
            }
        }
        return info
    }

    // 流式截断拉取：服务端忽略 Range 回 200 整文件时收到上限即断，
    // 不整片下载抢带宽；206 才认 Range 语义，200 截断数据只作测速/清单头
    private final class CappedFetch: NSObject, URLSessionDataDelegate {
        var data = Data()
        var status = 0
        let cap: Int
        var done: ((Data, Int) -> Void)?
        init(cap: Int) { self.cap = cap }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            completionHandler(.allow)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive chunk: Data) {
            data.append(chunk.prefix(max(0, cap - data.count)))
            if data.count >= cap { dataTask.cancel() }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            done?(data, status)
        }
    }
    private static func fetch(_ url: URL, headers: [String: String],
                              rangeBytes: Int) async -> (Data, Double)? {
        var req = URLRequest(url: url, timeoutInterval: 8)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=0-\(rangeBytes - 1)", forHTTPHeaderField: "Range")
        let start = Date()
        let capped = CappedFetch(cap: rangeBytes)
        let session = URLSession(configuration: .ephemeral, delegate: capped,
                                 delegateQueue: nil)
        let result: (Data, Int) = await withCheckedContinuation { cont in
            capped.done = { cont.resume(returning: ($0, $1)) }
            session.dataTask(with: req).resume()
        }
        session.invalidateAndCancel()
        let (data, status) = result
        guard !data.isEmpty, status == 200 || status == 206 else { return nil }
        let elapsed = max(Date().timeIntervalSince(start), 0.001)
        return (data, Double(data.count) / elapsed)
    }

    private static func parsePlaylist(_ text: String, base: URL,
                                      headers: [String: String],
                                      info: inout InfoStreamProbeInfo) async {
        // master：取最高 BANDWIDTH 档的 CODECS/FRAME-RATE，跟进子清单
        var bestBandwidth = 0.0
        var variantURL: URL?
        let lines = text.components(separatedBy: .newlines)
        for (i, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF") {
            let bw = attr(line, "BANDWIDTH").flatMap(Double.init) ?? 0
            if bw >= bestBandwidth {
                bestBandwidth = bw
                if bw > 0 { info.bitrate = bw }  // 跟最高档走，不留首档码率
                if let codecs = attr(line, "CODECS") {
                    let parts = codecs.split(separator: ",").map(String.init)
                    if let v = parts.first(where: {
                        $0.hasPrefix("avc") || $0.hasPrefix("hvc") || $0.hasPrefix("hev")
                            || $0.hasPrefix("vp") || $0.hasPrefix("av01")
                    }) {
                        info.videoCodec = String(v.prefix(4))
                    }
                }
                if let fr = attr(line, "FRAME-RATE").flatMap(Double.init), fr > 0 {
                    info.frameRate = fr
                }
                if i + 1 < lines.count {
                    variantURL = URL(string: lines[i + 1].trimmingCharacters(in: .whitespaces),
                                     relativeTo: base)?.absoluteURL
                }
            }
        }
        // media 清单（或子清单）：首分片 Range 计时测速，大小/时长估码率
        var mediaText = text
        var mediaBase = base
        if let variantURL,
           let (data, _) = await fetch(variantURL, headers: headers, rangeBytes: 262_144),
           let sub = String(data: data, encoding: .utf8), sub.contains("#EXTM3U") {
            mediaText = sub
            mediaBase = variantURL
        }
        var segDuration = 0.0
        var segURL: URL?
        for line in mediaText.components(separatedBy: .newlines) {
            if line.hasPrefix("#EXTINF:") {
                segDuration = Double(line.dropFirst(8).split(separator: ",").first ?? "") ?? 0
            } else if !line.isEmpty, !line.hasPrefix("#"), segURL == nil {
                segURL = URL(string: line.trimmingCharacters(in: .whitespaces),
                             relativeTo: mediaBase)?.absoluteURL
                break
            }
        }
        if let segURL,
           let (data, speed) = await fetch(segURL, headers: headers, rangeBytes: 262_144) {
            if speed > 0 { info.downloadSpeed = speed }
            // 拉满 1MiB 时分片更大，码率只作下限不采用；完整分片才估
            if data.count < 262_144, segDuration > 0, info.bitrate <= 0 {
                info.bitrate = Double(data.count) * 8 / segDuration
            }
        }
    }

    private static func attr(_ line: String, _ key: String) -> String? {
        guard let r = line.range(of: key + "=") else { return nil }
        let rest = line[r.upperBound...]
        if rest.hasPrefix("\"") {
            return rest.dropFirst().split(separator: "\"").first.map(String.init)
        }
        return rest.split(separator: ",").first.map(String.init)
    }
}

// MARK: - 顶栏间距唯一定义（三核内嵌 + 全屏共用一份，不许各核再抄字面量）
// 内嵌右上弹幕D/投屏：图标 20 居中于 44 热区。0.3.115 spacing12
// 图标边距 36、0.3.116 spacing8 边距 32/中心距 52，真机仍太宽。
// 下排倍速/选集等 spacing10、28 布局、图标边距 18、中心距 38
// （三核 bottomBar 同值）；上排对齐下排视觉：弹幕—投屏这一对
// spacing -6 使图标边距 18、中心距 38，不贴近、热区重叠 6 后置
// 钮吃重叠带、中心点按不串。负间距只许加在这一对的子 HStack
// 上，整行 spacing 回 8——整行负间距会把 LIVE 胶囊/信息/时钟
// 一并压重叠（0.3.117 审计打回）。原生/Aether 投屏是系统
// AVRoutePickerView 字形、尺寸代码未定，边距 18 只对自绘图标
// （弹幕 D、FS 投屏）成立，系统字形视觉间距以真机为准。
// 全屏行钮 28 布局 spacing6 边距 14/中心距 34。
enum PlayerChromeLayout {
    static let inlineTopBarSpacing: CGFloat = 8
    static let inlineTopPairSpacing: CGFloat = -6
    static let fullscreenRowSpacing: CGFloat = 6
}

// MARK: - 播放钮/时间唯一定义（三核内嵌 + 全屏共用一份，不许各核再抄）
// 图标 20 无底、视觉框 28、contentShape 外扩 8 = 热区 44；
// 倍速非 1 倍附小字只作状态（不是文字胶囊钮）；时间纯文字无底、只加阴影。
enum PlayerChromeIcon {
    static let speed = "gauge.with.dots.needle.50percent"
    static let episodes = "list.bullet"
}

struct PlayerChromeIconLabel: View {
    var icon: String
    var badge: String? = nil
    // 布局框默认 28（热区靠 contentShape 外扩到 44）；内嵌顶栏与悬浮返回
    // 同排须真 44 布局对齐中心时传 44，图标仍 20、热区仍 44。
    var layoutSize: CGFloat = 28
    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .regular))
            if let badge {
                Text(badge).font(.caption2.bold()).lineLimit(1).fixedSize()
            }
        }
        .foregroundStyle(.white)
        .frame(minWidth: layoutSize, minHeight: layoutSize)
        .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
        .contentShape(Rectangle().inset(by: -(44 - layoutSize) / 2))
    }
}

// 弹幕 D 钮唯一定义：20 方框描边无底，内嵌（44 布局）与全屏（28 布局）同形
struct PlayerChromeDanmakuLabel: View {
    var layoutSize: CGFloat = 28
    var body: some View {
        Text("D").font(.footnote.bold()).foregroundStyle(.white)
            .overlay(RoundedRectangle(cornerRadius: 5)
                .stroke(.white.opacity(0.9), lineWidth: 1.5)
                .frame(width: 20, height: 20))
            .frame(width: layoutSize, height: layoutSize)
            .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
            .contentShape(Rectangle().inset(by: -(44 - layoutSize) / 2))
    }
}

struct PlayerChromeTimeLabel: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.footnote.monospacedDigit()).foregroundStyle(.white)
            .lineLimit(1).fixedSize()
            .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
    }
}

// MARK: - 全屏按钮布局（大老板 2026-12-20 照图定版，三内核共用一份）
// 顶左 关闭/AirPlay/旋转/刷新，顶中标题，顶右 画中画/喜欢/截图/倍速；
// 左下视频信息一行真数据，右下 音轨/字幕/弹幕D/更多；进度全宽时间两端；
// 底左锁屏，底中 上一集/播放/下一集，底右选集。按钮小、透明、无底框。
// 可选动作传 nil 即不显钮（不做假钮）：喜欢无收藏身份、PiP 不支持时不出。
struct FullscreenPlayerChrome<AirPlay: View, Progress: View>: View {
    var title: String
    var infoLine: String? = nil
    var isLive = false
    var playing = true
    var isFavorite: Bool? = nil
    var closeAsBack = false  // 内嵌全屏左上返回箭头回详情，不用关闭语义
    var onClose: () -> Void
    var onRotate: () -> Void
    var onRefresh: () -> Void
    var onPiP: (() -> Void)? = nil
    var onFavorite: (() -> Void)? = nil
    var onScreenshot: () -> Void
    var onSpeed: () -> Void
    var onAudio: () -> Void
    var onSubtitle: () -> Void
    var onDanmaku: (() -> Void)? = nil
    var onMore: () -> Void
    var onPrev: (() -> Void)? = nil
    var onNext: (() -> Void)? = nil
    var onPlayPause: () -> Void
    var seekSeconds = 10
    var onSeekBack: (() -> Void)? = nil
    var onSeekForward: (() -> Void)? = nil
    var onEpisodes: (() -> Void)? = nil
    // 静音钮：开始静音的取消入口；宿主不传动作则不显（不做假钮）
    var isMuted = false
    var onMute: (() -> Void)? = nil
    var onInteract: () -> Void = {}
    @ViewBuilder var airPlay: () -> AirPlay
    @ViewBuilder var progress: () -> Progress
    @State private var locked = false
    // 标题去重：片名·集名相同只显一个（泥面人·泥面人 → 泥面人）
    static func dedupTitle(_ t: String) -> String {
        let parts = t.components(separatedBy: " · ").map {
            $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // 重复时去掉第一个，只留后面那个
        if parts.count > 1, Set(parts).count < parts.count {
            return parts.last ?? t
        }
        return parts.isEmpty ? t : parts.joined(separator: " · ")
    }

    var body: some View {
        ZStack {
            if locked {
                // 锁定时整层吃点按（防误触显隐/seek），只剩左下解锁钮
                Color.black.opacity(0.001).contentShape(Rectangle())
                    .onTapGesture {}
                VStack {
                    Spacer()
                    HStack {
                        iconButton("lock.fill", label: "解锁") { locked = false }
                        Spacer()
                    }
                }
            } else {
                VStack(spacing: 0) {
                    topRow
                    Spacer().allowsHitTesting(false)
                    lowerRow
                    if !isLive { progress() }
                    bottomRow
                }
            }
        }
    }

    private var topRow: some View {
        GeometryReader { geo in
        ZStack {
            Text(Self.dedupTitle(title))
                .font(.subheadline).foregroundStyle(.white)
                .lineLimit(1).truncationMode(.middle)
                .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                .frame(maxWidth: max(40, geo.size.width - 32))
                .offset(y: 30)
            HStack(spacing: PlayerChromeLayout.fullscreenRowSpacing) {
                iconButton(closeAsBack ? "chevron.left" : "xmark", label: closeAsBack ? "返回" : "关闭", action: onClose)
                if PlayerPrefs.buttonVisible("airplay") {
                    airPlay().frame(width: 28, height: 28)
                }
                if PlayerPrefs.buttonVisible("rotate") {
                    iconButton("rotate.right",
                               label: UIScreen.main.bounds.width > UIScreen.main.bounds.height
                                   ? "切竖屏" : "切横屏",
                               action: onRotate)
                }
                if PlayerPrefs.buttonVisible("refresh") {
                    iconButton("arrow.clockwise", label: "刷新", action: onRefresh)
                }
                Spacer()
                if let onPiP, PlayerPrefs.buttonVisible("pip") {
                    iconButton("pip.enter", label: "画中画") { onInteract(); onPiP() }
                }
                if let isFavorite, let onFavorite, PlayerPrefs.buttonVisible("favorite") {
                    iconButton(isFavorite ? "bookmark.fill" : "bookmark", label: "喜欢") {
                        onInteract(); onFavorite()
                    }
                }
                if PlayerPrefs.buttonVisible("screenshot") {
                    iconButton("camera", label: "截图") { onInteract(); onScreenshot() }
                }
                if !isLive, PlayerPrefs.buttonVisible("speed") {
                    iconButton(PlayerChromeIcon.speed, label: "倍速") {
                        onInteract(); onSpeed()
                    }
                }
            }
            .offset(y: 0) // 全屏上排下移2mm约6pt统一
        }
        }
        .frame(height: 72)
    }

    private var lowerRow: some View {
        HStack(spacing: PlayerChromeLayout.fullscreenRowSpacing) {
            if let infoLine, !infoLine.isEmpty {
                Text(infoLine)
                    .font(.footnote.monospacedDigit()).foregroundStyle(.white)
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.85), radius: 2, y: 1)
            }
            Spacer()
            if let onMute, PlayerPrefs.buttonVisible("mute") {
                iconButton(isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                           label: isMuted ? "取消静音" : "静音", action: onMute)
            }
            if PlayerPrefs.buttonVisible("audio") {
                iconButton("waveform.circle", label: "音轨", action: onAudio)
            }
            if PlayerPrefs.buttonVisible("subtitle") {
                iconButton("captions.bubble", label: "字幕", action: onSubtitle)
            }
            if let onDanmaku, PlayerPrefs.buttonVisible("danmaku") {
                Button { onInteract(); onDanmaku() } label: {
                    PlayerChromeDanmakuLabel()
                }
                .accessibilityLabel("弹幕")
            }
            iconButton("ellipsis.circle", label: "更多设置", action: onMore)
        }
        .frame(height: 40)
    }

    private var bottomRow: some View {
        ZStack {
            HStack(spacing: 22) {
                if let onPrev, !isLive {
                    iconButton("backward.end.fill", label: "上一集", action: onPrev)
                }
                if let onSeekBack, !isLive {
                    iconButton([5,10,15,30,60].contains(seekSeconds) ? "gobackward.\(seekSeconds)" : "gobackward",
                               label: "快退", action: onSeekBack)
                }
                Button { onInteract(); onPlayPause() } label: {
                    PlayerChromeIconLabel(icon: playing ? "pause.fill" : "play.fill")
                }
                .accessibilityLabel(playing ? "暂停" : "播放")
                if let onSeekForward, !isLive {
                    iconButton([5,10,15,30,60].contains(seekSeconds) ? "goforward.\(seekSeconds)" : "goforward",
                               label: "快进", action: onSeekForward)
                }
                if let onNext, !isLive {
                    iconButton("forward.end.fill", label: "下一集", action: onNext)
                }
            }
            HStack {
                iconButton("lock.open", label: "锁定控制层") { locked = true }
                Spacer()
                if let onEpisodes, !isLive, PlayerPrefs.buttonVisible("episodes") {
                    iconButton(PlayerChromeIcon.episodes, label: "选集", action: onEpisodes)
                }
            }
        }
        .frame(height: 44)
    }

    private func iconButton(_ icon: String, label: String,
                            action: @escaping () -> Void) -> some View {
        Button { onInteract(); action() } label: {
            PlayerChromeIconLabel(icon: icon)
        }
        .accessibilityLabel(label)
    }
}

// MARK: - 截图（逐内核真帧，黑帧不存不假装成功）
enum PlayerScreenshot {
    // 存相册：先验非黑帧，再走相册权限；结果 toast 明说
    static func save(_ image: UIImage?) {
        guard let image, !isBlack(image) else {
            toast("截图失败：当前内核取不到画面")
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                toast("截图失败：相册权限未开")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }) { ok, _ in
                toast(ok ? "截图已保存到相册" : "截图保存失败")
            }
        }
    }

    static func toast(_ text: String) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: Notification.Name("MerlinToast"), object: text)
        }
    }

    // 黑帧判定：缩到 16×16 采样，亮度全近 0 才算黑（夜景不误杀）
    static func isBlack(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return true }
        let w = 16, h = 16
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &pixels, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var bright = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if Int(pixels[i]) + Int(pixels[i + 1]) + Int(pixels[i + 2]) > 36 { bright += 1 }
        }
        return bright == 0
    }

    static func image(from pixelBuffer: CVPixelBuffer) -> UIImage? {
        let ci = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cg = CIContext().createCGImage(ci, from: ci.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    // AVPlayerItem 真帧：挂 VideoOutput 取当前帧（原生/重封装/Aether native 路）
    static func frame(from item: AVPlayerItem?) -> UIImage? {
        guard let item else { return nil }
        let output = AVPlayerItemVideoOutput(
            pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String:
                                        kCVPixelFormatType_32BGRA])
        item.add(output)
        defer { item.remove(output) }
        // 新挂 output 首帧常未就绪（hasNew=false 点了没反应根因）：
        // 不看 hasNew 直接 copy，取不到短等重试
        for _ in 0..<10 {
            let t = item.currentTime()
            if let buffer = output.copyPixelBuffer(forItemTime: t,
                                                   itemTimeForDisplay: nil) {
                return image(from: buffer)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    // 画面层快照（FS/Aether 软件渲染路）：截整窗，调用方先藏控制层
    static func windowSnapshot() -> UIImage? {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first?.windows.first
        else { return nil }
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        return renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
    }

    // 兜底：从流地址按当前进度抽帧（带 headers）；怪流抽不到回 nil 明说
    static func frameFromAsset(url: URL, headers: [String: String],
                               at seconds: Double) async -> UIImage? {
        let asset = AVURLAsset(url: url, options: headers.isEmpty ? nil
            : ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        guard let result = try? await gen.image(at: time) else { return nil }
        return UIImage(cgImage: result.image)
    }
}

// 字幕三件（照映匣）：外挂添加（地址）、样式（字号/描边）、延迟微调。
// 存 UserDefaults 四内核同读；宿主 overlay 按字号/描边渲染、按延迟偏移 cue 时钟，
// 添加的地址宿主优先加载为外挂字幕（原生/重封装 overlay 路）。
struct SubtitleStyleControls: View {
    @AppStorage("subtitle.fontSize") private var fontSize = 17.0
    @AppStorage("subtitle.outline") private var outline = true
    @AppStorage("subtitle.delay") private var delay = 0.0
    @AppStorage("subtitle.customURL") private var customURL = ""
    @AppStorage("subtitle.color") private var color = "white"
    @AppStorage("subtitle.background") private var background = 0.0
    @AppStorage("subtitle.bottom") private var bottom = 28.0
    @AppStorage("subtitle.sourceModule") private var sourceModule = true
    @AppStorage("subtitle.sourceManual") private var sourceManual = true
    @AppStorage("subtitle.language") private var language = "zh-Hans"
    @State private var draft = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("字幕样式").font(.subheadline.bold()).foregroundStyle(.white)
            HStack {
                Text("字号").foregroundStyle(.white)
                Slider(value: $fontSize, in: 13...26, step: 1)
                Text("\(Int(fontSize))").foregroundStyle(.white).font(.caption.monospacedDigit())
            }
            Toggle("描边", isOn: $outline).foregroundStyle(.white)
            Picker("字色", selection: $color) {
                Text("白色").tag("white")
                Text("黄色").tag("yellow")
            }.foregroundStyle(.white)
            HStack {
                Text("背景").foregroundStyle(.white)
                Slider(value: $background, in: 0...0.8, step: 0.1)
                Text(String(format: "%.1f", background)).foregroundStyle(.white).font(.caption.monospacedDigit())
            }
            HStack {
                Text("距底").foregroundStyle(.white)
                Slider(value: $bottom, in: 8...120, step: 4)
                Text("\(Int(bottom))").foregroundStyle(.white).font(.caption.monospacedDigit())
            }
            Text("样式作用于自绘外挂字幕；引擎内嵌轨由引擎绘制，不受此样式影响。")
                .font(.caption2).foregroundStyle(.white.opacity(0.55))
            Text("字幕来源与语言").font(.subheadline.bold()).foregroundStyle(.white)
            Toggle("模块提供的外挂字幕", isOn: $sourceModule).foregroundStyle(.white)
            Toggle("手动添加的字幕地址", isOn: $sourceManual).foregroundStyle(.white)
            Picker("首选语言", selection: $language) {
                Text("简体中文").tag("zh-Hans")
                Text("繁体中文").tag("zh-Hant")
                Text("英文").tag("en")
                Text("不排序").tag("off")
            }.foregroundStyle(.white)
            Text("外挂字幕按首选语言标签排序靠前；关掉的来源不加载。")
                .font(.caption2).foregroundStyle(.white.opacity(0.55))
            HStack {
                Text("延迟").foregroundStyle(.white)
                Slider(value: $delay, in: -5...5, step: 0.5)
                Text(String(format: "%+.1f秒", delay)).foregroundStyle(.white).font(.caption.monospacedDigit())
            }
            Text("添加外挂字幕（SRT/VTT 地址）").font(.subheadline.bold()).foregroundStyle(.white)
            TextField("https://…/sub.srt", text: $draft)
                .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            HStack(spacing: 12) {
                Button("添加") {
                    let v = draft.trimmingCharacters(in: .whitespaces)
                    if URL(string: v)?.host != nil { customURL = v; draft = "" }
                }.foregroundStyle(.white)
                if !customURL.isEmpty {
                    Button("移除已添加") { customURL = "" }.foregroundStyle(.orange)
                }
            }
            if !customURL.isEmpty {
                Text("已添加：\(customURL)").font(.caption).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
        }
        .padding(.top, 8)
    }
}

// 弹幕子页（照映匣）：开关在各内核子页，区域/透明度/字号在此并入面板；
// 写与宿主 DanmakuController 同一份 UserDefaults 并发通知，宿主即时重读。
struct DanmakuStyleControls: View {
    var openHost: (() -> Void)? = nil
    @AppStorage("danmakuArea") private var area = 1
    @AppStorage("danmakuOpacity") private var opacity = 0.6
    @AppStorage("danmakuSize") private var fontSize = 18.0
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("弹幕显示").font(.subheadline.bold()).foregroundStyle(.white)
            Picker("区域", selection: $area) {
                Text("全屏").tag(0); Text("上半").tag(1); Text("上1/3").tag(2)
            }.pickerStyle(.segmented)
            HStack {
                Text("透明度").foregroundStyle(.white)
                Slider(value: $opacity, in: 0.3...1, step: 0.1)
                Text(String(format: "%.1f", opacity)).foregroundStyle(.white).font(.caption.monospacedDigit())
            }
            HStack {
                Text("字号").foregroundStyle(.white)
                Slider(value: $fontSize, in: 11...24, step: 1)
                Text("\(Int(fontSize))").foregroundStyle(.white).font(.caption.monospacedDigit())
            }
            if let openHost {
                Button("搜索 / 导入弹幕…") { openHost() }.foregroundStyle(.white)
            }
        }
        .padding(.top, 8)
        .onChange(of: area) { _ in notify() }
        .onChange(of: opacity) { _ in notify() }
        .onChange(of: fontSize) { _ in notify() }
    }
    private func notify() {
        NotificationCenter.default.post(name: Notification.Name("DanmakuSettingsChanged"), object: nil)
    }
}
