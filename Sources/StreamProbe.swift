import SwiftUI
import Foundation
import Network
import UIKit
import CommonCrypto

// MARK: - 流形态预探（自动路由）
//
// 播放前先探 codec/封装。2026-12-19 用户真机：好多 Aether 能播的被自动跳到
// FS又播得很卡。口径收窄：auto 默认先 Aether，只有实锤 Aether 播不了的
// 才预探直达FS（拆流换 fMP4 喂系统硬解），不猜、不降画质：
//   - HEVC 装在 TS 里（看剧AI 海外4K 黑屏有声的实锤形态，HLS/裸 TS 同口径）
//   - HLS 分片伪装成图片等后缀但魔数是 FLV/MKV 等怪容器（按魔数不看后缀；
//     分片不是合法 HLS 段，Aether 的 HLS 解析救不了，维持直达）
//   - 分离音轨合流（宿主层强制FS，Aether/原生无 split 接口，不在本预探）
// FLV/AVI/WMV/MPEG-PS/裸 TS(H.264 等)/MKV 直链一律先 Aether（其 FFmpeg 拆流
// 本就认这些容器），看门狗失败再降 fsplayer（回退链已接线）。TS 内非 HEVC 的
// 非 H.264 codec（MPEG-2 等）同理先 Aether，不再凭 codec 直达。
// 探不到/超时/失败一律回规矩流原路，不因预探挡播放。

struct StreamProbeResult {
    var weirdStream = false
    var reason = ""
    var isHLS = false
    // HLS 已解析到的媒体清单（master 已选最高码率档），FS供字节直接用，免二次解析
    var mediaPlaylistURL: URL? = nil
    // master 独立音频 rendition 清单（EXT-X-MEDIA TYPE=AUDIO），FS双路供字节合流
    var audioPlaylistURL: URL? = nil
    // master RESOLUTION 探到的画面尺寸（自动旋转用；无 master/未声明为 nil）
    var videoSize: CGSize? = nil
    // 探不到/超时/取头失败：结论不可靠，不进缓存（下次进页重探，不钉死黑屏）
    var inconclusive = false
}

enum StreamProbe {
    private static var cache: [String: (Date, StreamProbeResult)] = [:]
    private static let cacheLock = NSLock()

    static func probe(url: URL, headers: [String: String], isLive: Bool) async -> StreamProbeResult {
        let headerSig = headers.keys.sorted().map { "\($0)=\(headers[$0] ?? "")" }.joined(separator: "&")
        let key = url.absoluteString + "|" + headerSig + "|" + (isLive ? "live" : "vod")
        cacheLock.lock()
        // 阳性缓存 10 分钟；阴性只缓存 60 秒节流（免每次进页重复探 8 秒，
        // 又不把瞬时失败的怪流长时间钉死在原内核）
        if let hit = cache[key],
           Date().timeIntervalSince(hit.0) < (hit.1.weirdStream ? 600 : 60) {
            cacheLock.unlock()
            return hit.1
        }
        cacheLock.unlock()
        // 总预算 8 秒封顶：超时放行原内核，不让预探挡播放。
        // 不用 withTaskGroup：它等全部子任务结束，取头 continuation 不响应取消，
        // 慢源会把「切自动」卡在探测页远超 8 秒。竞速先到先回，慢任务后台自生自灭。
        let result: StreamProbeResult = (try? await withCheckedThrowingContinuation { cont in
            let once = ResumeOnce<StreamProbeResult>(cont)
            Task { once.resume(returning: await probeUncached(url: url, headers: headers, isLive: isLive)) }
            Task {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                var r = StreamProbeResult(); r.inconclusive = true; once.resume(returning: r)
            }
        }) ?? StreamProbeResult()
        if !result.inconclusive {
            cacheLock.lock()
            if cache.count > 64 { cache.removeAll() }
            cache[key] = (Date(), result)
            cacheLock.unlock()
        }
        return result
    }

