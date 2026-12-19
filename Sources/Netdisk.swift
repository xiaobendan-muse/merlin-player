import SwiftUI
import WebKit

// 网盘登录：网页登录抓 Cookie / 手动粘贴 Cookie（阿里/123 为 token 型，粘贴 refresh_token 亦可）。
// 存储键 cookie.<id>，JSModuleHost 以 $env.cookies.<id> 注入模块（别名 ali/123/189 见宿主）。
struct NetdiskProvider: Identifiable {
    let id: String          // env 名：uc/xunlei/quark/baidu/aliyun/pan115/pan123/tianyi
    let name: String
    let url: String
    // 登录标志：任一分组内全部 Cookie 带非空值即算登录；空数组=标志未实锤，
    // 宽松接受任意 name=value 对（可能存到游客态，真机核到标志名再收紧）。
    let loginMarks: [[String]]
    // 标志是否真机实锤：夸克/百度/115 已实锤；UC 借夸克同名、迅雷/阿里/123/天翼
    // 未实锤。未实锤不自动保存（防首屏游客 Cookie 覆盖粘贴 token）、状态只报待核
    let verified: Bool
    var key: String { "cookie.\(id)" }
    static let all: [NetdiskProvider] = [
        .init(id: "uc", name: "UC 网盘", url: "https://drive.uc.cn/",
              loginMarks: [["__puus"], ["_UP_A4A_11_"]], verified: false),
        .init(id: "xunlei", name: "迅雷云盘", url: "https://pan.xunlei.com/",
              loginMarks: [], verified: false),
        .init(id: "quark", name: "夸克网盘", url: "https://pan.quark.cn/",
              loginMarks: [["__puus"], ["_UP_A4A_11_"]], verified: true),
        .init(id: "baidu", name: "百度网盘", url: "https://pan.baidu.com/",
              loginMarks: [["BDUSS"]], verified: true),
        .init(id: "aliyun", name: "阿里云盘", url: "https://www.alipan.com/",
              loginMarks: [], verified: false),
        .init(id: "pan115", name: "115 网盘", url: "https://115.com/",
              loginMarks: [["UID", "SEID"]], verified: true),
        .init(id: "pan123", name: "123 云盘", url: "https://www.123pan.com/",
              loginMarks: [], verified: false),
        .init(id: "tianyi", name: "天翼云盘", url: "https://cloud.189.cn/",
              loginMarks: [], verified: false),
    ]
}

struct NetdiskView: View {
    @State private var loginTarget: NetdiskProvider?
    @State private var captureTick = 0          // 未实锤家点「完成」才抓取保存
    @State private var pendingCapture: String?  // 抓到的 Cookie 待确认覆盖
    @State private var pasteHint = ""
    @State private var refreshTick = 0   // 网页登录回写 UserDefaults 后刷新状态行

    private func cookie(_ provider: NetdiskProvider) -> String {
        _ = refreshTick
        return UserDefaults.standard.string(forKey: provider.key) ?? ""
    }
    // 粘贴校验：有实锤标志的网盘无标志不保存（清空允许），防游客 Cookie 注入模块
    private func pasteBinding(_ provider: NetdiskProvider) -> Binding<String> {
        Binding(get: { cookie(provider) }, set: { v in
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || Self.hasLoginMark(key: provider.key, cookie: trimmed) {
                UserDefaults.standard.set(trimmed, forKey: provider.key)
                pasteHint = ""
            } else {
                pasteHint = "粘贴的 Cookie 无登录标志，未保存（请粘贴登录后的完整 Cookie）"
            }
            refreshTick += 1
        })
    }

