import SwiftUI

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
    var timerMinutes: Int?          // nil 未开
    var hasEpisodes: Bool
    var episodeText: String
    var hasNext: Bool
    var hasPiP: Bool
    var hasRotate: Bool
}

struct PlayerSettingsActions {
    var setFillMode: (Int) -> Void
    var setAspectMode: (Int) -> Void
    var setTimer: (Int?) -> Void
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
        case "info": return "视频信息"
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
                tile(icon: "moon.fill", tint: .cyan, label: "定时关闭",
                     selected: state.timerMinutes != nil) { go("timer") }
                tile(icon: "info.circle.fill", tint: .blue, label: "视频信息",
                     selected: false) { go("info") }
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
                checkRow("关闭", selected: state.timerMinutes == nil) {
                    actions.setTimer(nil)
                }
                ForEach([15, 30, 45, 60], id: \.self) { minutes in
                    divider
                    checkRow("\(minutes) 分钟后暂停",
                             selected: state.timerMinutes == minutes) {
                        actions.setTimer(minutes)
                    }
                }
            }
            .background(Color.white.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 20))
            Text("到时自动暂停播放；切集/切内核后定时失效，需重新设置。")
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