    private static func probeUncached(url: URL, headers: [String: String], isLive: Bool) async -> StreamProbeResult {
        var result = StreamProbeResult()
        let ext = url.pathExtension.lowercased()
        // DASH 不归FS（供字节层不解析 mpd），维持原内核
        if ext == "mpd" { return result }
        // 直链容器后缀明确是怪容器：仍取魔数核对，避免把改名 mp4 误路由
        let head = await fetchHead(url: url, headers: headers, limit: 65536)
        guard let head, !head.isEmpty else {
            // Range 取头失败（CDN 416/签名失效）但后缀是 m3u8：退回整清单文本探
            if ext == "m3u8" {
                result.isHLS = true
                return await probeHLS(url: url, headers: headers, firstText: nil)
            }
            result.inconclusive = true
            return result
        }
        if isPlaylist(head) || ext == "m3u8" {
            result.isHLS = true
            return await probeHLS(url: url, headers: headers, firstText: String(data: head, encoding: .utf8))
        }
        switch sniffContainer(head) {
        case .ts:
            // 只有 HEVC-in-TS 是实锤黑屏有声形态，直达FS；
            // 裸 TS 其余 codec（含 H.264/MPEG-2）先 Aether，失败看门狗降 fsplayer。
            if tsVideoCodec(head) == "hevc" {
                result.weirdStream = true; result.reason = "HEVC-in-TS"
            }
        case .flv, .mkv, .avi, .asf, .mpegPS, .mp4, .unknown:
            // FLV/AVI/WMV/MPEG-PS/MKV 直链先 Aether（FFmpeg 拆流认容器），
            // 不再预探直达FS；直播 FLV 同口径走原内核低延迟。
            break
        }
        return result
    }

    // MARK: HLS 预探

    private static func probeHLS(url: URL, headers: [String: String], firstText: String?) async -> StreamProbeResult {
        var result = StreamProbeResult()
        result.isHLS = true
        var playlistURL = url
        var text = firstText
        if text == nil || !(text?.contains("#EXTM3U") ?? false) {
            text = await fetchText(url: url, headers: headers)
        }
        guard let text, text.contains("#EXTM3U") else { result.inconclusive = true; return result }
        var codecs = ""
        if text.contains("#EXT-X-STREAM-INF") {
            // master：画质优先选最高码率档（与选档口径一致），记它的 CODECS
            let variants = parseMaster(text, base: url)
            guard let best = Self.pickVariant(variants) else { return result }
            codecs = best.codecs.lowercased()
            playlistURL = best.url
            result.audioPlaylistURL = parseAudioRendition(text, base: url, group: best.audioGroup)
            guard let media = await fetchText(url: playlistURL, headers: headers) else { result.inconclusive = true; return result }
            var probed = await probeMediaPlaylist(media, playlistURL: playlistURL, headers: headers, codecs: codecs)
            probed.audioPlaylistURL = result.audioPlaylistURL
            if best.width > 0, best.height > 0 {
                probed.videoSize = CGSize(width: best.width, height: best.height)
            }
            return probed
        }
        return await probeMediaPlaylist(text, playlistURL: playlistURL, headers: headers, codecs: codecs)
    }

