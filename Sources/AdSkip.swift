import Foundation
import Network

/// AdSkip 本体去广告（自研实现，借「清洗 m3u8 广告段」原理，不抄任何 GPL 代码）。
///
/// 做法：本地回环代理拉清单 → 保守识别广告段 → 重写成清洗后清单喂播放器，
/// 分片/子清单/KEY/MAP 经代理带原 headers 回源。识别只用强信号，宁漏删不误删：
///   1. 主目录法：正片分片绝大多数同 host+同目录时，异目录的短段群（被
///      DISCONTINUITY 夹住或在头尾、总时长短）判广告；
///   2. 强关键词：路径含 /ad/、advert、sponsor 等且非主目录，判广告。
/// 守卫：清洗删掉超过 40% 段数或时长 → 判定误杀，整单放弃回原清单；
/// BYTERANGE/LL-HLS（EXT-X-PART）清单不清洗；无 ENDLIST 的直播清单不清洗，
/// 只经代理重写（保 headers）。
/// 开关：UserDefaults `settings.adSkip`，默认开，设置页可关。
enum AdSkip {
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "settings.adSkip") as? Bool ?? true
    }

    struct CleanResult {
        var text: String
        var removedSegments: Int
        var totalSegments: Int
    }

    /// 清洗媒体清单文本。返回 nil = 不清洗（master/无广告/守卫触发），调用方用原文。
    /// rewrite 把绝对 URL 换成代理地址（分片/KEY/MAP）；variantRewrite 换子清单地址。
    static func cleanMediaPlaylist(_ text: String, base: URL,
                                   rewrite: (URL) -> String) -> CleanResult? {
        if text.contains("#EXT-X-STREAM-INF") || text.contains("#EXT-X-BYTERANGE")
            || text.contains("#EXT-X-PART") { return nil }
        struct Seg {
            var url: URL
            var duration: Double
            var discontinuityBefore: Bool
            var keyLine: String?
            var mapLine: String?
            var extraTags: [String] = []
        }
        var headerTags: [String] = []
        var segs: [Seg] = []
        var pendingDuration = 0.0
        var pendingDiscontinuity = false
        var curKey: String?
        var curMap: String?
        var pendingTags: [String] = []
        var isEndList = false
        var targetDuration = 6
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                targetDuration = Int(line.dropFirst("#EXT-X-TARGETDURATION:".count)) ?? 6
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                isEndList = true
            } else if line.hasPrefix("#EXT-X-KEY:") {
                curKey = rewriteTagURI(line, base: base, rewrite: rewrite)
            } else if line.hasPrefix("#EXT-X-MAP:") {
                curMap = rewriteTagURI(line, base: base, rewrite: rewrite)
            } else if line.hasPrefix("#EXT-X-DISCONTINUITY") {
                pendingDiscontinuity = true
            } else if line.hasPrefix("#EXTINF:") {
                pendingDuration = Double(line.dropFirst(8).split(separator: ",").first ?? "") ?? 0
            } else if line.hasPrefix("#EXTM3U") || line.hasPrefix("#EXT-X-VERSION")
                        || line.hasPrefix("#EXT-X-PLAYLIST-TYPE") || line.hasPrefix("#EXT-X-MEDIA-SEQUENCE")
                        || line.hasPrefix("#EXT-X-INDEPENDENT-SEGMENTS") {
                headerTags.append(line)
            } else if line.hasPrefix("#") {
                if !line.isEmpty { pendingTags.append(line) }
            } else if !line.isEmpty {
                guard let u = URL(string: line, relativeTo: base)?.absoluteURL else { continue }
                segs.append(Seg(url: u, duration: pendingDuration,
                                discontinuityBefore: pendingDiscontinuity,
                                keyLine: curKey, mapLine: curMap, extraTags: pendingTags))
                pendingDuration = 0
                pendingDiscontinuity = false
                pendingTags = []
            }
        }
        guard segs.count >= 8, isEndList else { return nil }
        let totalDuration = segs.reduce(0) { $0 + $1.duration }
        guard totalDuration >= 180 else { return nil }

        func dirKey(_ u: URL) -> String {
            let dir = u.deletingLastPathComponent().absoluteString
            return dir
        }
        var dirDur: [String: Double] = [:]
        for s in segs { dirDur[dirKey(s.url), default: 0] += s.duration }
        guard dirDur.count <= 5,
              let mainDir = dirDur.max(by: { $0.value < $1.value })?.key,
              (dirDur[mainDir] ?? 0) / totalDuration >= 0.75 else { return nil }
        let mainDirValid = true

        let adKeywords = ["/ad/", "/ads/", "advert", "sponsor", "/promo/", "adsegment", "ad_segment"]
        func strongKeyword(_ u: URL) -> Bool {
            let p = u.path.lowercased()
            return adKeywords.contains { p.contains($0) }
        }

        // 按 DISCONTINUITY 切组；无 discontinuity 时整表一组，只许删头尾异目录短群
        var groups: [[Int]] = []
        var cur: [Int] = []
        for (i, s) in segs.enumerated() {
            if s.discontinuityBefore && !cur.isEmpty {
                groups.append(cur); cur = []
            }
            cur.append(i)
        }
        if !cur.isEmpty { groups.append(cur) }

        var drop = Set<Int>()
        if groups.count > 1 {
            for (gi, g) in groups.enumerated() {
                let mainCount = g.filter { dirKey(segs[$0].url) == mainDir }.count
                let dur = g.reduce(0) { $0 + segs[$1].duration }
                let keywordCount = g.filter { strongKeyword(segs[$0].url) }.count
                let isEdge = gi == 0 || gi == groups.count - 1
                if mainDirValid && mainCount == 0 && dur >= 3 && dur <= 60 {
                    // 整组异目录短段群：广告组（中插/前贴/后贴）
                    drop.formUnion(g)
                } else if keywordCount == g.count && dur >= 3 && dur <= 60 && isEdge {
                    drop.formUnion(g)
                }
            }
        } else if mainDirValid {
            // 无 discontinuity：只删头尾连续异目录短群（前贴/后贴），中间不动
            var head: [Int] = []
            for i in segs.indices {
                if dirKey(segs[i].url) != mainDir { head.append(i) } else { break }
            }
            let headDur = head.reduce(0) { $0 + segs[$1].duration }
            if !head.isEmpty && headDur >= 3 && headDur <= 60 {
                drop.formUnion(head)
            }
            var tail: [Int] = []
            for i in segs.indices.reversed() {
                if dirKey(segs[i].url) != mainDir { tail.append(i) } else { break }
            }
            let tailDur = tail.reduce(0) { $0 + segs[$1].duration }
            if !tail.isEmpty && tailDur >= 3 && tailDur <= 60 {
                drop.formUnion(tail)
            }
        }
        guard !drop.isEmpty else { return nil }
        // AES 隐式 IV 按 MEDIA-SEQUENCE+段序派生，删段会错位后续 IV 解不出：
        // 任一保留段 KEY 无显式 IV 且其前有删段，整单放弃不清洗
        var droppedBefore = false
        for i in segs.indices {
            if drop.contains(i) { droppedBefore = true; continue }
            if droppedBefore, let k = segs[i].keyLine,
               k.contains("METHOD=AES-128"), !k.contains("IV=") { return nil }
        }
        // 样本闸门：候选块 ≤6、合计 ≤15% 总时长，超限整单放弃（宁漏删不误杀）
        var blockCount = 0
        var prevDropped = false
        for i in segs.indices {
            if drop.contains(i) && !prevDropped { blockCount += 1 }
            prevDropped = drop.contains(i)
        }
        let dropDur = drop.reduce(0) { $0 + segs[$1].duration }
        guard blockCount <= 6, dropDur / totalDuration <= 0.15 else { return nil }
        // KEY/MAP 安全：片头块带 KEY/MAP 而正片首段不自带 → 状态不明整单放弃；
        // 中段块带非 NONE 新 KEY 且其后保留段不自带 → 放弃。
        if drop.contains(0), let firstKept = segs.indices.first(where: { !drop.contains($0) }) {
            let headHasKey = segs[..<firstKept].contains { $0.keyLine != nil }
            let headHasMap = segs[..<firstKept].contains { $0.mapLine != nil }
            if headHasKey && segs[firstKept].keyLine == nil { return nil }
            if headHasMap && segs[firstKept].mapLine == nil { return nil }
        }
        let kept = segs.indices.filter { !drop.contains($0) }
        guard !kept.isEmpty else { return nil }
        let totalDur = segs.reduce(0) { $0 + $1.duration }
        let keptDur = kept.reduce(0) { $0 + segs[$1].duration }
        // 误杀守卫：删太多说明识别前提错了，整单放弃
        if Double(drop.count) / Double(segs.count) > 0.4 { return nil }
        if totalDur > 0 && keptDur / totalDur < 0.6 { return nil }

        var out = "#EXTM3U\n"
        for t in headerTags where !t.hasPrefix("#EXTM3U") && !t.hasPrefix("#EXT-X-MEDIA-SEQUENCE") {
            out += t + "\n"
        }
        out += "#EXT-X-TARGETDURATION:\(targetDuration)\n#EXT-X-MEDIA-SEQUENCE:0\n"
        var lastKey: String?
        var lastMap: String?
        var first = true
        var prevIndex = -2
        for i in kept {
            let s = segs[i]
            if s.mapLine != lastMap {
                if let m = s.mapLine { out += m + "\n" }
                lastMap = s.mapLine
            }
            if s.keyLine != lastKey {
                if let k = s.keyLine { out += k + "\n" }
                lastKey = s.keyLine
            }
            if !first && (s.discontinuityBefore || i != prevIndex + 1) {
                out += "#EXT-X-DISCONTINUITY\n"
            }
            for t in s.extraTags { out += t + "\n" }
            out += String(format: "#EXTINF:%.3f,\n", s.duration)
            out += rewrite(s.url) + "\n"
            first = false
            prevIndex = i
        }
        if isEndList { out += "#EXT-X-ENDLIST\n" }
        return CleanResult(text: out, removedSegments: drop.count, totalSegments: segs.count)
    }

    /// 把 #EXT-X-KEY/MAP/MEDIA 里的 URI="..." 绝对化后经 rewrite 换代理地址
    static func rewriteTagURI(_ line: String, base: URL, rewrite: (URL) -> String) -> String {
        guard let r = line.range(of: "URI=\""),
              let end = line[r.upperBound...].firstIndex(of: "\"") else { return line }
        let uri = String(line[r.upperBound..<end])
        guard let u = URL(string: uri, relativeTo: base)?.absoluteURL else { return line }
        return line.replacingCharacters(in: r.upperBound..<end, with: rewrite(u))
    }

    /// master 清单：variant 与 MEDIA 的 URI 换成代理子清单地址，不删档
    static func rewriteMaster(_ text: String, base: URL,
                              variantRewrite: (URL) -> String,
                              mediaRewrite: (URL) -> String) -> String {
        var out: [String] = []
        var nextIsVariant = false
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                out.append(line); nextIsVariant = true
            } else if line.hasPrefix("#EXT-X-MEDIA:")
                        || line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF")
                        || line.hasPrefix("#EXT-X-RENDITION-REPORT") {
                out.append(rewriteTagURI(line, base: base, rewrite: mediaRewrite))
            } else if nextIsVariant && !line.isEmpty && !line.hasPrefix("#") {
                if let u = URL(string: line, relativeTo: base)?.absoluteURL {
                    out.append(variantRewrite(u))
                } else { out.append(line) }
                nextIsVariant = false
            } else if !line.isEmpty {
                out.append(line)
            }
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// 非清洗路径的媒体清单重写：分片/KEY/MAP 全绝对化经代理（保 headers、给 .m3u8 后缀）
    static func rewriteMedia(_ text: String, base: URL, rewrite: (URL) -> String) -> String {
        var out: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-MAP:")
                || line.hasPrefix("#EXT-X-PART:") || line.hasPrefix("#EXT-X-PRELOAD-HINT")
                || line.hasPrefix("#EXT-X-RENDITION-REPORT") {
                out.append(rewriteTagURI(line, base: base, rewrite: rewrite))
            } else if !line.isEmpty && !line.hasPrefix("#") {
                if let u = URL(string: line, relativeTo: base)?.absoluteURL {
                    out.append(rewrite(u))
                } else { out.append(line) }
            } else if !line.isEmpty {
                out.append(line)
            }
        }
        return out.joined(separator: "\n") + "\n"
    }
}

