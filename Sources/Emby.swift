import Foundation

struct EmbyServer: Codable, Identifiable, Hashable {
    var id: String          // baseURL + userId
    var name: String
    var baseURL: String
    var userId: String
    var token: String
    var username: String
}

struct EmbyItem: Codable, Identifiable, Hashable {
    var Id: String
    var Name: String
    var type: String?
    enum CodingKeys: String, CodingKey { case Id, Name, type = "Type", ProductionYear, Overview, ImageTags, BackdropImageTags, SeriesName, IndexNumber, ParentIndexNumber, SeriesId, CommunityRating, UserData }
    var ProductionYear: Int?
    var Overview: String?
    var ImageTags: [String: String]?
    var BackdropImageTags: [String]?
    var SeriesName: String?
    var IndexNumber: Int?
    var ParentIndexNumber: Int?
    var SeriesId: String?
    // Emby 社区评分（TMDB/IMDb 刮削分）；UserData 带服务端收藏态
    var CommunityRating: Double?
    var UserData: EmbyUserData?
    var id: String { Id }
}

struct EmbyUserData: Codable, Hashable {
    var IsFavorite: Bool?
}

struct EmbyItemsResponse: Codable {
    var Items: [EmbyItem]
    var TotalRecordCount: Int?
}

/// Emby 多版本（MediaSources 一项）：同集多清晰度版本全列择优用
struct EmbyMediaSource: Identifiable {
    var id: String
    var name: String
    var container: String
    var width: Int?
    var height: Int?
    var bitrate: Int?
    var size: Int64?
    // 画质标文本：文件名优先，无名用分辨率+容器；带高度数字供分桶
    var label: String {
        if !name.isEmpty { return name }
        var parts: [String] = []
        if let height { parts.append("\(height)p") }
        if !container.isEmpty { parts.append(container.uppercased()) }
        return parts.isEmpty ? "默认版本" : parts.joined(separator: " · ")
    }
    var bucketText: String { label + " " + (height.map(String.init) ?? "") + " " + container }
    var sortSize: Double { Double(bitrate ?? 0) > 0 ? Double(bitrate ?? 0) : Double(size ?? 0) }
}

final class EmbyClient {
    let server: EmbyServer
    init(server: EmbyServer) { self.server = server }

    /// 存量服务器 baseURL 可能带尾斜杠，拼路径会出双斜杠（部分反代直接 404），统一剥掉
    var normalizedBase: String {
        var b = server.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while b.hasSuffix("/") { b.removeLast() }
        return b
    }