    var body: some View {
        Form {
            ForEach(NetdiskProvider.all) { provider in
                Section(provider.name) {
                    statusRow(cookie(provider), key: provider.key)
                    Button("网页登录") { loginTarget = provider }
                    TextField(provider.loginMarks.isEmpty ? "粘贴 Cookie / Token" : "粘贴 Cookie",
                              text: pasteBinding(provider), axis: .vertical)
                        .lineLimit(2...4)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !cookie(provider).isEmpty {
                        Button("退出登录（清除）", role: .destructive) {
                            UserDefaults.standard.removeObject(forKey: provider.key)
                            refreshTick += 1
                        }
                    }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if !pasteHint.isEmpty {
                Text(pasteHint).font(.footnote).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.orange, in: Capsule()).padding(.bottom, 24)
            }
        }
        .navigationTitle("网盘账号")
        .fullScreenCover(item: $loginTarget, onDismiss: { refreshTick += 1 }) { item in
            NavigationStack {
                CookieLoginView(urlString: item.url, storageKey: item.key,
                                verified: item.verified, captureTick: captureTick) { captured in
                    // 未实锤家：点完成才抓；没抓到不保存，已有非空先确认再覆盖，
                    // 防首屏游客 Cookie 冲掉用户粘贴的有效 token（FEAT-03）
                    if captured.isEmpty || !Self.hasLoginMark(key: item.key, cookie: captured) {
                        pasteHint = "未抓到登录 Cookie，未保存（登录后再点完成）"
                        loginTarget = nil
                    } else if cookie(item).isEmpty || cookie(item) == captured {
                        UserDefaults.standard.set(captured, forKey: item.key)
                        loginTarget = nil
                    } else {
                        pendingCapture = captured
                    }
                    refreshTick += 1
                }
                    .navigationTitle("\(item.name)登录")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button { loginTarget = nil } label: { Image(systemName: "chevron.left") }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") {
                                if item.verified { loginTarget = nil }
                                else { captureTick += 1 }
                            }
                        }
                    }
                    .confirmationDialog("覆盖已保存的登录信息？",
                                        isPresented: Binding(
                                            get: { pendingCapture != nil },
                                            set: { if !$0 { pendingCapture = nil } }),
                                        titleVisibility: .visible) {
                        Button("覆盖保存", role: .destructive) {
                            if let pendingCapture {
                                UserDefaults.standard.set(pendingCapture, forKey: item.key)
                            }
                            pendingCapture = nil
                            loginTarget = nil
                            refreshTick += 1
                        }
                        Button("保留原有", role: .cancel) {
                            pendingCapture = nil
                            loginTarget = nil
                        }
                    } message: {
                        Text("抓到的 Cookie 将替换此前保存/粘贴的内容。")
                    }
            }
        }
    }

    // 登录标志 Cookie：没有这些就是游客态，不能算已登录
    static func hasLoginMark(key: String, cookie: String) -> Bool {
        // 标志须带非空值（BDUSS= 空值/子串冒充不算）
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
            // 标志未实锤（迅雷/阿里/123/天翼）：任意 name=value 对或够长的 token 先接受，
            // 状态行只报「已保存」不冒充已登录，真机核到标志名后填 loginMarks 收紧。
            if cookie.count >= 20, !cookie.contains("=") { return true }
            return cookie.split(separator: ";").contains {
                let kv = $0.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
                return kv.count == 2 && !kv[0].isEmpty && !kv[1].isEmpty
            }
        }
        return provider.loginMarks.contains { group in group.allSatisfy { hasValue($0) } }
    }
    private func statusRow(_ cookie: String, key: String = "") -> some View {
        let logged = Self.hasLoginMark(key: key, cookie: cookie)
        let marksVerified = NetdiskProvider.all.first { $0.key == key }?.verified == true
        return HStack {
            Text(cookie.isEmpty ? "未登录"
                 : (logged ? (marksVerified ? "已登录" : "已保存（登录标志待真机核）")
                           : "Cookie 无登录标志（游客态）"))
            Spacer()
            if logged {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            } else if !cookie.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }
}

struct CookieLoginView: UIViewRepresentable {
    let urlString: String
    let storageKey: String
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
        Coordinator(storageKey: storageKey, verified: verified, onCapture: onCapture)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let storageKey: String
        let verified: Bool
        var onCapture: (String) -> Void
        weak var webView: WKWebView?
        var lastCaptureTick = 0
        init(storageKey: String, verified: Bool, onCapture: @escaping (String) -> Void) {
            self.storageKey = storageKey
            self.verified = verified
            self.onCapture = onCapture
        }
        private func cookieString(_ webView: WKWebView,
                                  completion: @escaping (String) -> Void) {
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                guard let host = webView.url?.host else { completion(""); return }
                let domain = host.split(separator: ".").suffix(2).joined(separator: ".")
                let mine = cookies.filter { $0.domain.contains(domain) }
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
                UserDefaults.standard.set(str, forKey: self.storageKey)
            }
        }
    }
}