/// 本地回环代理：/pl/<id>.m3u8 清洗后清单，/seg/<id> 分片回源（带原 headers）。
/// id 是 URL+headers 的哈希，映射表进程内保存；直播清单每次请求现拉现洗。
final class AdSkipProxy {
    static let shared = AdSkipProxy()
    // 清单与分片共用同一会话：CDN 常在清单响应里下发 Cookie，
    // 一次性 ephemeral 会话每请求新建会把 Cookie 丢掉，分片回源 403，
    // 内核只报 resource unavailable。共用会话保留 Cookie 与连接复用。
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpShouldSetCookies = true
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.httpCookieAcceptPolicy = .always
        return URLSession(configuration: config)
    }()
    private var listener: NWListener?
    private var port: UInt16 = 0
    private let lock = NSLock()
    private var targets: [String: (url: URL, headers: [String: String])] = [:]
    private var targetOrder: [String] = []
    // 清单输出缓存 45 秒：validateLocal 预拉与内核正式拉共用，
    // 不再播前连拉两遍上游（黑屏等首帧的主因之一）
    private var playlistCache: [String: (Date, String)] = [:]
    private var starting: Task<Bool, Never>?

    private func targetId(url: URL, headers: [String: String]) -> String {
        let sig = url.absoluteString + "|" + headers.keys.sorted()
            .map { "\($0)=\(headers[$0] ?? "")" }.joined(separator: "&")
        return HamoFile.sha256(sig).prefix(24).description
    }

    private func register(url: URL, headers: [String: String]) -> String {
        let id = targetId(url: url, headers: headers)
        lock.lock()
        if targets[id] == nil { targetOrder.append(id) }
        targets[id] = (url, headers)
        // FIFO 淘汰最旧一半，绝不整表清空（长片分片>512 时清表会把当前
        // 清单/分片映射一起清掉，播放中途 404 断流）
        if targets.count > 65536 {
            let evict = Array(targetOrder.prefix(8192))
            targetOrder.removeFirst(min(8192, targetOrder.count))
            for old in evict where old != id { targets[old] = nil }
        }
        lock.unlock()
        return id
    }

    /// 返回清洗后本地清单 URL；失败/非 HLS 返回 nil，调用方回原地址。
    /// clean=false 时只重写不清洗（format:"hls" 无后缀时给播放器明确 .m3u8 形态）。
    func playlistURL(for url: URL, headers: [String: String], clean: Bool) async -> URL? {
        guard await ensureStarted() else { return nil }
        // 只靠回环自检验清单可达：自检本身经代理拉一次上游清单，
        // 再预拉一遍等于播前连拉三次，签名清单易被限流/失效。
        let id = register(url: url, headers: headers)
        let mode = clean ? "clean" : "raw"
        let local = URL(string: "http://127.0.0.1:\(port)/pl/\(id).m3u8?mode=\(mode)")
        // 回环自检：listener 可能已死（切网/后台回收）而 port 还是旧值，
        // 内核连 127.0.0.1 会报 Could not connect。自检不过重启一次，
        // 再不过回 nil 用原地址直连，不把死代理递给内核。
        if let local, await Self.validateLocal(local) { return local }
        lock.lock(); listener?.cancel(); listener = nil; port = 0; lock.unlock()
        guard await ensureStarted() else { return nil }
        let retry = URL(string: "http://127.0.0.1:\(port)/pl/\(id).m3u8?mode=\(mode)")
        if let retry, await Self.validateLocal(retry) { return retry }
        return nil
    }

    /// 一次拉本地清单同时验：listener 活着 + 清单形态 + 首分片不 401/403。
    /// 旧版 loopbackOK 与分片预检各拉一遍清单，播前连拉三次。
    static func validateLocal(_ playlist: URL) async -> Bool {
        func fetch(_ url: URL, range: Bool) async -> (Int, Data)? {
            var req = URLRequest(url: url)
            req.timeoutInterval = 6
            if range { req.setValue("bytes=0-1023", forHTTPHeaderField: "Range") }
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse else { return nil }
            return (http.statusCode, data)
        }
        guard let (status, data) = await fetch(playlist, range: false),
              status == 200,
              let text = String(data: data, encoding: .utf8),
              text.contains("#EXTM3U") else { return false }
        func firstURI(_ text: String) -> URL? {
            text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty && !$0.hasPrefix("#") }
                .flatMap { URL(string: $0) }
        }
        guard let first = firstURI(text) else { return true }
        if first.path.hasPrefix("/pl/") {
            guard let (_, sub) = await fetch(first, range: false),
                  let subText = String(data: sub, encoding: .utf8),
                  let seg = firstURI(subText) else { return true }
            let r = await fetch(seg, range: true)
            return r?.0 != 401 && r?.0 != 403
        }
        let r = await fetch(first, range: true)
        return r?.0 != 401 && r?.0 != 403
    }

    private func ensureStarted() async -> Bool {
        lock.lock()
        if listener != nil && port != 0 { lock.unlock(); return true }
        if let starting { lock.unlock(); return await starting.value }
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            return await self.start()
        }
        starting = task
        lock.unlock()
        let ok = await task.value
        lock.lock(); starting = nil; lock.unlock()
        return ok
    }

    private func start() async -> Bool {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        guard let l = try? NWListener(using: params) else { return false }
        l.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.lock.lock(); self?.listener = nil; self?.port = 0; self?.lock.unlock()
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global(qos: .userInitiated))
            self?.serve(conn, buffer: Data())
        }
        let ok: Bool = await withCheckedContinuation { cont in
            let once = AdSkipResumeOnce(cont)
            l.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(true)
                case .failed, .cancelled:
                    self.lock.lock(); self.listener = nil; self.port = 0; self.lock.unlock()
                    once.resume(false)
                default: break
                }
            }
            l.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { once.resume(false) }
        }
        guard ok, let p = l.port else { return false }
        lock.lock(); listener = l; port = p.rawValue; lock.unlock()
        return true
    }

    private func serve(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, _ in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            let text = String(data: buf, encoding: .utf8) ?? ""
            if !text.contains("\r\n\r\n") && !isComplete && buf.count < 65536 {
                self.serve(conn, buffer: buf); return
            }
            let firstLine = text.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"
            let range = text.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("range:") }
                .map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
            Task {
                let (status, type, body, extra) = await self.response(path: path, range: range)
                var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\n"
                head += "Content-Length: \(body.count)\r\nCache-Control: no-cache\r\n"
                head += "Accept-Ranges: bytes\r\nConnection: close\r\n"
                for (k, v) in extra { head += "\(k): \(v)\r\n" }
                head += "\r\n"
                var payload = Data(head.utf8); payload.append(body)
                // isComplete=true 做正常半关闭：数据送完才 EOF。
                // 原先 send 后立即 cancel，大分片会被 RST 截断，内核判流坏。
                conn.send(content: payload, isComplete: true,
                          completion: .contentProcessed { _ in conn.cancel() })
            }
        }
    }

    private func response(path: String, range: String?) async -> (String, String, Data, [String: String]) {
        let comps = URLComponents(string: "http://x" + path)
        let cleanPath = comps?.path ?? path
        let mode = comps?.queryItems?.first { $0.name == "mode" }?.value ?? "clean"
        let name = (cleanPath as NSString).lastPathComponent
        if cleanPath.hasPrefix("/pl/") {
            let id = name.replacingOccurrences(of: ".m3u8", with: "")
            lock.lock(); let target = targets[id]; lock.unlock()
            guard let target else {
                return ("502 Bad Gateway", "text/plain", Data(), [:])
            }
            let cacheKey = id + "|" + mode
            lock.lock()
            let cached = playlistCache[cacheKey]
            lock.unlock()
            if let cached, Date().timeIntervalSince(cached.0) < 45 {
                return ("200 OK", "application/vnd.apple.mpegurl", Data(cached.1.utf8), [:])
            }
            guard let text = await Self.fetchText(url: target.url, headers: target.headers),
                  text.contains("#EXTM3U") else {
                return ("502 Bad Gateway", "text/plain", Data(), [:])
            }
            let segRewrite: (URL) -> String = { [weak self] u in
                guard let self else { return u.absoluteString }
                // Cookie/Authorization 只发同域，异域 CDN 不带敏感头
                var segHeaders = target.headers
                if u.host != target.url.host {
                    segHeaders = segHeaders.filter {
                        !["cookie", "authorization"].contains($0.key.lowercased())
                    }
                }
                let sid = self.register(url: u, headers: segHeaders)
                let ext = u.pathExtension.isEmpty ? "ts" : u.pathExtension
                return "http://127.0.0.1:\(self.port)/seg/\(sid).\(ext)"
            }
            let plRewrite: (URL) -> String = { [weak self] u in
                guard let self else { return u.absoluteString }
                let sid = self.register(url: u, headers: target.headers)
                return "http://127.0.0.1:\(self.port)/pl/\(sid).m3u8?mode=\(mode)"
            }
            let out: String
            if text.contains("#EXT-X-STREAM-INF") {
                out = AdSkip.rewriteMaster(text, base: target.url,
                                           variantRewrite: plRewrite, mediaRewrite: plRewrite)
            } else if mode == "clean",
                      let cleaned = AdSkip.cleanMediaPlaylist(text, base: target.url, rewrite: segRewrite) {
                out = cleaned.text
            } else {
                out = AdSkip.rewriteMedia(text, base: target.url, rewrite: segRewrite)
            }
            lock.lock()
            if playlistCache.count > 64 { playlistCache.removeAll() }
            playlistCache[cacheKey] = (Date(), out)
            lock.unlock()
            return ("200 OK", "application/vnd.apple.mpegurl", Data(out.utf8), [:])
        }
        if cleanPath.hasPrefix("/seg/") {
            let segId = (name as NSString).deletingPathExtension
            lock.lock(); let target = targets[segId] ?? targets[name]; lock.unlock()
            guard let target else { return ("404 Not Found", "text/plain", Data(), [:]) }
            var req = URLRequest(url: target.url)
            req.timeoutInterval = 30
            for (k, v) in target.headers { req.setValue(v, forHTTPHeaderField: k) }
            if req.value(forHTTPHeaderField: "User-Agent") == nil {
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                             forHTTPHeaderField: "User-Agent")
            }
            if let range { req.setValue(range, forHTTPHeaderField: "Range") }
            // 流式限内存：分片整段入内存上限 64MB，超限断开回 502 不 OOM
            guard let (bytes, resp) = try? await Self.session.bytes(for: req),
                  let http = resp as? HTTPURLResponse else {
                return ("502 Bad Gateway", "text/plain", Data(), [:])
            }
            var data = Data()
            do {
                for try await byte in bytes {
                    data.append(byte)
                    if data.count > 64 * 1024 * 1024 {
                        return ("502 Bad Gateway", "text/plain", Data(), [:])
                    }
                }
            } catch {
                return ("502 Bad Gateway", "text/plain", Data(), [:])
            }
            var extra: [String: String] = [:]
            if let cr = http.value(forHTTPHeaderField: "Content-Range") {
                extra["Content-Range"] = cr
            }
            let type = http.value(forHTTPHeaderField: "Content-Type") ?? "video/mp2t"
            // 上游忽略 Range 回 200 全量时按请求区间切片回 206，
            // 否则 AVPlayer 拿全量对区间请求会直接判流坏
            if let range, http.statusCode == 200,
               let sliced = Self.slice(data, rangeHeader: range) {
                extra["Content-Range"] = "bytes \(sliced.1)-\(sliced.2)/\(data.count)"
                return ("206 Partial Content", type, sliced.0, extra)
            }
            return ("\(http.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))",
                    type, data, extra)
        }
        return ("404 Not Found", "text/plain", Data(), [:])
    }

    static func slice(_ data: Data, rangeHeader: String) -> (Data, Int, Int)? {
        // bytes=start-end / bytes=start- / bytes=-suffix
        let spec = rangeHeader.replacingOccurrences(of: "bytes=", with: "")
            .split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let total = data.count
        if parts[0].isEmpty, let suffix = Int(parts[1]), suffix > 0 {
            let start = max(0, total - suffix)
            return (data.subdata(in: start..<total), start, total - 1)
        }
        guard let start = Int(parts[0]), start >= 0, start < total else { return nil }
        let end = parts[1].isEmpty ? total - 1
            : min(Int(parts[1]) ?? total - 1, total - 1)
        guard end >= start else { return nil }
        return (data.subdata(in: start..<(end + 1)), start, end)
    }

    static func fetchText(url: URL, headers: [String: String]) async -> String? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if req.value(forHTTPHeaderField: "User-Agent") == nil {
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= 4 * 1024 * 1024 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

private final class AdSkipResumeOnce {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Bool, Never>?
    init(_ cont: CheckedContinuation<Bool, Never>) { self.cont = cont }
    func resume(_ v: Bool) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(returning: v)
    }
}