    private static func probeMediaPlaylist(_ text: String, playlistURL: URL,
                                           headers: [String: String], codecs: String) async -> StreamProbeResult {
        var result = StreamProbeResult()
        result.isHLS = true
        result.mediaPlaylistURL = playlistURL
        let parsed = HLSPlaylist.parse(text, base: playlistURL)
        // BYTERANGE 分片供字节层不支持 Range 切片，不路由（整文件重复喂必坏）
        if parsed.hasByteRange { return result }
        // SAMPLE-AES/DRM 解不了，FS也救不了，维持原内核
        if let method = parsed.keyMethod, method != "NONE", method != "AES-128" {
            return result
        }
        // fMP4 HLS（EXT-X-MAP + ftyp 分片）是规矩流，HEVC 也能硬解，不路由
        let declaredHEVC = codecs.contains("hvc1") || codecs.contains("hev1") || codecs.contains("hevc")
        let sniffURL = parsed.mapURL ?? parsed.segments.first?.url
        guard let sniffURL, var head = await fetchHead(url: sniffURL, headers: headers, limit: 65536) else {
            // 分片探不到：无 EXT-X-MAP（非 fMP4）且 master 明声明 HEVC codec，
            // 分片只能是 TS 装 HEVC（黑屏有声实锤形态），凭声明直达FS；
            // 有 MAP 的 fMP4 HEVC 是规矩流，维持原路。探不到标 inconclusive 不缓存。
            if declaredHEVC && parsed.mapURL == nil {
                result.weirdStream = true; result.reason = "HEVC-in-TS（CODECS 声明）"
            } else {
                result.inconclusive = true
            }
            return result
        }
        // AES-128 加密分片：密文嗅探恒 unknown（看剧AI 海外线漏判嫌疑），
        // 取 key 解密头部再嗅探。CBC 解截断头须无填充、长度取 16 倍数。
        if parsed.mapURL == nil, let seg = parsed.segments.first,
           seg.keyMethod == "AES-128", let keyURI = seg.keyURI,
           let keyURL = URL(string: keyURI, relativeTo: playlistURL)?.absoluteURL,
           let key = await fetchData(url: keyURL, headers: headers), key.count == 16,
           let plain = aes128DecryptHead(head, key: key, ivHex: seg.keyIV, sequence: seg.sequence) {
            head = plain
        }
        switch sniffContainer(head) {
        case .ts:
            // 只有 HEVC-in-TS 直达（CODECS 声明或分片 PMT 实锤任一）；
            // TS 内其余 codec 先 Aether，失败看门狗降 fsplayer。
            if declaredHEVC || tsVideoCodec(head) == "hevc" {
                result.weirdStream = true; result.reason = "HEVC-in-TS"
            }
        case .flv, .mkv, .avi, .asf, .mpegPS:
            result.weirdStream = true; result.reason = "HLS 分片实为 \(sniffContainer(head).label) 容器"
        case .mp4:
            break
        case .unknown:
            // 嗅探不出容器但 master 明声明 HEVC 且无 MAP：TS 装 HEVC 嫌疑最大
            // （加密/伪装头），直达FS胜过 Aether 黑屏有声；无声明标不可靠重探。
            if declaredHEVC && parsed.mapURL == nil {
                result.weirdStream = true; result.reason = "HEVC-in-TS（CODECS 声明）"
            } else if parsed.mapURL == nil {
                result.inconclusive = true
            }
        }
        return result
    }

    // AES-128-CBC 解密截断头部（无填充）：供加密分片嗅探
    static func aes128DecryptHead(_ data: Data, key: Data, ivHex: String?, sequence: Int) -> Data? {
        var iv = Data(count: 16)
        if let ivHex {
            let hex = ivHex.hasPrefix("0x") || ivHex.hasPrefix("0X") ? String(ivHex.dropFirst(2)) : ivHex
            var bytes: [UInt8] = []
            var idx = hex.startIndex
            while idx < hex.endIndex {
                let next = hex.index(idx, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
                bytes.append(UInt8(hex[idx..<next], radix: 16) ?? 0)
                idx = next
            }
            if bytes.count == 16 { iv = Data(bytes) }
        } else {
            var seq = UInt64(sequence)
            for i in (0..<8).reversed() {
                iv[8 + i] = UInt8(seq & 0xFF)
                seq >>= 8
            }
        }
        let usable = data.count - data.count % 16
        guard usable >= 188 else { return nil }
        let input = Data(data.prefix(usable))
        var out = Data(count: usable + kCCBlockSizeAES128)
        var moved = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            input.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(0),
                                keyBuf.baseAddress, key.count,
                                ivBuf.baseAddress,
                                inBuf.baseAddress, input.count,
                                outBuf.baseAddress, outBuf.count, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess, moved > 0 else { return nil }
        out.count = moved
        return out
    }

    struct MasterVariant { var url: URL; var bandwidth: Int; var codecs: String; var width = 0; var height = 0; var audioGroup: String? = nil }
    static func parseMaster(_ text: String, base: URL) -> [MasterVariant] {
        var out: [MasterVariant] = []
        var pending: (Int, String, Int, Int, String?)? = nil
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                let attrs = parseAttrs(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                let res = (attrs["RESOLUTION"] ?? "").lowercased().split(separator: "x")
                pending = (Int(attrs["BANDWIDTH"] ?? "") ?? 0, attrs["CODECS"] ?? "",
                           res.count == 2 ? Int(res[0]) ?? 0 : 0,
                           res.count == 2 ? Int(res[1]) ?? 0 : 0,
                           attrs["AUDIO"])
            } else if !line.isEmpty, !line.hasPrefix("#"), let p = pending,
                      let u = URL(string: line, relativeTo: base)?.absoluteURL {
                out.append(MasterVariant(url: u, bandwidth: p.0, codecs: p.1, width: p.2, height: p.3, audioGroup: p.4))
                pending = nil
            }
        }
        return out
    }

