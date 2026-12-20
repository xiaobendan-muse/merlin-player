import SwiftUI
import AVFoundation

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
    static func loadAspect() -> Int {
        min(2, max(0, UserDefaults.standard.integer(forKey: "settings.aspectMode")))
    }
    static func save(fill: Int, aspect: Int) {
        UserDefaults.standard.set(fill, forKey: "settings.fillMode")
        UserDefaults.standard.set(aspect, forKey: "settings.aspectMode")
    }
    // 画面盒：原始比例=整个容器；显式比例=按比例适配的盒，填满档再放大到盖满容器
    static func box(container: CGSize, fill: Int, aspect: Int) -> CGSize {
        guard let r = ratio(aspect), container.width > 0, container.height > 0 else { return container }
        var w = container.width, h = w / r
        if h > container.height { h = container.height; w = h * r }
        if fill == 1 {
            let scale = max(container.width / w, container.height / h)
            w *= scale; h *= scale
        }
        return CGSize(width: w, height: h)
    }
}

struct PlayerSettingsState {
    var fillMode: Int
    var aspectMode: Int
    var sourceText: String          // 片源与画质行状态：内核 · 清晰度
    var subtitleText: String        // 字幕行状态：关 / 轨名
    var danmakuText: String?        // nil 不显示弹幕行
    var skipText: String?           // nil 不显示（直播）；未设置 / 已设置
    var timerMode: Int              // 0 关 / -1 播完本集 / >0 分钟（全局单例口径）
    var timerText: String           // 定时瓷砖回显：定时关闭 / 剩 X 分 / 播完本集
    var hasEpisodes: Bool
    var episodeText: String
    var hasNext: Bool
    var hasPiP: Bool
    var hasRotate: Bool
}

struct PlayerSettingsActions {
    var setFillMode: (Int) -> Void
    var setAspectMode: (Int) -> Void
    var setTimer: (Int) -> Void     // 0 关 / -1 播完本集 / >0 分钟
    // 宿主弹幕面板入口；nil 时弹幕行进本面板 danmaku 子页（开关）
    var openDanmaku: (() -> Void)? = nil
    var next: (() -> Void)? = nil
    var pip: (() -> Void)? = nil
    var rotate: (() -> Void)? = nil
}

struct PlayerSettingsPanel<Subpage: View>: View {
    let state: PlayerSettingsState
    let actions: PlayerSettingsActions
    @Binding var page: String?
    let onClose: () -> Void
    // 视频信息是开关不是子页（照映匣）：点开左上角常显三行真数据、面板收起；
    // 状态存 UserDefaults，四内核同读同写
    @AppStorage("player.infoOverlay") private var infoOverlayOn = false
    @ViewBuilder let subpage: (String) -> Subpage

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let page {
                        pageContent(page)
                    } else {
                        rootContent
                    }
                }
                .padding(.bottom, 8)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // 面板强制深色底（照映匣弹屏）：文字全是白字，底色不许跟随系统
        // 浅色外观变白——ultraThinMaterial 在浅色下是白毛玻璃，白字隐形。
        .background(Color(red: 0.07, green: 0.07, blue: 0.09))
        .environment(\.colorScheme, .dark)
    }

    private var header: some View {
        HStack(spacing: 10) {
            if page != nil {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { page = nil }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.bold()).foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(Color.white.opacity(0.14), in: Circle())
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("返回设置")
            }
            Text(pageTitle).font(.title3.bold()).foregroundStyle(.white)
            Spacer()
            Button { onClose() } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.bold()).foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.14), in: Circle())
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("关闭设置")
        }
    }

    private var pageTitle: String {
        switch page {
        case "source": return "片源与画质"
        case "tracks": return "字幕"
        case "danmaku": return "弹幕"
        case "aspect": return "画面"
        case "skip": return "跳过片头片尾"
        case "timer": return "定时关闭"
        case "episodes": return "选集"
        default: return "设置"
        }
    }

    // MARK: - 根页：网格 + 行（照映匣排布，状态回显齐）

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
                     selected: infoOverlayOn) {
                    infoOverlayOn.toggle()
                    onClose()
                }
                if state.hasEpisodes {
                    tile(icon: "list.bullet", tint: .orange, label: "选集",
                         selected: false) { go("episodes") }
                }
                if state.hasNext {
                    tile(icon: "forward.end.fill", tint: .pink, label: "下一集",
                         selected: false) { actions.next?() }
                }
                if state.hasPiP {
                    tile(icon: "pip.enter", tint: .teal, label: "画中画",
                         selected: false) { actions.pip?() }
                }
                if state.hasRotate {
                    tile(icon: "rotate.right", tint: .mint, label: "旋转画面",
                         selected: false) { actions.rotate?() }
                }
            }
            VStack(spacing: 0) {
                row(icon: "play.tv.fill", tint: .purple, title: "片源与画质",
                    value: state.sourceText) { go("source") }
                divider
                row(icon: "captions.bubble.fill", tint: .orange, title: "字幕",
                    value: state.subtitleText) { go("tracks") }
                if let danmakuText = state.danmakuText {
                    divider
                    row(icon: "text.bubble.fill", tint: .cyan, title: "弹幕",
                        value: danmakuText) {
                        if let openDanmaku = actions.openDanmaku { openDanmaku() }
                        else { go("danmaku") }
                    }
                }
                divider
                row(icon: "photo.fill", tint: .blue, title: "画面",
                    value: PictureMode.fillTitles[state.fillMode]) { go("aspect") }
                if let skipText = state.skipText {
                    divider
                    row(icon: "forward.frame.fill", tint: .green, title: "跳过片头片尾",
                        value: skipText) { go("skip") }
                }
                if state.hasEpisodes {
                    divider
                    row(icon: "list.bullet.rectangle.fill", tint: .pink, title: "选集",
                        value: state.episodeText) { go("episodes") }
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

    private static func fetch(_ url: URL, headers: [String: String],
                              rangeBytes: Int) async -> (Data, Double)? {
        var req = URLRequest(url: url, timeoutInterval: 8)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=0-\(rangeBytes - 1)", forHTTPHeaderField: "Range")
        let start = Date()
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              !data.isEmpty else { return nil }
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
                if info.bitrate <= 0, bw > 0 { info.bitrate = bw }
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
           let (data, speed) = await fetch(segURL, headers: headers, rangeBytes: 1_048_576) {
            if speed > 0 { info.downloadSpeed = speed }
            // 拉满 1MiB 时分片更大，码率只作下限不采用；完整分片才估
            if data.count < 1_048_576, segDuration > 0, info.bitrate <= 0 {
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
