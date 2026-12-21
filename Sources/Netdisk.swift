import SwiftUI
import WebKit

// 网盘配置中心（照 MarcoMovie 形态）：11 家卡片、扫码/App 授权/网页登录/
// 粘 Cookie 验证保存；一次登录同步全部源变量（cookie.<id>、env.custom.<id>、
// env.custom.<id>_cookie 及别名），各源声明哪种读法都拿到同一份。
// 线路排序：画质偏好（原画/智能/流畅）+ 首选置顶 + 拖拽盘序，选线时生效。
struct NetdiskProvider: Identifiable {
    let id: String
    let name: String
    let url: String
    let loginMarks: [[String]]
    let verified: Bool
    /// 注册域钉死（朋友原版细节）：抓 Cookie/退出清会话只认本域及子域，
    /// 禁 contains 子串匹配（evilquark.cn 也含 quark.cn）。
    var cookieDomain: String {
        switch id {
        case "quark": return "quark.cn"
        case "uc": return "uc.cn"
        case "pan115": return "115.com"
        case "baidu": return "baidu.com"
        case "aliyun": return "alipan.com"
        case "xunlei": return "xunlei.com"
        case "pan123": return "123pan.com"
        case "tianyi": return "189.cn"
        case "woniu": return "woniucloud.com"
        case "pikpak": return "mypikpak.com"
        case "googledrive": return "google.com"
        case "qishui": return "qishui.com"
        case "netease": return "163.com"
        case "youku": return "youku.com"
        case "tencent": return "qq.com"
        case "iqiyi": return "iqiyi.com"
        case "bilibili": return "bilibili.com"
        default: return URL(string: url)?.host ?? ""
        }
    }
    static func isDomain(_ domain: String, within registrable: String) -> Bool {
        func normalize(_ s: String) -> String {
            var d = s.lowercased().trimmingCharacters(in: .whitespaces)
            while d.hasPrefix(".") { d.removeFirst() }
            while d.hasSuffix(".") { d.removeLast() }
            return d
        }
        let d = normalize(domain), r = normalize(registrable)
        guard !d.isEmpty, !r.isEmpty else { return false }
        return d == r || d.hasSuffix("." + r)
    }
    /// 退出清 WebView 会话（朋友原版）：删本家域 Cookie+网站数据，
    /// 否则下次网页登录仍是登录态、自动保存把旧 Cookie 写回，退出等于没退。
    func clearWebSession(completion: @escaping () -> Void) {
        let store = WKWebsiteDataStore.default()
        let group = DispatchGroup()
        group.enter()
        store.httpCookieStore.getAllCookies { cookies in
            for cookie in cookies where Self.isDomain(cookie.domain, within: cookieDomain) {
                group.enter()
                store.httpCookieStore.delete(cookie) { group.leave() }
            }
            group.leave()
        }
        group.enter()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.fetchDataRecords(ofTypes: types) { records in
            let mine = records.filter { Self.isDomain($0.displayName, within: cookieDomain) }
            if mine.isEmpty { group.leave() }
            else { store.removeData(ofTypes: types, for: mine) { group.leave() } }
        }
        group.notify(queue: .main) { completion() }
    }
    var appScheme: String = ""
    var verifyURL: String = ""
    var key: String { "cookie.\(id)" }
    var aliases: [String] {
        switch id {
        case "aliyun": return ["ali"]
        case "pan123": return ["123"]
        case "tianyi": return ["189"]
        default: return []
        }
    }
    static let all: [NetdiskProvider] = [
        .init(id: "quark", name: "夸克网盘", url: "https://pan.quark.cn/",
              loginMarks: [["__puus"], ["_UP_A4A_11_"]], verified: true,
              appScheme: "quark://", verifyURL: "https://pan.quark.cn/account/info?fr=pc&platform=pc"),
        .init(id: "uc", name: "UC 网盘", url: "https://drive.uc.cn/",
              loginMarks: [["__puus"], ["_UP_A4A_11_"]], verified: false,
              appScheme: "ucbrowser://", verifyURL: "https://drive.uc.cn/account/info?fr=pc&platform=pc"),
        .init(id: "pan115", name: "115 网盘", url: "https://115.com/",
              loginMarks: [["UID", "SEID"]], verified: true,
              appScheme: "115://", verifyURL: "https://my.115.com/?ct=ajax&ac=get_user_aq"),
        .init(id: "baidu", name: "百度网盘", url: "https://pan.baidu.com/",
              loginMarks: [["BDUSS"]], verified: true,
              appScheme: "baidunetdisk://", verifyURL: "https://pan.baidu.com/api/loginStatus?clienttype=0"),
        .init(id: "aliyun", name: "阿里云盘", url: "https://www.alipan.com/",
              loginMarks: [], verified: false, appScheme: "smartdrive://"),
        .init(id: "xunlei", name: "迅雷云盘", url: "https://pan.xunlei.com/",
              loginMarks: [], verified: false, appScheme: "xunlei://"),
        .init(id: "pan123", name: "123 云盘", url: "https://www.123pan.com/",
              loginMarks: [], verified: false),
        .init(id: "tianyi", name: "天翼云盘", url: "https://cloud.189.cn/",
              loginMarks: [], verified: false),
        .init(id: "woniu", name: "蜗牛云盘", url: "https://www.woniucloud.com/",
              loginMarks: [], verified: false),
        .init(id: "pikpak", name: "PikPak", url: "https://mypikpak.com/",
              loginMarks: [], verified: false, appScheme: "pikpak://"),
        .init(id: "googledrive", name: "Google Drive", url: "https://drive.google.com/",
              loginMarks: [], verified: false, appScheme: "googledrive://"),
        // 账号中心：音乐/视频账号 Cookie 同处集中填，同步注入对应键
        .init(id: "qishui", name: "汽水音乐", url: "https://www.qishui.com/",
              loginMarks: [], verified: false),
        .init(id: "netease", name: "网易云音乐", url: "https://music.163.com/",
              loginMarks: [["MUSIC_U"]], verified: false),
        .init(id: "youku", name: "优酷", url: "https://www.youku.com/",
              loginMarks: [], verified: false),
        .init(id: "tencent", name: "腾讯视频", url: "https://v.qq.com/",
              loginMarks: [], verified: false),
        .init(id: "iqiyi", name: "爱奇艺", url: "https://www.iqiyi.com/",
              loginMarks: [], verified: false),
        .init(id: "bilibili", name: "哔哩哔哩", url: "https://www.bilibili.com/",
              loginMarks: [["SESSDATA"]], verified: false),
    ]
    /// 存量迁移：旧版只存 cookie.<id>/单别名，启动时补齐全部别名登记，
    /// 不等用户重新登录（115_cookie/ali_cookie 等读法才拿得到）
    static func migrateAliases() {
        for provider in all {
            var names = [provider.id, provider.id + "_cookie"] + provider.aliases
                + provider.aliases.map { $0 + "_cookie" }
            if provider.id == "pan115" { names += ["115_cookie"] }
            let existing = SecureStore.get(provider.key)
                ?? names.compactMap { SecureStore.get("env.custom.\($0)") }
                    .first { !$0.isEmpty }
            if let existing, !existing.isEmpty { syncSave(provider, cookie: existing) }
        }
    }
    /// 一次登录同步全部源变量；清空同步清全部别名
    static func syncSave(_ provider: NetdiskProvider, cookie: String) {
        let v = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        var names = [provider.id, provider.id + "_cookie"] + provider.aliases
            + provider.aliases.map { $0 + "_cookie" }
        if provider.id == "pan115" { names += ["115_cookie"] }
        if v.isEmpty {
            SecureStore.remove(provider.key)
            for n in names { SecureStore.remove("env.custom.\(n)") }
        } else {
            SecureStore.set(v, forKey: provider.key)
            for n in names { SecureStore.set(v, forKey: "env.custom.\(n)") }
            // 登记别名供备份/drpy 枚举；环境变量页只过滤显示不删登记
            var keys = UserDefaults.standard.stringArray(forKey: "env.customKeys") ?? []
            for n in names where !keys.contains(n) { keys.append(n) }
            UserDefaults.standard.set(keys, forKey: "env.customKeys")
        }
    }
}