    // 码率上限选档：settings.fsplayerMaxBitrate（Mbps，0=不限）；取不超上限最高档，全超取最低档
    static func pickVariant(_ variants: [MasterVariant]) -> MasterVariant? {
        guard !variants.isEmpty else { return nil }
        // codec 兼容优先：VP9/AV1/Opus FS白名单过不了，最高码率档是它们
        // 会整集失败；有兼容档先在兼容档里选
        func compatible(_ v: MasterVariant) -> Bool {
            let c = v.codecs.lowercased()
            if c.isEmpty { return true }
            return !c.contains("vp09") && !c.contains("vp9") && !c.contains("av01")
                && !c.contains("opus")
        }
        let pool = variants.filter(compatible)
        let candidates = pool.isEmpty ? variants : pool
        let capMbps = UserDefaults.standard.double(forKey: "settings.fsplayerMaxBitrate")
        guard capMbps > 0 else { return candidates.max(by: { $0.bandwidth < $1.bandwidth }) }
        let cap = Int(capMbps * 1_000_000)
        let under = candidates.filter { $0.bandwidth <= cap }
        return under.max(by: { $0.bandwidth < $1.bandwidth })
            ?? candidates.min(by: { $0.bandwidth < $1.bandwidth })
    }

    static func parseAudioRendition(_ text: String, base: URL, group: String? = nil) -> URL? {
        var fallback: URL?
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("#EXT-X-MEDIA:") else { continue }
            let attrs = parseAttrs(String(line.dropFirst("#EXT-X-MEDIA:".count)))
            guard attrs["TYPE"] == "AUDIO", let uri = attrs["URI"], !uri.isEmpty,
                  let url = URL(string: uri, relativeTo: base)?.absoluteURL else { continue }
            // 优先与选中 variant 的 AUDIO group 对应、且 DEFAULT=YES 的音轨
            if let group, attrs["GROUP-ID"] == group {
                if attrs["DEFAULT"] == "YES" { return url }
                if fallback == nil { fallback = url }
            } else if fallback == nil {
                fallback = url
            }
        }
        return fallback
    }

    static func parseAttrs(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        var key = ""
        var value = ""
        var inQuotes = false
        var readingKey = true
        func flush() {
            let k = key.trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { out[k] = value.trimmingCharacters(in: .whitespaces) }
            key = ""; value = ""; readingKey = true
        }
        for ch in s {
            if ch == "\"" { inQuotes.toggle(); continue }
            if ch == "," && !inQuotes { flush(); continue }
            if ch == "=" && readingKey { readingKey = false; continue }
            if readingKey { key.append(ch) } else { value.append(ch) }
        }
        flush()
        return out
    }

    // MARK: 魔数 / TS PMT

    enum Container {
        case ts, flv, mkv, avi, asf, mpegPS, mp4, unknown
        var label: String {
            switch self {
            case .ts: return "TS"
            case .flv: return "FLV"
            case .mkv: return "MKV"
            case .avi: return "AVI"
            case .asf: return "ASF"
            case .mpegPS: return "MPEG-PS"
            case .mp4: return "MP4"
            case .unknown: return "未知"
            }
        }
    }

    static func sniffContainer(_ d: Data) -> Container {
        let b = [UInt8](d.prefix(16))
        guard b.count >= 4 else { return .unknown }
        if b.count >= 12, b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 { return .mp4 } // ftyp
        if b[0] == 0x46, b[1] == 0x4C, b[2] == 0x56 { return .flv }                              // FLV
        if b[0] == 0x1A, b[1] == 0x45, b[2] == 0xDF, b[3] == 0xA3 { return .mkv }                  // EBML
        if b.count >= 12, b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x41, b[9] == 0x56, b[10] == 0x49 { return .avi }                              // RIFF....AVI
        if b.count >= 16, b[0] == 0x30, b[1] == 0x26, b[2] == 0xB2, b[3] == 0x75 { return .asf }   // ASF GUID
        if b[0] == 0x00, b[1] == 0x00, b[2] == 0x01, b[3] == 0xBA { return .mpegPS }              // pack header
        if isTS(d) { return .ts }
        return .unknown
    }

    static func isTS(_ d: Data) -> Bool {
        // 同步字节 0x47 每 188 字节重复；容忍前面少量伪装头时不认（防误判图片）
        guard d.count >= 189, d[d.startIndex] == 0x47 else { return false }
        let second = d.index(d.startIndex, offsetBy: 188)
        return d[second] == 0x47
    }

    // 解析 PAT→PMT 拿视频 stream_type：0x24=HEVC 0x1B=H.264 0x02=MPEG-2 0x10=MPEG-4 0x42=AVS
    static func tsVideoCodec(_ d: Data) -> String? {
        let bytes = [UInt8](d)
        var pmtPID: Int? = nil
        var i = 0
        while i + 188 <= bytes.count {
            defer { i += 188 }
            guard bytes[i] == 0x47 else { continue }
            let pusi = bytes[i + 1] & 0x40 != 0
            let pid = (Int(bytes[i + 1] & 0x1F) << 8) | Int(bytes[i + 2])
            let adaptation = (bytes[i + 3] >> 4) & 0x3
            var off = i + 4
            if adaptation == 2 || adaptation == 3 {
                off += 1 + Int(bytes[off])
            }
            guard off < i + 188, pusi else { continue }
            off += 1 + Int(bytes[off]) // pointer_field
            guard off + 3 <= i + 188 else { continue }
            let tableID = bytes[off]
            let sectionLen = (Int(bytes[off + 1] & 0x0F) << 8) | Int(bytes[off + 2])
            let sectionEnd = min(off + 3 + sectionLen, i + 188)
            if pid == 0, tableID == 0x00 {
                // PAT：节目表每项 4 字节，program_number!=0 的是 PMT PID
                var p = off + 8
                while p + 4 <= sectionEnd - 4 {
                    let program = (Int(bytes[p]) << 8) | Int(bytes[p + 1])
                    let ppid = (Int(bytes[p + 2] & 0x1F) << 8) | Int(bytes[p + 3])
                    if program != 0 { pmtPID = ppid }
                    p += 4
                }
            } else if let pmt = pmtPID, pid == pmt, tableID == 0x02 {
                guard off + 12 <= sectionEnd else { continue }
                let programInfoLen = (Int(bytes[off + 10] & 0x0F) << 8) | Int(bytes[off + 11])
                var p = off + 12 + programInfoLen
                while p + 5 <= sectionEnd - 4 {
                    let streamType = bytes[p]
                    let esInfoLen = (Int(bytes[p + 3] & 0x0F) << 8) | Int(bytes[p + 4])
                    switch streamType {
                    case 0x24, 0x27: return "hevc"
                    case 0x06:
                        // 私有流带 registration descriptor（tag 0x05）声明 HEVC/HVC1
                        var q = p + 5
                        let descEnd = min(p + 5 + esInfoLen, sectionEnd - 4)
                        while q + 2 <= descEnd {
                            let tag = bytes[q]; let dlen = Int(bytes[q + 1])
                            if tag == 0x05, q + 2 + min(dlen, 4) <= descEnd {
                                let reg = String(bytes: bytes[(q + 2)..<(q + 2 + min(dlen, 4))], encoding: .ascii) ?? ""
                                if reg == "HEVC" || reg == "HVC1" { return "hevc" }
                            }
                            q += 2 + dlen
                        }
                    case 0x1B: return "h264"
                    case 0x02, 0x01: return "mpeg2"
                    case 0x10: return "mpeg4"
                    case 0x42: return "avs"
                    case 0xD1: return "avs2"
                    default: break
                    }
                    p += 5 + esInfoLen
                }
                return nil
            }
        }
        return nil
    }

    static func isPlaylist(_ d: Data) -> Bool {
        guard let s = String(data: d.prefix(64), encoding: .utf8) else { return false }
        return s.contains("#EXTM3U")
    }

    // MARK: 网络（带头、限量、短超时）

    static func makeRequest(url: URL, headers: [String: String], range: String? = nil) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: 10)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if req.value(forHTTPHeaderField: "User-Agent") == nil {
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        }
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        return req
    }

    static func fetchHead(url: URL, headers: [String: String], limit: Int) async -> Data? {
        let req = makeRequest(url: url, headers: headers, range: "bytes=0-\(limit - 1)")
        if let data = await HeadFetcher.fetch(request: req, limit: limit) { return data }
        // 部分 CDN 拒 Range（403/416）：无 Range 重试，HeadFetcher 够 limit 即取消
        return await HeadFetcher.fetch(request: makeRequest(url: url, headers: headers), limit: limit)
    }

    static func fetchText(url: URL, headers: [String: String]) async -> String? {
        guard let data = await fetchHead(url: url, headers: headers, limit: 1_048_576) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func fetchData(url: URL, headers: [String: String]) async -> Data? {
        let req = makeRequest(url: url, headers: headers)
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 { return nil }
        return data
    }

    // seek 门控预探（片A P0）：Range bytes=0-0 实测，206 且 Content-Range 总长可解析
    // 才算可 seek。200（忽略 Range）/总长 * /探不到一律顺序模式，不注册 seek 回调——
    // 注册了 FFmpeg 就跳尾部索引，跳不动 open_input 直接失败。Accept-Ranges 头不算数。
    struct RangeGate { var seekable = false; var totalLength: Int64 = -1 }
    static func probeRangeGate(url: URL, headers: [String: String]) async -> RangeGate {
        var req = makeRequest(url: url, headers: headers, range: "bytes=0-0")
        req.timeoutInterval = 6
        return await RangeGateFetcher.fetch(request: req)
    }
    // 门控判定纯函数（小样本可验）：206 + Content-Range "bytes 0-0/<total>" total>0
    static func rangeGate(status: Int, contentRange: String?) -> RangeGate {
        guard status == 206, let cr = contentRange,
              let totalPart = cr.split(separator: "/").last,
              let total = Int64(totalPart.trimmingCharacters(in: .whitespaces)),
              total > 0 else { return RangeGate() }
        return RangeGate(seekable: true, totalLength: total)
    }
}