    private func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
        guard let url = URL(string: normalizedBase + path) else { throw JSError.message("地址无效") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 15
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        req.setValue("MediaBrowser Client=\"Fengplayer\", Device=\"iPhone\", DeviceId=\"feng-player\", Version=\"\(appVersion)\"", forHTTPHeaderField: "X-Emby-Authorization")
        if !server.token.isEmpty {
            req.setValue(server.token, forHTTPHeaderField: "X-Emby-Token")
        }
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw JSError.message("Emby 请求失败 HTTP \(http.statusCode)")
        }
        return data
    }

    static func login(baseURL: String, username: String, password: String) async throws -> EmbyServer {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if !base.hasPrefix("http") { base = "http://" + base }
        let probe = EmbyServer(id: "", name: "", baseURL: base, userId: "", token: "", username: username)
        let client = EmbyClient(server: probe)
        let data = try await client.request("/Users/AuthenticateByName", method: "POST",
                                            body: ["Username": username, "Pw": password])
        struct Auth: Codable {
            var AccessToken: String
            var User: U
            var ServerId: String?
            struct U: Codable { var Id: String; var Name: String }
        }
        let auth = try JSONDecoder().decode(Auth.self, from: data)
        var name = URL(string: base)?.host ?? "Emby"
        if let infoData = try? await EmbyClient(server: EmbyServer(
            id: "", name: "", baseURL: base, userId: auth.User.Id,
            token: auth.AccessToken, username: username)).request("/System/Info"),
           let obj = try? JSONSerialization.jsonObject(with: infoData) as? [String: Any],
           let serverName = obj["ServerName"] as? String, !serverName.isEmpty {
            name = serverName
        }
        return EmbyServer(id: base + "|" + auth.User.Id, name: name, baseURL: base,
                          userId: auth.User.Id, token: auth.AccessToken, username: username)
    }

    func views() async throws -> [EmbyItem] {
        let data = try await request("/Users/\(server.userId)/Views")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }

    func items(parentId: String, startIndex: Int = 0, limit: Int = 60) async throws -> [EmbyItem] {
        let path = "/Users/\(server.userId)/Items?ParentId=\(parentId)&StartIndex=\(startIndex)&Limit=\(limit)"
            + "&Recursive=true&IncludeItemTypes=Movie,Series,Video&Fields=Overview,ProductionYear,CommunityRating"
            + "&SortBy=DateCreated&SortOrder=Descending"
        let data = try await request(path)
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }

    func seasons(seriesId: String) async throws -> [EmbyItem] {
        let data = try await request("/Shows/\(seriesId)/Seasons?userId=\(server.userId)")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }

    func episodes(seriesId: String, seasonId: String) async throws -> [EmbyItem] {
        let data = try await request("/Shows/\(seriesId)/Episodes?userId=\(server.userId)&seasonId=\(seasonId)&Fields=Overview")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }

    func imageURL(item: EmbyItem, type: String = "Primary", maxWidth: Int = 400) -> String? {
        if type == "Backdrop" {
            guard let tag = item.BackdropImageTags?.first else { return nil }
            return "\(normalizedBase)/Items/\(item.Id)/Images/Backdrop/0?maxWidth=900&tag=\(tag)&api_key=\(server.token)"
        }
        guard let tag = item.ImageTags?["Primary"] else { return nil }
        return "\(normalizedBase)/Items/\(item.Id)/Images/Primary?maxWidth=\(maxWidth)&tag=\(tag)&api_key=\(server.token)"
    }

    func resume(startIndex: Int = 0, limit: Int = 20) async throws -> [EmbyItem] {
        let data = try await request("/Users/\(server.userId)/Items/Resume?StartIndex=\(startIndex)&Limit=\(limit)&Fields=Overview,ProductionYear,CommunityRating")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }
    func latest(limit: Int = 20) async throws -> [EmbyItem] {
        // Latest 接口无 StartIndex，续拉靠加大 Limit 取全量前缀再去重
        let data = try await request("/Users/\(server.userId)/Items/Latest?Limit=\(limit)&Fields=Overview,ProductionYear,CommunityRating")
        return try JSONDecoder().decode([EmbyItem].self, from: data)
    }
    func byTmdbId(_ tmdbId: Int) async throws -> [EmbyItem] {
        let data = try await request("/Users/\(server.userId)/Items?AnyProviderIdEquals=tmdb.\(tmdbId)&Recursive=true&IncludeItemTypes=Movie,Series&Limit=20&Fields=Overview,ProductionYear,CommunityRating,ProviderIds")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }
    func search(_ keyword: String) async throws -> [EmbyItem] {
        let q = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
        let data = try await request("/Users/\(server.userId)/Items?SearchTerm=\(q)&Recursive=true&IncludeItemTypes=Movie,Series&Limit=60&Fields=Overview,ProductionYear,CommunityRating")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }
    /// 服务端收藏开关：POST 加入 / DELETE 移除（Emby FavoriteItems 接口），
    /// 与本地待看同步，Emby 首页「收藏」分区才认
    func setFavorite(itemId: String, favorite: Bool) async throws {
        _ = try await request("/Users/\(enc(server.userId))/FavoriteItems/\(enc(itemId))",
                              method: favorite ? "POST" : "DELETE")
    }
    func favorites(startIndex: Int = 0, limit: Int = 60) async throws -> [EmbyItem] {
        let data = try await request("/Users/\(server.userId)/Items?Filters=IsFavorite&Recursive=true&IncludeItemTypes=Movie,Series&StartIndex=\(startIndex)&Limit=\(limit)&Fields=Overview,ProductionYear,CommunityRating")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }
    /// 播放请求头：api_key 已在 URL，头再带 X-Emby-Token 双保险（重定向/反代丢 query 时仍鉴权）
    var playbackHeaders: [String: String] {
        ["X-Emby-Token": server.token,
         "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"]
    }
    /// 路径段/查询值编码：Id、token 含特殊字符时不编码会拼出坏 URL（源站 404）
    private func enc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// 诊断形态：只留路径 + 查询参数名，不带 token/参数值，可安全上屏截图
    static func diagnosticForm(_ urlString: String) -> String {
        guard let c = URLComponents(string: urlString) else { return "无法解析的URL" }
        let keys = (c.queryItems ?? []).map { $0.name }.joined(separator: "&")
        return keys.isEmpty ? c.path : c.path + "?" + keys
    }

    /// 相对地址绝对化。真机 404 嫌疑形态逐个堵：
    /// ① base 带路径前缀（如 https://host/emby）且 DirectStreamUrl 已带 /emby 前缀，
    ///    旧版直拼成 /emby/emby/Videos/... 必 404——已带前缀只补 origin；
    /// ② DirectStreamUrl/TranscodingUrl 未带 api_key 时补上，已带不重复拼；
    /// ③ 协议相对 //host、相对无前导斜杠、空格未编码。
    private func absolutize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "%20")
        let base = normalizedBase
        if s.hasPrefix("//") {
            let scheme = URLComponents(string: base)?.scheme ?? "http"
            s = scheme + ":" + s
        } else if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            let rel = s.hasPrefix("/") ? s : "/" + s
            if let c = URLComponents(string: base), let host = c.host {
                var origin = (c.scheme ?? "http") + "://" + host
                if let port = c.port { origin += ":\(port)" }
                let basePath = c.path.hasSuffix("/") ? String(c.path.dropLast()) : c.path
                let relPath = rel.split(separator: "?").first.map(String.init) ?? rel
                if !basePath.isEmpty && (relPath == basePath || relPath.hasPrefix(basePath + "/")) {
                    s = origin + rel
                } else {
                    s = base + rel
                }
            } else {
                s = base + rel
            }
        }
        // api_key 只补同 host 地址：外链 CDN 签名 URL 追加参数会破签名回 404
        let sameHost = URLComponents(string: s)?.host == URLComponents(string: base)?.host
        if sameHost, !server.token.isEmpty, !s.lowercased().contains("api_key=") {
            s += (s.contains("?") ? "&" : "?") + "api_key=" + enc(server.token)
        }
        return s
    }

    /// 候选探活：Range bytes=0-0 拿到响应头即取消，不下整片。
    /// 返回 HTTP 状态码，网络错误/超时回 -1（探活失败不等于地址坏）。
    private func probeStatus(_ urlString: String, useRange: Bool = true,
                             extraHeaders: [String: String] = [:]) async -> Int {
        guard let url = URL(string: urlString) else { return -2 }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        if useRange { req.setValue("bytes=0-0", forHTTPHeaderField: "Range") }
        for (k, v) in playbackHeaders { req.setValue(v, forHTTPHeaderField: k) }
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        let delegate = EmbyProbeDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return await withCheckedContinuation { cont in
            delegate.continuation = cont
            session.dataTask(with: req).resume()
        }
    }

    /// 兜底直链（PlaybackInfo 失败时）：官方文档 stream 必带 MediaSourceId+PlaySessionId，
    /// 不走 MediaSource API 时 PlaySessionId 随机生成、MediaSourceId 常用 itemId（dev.emby.media 实锤）。
    /// 旧版两参全缺、无容器后缀，双内核都播不了（1.1.18 真机）。
    func streamURL(itemId: String) -> String {
        let ps = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        return "\(normalizedBase)/Videos/\(enc(itemId))/stream?Static=true&MediaSourceId=\(enc(itemId))&DeviceId=feng-player&PlaySessionId=\(ps)&api_key=\(enc(server.token))"
    }
    /// 正规取流：POST PlaybackInfo 拿 MediaSources，组候选链逐个探活取首个可用：
    /// DirectStreamUrl → stream.{Container} → stream（无后缀）→ TranscodingUrl。
    /// 真机曾单候选源站 404 已供 0 字节（1.1.19），单点形态错就全灭，故探活择优；
    /// 全 404 抛诊断（路径形态+状态码，不带 token）供截图定点。
    private func playbackInfo(itemId: String) async throws -> (sources: [[String: Any]], playSession: String) {
        let profile: [String: Any] = ["Name": "Fengplayer", "MaxStreamingBitrate": 120_000_000,
            "DirectPlayProfiles": [["Container": "mp4,mkv,mov,ts,m2ts,avi,wmv,flv,webm", "Type": "Video"]],
            "TranscodingProfiles": [["Container": "ts", "Type": "Video", "Protocol": "hls",
                                     "VideoCodec": "h264,hevc", "AudioCodec": "aac,ac3,eac3,mp3"]]]
        let body: [String: Any] = ["UserId": server.userId, "DeviceProfile": profile,
                                   "EnableDirectPlay": true, "EnableDirectStream": true,
                                   "EnableTranscoding": true, "AllowVideoStreamCopy": true,
                                   "AllowAudioStreamCopy": true]
        let data = try await request("/Items/\(enc(itemId))/PlaybackInfo?UserId=\(enc(server.userId))",
                                     method: "POST", body: body)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sources = obj["MediaSources"] as? [[String: Any]], !sources.isEmpty else {
            throw JSError.message("Emby PlaybackInfo 无 MediaSources")
        }
        let playSession = (obj["PlaySessionId"] as? String) ?? UUID().uuidString.replacingOccurrences(of: "-", with: "")
        return (sources, playSession)
    }
    /// 同集多版本全列（详情资源区择优三用）：去重只去同 Id 完全相同版本
    func mediaSources(itemId: String) async throws -> [EmbyMediaSource] {
        let (sources, _) = try await playbackInfo(itemId: itemId)
        var seen = Set<String>()
        return sources.compactMap { src -> EmbyMediaSource? in
            let id = (src["Id"] as? String) ?? itemId
            guard seen.insert(id).inserted else { return nil }
            let streams = src["MediaStreams"] as? [[String: Any]] ?? []
            let video = streams.first { ($0["Type"] as? String) == "Video" }
            return EmbyMediaSource(
                id: id,
                name: (src["Name"] as? String) ?? "",
                container: (src["Container"] as? String) ?? "",
                width: video?["Width"] as? Int,
                height: video?["Height"] as? Int,
                bitrate: (src["Bitrate"] as? Int) ?? (video?["BitRate"] as? Int),
                size: (src["Size"] as? NSNumber)?.int64Value)
        }
    }
    /// 返回可播地址 + 播放头（RequiredHttpHeaders 并入，远程源必填头不丢）
    func playbackURL(itemId: String, mediaSourceId: String? = nil) async throws
        -> (url: String, headers: [String: String]) {
        let (sources, playSession) = try await playbackInfo(itemId: itemId)
        // 指定版本（详情资源卡点选）优先；未指定（自动播/默认播）选最高画质，
        // 不再拿首个直串版本（常是低清版排前面）。直串/直放池内比画质，
        // 全不支持直串才在全量里比（走转码候选）。
        func qualityKey(_ src: [String: Any]) -> (Int, Int, Int64) {
            let streams = src["MediaStreams"] as? [[String: Any]] ?? []
            let video = streams.first { ($0["Type"] as? String) == "Video" }
            return (video?["Height"] as? Int ?? 0,
                    (src["Bitrate"] as? Int) ?? (video?["BitRate"] as? Int) ?? 0,
                    (src["Size"] as? NSNumber)?.int64Value ?? 0)
        }
        let directPool = sources.filter {
            ($0["SupportsDirectStream"] as? Bool) == true
                || ($0["SupportsDirectPlay"] as? Bool) == true
        }
        let bestDefault = (directPool.isEmpty ? sources : directPool)
            .max { qualityKey($0) < qualityKey($1) }
        let src = sources.first { ($0["Id"] as? String) == mediaSourceId }
            ?? bestDefault ?? sources[0]
        let msId = (src["Id"] as? String) ?? itemId
        // Container 可能是逗号列表（如 "mkv,mp4"）/大写/带点，拼 stream.mkv,mp4 必坏：
        // 取首段、小写、只留字母数字；strm 是指针文件不是媒体容器，后缀必 404，按无后缀处理
        var container = (((src["Container"] as? String) ?? "")
            .split(whereSeparator: { ",;| ".contains($0) }).first.map(String.init) ?? "")
            .lowercased().filter { $0.isLetter || $0.isNumber }
        container = ["mpegts": "ts", "matroska": "mkv", "quicktime": "mov", "strm": ""][container] ?? container
        let supportsDirect = (src["SupportsDirectStream"] as? Bool) == true
            || (src["SupportsDirectPlay"] as? Bool) == true
        // 远程源必填头（strm/外链源常见）：探活与播放都必须带
        let requiredHeaders = (src["RequiredHttpHeaders"] as? [String: String]) ?? [:]
        let playHeaders = playbackHeaders.merging(requiredHeaders) { _, new in new }
        func constructed(ext: String) -> String {
            "\(normalizedBase)/Videos/\(enc(itemId))/stream\(ext)?Static=true&MediaSourceId=\(enc(msId))&DeviceId=feng-player&PlaySessionId=\(enc(playSession))&api_key=\(enc(server.token))"
        }
        var candidates: [(label: String, url: String)] = []
        if let direct = src["DirectStreamUrl"] as? String, !direct.isEmpty {
            candidates.append(("DirectStreamUrl", absolutize(direct)))
        }
        // 远程源（Protocol=Http）：Path 即真实可播地址（strm 解析后形态），
        // 拼 /Videos/stream 服务端只会回 404；原样用不追加 api_key 破签名
        if (src["Protocol"] as? String) == "Http",
           let path = src["Path"] as? String,
           path.lowercased().hasPrefix("http://") || path.lowercased().hasPrefix("https://") {
            candidates.append(("Path", path))
        }
        if supportsDirect {
            if !container.isEmpty { candidates.append(("stream.\(container)", constructed(ext: ".\(container)"))) }
            candidates.append(("stream", constructed(ext: "")))
        }
        if let trans = src["TranscodingUrl"] as? String, !trans.isEmpty {
            candidates.append(("TranscodingUrl", absolutize(trans)))
        }
        if !supportsDirect {
            if !container.isEmpty { candidates.append(("stream.\(container)", constructed(ext: ".\(container)"))) }
            candidates.append(("stream", constructed(ext: "")))
        }
        // 兜底形态：MediaSourceId 作 Videos id / 无 static / Download
        candidates.append(("stream-msId", "\(normalizedBase)/Videos/\(enc(msId))/stream?Static=true&MediaSourceId=\(enc(msId))&DeviceId=feng-player&PlaySessionId=\(enc(playSession))&api_key=\(enc(server.token))"))
        candidates.append(("stream-nostatic", "\(normalizedBase)/Videos/\(enc(itemId))/stream?MediaSourceId=\(enc(msId))&DeviceId=feng-player&PlaySessionId=\(enc(playSession))&api_key=\(enc(server.token))"))
        // 去重保序
        var seen = Set<String>()
        candidates = candidates.filter { seen.insert($0.url).inserted }
        guard !candidates.isEmpty else {
            throw JSError.message("Emby 无可播 MediaSource（容器 \(container.isEmpty ? "未知" : container)）")
        }
        var results: [(label: String, url: String, status: Int)] = []
        for cand in candidates {
            var status = await probeStatus(cand.url, extraHeaders: requiredHeaders)
            // 部分 Emby/反代对 Range bytes=0-0 回 404/416，地址本身可播：无 Range 复探一次
            if status == 404 || status == 405 || status == 416 {
                let plain = await probeStatus(cand.url, useRange: false, extraHeaders: requiredHeaders)
                if plain == 200 || plain == 206 { status = plain }
            }
            if status == 200 || status == 206 { return (cand.url, playHeaders) }
            results.append((cand.label, cand.url, status))
        }
        // 全 404/410：形态全错，抛诊断不兜底（兜底直链同形态只会再 404 一遍）
        if results.allSatisfy({ $0.status == 404 || $0.status == 410 }) {
            let diag = results.map { "\($0.label) HTTP\($0.status) \(Self.diagnosticForm($0.url))" }
                .joined(separator: "；")
            throw JSError.message("Emby 取流全 404：\(diag)")
        }
        // 探活 inconclusive（网络错/405/403 等）：优先首个非 404 候选，探活不误杀可播地址
        if let first = results.first(where: { $0.status != 404 && $0.status != 410 }) {
            return (first.url, playHeaders)
        }
        return (candidates[0].url, playHeaders)
    }
}

/// 探活代理：拿到响应头即回状态码并取消，避免服务器忽略 Range 时下整片
private final class EmbyProbeDelegate: NSObject, URLSessionDataDelegate {
    var continuation: CheckedContinuation<Int, Never>?
    private let lock = NSLock()
    private func finish(_ status: Int) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: status)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        finish((response as? HTTPURLResponse)?.statusCode ?? -1)
        completionHandler(.cancel)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(-1)
    }
}
@MainActor
final class EmbyStore: ObservableObject {
    @Published var servers: [EmbyServer] = []
    private let key = "emby.servers.v1"
    init() {
        if let data = SecureStore.getData(key),
           let list = try? JSONDecoder().decode([EmbyServer].self, from: data) {
            servers = list
        }
    }
    func add(_ s: EmbyServer) {
        servers.removeAll { $0.id == s.id }
        servers.append(s)
        save()
    }
    func remove(_ s: EmbyServer) {
        servers.removeAll { $0.id == s.id }
        save()
    }
    private func save() {
        if let data = try? JSONEncoder().encode(servers) {
            SecureStore.setData(data, forKey: key)
        }
    }
}