/// 线路排序偏好：画质 + 首选置顶 + 拖拽盘序（选线/分组共用）
enum NetdiskLinePrefs {
    static var quality: String {
        get { UserDefaults.standard.string(forKey: "settings.netdiskQuality") ?? "smart" }
        set { UserDefaults.standard.set(newValue, forKey: "settings.netdiskQuality") }
    }
    static var preferred: String {
        get { UserDefaults.standard.string(forKey: "settings.netdiskPreferred") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "settings.netdiskPreferred") }
    }
    static var order: [String] {
        get {
            let saved = UserDefaults.standard.stringArray(forKey: "settings.netdiskOrder") ?? []
            let ids = NetdiskProvider.all.map(\.id)
            return saved.filter { ids.contains($0) } + ids.filter { !saved.contains($0) }
        }
        set { UserDefaults.standard.set(newValue, forKey: "settings.netdiskOrder") }
    }
    static var orderedProviders: [NetdiskProvider] {
        order.compactMap { id in NetdiskProvider.all.first { $0.id == id } }
    }
    /// 线路名对应的网盘 id（认不出回 nil，不参与盘序）
    static func providerId(lineName: String) -> String? {
        let t = lineName.lowercased()
        if t.contains("夸克") { return "quark" }
        if t.contains("百度") || t.contains("无限") && !t.contains("夸克") { return "baidu" }
        if t.range(of: "(?<![a-z])uc(?![a-z])", options: .regularExpression) != nil { return "uc" }
        if t.range(of: "(?<![0-9])115(?![0-9])", options: .regularExpression) != nil { return "pan115" }
        if t.contains("阿里") { return "aliyun" }
        if t.contains("迅雷") { return "xunlei" }
        if t.contains("天翼") { return "tianyi" }
        if t.contains("蜗牛") { return "woniu" }
        if t.contains("pikpak") { return "pikpak" }
        if t.range(of: "(?<![0-9])123(?![0-9])", options: .regularExpression) != nil { return "pan123" }
        return nil
    }
    /// 盘序键：首选最前，其余按拖拽序；非网盘线路排后同级
    static func driveRank(lineName: String) -> Int {
        guard let pid = providerId(lineName: lineName) else { return 100 }
        if pid == preferred, !preferred.isEmpty { return -1 }
        return order.firstIndex(of: pid) ?? 50
    }
    /// 画质偏好排序键（越小越优先）：原画最高、智能居中、流畅优先转码/720
    static func qualityRank(text: String) -> Int {
        let t = text.lowercased()
        let isTranscode = t.contains("转码") || t.contains("流畅") || t.contains("极速")
        switch quality {
        case "original":
            if t.contains("原画") || t.contains("原盘") { return 0 }
            if t.contains("4k") || t.contains("2160") { return 1 }
            if t.contains("1080") || t.contains("蓝光") { return 2 }
            if t.contains("720") { return 3 }
            return isTranscode ? 5 : 4
        case "smooth":
            if isTranscode { return 0 }
            if t.contains("720") || t.contains("高清") { return 1 }
            if t.contains("1080") { return 2 }
            if t.contains("4k") || t.contains("2160") || t.contains("原画") { return 4 }
            return 3
        default: // smart
            if t.contains("1080") || t.contains("超清") { return 0 }
            if t.contains("4k") || t.contains("2160") { return 1 }
            if t.contains("720") { return 2 }
            if t.contains("原画") || t.contains("原盘") { return 3 }
            return isTranscode ? 5 : 4
        }
    }
}

