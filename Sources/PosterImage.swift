import SwiftUI
import UIKit
import ImageIO
import AetherKit
import FSKit
import UniformTypeIdentifiers
import WebKit

// MARK: - 主题

struct PosterImage: View {
    static let lazyCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>()
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()
    static let imageCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 120 * 1024 * 1024
        return c
    }()
    // 负缓存（失败 5 分钟内不重拉）+ in-flight 合并（同图多 cell 只拉一次）
    private static let stateLock = NSLock()
    private static var negativeCache: [String: Date] = [:]
    private static var inflight: [String: Task<UIImage?, Never>] = [:]
    // 封面专用会话：证书放行（与模块 $http 同口径）
    static let imageSession: URLSession = {
        final class D: NSObject, URLSessionDelegate {
            func urlSession(_ s: URLSession, didReceive challenge: URLAuthenticationChallenge,
                            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
                if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                   let trust = challenge.protectionSpace.serverTrust {
                    completionHandler(.useCredential, URLCredential(trust: trust))
                } else { completionHandler(.performDefaultHandling, nil) }
            }
        }
        return URLSession(configuration: .default, delegate: D(), delegateQueue: nil)
    }()
    static func clearCaches() {
        lazyCache.removeAllObjects()
        imageCache.removeAllObjects()
        stateLock.lock()
        negativeCache.removeAll()
        stateLock.unlock()
        // 磁盘封面一并清（旧版只清内存，存储页清理后磁盘封面还在）
        try? FileManager.default.removeItem(at: diskDir)
    }
    /// 磁盘封面占用（存储页统计用，旧版统计不含它、释放量对不上）
    static var diskBytes: Int64 {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: diskDir, includingPropertiesForKeys: [.fileSizeKey])
        else { return 0 }
        return items.reduce(0) {
            $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }
    // 磁盘 LRU 治理（旧版无 TTL/上限/淘汰，posters 只增不减）：
    // 30 天未用删、总量超 200MB 按 mtime 最旧先删；写入后节流触发。
    private static var lastPrune = Date.distantPast
    private static func pruneDiskIfNeeded() {
        stateLock.lock()
        let due = Date().timeIntervalSince(lastPrune) > 600
        if due { lastPrune = Date() }
        stateLock.unlock()
        guard due else { return }
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(
                at: diskDir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
            else { return }
            var entries: [(url: URL, size: Int64, mtime: Date)] = []
            for item in items {
                let v = try? item.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey])
                entries.append((item, Int64(v?.fileSize ?? 0),
                                v?.contentModificationDate ?? .distantPast))
            }
            let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
            var total: Int64 = 0
            for e in entries where e.mtime < cutoff {
                try? fm.removeItem(at: e.url)
            }
            let alive = entries.filter { $0.mtime >= cutoff }
                .sorted(by: { $0.mtime < $1.mtime })
            total = alive.reduce(0) { $0 + $1.size }
            let cap: Int64 = 200 * 1024 * 1024
            for e in alive where total > cap {
                try? fm.removeItem(at: e.url)
                total -= e.size
            }
        }
    }
    /// 降采样解码：封面显示最大约 800px，原图几千像素整解码费内存
    static func decodeDownsampled(_ data: Data, maxPixel: Int = 800) -> UIImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary)
        else { return UIImage(data: data) }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(
            source, 0, thumbOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cg)
    }
    // 磁盘缓存：封面落 Caches/posters，重进秒出不重拉
    private static var diskDir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("posters")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private static func diskFile(_ key: String) -> URL {
        var h: UInt64 = 1469598103934665603
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return diskDir.appendingPathComponent(String(h, radix: 16))
    }
    /// 预取一批封面（并发拉，不串行）：列表出数据后调用
    static func prefetch(_ urls: [String?], moduleId: String = "") {
        // 限并发 6 批跑，不抢解析/起播带宽（旧版 60 张齐发卡解析地址）
        let list = Array(urls.prefix(36))
        Task(priority: .utility) {
            for chunk in stride(from: 0, to: list.count, by: 6) {
                await withTaskGroup(of: Void.self) { g in
                    for u in list[chunk..<min(chunk + 6, list.count)] {
                        guard let u, let parsed = parse(u) else { continue }
                        g.addTask {
                            _ = await fetchImage(key: moduleId + "|" + "|" + u,
                                                 url: parsed.url, headers: parsed.headers)
                        }
                    }
                }
            }
        }
    }
    static func fetchImage(key: String, url: URL,
                           headers: [String: String]) async -> UIImage? {
        if let cached = imageCache.object(forKey: key as NSString) { return cached }
        // 磁盘命中：超 30 天不认旧图（同 URL 换图不永远旧），删后走网络；
        // 命中刷新 mtime 作 LRU 依据（超 1 天才写，免每次命中落盘）
        let disk = diskFile(key)
        let mtime = (try? disk.resourceValues(
            forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if let mtime, Date().timeIntervalSince(mtime) > 30 * 24 * 3600 {
            try? FileManager.default.removeItem(at: disk)
        } else if let data = try? Data(contentsOf: disk),
                  let img = decodeDownsampled(data) {
            if let mtime, Date().timeIntervalSince(mtime) > 24 * 3600 {
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date()], ofItemAtPath: disk.path)
            }
            imageCache.setObject(img, forKey: key as NSString,
                                 cost: Int(img.size.width * img.size.height * 4))
            return img
        }
        stateLock.lock()
        if let failedAt = negativeCache[key],
           Date().timeIntervalSince(failedAt) < 60 {
            stateLock.unlock()
            return nil
        }
        if let task = inflight[key] {
            stateLock.unlock()
            return await task.value
        }
        let task = Task<UIImage?, Never> {
            var req = URLRequest(url: url)
            req.timeoutInterval = 15
            headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
            if req.value(forHTTPHeaderField: "User-Agent") == nil {
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                             forHTTPHeaderField: "User-Agent")
            }
            var image: UIImage?
            // AVDB 等封面防盗链/证书问题：依次试 原头 → 补 Referer(站点根) → 无头，
            // 证书放行与模块请求同口径（自签/过期/域名不符不挡封面）
            var attempts: [[String: String]] = [headers]
            if headers.keys.allSatisfy({ $0.lowercased() != "referer" }),
               let host = url.host {
                var h = headers
                h["Referer"] = "\(url.scheme ?? "https")://\(host)/"
                attempts.append(h)
            }
            attempts.append([:])
            // https 降级兜底：https 全败（源站只开 http）最后试同址
            // http，只作末位。降级是明文：带 Cookie/授权头、userinfo、
            // 签名类 query 的地址不许降（凭据/签名会被明文送出且可被
            // 中间人换图）；可降的也剥敏感头，显式 443 端口一并清掉
            // （http://host:443 必连不上，旧版降级对这类地址恒失败）
            var attemptURLs = attempts.map { (url, $0) }
            let sensitiveHeaders: Set<String> = [
                "cookie", "authorization", "proxy-authorization",
                "x-api-key", "apikey"]
            let hasSensitiveHeader = headers.keys.contains {
                sensitiveHeaders.contains($0.lowercased())
            }
            let signedQuery = (URLComponents(
                url: url, resolvingAgainstBaseURL: false)?
                .queryItems ?? []).contains {
                ["token", "sign", "signature", "auth", "key",
                 "expires", "exp", "policy", "credential"]
                    .contains($0.name.lowercased())
            }
            if url.scheme?.lowercased() == "https",
               !hasSensitiveHeader, !signedQuery,
               url.user == nil, url.password == nil,
               var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                c.scheme = "http"
                if c.port == 443 { c.port = nil }
                // Referer 只留站点根：原值常是详情页地址，明文送出
                // 等于把在看什么一并广播；防盗链认根域足够
                var safeHeaders = headers.filter {
                    !sensitiveHeaders.contains($0.key.lowercased())
                        && $0.key.lowercased() != "referer"
                }
                if let host = c.host {
                    safeHeaders["Referer"] = "http://\(host)/"
                }
                if let httpURL = c.url {
                    attemptURLs.append((httpURL, safeHeaders))
                }
            }
            for (attemptURL, attempt) in attemptURLs {
                var r = URLRequest(url: attemptURL)
                r.timeoutInterval = 15
                attempt.forEach { r.setValue($0.value, forHTTPHeaderField: $0.key) }
                if r.value(forHTTPHeaderField: "User-Agent") == nil {
                    r.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                               forHTTPHeaderField: "User-Agent")
                }
                r.setValue("image/avif,image/webp,image/*,*/*;q=0.8",
                           forHTTPHeaderField: "Accept")
                if let (data, resp) = try? await Self.imageSession.data(for: r),
                   (resp as? HTTPURLResponse).map({ $0.statusCode < 400 }) ?? true,
                   let img = decodeDownsampled(data) {
                    image = img
                    try? data.write(to: Self.diskFile(key), options: .atomic)
                    Self.pruneDiskIfNeeded()
                    break
                }
            }
            _ = req
            stateLock.lock()
            inflight[key] = nil
            if let image {
                let cost = Int(image.size.width * image.size.height * 4)
                imageCache.setObject(image, forKey: key as NSString, cost: cost)
                negativeCache[key] = nil
            } else {
                negativeCache[key] = Date()
            }
            stateLock.unlock()
            return image
        }
        inflight[key] = task
        stateLock.unlock()
        return await task.value
    }
    let urlString: String?
    var module: JSModule? = nil
    // 猫源相对封面（/proxy?…、pic/…）的解析基准（猫源 base）；Hamo/TMDB 不传
    var baseURL: String? = nil
    // 兜底链（BUG-25）：主图为空/解析不出/加载失败时依次试 fallbackURLStrings，
    // 全失败且给了 fallbackEpisode 时显集号占位，不留空白/破图
    var fallbackURLStrings: [String] = []
    var fallbackEpisode: Int? = nil
    // 主图失败原因透传兜底链（BUG-25 诊断）：最终占位标明 still 空还是拉图失败
    var primaryReason: String? = nil
    private var currentReason: String {
        if normalized == nil { return "无剧照地址" }
        if failedURL == normalized { return "剧照加载失败" }
        return "剧照地址无效"
    }
    private var normalized: String? {
        let t = urlString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? nil : t
    }
    // 图与 URL 绑定存放：cell 复用换 URL 时旧图不串显（只靠 task 里清 nil 会先闪一帧旧图）
    @State private var lazyData: (url: String, data: Data)?
    @State private var decodedImage: (url: String, image: UIImage)?
    @State private var failedURL: String?
    private var unusable: Bool {
        // 主图为空、或已实测加载失败（failedURL 与当前图绑定，换图不误触发）
        normalized == nil || failedURL == normalized
            || (normalized?.hasPrefix("image://") == true && module == nil)
            || (normalized?.hasPrefix("fengproxy://") == true && module == nil)
            || (normalized.map { !$0.hasPrefix("image://") && !$0.hasPrefix("data:image")
                                  && !$0.hasPrefix("fengproxy://")
                                  && Self.parse($0, baseURL: baseURL) == nil } ?? false)
    }
    var body: some View {
        if unusable {
            if let idx = fallbackURLStrings.firstIndex(where: {
                let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return !t.isEmpty && t != normalized
            }) {
                PosterImage(urlString: fallbackURLStrings[idx], module: module, baseURL: baseURL,
                            fallbackURLStrings: Array(fallbackURLStrings.dropFirst(idx + 1)),
                            fallbackEpisode: fallbackEpisode,
                            primaryReason: primaryReason ?? currentReason)
            } else if let fallbackEpisode {
                EpisodeStillPlaceholder(episode: fallbackEpisode,
                                        reason: primaryReason ?? currentReason)
            } else {
                placeholder
            }
        } else {
            mainBody
        }
    }
    private func loadProxyImage(s: String, module: JSModule) async {
        if lazyData?.url != s { lazyData = nil }
        let cacheKey = (module.id + "|" + s) as NSString
        if let cached = Self.lazyCache.object(forKey: cacheKey) {
            let data = cached as Data
            if UIImage(data: data) != nil { lazyData = (s, data) }
            else if !Task.isCancelled, normalized == s { failedURL = s }
            return
        }
        var params: [String: Any] = [:]
        if let comps = URLComponents(string: s) {
            for item in comps.queryItems ?? [] {
                params[item.name] = item.value ?? ""
            }
        }
        let data = try? await ModuleHost(module: module).proxyImage(params: params)
        if let data, UIImage(data: data) != nil {
            Self.lazyCache.setObject(data as NSData, forKey: cacheKey, cost: data.count)
            if !Task.isCancelled, normalized == s {
                withAnimation(Theme.Motion.fast) { lazyData = (s, data) }
            }
        } else if !Task.isCancelled, normalized == s {
            failedURL = s
        }
    }
    private func loadLazyImage(s: String, module: JSModule) async {
        if lazyData?.url != s { lazyData = nil }
        let cacheKey = (module.id + "|" + s) as NSString
        if let cached = Self.lazyCache.object(forKey: cacheKey) {
            let data = cached as Data
            if UIImage(data: data) != nil { lazyData = (s, data) }
            else if !Task.isCancelled, normalized == s { failedURL = s }
            return
        }
        struct LazyResult: Codable { var mimeType: String?; var base64: String }
        let lazyDeclared = module.capabilities.map { $0.contains("lazyImage") } ?? true
        var data: Data? = nil
        if lazyDeclared {
            let r: LazyResult? = try? await ModuleHost(module: module)
                .call("lazyImage", params: ["address": s])
            if let r { data = Data(base64Encoded: r.base64) }
        }
        if let data, UIImage(data: data) != nil {
            Self.lazyCache.setObject(data as NSData, forKey: cacheKey, cost: data.count)
            if !Task.isCancelled, normalized == s {
                withAnimation(Theme.Motion.fast) { lazyData = (s, data) }
            }
        } else if !Task.isCancelled, normalized == s {
            failedURL = s
        }
    }
    private func loadHTTPImage(s: String, parsed: (url: URL, headers: [String: String])) async {
        if decodedImage?.url != s { decodedImage = nil }
        let cacheKey = (module?.id ?? "") + "|" + (baseURL ?? "") + "|" + s
        let ui = await Self.fetchImage(key: cacheKey, url: parsed.url, headers: parsed.headers)
        if let ui {
            if !Task.isCancelled, normalized == s {
                withAnimation(Theme.Motion.fast) { decodedImage = (s, ui) }
            }
        } else if !Task.isCancelled, normalized == s {
            failedURL = s
        }
    }
    private var mainBody: AnyView {
        guard let s = normalized else { return AnyView(placeholder) }
        if s.hasPrefix("fengproxy://"), let module {
            return AnyView(proxyBody(s: s, module: module))
        }
        if s.hasPrefix("image://"), let module {
            return AnyView(lazyBody(s: s, module: module))
        }
        if s.hasPrefix("data:image") {
            return AnyView(dataBody(s: s))
        }
        if let parsed = Self.parse(s, baseURL: baseURL) {
            return AnyView(httpBody(s: s, url: parsed.url, headers: parsed.headers))
        }
        return AnyView(placeholder)
    }
    private func posterImageView(_ ui: UIImage) -> AnyView {
        AnyView(Image(uiImage: ui).resizable().scaledToFill()
            .frame(maxWidth: CGFloat.infinity, maxHeight: CGFloat.infinity)
            .clipped()
            .contentShape(Rectangle())
            .transition(.opacity))
    }
    private func lazyGroup(s: String) -> AnyView {
        if let lazyData, lazyData.url == s, let ui = UIImage(data: lazyData.data) {
            return posterImageView(ui)
        }
        return AnyView(placeholder)
    }
    @ViewBuilder private func proxyBody(s: String, module: JSModule) -> some View {
        lazyGroup(s: s)
            .task(id: module.id + "|" + s) { await loadProxyImage(s: s, module: module) }
    }
    @ViewBuilder private func lazyBody(s: String, module: JSModule) -> some View {
        lazyGroup(s: s)
            .task(id: module.id + "|" + s) { await loadLazyImage(s: s, module: module) }
    }
    private static func decodeDataImage(_ s: String) -> UIImage? {
        guard let comma = s.firstIndex(of: ",") else { return nil }
        let b64 = String(s[s.index(after: comma)...])
        guard let data = Data(base64Encoded: b64) else { return nil }
        return UIImage(data: data)
    }
    @ViewBuilder private func dataBody(s: String) -> some View {
        lazyGroup(s: s)
            .task(id: s) {
                guard lazyData?.url != s else { return }
                if let comma = s.firstIndex(of: ","),
                   let data = Data(base64Encoded: String(s[s.index(after: comma)...])),
                   UIImage(data: data) != nil {
                    lazyData = (s, data)
                } else {
                    failedURL = s
                }
            }
    }
    private func httpBody(s: String, url: URL, headers: [String: String]) -> AnyView {
        let content: AnyView
        if let decodedImage, decodedImage.url == s {
            content = posterImageView(decodedImage.image)
        } else {
            content = AnyView(placeholder)
        }
        return AnyView(content.task(
            id: (module?.id ?? "") + "|" + (baseURL ?? "") + "|" + s) {
            await loadHTTPImage(s: s, parsed: (url: url, headers: headers))
        })
    }
    private var placeholder: some View {
        ZStack {
            Theme.card
            VStack(spacing: 4) {
                Image(systemName: "photo").foregroundStyle(.secondary)
                Text("暂无海报").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
    /// Hamo 防盗链后缀 <url>@Referer=..&User-Agent=..，解析出头带上请求
    /// 封面地址归一化：协议相对 //cdn/… 补 https、相对路径按 baseURL 解析、
    /// 含空格/中文时百分号编码。旧版 URL(string:) 直吃，相对地址请求必失败占位。
    static func makeURL(_ raw: String, baseURL: String?) -> URL? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        if t.hasPrefix("//") { t = "https:" + t }
        func acceptable(_ u: URL?) -> URL? {
            guard let u, let scheme = u.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", u.host != nil else { return nil }
            return u
        }
        if let u = acceptable(URL(string: t)) { return u }
        if let baseURL, let base = URL(string: baseURL),
           let u = acceptable(URL(string: t, relativeTo: base)?.absoluteURL) { return u }
        if let enc = t.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let u = acceptable(URL(string: enc)) { return u }
        return nil
    }
    static func parse(_ s: String, baseURL: String? = nil) -> (url: URL, headers: [String: String])? {
        if s.hasPrefix("image://") { return nil }
        // 取最早出现的标记（UA 在 Referer 前也认）；只按已知键名切分，
        // 头值里含 & 不被拆坏（& 后不是已知键名= 就归当前值）
        let markers = ["@Referer=", "@User-Agent=", "@Cookie=", "@Origin="]
        let found = markers.compactMap {
            s.range(of: $0, options: .caseInsensitive)
        }.min { $0.lowerBound < $1.lowerBound }
        if let at = found {
            let base = String(s[..<at.lowerBound])
            guard let url = makeURL(base, baseURL: baseURL) else { return nil }
            var headers: [String: String] = [:]
            var rest = String(s[at.lowerBound...].dropFirst()) // Referer=..&User-Agent=..
            while !rest.isEmpty {
                guard let eq = rest.firstIndex(of: "=") else { break }
                let key = String(rest[..<eq])
                var value = String(rest[rest.index(after: eq)...])
                var nextRest = ""
                // 找下一个 &已知键= 的位置作为值边界
                var searchFrom = value.startIndex
                while let amp = value.range(of: "&", range: searchFrom..<value.endIndex) {
                    let after = String(value[amp.upperBound...])
                    if markers.contains(where: {
                        after.lowercased().hasPrefix(String($0.dropFirst()).lowercased())
                    }) {
                        nextRest = after
                        value = String(value[..<amp.lowerBound])
                        break
                    }
                    searchFrom = amp.upperBound
                }
                headers[key] = value.removingPercentEncoding ?? value
                rest = nextRest
            }
            return (url, headers)
        }
        if let url = makeURL(s, baseURL: baseURL) { return (url, [:]) }
        return nil
    }
}

// MARK: - 详情（Hamo 形态）
/// 换源续播交接：详情页点换源时记下剧名/集号/进度秒数，用户在其他模块
/// 打开同剧详情时消费一次（选同集、种子进度、自动开播）。10 分钟过期，
/// 只认不同模块、标题归一后相等或互含，避免串到别的剧。