// Range 门控预探：只看响应头即取消，服务器忽略 Range 回 200 也不整文件下载
private final class RangeGateFetcher: NSObject, URLSessionDataDelegate {
    private var cont: CheckedContinuation<StreamProbe.RangeGate, Never>?
    private var session: URLSession?
    private let lock = NSLock()
    static func fetch(request: URLRequest) async -> StreamProbe.RangeGate {
        let fetcher = RangeGateFetcher()
        return await withCheckedContinuation { cont in
            fetcher.cont = cont
            let session = URLSession(configuration: .ephemeral, delegate: fetcher, delegateQueue: nil)
            fetcher.session = session
            session.dataTask(with: request).resume()
            DispatchQueue.global().asyncAfter(deadline: .now() + 7) {
                fetcher.finish(StreamProbe.RangeGate())
            }
        }
    }
    private func finish(_ gate: StreamProbe.RangeGate) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        session?.invalidateAndCancel(); session = nil
        c?.resume(returning: gate)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.cancel)
        if let http = response as? HTTPURLResponse {
            finish(StreamProbe.rangeGate(status: http.statusCode,
                                         contentRange: http.value(forHTTPHeaderField: "Content-Range")))
        } else {
            finish(StreamProbe.RangeGate())
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(StreamProbe.RangeGate())
    }
}