struct NetdiskView: View {
    @State private var loginTarget: NetdiskProvider?
    @State private var detailTarget: NetdiskProvider?
    @State private var captureTick = 0
    @State private var pendingCapture: String?
    @State private var hint = ""
    @State private var refreshTick = 0
    @State private var quality = NetdiskLinePrefs.quality
    @State private var preferred = NetdiskLinePrefs.preferred
    @State private var orderIds = NetdiskLinePrefs.order
    @State private var editOrder = false
    @Environment(\.openURL) private var openURL

    private var providers: [NetdiskProvider] {
        orderIds.compactMap { id in NetdiskProvider.all.first { $0.id == id } }
    }
    private func cookie(_ p: NetdiskProvider) -> String {
        _ = refreshTick
        return SecureStore.get(p.key) ?? ""
    }
    private func logged(_ p: NetdiskProvider) -> Bool {
        Self.hasLoginMark(key: p.key, cookie: cookie(p))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                qualitySection
                if editOrder { orderSection } else { cardsSection }
            }
            .padding(16)
        }
        .navigationTitle("账号中心")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(editOrder ? "完成" : "盘序") { editOrder.toggle() }
            }
        }
        .overlay(alignment: .bottom) {
            if !hint.isEmpty {
                Text(hint).font(.footnote).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.orange, in: Capsule()).padding(.bottom, 24)
            }
        }
        .sheet(item: $detailTarget) { p in
            NetdiskDetailView(provider: p, isPreferred: preferred == p.id,
                              onPin: { pin(p) },
                              onWebLogin: { detailTarget = nil; loginTarget = p },
                              onSaved: { refreshTick += 1 })
        }
        .fullScreenCover(item: $loginTarget, onDismiss: { refreshTick += 1 }) { item in
            NavigationStack {
                CookieLoginView(urlString: item.url, storageKey: item.key,
                                cookieDomain: item.cookieDomain,
                                verified: item.verified, captureTick: captureTick) { captured in
                    if captured.isEmpty || !Self.hasLoginMark(key: item.key, cookie: captured) {
                        hint = "未抓到登录 Cookie，未保存（登录后再点完成）"
                        loginTarget = nil
                    } else if cookie(item).isEmpty || cookie(item) == captured {
                        NetdiskProvider.syncSave(item, cookie: captured)
                        hint = "\(item.name)已登录，已同步全部源变量"
                        loginTarget = nil
                    } else {
                        pendingCapture = captured
                    }
                    refreshTick += 1
                }
                .navigationTitle("\(item.name)登录（可扫码）")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { loginTarget = nil } label: { Image(systemName: "chevron.left") }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") {
                            if item.verified {
                                // 实锤家网页登录自动存 cookie.<id>，完成时同步变量
                                let c = SecureStore.get(item.key) ?? ""
                                if Self.hasLoginMark(key: item.key, cookie: c) {
                                    NetdiskProvider.syncSave(item, cookie: c)
                                    hint = "\(item.name)已登录，已同步全部源变量"
                                }
                                loginTarget = nil
                            } else { captureTick += 1 }
                        }
                    }
                }
                .confirmationDialog("覆盖已保存的登录信息？",
                                    isPresented: Binding(get: { pendingCapture != nil },
                                                         set: { if !$0 { pendingCapture = nil } }),
                                    titleVisibility: .visible) {
                    Button("覆盖保存", role: .destructive) {
                        if let pendingCapture { NetdiskProvider.syncSave(item, cookie: pendingCapture) }
                        pendingCapture = nil; loginTarget = nil; refreshTick += 1
                    }
                    Button("保留原有", role: .cancel) { pendingCapture = nil; loginTarget = nil }
                } message: { Text("抓到的 Cookie 将替换此前保存/粘贴的内容，并同步全部源变量。") }
            }
        }
    }

    private var qualitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("线路排序").font(.headline)
            Picker("画质偏好", selection: $quality) {
                Text("原画优先").tag("original")
                Text("智能").tag("smart")
                Text("流畅优先").tag("smooth")
            }
            .pickerStyle(.segmented)
            .onChange(of: quality) { NetdiskLinePrefs.quality = $0 }
            Text("选线先按首选盘与盘序，再按画质偏好；卡片点图钉快速置顶首选，「盘序」拖拽调整。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var cardsSection: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
            ForEach(providers) { p in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(String(p.name.prefix(1)))
                            .font(.title3.bold()).foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(logged(p) ? Color.green : Color.gray,
                                        in: RoundedRectangle(cornerRadius: 9))
                        Spacer()
                        Button { pin(p) } label: {
                            Image(systemName: preferred == p.id ? "pin.fill" : "pin")
                                .foregroundStyle(preferred == p.id ? .orange : .secondary)
                        }
                        .accessibilityLabel("置顶首选")
                    }
                    Text(p.name).font(.headline)
                    Text(cookie(p).isEmpty ? "未登录"
                         : logged(p) ? (p.verified ? "已登录" : "已保存（标志待核）")
                         : "Cookie 无登录标志")
                        .font(.footnote)
                        .foregroundStyle(logged(p) ? .green : .secondary)
                    if preferred == p.id {
                        Text("首选").font(.caption.bold()).foregroundStyle(.orange)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle())
                .onTapGesture { detailTarget = p }
            }
        }
    }

    private var orderSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("拖拽调整盘序（首选恒置顶）").font(.subheadline).foregroundStyle(.secondary)
            List {
                ForEach(providers) { p in
                    HStack {
                        Text(p.name)
                        if preferred == p.id { Text("首选").foregroundStyle(.orange).font(.caption.bold()) }
                        Spacer()
                        Text(logged(p) ? "已登录" : "未登录").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .onMove { from, to in
                    orderIds.move(fromOffsets: from, toOffset: to)
                    NetdiskLinePrefs.order = orderIds
                }
            }
            .listStyle(.plain)
            .frame(height: CGFloat(providers.count) * 52)
            .environment(\.editMode, .constant(.active))
        }
    }

    private func pin(_ p: NetdiskProvider) {
        preferred = preferred == p.id ? "" : p.id
        NetdiskLinePrefs.preferred = preferred
        hint = preferred.isEmpty ? "已取消首选" : "\(p.name)已置顶首选"
    }

    static func hasLoginMark(key: String, cookie: String) -> Bool {
        func hasValue(_ name: String) -> Bool {
            for part in cookie.split(separator: ";") {
                let kv = part.trimmingCharacters(in: .whitespaces)
                    .split(separator: "=", maxSplits: 1)
                if kv.count == 2, String(kv[0]) == name, !kv[1].isEmpty { return true }
            }
            return false
        }
        guard let provider = NetdiskProvider.all.first(where: { $0.key == key }) else {
            return !cookie.isEmpty
        }
        if provider.loginMarks.isEmpty {
            if cookie.count >= 20, !cookie.contains("=") { return true }
            return cookie.split(separator: ";").contains {
                let kv = $0.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
                return kv.count == 2 && !kv[0].isEmpty && !kv[1].isEmpty
            }
        }
        return provider.loginMarks.contains { group in group.allSatisfy { hasValue($0) } }
    }
}

/// 单盘详情：扫码/网页登录、App 授权、粘 Cookie 验证保存、置顶、退出
struct NetdiskDetailView: View {
    let provider: NetdiskProvider
    let isPreferred: Bool
    var onPin: () -> Void
    var onWebLogin: () -> Void
    var onSaved: () -> Void
    @State private var paste = ""
    @State private var status = ""
    @State private var verifying = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(current.isEmpty ? "未登录"
                         : NetdiskView.hasLoginMark(key: provider.key, cookie: current)
                           ? "已登录（已同步全部源变量）" : "已保存但无登录标志")
                    Button(isPreferred ? "取消首选置顶" : "置顶为首选") { onPin(); dismiss() }
                }
                Section("登录方式") {
                    Button("扫码 / 网页登录") { onWebLogin() }
                    if !provider.appScheme.isEmpty {
                        Button("App 授权（打开\(provider.name)App）") {
                            if let u = URL(string: provider.appScheme) {
                                openURL(u) { ok in
                                    if !ok { status = "没装或打不开 App，改用扫码/网页登录" }
                                }
                            }
                        }
                    }
                }
                Section("粘贴 Cookie") {
                    MaskedField(provider.loginMarks.isEmpty ? "粘贴 Cookie / Token" : "粘贴 Cookie",
                                text: $paste)
                        .lineLimit(2...5)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(verifying ? "验证中…" : "验证并保存") { verifyAndSave() }
                        .disabled(verifying || paste.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if !status.isEmpty { Text(status).font(.footnote) }
                }
                Section {
                    Button("退出登录（清除并同步变量）", role: .destructive) {
                        NetdiskProvider.syncSave(provider, cookie: "")
                        // 等 WebView 会话删完再走，防马上重进把旧 Cookie 写回
                        provider.clearWebSession {
                            DispatchQueue.main.async { onSaved(); dismiss() }
                        }
                    }
                }
            }
            .navigationTitle(provider.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "chevron.left") }
                }
            }
        }
    }
    private var current: String { SecureStore.get(provider.key) ?? "" }

    private func verifyAndSave() {
        let v = paste.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NetdiskView.hasLoginMark(key: provider.key, cookie: v) else {
            status = "无登录标志，未保存（请粘贴登录后的完整 Cookie）"
            return
        }
        guard !provider.verifyURL.isEmpty, let url = URL(string: provider.verifyURL) else {
            NetdiskProvider.syncSave(provider, cookie: v)
            status = "标志验证通过，已保存并同步全部源变量"
            onSaved()
            return
        }
        verifying = true
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue(v, forHTTPHeaderField: "Cookie")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            DispatchQueue.main.async {
                verifying = false
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let onlineOK = err == nil && code == 200
                    && !body.contains("\"errno\":-6") && !body.contains("login")
                NetdiskProvider.syncSave(provider, cookie: v)
                status = onlineOK
                    ? "在线验证通过，已保存并同步全部源变量"
                    : "标志验证通过已保存（在线验证未确认 HTTP \(code)，真机播一次为准）"
                onSaved()
            }
        }.resume()
    }
}