// 分片限量下载：Content-Length 或实收字节超 cap 立即取消报 oversize，
// 调用方改串行直取；HTTP>=400/网络错报 failed 走重试。
private final class SegmentFetcher: NSObject, URLSessionDataDelegate {
    enum Result { case ok(Data), oversize, failed }
    private var data = Data()
    private let cap: Int
    private var cont: CheckedContinuation<Result, Never>?
    private var session: URLSession?
    private let lock = NSLock()
    private init(cap: Int) { self.cap = cap }
    static func fetch(url: URL, headers: [String: String], cap: Int) async -> Result {
        let fetcher = SegmentFetcher(cap: cap)
        return await withCheckedContinuation { cont in
            fetcher.cont = cont
            let session = URLSession(configuration: .ephemeral, delegate: fetcher, delegateQueue: nil)
            fetcher.session = session
            var req = StreamProbe.makeRequest(url: url, headers: headers)
            req.timeoutInterval = 30
            session.dataTask(with: req).resume()
        }
    }
    private func finish(_ result: Result) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        session?.invalidateAndCancel(); session = nil
        c?.resume(returning: result)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            completionHandler(.cancel); finish(.failed); return
        }
        if response.expectedContentLength > Int64(cap) {
            completionHandler(.cancel); finish(.oversize); return
        }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock(); data.append(chunk); let over = data.count > cap; lock.unlock()
        if over { dataTask.cancel(); finish(.oversize) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let result = data; lock.unlock()
        if error != nil || result.isEmpty { finish(.failed) } else { finish(.ok(result)) }
    }
}

// 限量取头：delegate 分块收，够 limit 立即取消（服务器忽略 Range 也不整文件下载）
private final class HeadFetcher: NSObject, URLSessionDataDelegate {
    private var data = Data()
    private let limit: Int
    private var cont: CheckedContinuation<Data?, Never>?
    private var session: URLSession?
    private let lock = NSLock()

    private init(limit: Int) { self.limit = limit }

    static func fetch(request: URLRequest, limit: Int) async -> Data? {
        let fetcher = HeadFetcher(limit: limit)
        return await withCheckedContinuation { cont in
            fetcher.cont = cont
            let session = URLSession(configuration: .ephemeral, delegate: fetcher, delegateQueue: nil)
            fetcher.session = session
            session.dataTask(with: request).resume()
            DispatchQueue.global().asyncAfter(deadline: .now() + 12) {
                fetcher.finish()
            }
        }
    }

    private func finish() {
        lock.lock()
        let c = cont
        cont = nil
        let result = data.isEmpty ? nil : Data(data.prefix(limit))
        lock.unlock()
        session?.invalidateAndCancel()
        session = nil
        c?.resume(returning: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            completionHandler(.cancel)
            finish()
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        data.append(chunk)
        let enough = data.count >= limit
        lock.unlock()
        if enough { finish() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish()
    }
}

// MARK: - HLS 清单解析（预探与供字节共用）

struct HLSPlaylist {
    struct Segment {
        var url: URL; var duration: Double; var sequence: Int
        var keyMethod: String? = nil; var keyURI: String? = nil; var keyIV: String? = nil
        var mapURL: URL? = nil
        var discontinuity = false
    }
    var segments: [Segment] = []
    var mapURL: URL? = nil
    var keyMethod: String? = nil
    var keyURI: String? = nil
    var keyIV: String? = nil
    var mediaSequence = 0
    var hasByteRange = false
    var isEndList = false
    var isEvent = false
    var targetDuration = 6.0

    static func parse(_ text: String, base: URL) -> HLSPlaylist {
        var pl = HLSPlaylist()
        var pendingDuration = 0.0
        var sequence: Int? = nil
        var curKeyMethod: String? = nil
        var curKeyURI: String? = nil
        var curKeyIV: String? = nil
        var curMapURL: URL? = nil
        var pendingDiscontinuity = false
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                pl.mediaSequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
                sequence = pl.mediaSequence
            } else if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                pl.targetDuration = Double(line.dropFirst("#EXT-X-TARGETDURATION:".count)) ?? 6
            } else if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") {
                pl.isEvent = line.uppercased().contains("EVENT")
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = StreamProbe.parseAttrs(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let uri = attrs["URI"] {
                    pl.mapURL = URL(string: uri, relativeTo: base)?.absoluteURL
                    curMapURL = pl.mapURL
                }
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = StreamProbe.parseAttrs(String(line.dropFirst("#EXT-X-KEY:".count)))
                pl.keyMethod = attrs["METHOD"]
                pl.keyURI = attrs["URI"]
                pl.keyIV = attrs["IV"]
                curKeyMethod = attrs["METHOD"]; curKeyURI = attrs["URI"]; curKeyIV = attrs["IV"]
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                pl.hasByteRange = true
            } else if line.hasPrefix("#EXT-X-DISCONTINUITY") {
                pendingDiscontinuity = true
            } else if line.hasPrefix("#EXTINF:") {
                let rest = line.dropFirst("#EXTINF:".count)
                pendingDuration = Double(rest.split(separator: ",").first ?? "") ?? 0
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                pl.isEndList = true
            } else if !line.isEmpty, !line.hasPrefix("#") {
                if let u = URL(string: line, relativeTo: base)?.absoluteURL {
                    let seq = sequence ?? pl.mediaSequence + pl.segments.count
                    pl.segments.append(Segment(url: u, duration: pendingDuration, sequence: seq,
                                               keyMethod: curKeyMethod, keyURI: curKeyURI, keyIV: curKeyIV,
                                               mapURL: curMapURL,
                                               discontinuity: pendingDiscontinuity))
                    pendingDiscontinuity = false
                    sequence = seq + 1
                }
                pendingDuration = 0
            }
        }
        return pl
    }
}


private final class ResumeOnce<T> {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Error>?
    init(_ cont: CheckedContinuation<T, Error>) { self.cont = cont }
    @discardableResult
    func resume(returning value: T) -> Bool {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(returning: value)
        return c != nil
    }
    @discardableResult
    func resume(throwing error: Error) -> Bool {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(throwing: error)
        return c != nil
    }
}