struct CookieLoginView: UIViewRepresentable {
    let urlString: String
    let storageKey: String
    var cookieDomain: String = ""
    let verified: Bool
    var captureTick: Int = 0
    var onCapture: (String) -> Void = { _ in }

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.navigationDelegate = context.coordinator
        context.coordinator.webView = webView
        if let url = URL(string: urlString) {
            webView.load(URLRequest(url: url))
        }
        return webView
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onCapture = onCapture
        if captureTick != context.coordinator.lastCaptureTick {
            context.coordinator.lastCaptureTick = captureTick
            context.coordinator.capture()
        }
    }
    func makeCoordinator() -> Coordinator {
        Coordinator(storageKey: storageKey, cookieDomain: cookieDomain, verified: verified, onCapture: onCapture)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let storageKey: String
        let cookieDomain: String
        let verified: Bool
        var onCapture: (String) -> Void
        weak var webView: WKWebView?
        var lastCaptureTick = 0
        init(storageKey: String, cookieDomain: String, verified: Bool, onCapture: @escaping (String) -> Void) {
            self.storageKey = storageKey
            self.cookieDomain = cookieDomain
            self.verified = verified
            self.onCapture = onCapture
        }
        private func cookieString(_ webView: WKWebView,
                                  completion: @escaping (String) -> Void) {
            let domain = cookieDomain
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                let mine = cookies.filter {
                    NetdiskProvider.isDomain($0.domain, within: domain)
                }
                completion(mine.map { "\($0.name)=\($0.value)" }.joined(separator: "; "))
            }
        }
        /// 未实锤家点「完成」时抓取，交宿主确认后保存，不自动落盘
        func capture() {
            guard let webView else { onCapture(""); return }
            cookieString(webView) { [weak self] str in self?.onCapture(str) }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // 只有标志已实锤的旧三家自动保存；未实锤五家（含 UC）首屏游客
            // Cookie 不落盘，防覆盖用户粘贴的有效 token（FEAT-03）
            guard verified else { return }
            cookieString(webView) { str in
                guard !str.isEmpty,
                      NetdiskView.hasLoginMark(key: self.storageKey, cookie: str) else { return }
                if let provider = NetdiskProvider.all.first(where: { $0.key == self.storageKey }) {
                    NetdiskProvider.syncSave(provider, cookie: str)
                }
            }
        }
    }
}
