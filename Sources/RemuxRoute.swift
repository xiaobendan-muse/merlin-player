import SwiftUI
import Foundation
import Network
import UIKit
import CommonCrypto
import RemuxKit

// MARK: - 流形态预探（自动路由）
//
// 播放前先探 codec/封装。2026-12-19 用户真机：好多 Aether 能播的被自动跳到
// 重封装又播得很卡。口径收窄：auto 默认先 Aether，只有实锤 Aether 播不了的
// 才预探直达重封装（拆流换 fMP4 喂系统硬解），不猜、不降画质：
//   - HEVC 装在 TS 里（看剧AI 海外4K 黑屏有声的实锤形态，HLS/裸 TS 同口径）
//   - HLS 分片伪装成图片等后缀但魔数是 FLV/MKV 等怪容器（按魔数不看后缀；
//     分片不是合法 HLS 段，Aether 的 HLS 解析救不了，维持直达）
//   - 分离音轨合流（宿主层强制重封装，Aether/原生无 split 接口，不在本预探）
// FLV/AVI/WMV/MPEG-PS/裸 TS(H.264 等)/MKV 直链一律先 Aether（其 FFmpeg 拆流
// 本就认这些容器），看门狗失败再降 remux（回退链已接线）。TS 内非 HEVC 的
// 非 H.264 codec（MPEG-2 等）同理先 Aether，不再凭 codec 直达。
// 探不到/超时/失败一律回规矩流原路，不因预探挡播放。

struct StreamProbeResult {
    var useRemux = false
    var reason = ""
    var isHLS = false
    // HLS 已解析到的媒体清单（master 已选最高码率档），重封装供字节直接用，免二次解析
    var mediaPlaylistURL: URL? = nil
    // master 独立音频 rendition 清单（EXT-X-MEDIA TYPE=AUDIO），重封装双路供字节合流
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
           Date().timeIntervalSince(hit.0) < (hit.1.useRemux ? 600 : 60) {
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
        // DASH 不归重封装（供字节层不解析 mpd），维持原内核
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
            // 只有 HEVC-in-TS 是实锤黑屏有声形态，直达重封装；
            // 裸 TS 其余 codec（含 H.264/MPEG-2）先 Aether，失败看门狗降 remux。
            if tsVideoCodec(head) == "hevc" {
                result.useRemux = true; result.reason = "HEVC-in-TS"
            }
        case .flv, .mkv, .avi, .asf, .mpegPS, .mp4, .unknown:
            // FLV/AVI/WMV/MPEG-PS/MKV 直链先 Aether（FFmpeg 拆流认容器），
            // 不再预探直达重封装；直播 FLV 同口径走原内核低延迟。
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
        // SAMPLE-AES/DRM 解不了，重封装也救不了，维持原内核
        if let method = parsed.keyMethod, method != "NONE", method != "AES-128" {
            return result
        }
        // fMP4 HLS（EXT-X-MAP + ftyp 分片）是规矩流，HEVC 也能硬解，不路由
        let declaredHEVC = codecs.contains("hvc1") || codecs.contains("hev1") || codecs.contains("hevc")
        let sniffURL = parsed.mapURL ?? parsed.segments.first?.url
        guard let sniffURL, var head = await fetchHead(url: sniffURL, headers: headers, limit: 65536) else {
            // 分片探不到：无 EXT-X-MAP（非 fMP4）且 master 明声明 HEVC codec，
            // 分片只能是 TS 装 HEVC（黑屏有声实锤形态），凭声明直达重封装；
            // 有 MAP 的 fMP4 HEVC 是规矩流，维持原路。探不到标 inconclusive 不缓存。
            if declaredHEVC && parsed.mapURL == nil {
                result.useRemux = true; result.reason = "HEVC-in-TS（CODECS 声明）"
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
            // TS 内其余 codec 先 Aether，失败看门狗降 remux。
            if declaredHEVC || tsVideoCodec(head) == "hevc" {
                result.useRemux = true; result.reason = "HEVC-in-TS"
            }
        case .flv, .mkv, .avi, .asf, .mpegPS:
            result.useRemux = true; result.reason = "HLS 分片实为 \(sniffContainer(head).label) 容器"
        case .mp4:
            break
        case .unknown:
            // 嗅探不出容器但 master 明声明 HEVC 且无 MAP：TS 装 HEVC 嫌疑最大
            // （加密/伪装头），直达重封装胜过 Aether 黑屏有声；无声明标不可靠重探。
            if declaredHEVC && parsed.mapURL == nil {
                result.useRemux = true; result.reason = "HEVC-in-TS（CODECS 声明）"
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

    // 码率上限选档：settings.remuxMaxBitrate（Mbps，0=不限）；取不超上限最高档，全超取最低档
    static func pickVariant(_ variants: [MasterVariant]) -> MasterVariant? {
        guard !variants.isEmpty else { return nil }
        // codec 兼容优先：VP9/AV1/Opus 重封装白名单过不了，最高码率档是它们
        // 会整集失败；有兼容档先在兼容档里选
        func compatible(_ v: MasterVariant) -> Bool {
            let c = v.codecs.lowercased()
            if c.isEmpty { return true }
            return !c.contains("vp09") && !c.contains("vp9") && !c.contains("av01")
                && !c.contains("opus")
        }
        let pool = variants.filter(compatible)
        let candidates = pool.isEmpty ? variants : pool
        let capMbps = UserDefaults.standard.double(forKey: "settings.remuxMaxBitrate")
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

// MARK: - 供字节层（Swift 拉流，C 桥阻塞读）
//
// read_fn 契约：分片等待 ≤500ms 并查取消标志（头文件约定）。
// 供字节侧带背压：缓冲超上限暂停下载，不整集囤内存。

final class RemuxByteSource {
    private let cond = NSCondition()
    private var queue: [UInt8] = []
    private var head = 0
    private var eof = false
    private var ended = false   // feeder 已收尾；缓冲内回跳不清此标志防 read 挂死
    private var failed = false
    private(set) var cancelled = false
    // 直链（Emby/猫源文件）可 seek：MKV 的 cues、MP4 的 moov 常在文件尾，
    // avformat_open_input/find_stream_info 必须跳过去读索引。旧版 seek 恒回 -1
    // 却注册了 seek 回调，FFmpeg 以为可 seek、跳索引被拒 -> open_input 失败
    // （rc=-22 EINVAL 一类）。现直链走 HTTP Range 真 seek；HLS 不注册 seek
    // 回调走顺序模式，demuxer 不会去跳 SeekHead。
    // 显式 seek 门控标志：仅 Range 预探 206+总长可用才置 true 并注册 seek 回调，
    // 其余（HLS/200 忽略 Range/总长未知）顺序模式不注册（片A P0）
    var rangeSeekEnabled = false
    // 供字节 HTTP 诊断：源站 401/403/404 时读回调只能回错误码（rc=-1 一类），
    // 状态不带出来真机截图定位不了（Emby 双内核播不了实锤缺口）
    private var httpStatus = 0
    private var feederError = ""
    private var bytesServed: Int64 = 0
    var gateDiag = ""
    func noteHTTPStatus(_ code: Int) { cond.lock(); httpStatus = code; cond.unlock() }
    func noteFeederError(_ msg: String) { cond.lock(); if feederError.isEmpty { feederError = msg }; cond.unlock() }
    var lastHTTPStatus: Int { cond.lock(); defer { cond.unlock() }; return httpStatus }
    var totalServed: Int64 { cond.lock(); defer { cond.unlock() }; return bytesServed }
    var httpDiag: String { diagnostic }
    // open 失败诊断：阶段由 C 侧 err 带，源站状态/已供字节/门控/供字节错误在这里拼，
    // 真机截图一图定位（rc=-1 EPERM 旧文案什么都看不出）
    var diagnostic: String {
        cond.lock(); defer { cond.unlock() }
        var parts: [String] = []
        if httpStatus > 0 { parts.append("源站 HTTP \(httpStatus)") }
        parts.append("已供 \(bytesServed) 字节")
        if !gateDiag.isEmpty { parts.append(gateDiag) }
        if !feederError.isEmpty { parts.append(feederError) }
        if cancelled { parts.append("已取消") }
        return "（" + parts.joined(separator: "，") + "）"
    }
    // 供字节队列硬上限（分离音视频各一份）：append 阻塞背压，不无限囤内存（片A P0）
    static let maxBufferedBytes = 48 * 1024 * 1024
    private var queueStart: Int64 = 0   // queue[0] 的绝对文件偏移
    private var generation = 0          // seek 重启下载的代次，旧代字节丢弃
    private var totalLength: Int64 = -1

    var bufferedBytes: Int {
        cond.lock(); defer { cond.unlock() }
        return queue.count - head
    }
    var isCancelled: Bool {
        cond.lock(); defer { cond.unlock() }
        return cancelled
    }
    var currentGeneration: Int {
        cond.lock(); defer { cond.unlock() }
        return generation
    }
    // 当前代次下载应从哪个绝对偏移起（seek 后 feeder 重启 Range 用）
    var restartOffset: Int64 {
        cond.lock(); defer { cond.unlock() }
        return queueStart
    }

    func append(_ data: Data) { append(data, generation: nil) }
    func append(_ data: Data, generation gen: Int?) {
        // 有界队列：缓冲达上限时阻塞供字节侧（delegate/feeder 线程），read 消费后
        // broadcast 唤醒；取消/seek 代次变化立即放弃。分片入队防单个大分片冲破上限。
        var offset = 0
        while offset < data.count {
            cond.lock()
            while !cancelled && (gen == nil || gen == generation)
                    && queue.count - head >= Self.maxBufferedBytes {
                _ = cond.wait(until: Date().addingTimeInterval(0.5))
            }
            if cancelled || (gen != nil && gen != generation) {
                cond.unlock()
                return
            }
            let room = Self.maxBufferedBytes - (queue.count - head)
            let n = min(room, data.count - offset, 1_048_576)
            queue.append(contentsOf: data.dropFirst(offset).prefix(n))
            cond.broadcast()
            cond.unlock()
            offset += n
        }
    }
    func setTotalLength(_ n: Int64) {
        guard n > 0 else { return }
        cond.lock(); totalLength = n; cond.unlock()
    }
    func finish(failed: Bool = false) { finish(failed: failed, generation: nil) }
    func finish(failed: Bool = false, generation gen: Int?) {
        cond.lock()
        if gen == nil || gen == generation {
            eof = true
            ended = true
            self.failed = failed
            cond.broadcast()
        }
        cond.unlock()
    }
    // C seek_fn 入口：whence 0/1/2=SET/CUR/END，0x10000=AVSEEK_SIZE。
    // 成功回新位置；不支持回 -78（ENOSYS），不许回 -1 冒充（FFmpeg 读成 EPERM）。
    func seek(offset: Int64, whence: Int32) -> Int64 {
        cond.lock(); defer { cond.unlock() }
        if cancelled { return -78 }
        if whence == 0x10000 { return totalLength > 0 ? totalLength : -78 }
        let position = queueStart + Int64(head)
        let target: Int64
        switch whence {
        case 0: target = offset
        case 1: target = position + offset
        case 2:
            guard totalLength > 0 else { return -78 }
            target = totalLength + offset
        default: return -78
        }
        guard target >= 0 else { return -22 }
        if totalLength > 0 && target > totalLength { return -22 }
        let bufferedEnd = queueStart + Int64(queue.count)
        if target >= queueStart && target <= bufferedEnd {
            head = Int(target - queueStart)
            if target < bufferedEnd { eof = false; failed = false }
            cond.broadcast()
            return target
        }
        guard rangeSeekEnabled else { return -78 }
        // 跳出缓冲：清队列、代次+1，feeder 见代次变化取消旧下载、
        // 以 Range: bytes=target- 重启；read 在新字节到前阻塞等待
        queue.removeAll(keepingCapacity: true)
        head = 0
        queueStart = target
        eof = false
        ended = false
        failed = false
        generation += 1
        cond.broadcast()
        return target
    }
    func cancel() {
        cond.lock()
        cancelled = true
        cond.broadcast()
        cond.unlock()
    }
    // 供字节侧背压等待：缓冲降到上限以下或取消才继续下载
    func waitForDrain(limit: Int) async {
        while bufferedBytes > limit && !isCancelled {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }
    // C read_fn 入口：返回字节数，0=EOF，负=AVERROR 规范码。
    // 旧版取消/供字节失败回 -1，FFmpeg 读成 AVERROR(EPERM)，
    // 真机只看到 open_input rc=-1（Operation not permitted），根因全被盖住。
    // 取消=AVERROR_EXIT(-1414092869)，供字节失败=AVERROR(EIO)=-5。
    func read(into buf: UnsafeMutablePointer<UInt8>, size: Int32) -> Int32 {
        cond.lock()
        while queue.count - head == 0 && !eof && !ended && !cancelled {
            _ = cond.wait(until: Date().addingTimeInterval(0.5))
        }
        if cancelled { cond.unlock(); return -1414092869 }
        let available = queue.count - head
        if available == 0 {
            let wasFailed = failed
            cond.unlock()
            return wasFailed ? -5 : 0
        }
        let n = min(available, Int(size))
        queue.withUnsafeBufferPointer { src in
            buf.update(from: src.baseAddress!.advanced(by: head), count: n)
        }
        head += n
        bytesServed += Int64(n)
        // 压实阈值 8MB：旧版 1MB 触发 removeFirst，队列 48MB 时每读 1MB
        // memmove 约 47MB，泵包线程大半耗在搬字节。8MB 触发摊销降到约 5 倍。
        if head >= 8_388_608 {
            queue.removeFirst(head)
            queueStart += Int64(head)
            head = 0
        }
        cond.broadcast()   // 唤醒达上限阻塞中的 append（背压）
        cond.unlock()
        return Int32(n)
    }
}

private func remuxReadFn(_ opaque: UnsafeMutableRawPointer?,
                         _ buf: UnsafeMutablePointer<UInt8>?,
                         _ size: Int32) -> Int32 {
    guard let opaque, let buf else { return -22 } // AVERROR(EINVAL)，不回 -1 冒充 EPERM
    let source = Unmanaged<RemuxByteSource>.fromOpaque(opaque).takeUnretainedValue()
    return source.read(into: buf, size: size)
}
private func remuxSeekFn(_ opaque: UnsafeMutableRawPointer?,
                         _ offset: Int64, _ whence: Int32) -> Int64 {
    guard let opaque else { return -78 }
    let source = Unmanaged<RemuxByteSource>.fromOpaque(opaque).takeUnretainedValue()
    return source.seek(offset: offset, whence: whence)
}
private func remuxWriteFn(_ opaque: UnsafeMutableRawPointer?,
                          _ buf: UnsafePointer<UInt8>?,
                          _ size: Int32, _ isInit: Int32) {
    guard let opaque, let buf, size > 0 else { return }
    let session = Unmanaged<RemuxSession>.fromOpaque(opaque).takeUnretainedValue()
    session.ingest(Data(bytes: buf, count: Int(size)), isInit: isInit != 0)
}

// HLS / 直链供字节任务
enum RemuxFeeder {
    static func feed(source: RemuxByteSource, url: URL, headers: [String: String],
                     probe: StreamProbeResult) async {
        if probe.isHLS {
            await feedHLS(source: source, playlistURL: probe.mediaPlaylistURL ?? url, headers: headers)
        } else {
            await feedDirect(source: source, url: url, headers: headers)
        }
    }

    private static func feedDirect(source: RemuxByteSource, url: URL, headers: [String: String]) async {
        // seek 重启循环：demuxer 跳出缓冲时 source 代次+1 并记 restartOffset，
        // 旧下载被 DirectStreamer 察觉代次变化后取消，这里以 Range 续拉
        var offset: Int64 = 0
        while !source.isCancelled {
            let gen = source.currentGeneration
            let req = StreamProbe.makeRequest(url: url, headers: headers,
                                              range: offset > 0 ? "bytes=\(offset)-" : nil)
            var ok = await DirectStreamer.stream(request: req, source: source,
                                                 generation: gen, startOffset: offset)
            // 零字节网络失败（非 HTTP 错误码）重试一次：Emby 会话/连接瞬断不该整集死，
            // HTTP>=400 是确定性拒绝不重试。重试前 read 仍阻塞等，不回错误码。
            if !ok && source.currentGeneration == gen && !source.isCancelled
                && source.totalServed == 0 && source.lastHTTPStatus < 400 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                ok = await DirectStreamer.stream(request: req, source: source,
                                                 generation: gen, startOffset: offset)
            }
            if source.currentGeneration != gen {
                offset = source.restartOffset
                continue
            }
            source.finish(failed: !ok, generation: gen)
            return
        }
    }

    private static func feedHLS(source: RemuxByteSource, playlistURL: URL, headers: [String: String]) async {
        var sentSequences = Set<Int>()
        var minSequence: Int? = nil
        var sentMapURL: URL? = nil
        var keyCache: [String: Data] = [:]
        var firstLoad = true
        while !source.isCancelled {
            guard let text = await StreamProbe.fetchText(url: playlistURL, headers: headers) else {
                source.finish(failed: true); return
            }
            // 供字节途中清单变 master（重定向档位）：解析最高档再拉
            if text.contains("#EXT-X-STREAM-INF") {
                let variants = StreamProbe.parseMaster(text, base: playlistURL)
                if let best = StreamProbe.pickVariant(variants) {
                    await feedHLS(source: source, playlistURL: best.url, headers: headers)
                    return
                }
                source.finish(failed: true); return
            }
            let pl = HLSPlaylist.parse(text, base: playlistURL)
            if pl.hasByteRange { source.finish(failed: true); return }
            if let method = pl.keyMethod, method != "NONE", method != "AES-128" {
                source.finish(failed: true); return
            }
            var segments = pl.segments
            if firstLoad && !pl.isEndList && !pl.isEvent && segments.count > 3 {
                // 直播从近直播边缘起；记下限防旧片下一轮补发到新片后倒序
                segments = Array(segments.suffix(3))
                minSequence = segments.first?.sequence
            }
            firstLoad = false
            if let floor = minSequence {
                segments = segments.filter { $0.sequence >= floor }
            }
            // 并行预下载窗口（预缓冲改造）：旧版逐片串行 fetch，RTT 全串行，
            // 产出追不上播放贴边缘卡。现最多 4 路并发下载、严格按序 append
            // 供字节（demuxer 顺序不变）；解密仍在按序消费侧做（keyCache 单线程）。
            // 内存有界：窗口 4 片 + 字节队列 48MB 硬上限；队列超 24MB 不再
            // 新开下载（已在飞的最多 3 片额外持有），append 背压兜底。
            let pendingSegs = segments.filter { !sentSequences.contains($0.sequence) }
            var nextLaunch = 0
            var nextAppend = 0
            var inFlight: [Int: Task<Data?, Never>] = [:]
            while nextAppend < pendingSegs.count {
                if source.isCancelled {
                    inFlight.values.forEach { $0.cancel() }
                    return
                }
                while inFlight.count < 4 && nextLaunch < pendingSegs.count
                        && (inFlight.isEmpty || source.bufferedBytes < 25_165_824) {
                    let seg = pendingSegs[nextLaunch]
                    let idx = nextLaunch
                    inFlight[idx] = Task { await fetchWithRetry(url: seg.url, headers: headers) }
                    nextLaunch += 1
                }
                guard let task = inFlight[nextAppend] else {
                    // 队列满且最早片未开下：等消费降下来再开，不空转
                    await source.waitForDrain(limit: 16_777_216)
                    continue
                }
                let seg = pendingSegs[nextAppend]
                guard var data = await task.value else {
                    inFlight.values.forEach { $0.cancel() }
                    source.finish(failed: true); return
                }
                inFlight[nextAppend] = nil
                nextAppend += 1
                // MAP 变更（中途换 init）：新 map 先喂再喂分片，旧版只喂首个
                if let mapURL = seg.mapURL, mapURL != sentMapURL {
                    guard let mapData = await fetchWithRetry(url: mapURL, headers: headers) else {
                        inFlight.values.forEach { $0.cancel() }
                        source.finish(failed: true); return
                    }
                    source.append(mapData)
                    sentMapURL = mapURL
                }
                if seg.keyMethod == "AES-128", let keyURI = seg.keyURI,
                   let keyURL = URL(string: keyURI, relativeTo: playlistURL)?.absoluteURL {
                    var key = keyCache[keyURI]
                    if key == nil {
                        key = await StreamProbe.fetchData(url: keyURL, headers: headers)
                        if let key { keyCache[keyURI] = key }
                    }
                    guard let key, key.count == 16,
                          let plain = aes128Decrypt(data, key: key, ivHex: seg.keyIV, sequence: seg.sequence) else {
                        inFlight.values.forEach { $0.cancel() }
                        source.finish(failed: true); return
                    }
                    data = plain
                }
                source.append(data)
                sentSequences.insert(seg.sequence)
            }
            if pl.isEndList {
                source.finish()
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    // 单片字节上限：4 路并发整片入内存，单片无界则字节层面无界
    // （异常大分片/伪装整文件可冲爆内存）。超限取消并发下载、改串行
    // 单片直取（同一时刻只持有一片），仍失败才报供字节失败。
    static let maxSegmentBytes = 64 * 1024 * 1024

    private static func fetchWithRetry(url: URL, headers: [String: String]) async -> Data? {
        for attempt in 0..<3 {
            switch await SegmentFetcher.fetch(url: url, headers: headers, cap: maxSegmentBytes) {
            case .ok(let data): return data
            case .oversize:
                // 超限不重试并发路：串行整片取一次，内存只多这一片
                return await StreamProbe.fetchData(url: url, headers: headers)
            case .failed: break
            }
            if attempt < 2 { try? await Task.sleep(nanoseconds: 500_000_000) }
        }
        return nil
    }

    private static func aes128Decrypt(_ data: Data, key: Data, ivHex: String?, sequence: Int) -> Data? {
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
            // 无 IV 属性：媒体序列号大端填 16 字节（HLS 规范）
            var seq = UInt64(sequence)
            for i in (0..<8).reversed() {
                iv[8 + i] = UInt8(seq & 0xFF)
                seq >>= 8
            }
        }
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            data.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyBuf.baseAddress, key.count,
                                ivBuf.baseAddress,
                                inBuf.baseAddress, data.count,
                                outBuf.baseAddress, outBuf.count, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = moved
        return out
    }
}

// 直链流式供字节：delegate 分块 append，缓冲超限 suspend 任务背压，取消即停
private final class DirectStreamer: NSObject, URLSessionDataDelegate {
    private let source: RemuxByteSource
    private let generation: Int
    private let startOffset: Int64
    private var discardRemaining: Int64 = 0   // 服务器忽略 Range 回 200 时丢弃前缀
    private var cont: CheckedContinuation<Bool, Never>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var sawError = false
    private let lock = NSLock()

    private init(source: RemuxByteSource, generation: Int, startOffset: Int64) {
        self.source = source
        self.generation = generation
        self.startOffset = startOffset
    }

    static func stream(request: URLRequest, source: RemuxByteSource,
                       generation: Int, startOffset: Int64) async -> Bool {
        let streamer = DirectStreamer(source: source, generation: generation, startOffset: startOffset)
        return await withCheckedContinuation { cont in
            streamer.cont = cont
            let session = URLSession(configuration: .ephemeral, delegate: streamer, delegateQueue: nil)
            streamer.session = session
            let task = session.dataTask(with: request)
            streamer.task = task
            task.resume()
            streamer.watchCancel()
        }
    }

    private func watchCancel() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            if self.source.isCancelled || self.source.currentGeneration != self.generation {
                self.finish(ok: false)
            } else if self.cont != nil {
                self.watchCancel()
            }
        }
    }

    private func finish(ok: Bool) {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
        session = nil
        task = nil
        c?.resume(returning: ok && !sawError)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            source.noteHTTPStatus(http.statusCode)
            if http.statusCode >= 400 {
                sawError = true
                completionHandler(.cancel)
                finish(ok: false)
                return
            }
            // 总长供 AVSEEK_SIZE/SEEK_END：Content-Range 尾数优先
            if let cr = http.value(forHTTPHeaderField: "Content-Range"),
               let total = cr.split(separator: "/").last, let n = Int64(total) {
                source.setTotalLength(n)
            } else if http.expectedContentLength > 0 {
                source.setTotalLength(http.statusCode == 206
                    ? startOffset + http.expectedContentLength
                    : http.expectedContentLength)
            }
            if startOffset > 0 && http.statusCode == 200 {
                discardRemaining = startOffset   // 服务器不支持 Range：整文件丢前缀
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        var chunk = chunk
        if discardRemaining > 0 {
            if Int64(chunk.count) <= discardRemaining {
                discardRemaining -= Int64(chunk.count)
                return
            }
            chunk = chunk.dropFirst(Int(discardRemaining))
            discardRemaining = 0
        }
        source.append(chunk, generation: generation)
        if source.bufferedBytes > 41_943_040 {
            dataTask.suspend()
            DispatchQueue.global().async { [weak self] in
                while let self, self.source.bufferedBytes > 25_165_824, !self.source.isCancelled {
                    Thread.sleep(forTimeInterval: 0.25)
                }
                dataTask.resume()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, (error as NSError).code != NSURLErrorCancelled {
            sawError = true
            source.noteFeederError("供字节网络错误 \((error as NSError).code) \(error.localizedDescription)")
        }
        finish(ok: error == nil)
    }
}

// MARK: - 重封装会话（mr_open/mr_pump + 本地 HLS 服务）
//
// fMP4 分片落临时文件（整集不囤内存），本地 HTTP 服务出 EVENT 清单喂 AVPlayer：
// init.mp4（ftyp+moov）+ segN.m4s（moof+mdat），分片时长从 moof 的 trun 实算。

final class RemuxSession {
    enum SessionError: Error, LocalizedError {
        case openFailed(String)
        case pumpFailed(String)
        case unsupportedCodec(String)
        case timeout
        case serverFailed
        var errorDescription: String? {
            switch self {
            case .openFailed(let m): return "重封装打开失败：\(m)"
            case .pumpFailed(let m): return "重封装泵包失败：\(m)"
            case .unsupportedCodec(let c): return "重封装不支持的视频编码：\(c)"
            case .timeout: return "重封装首帧超时"
            case .serverFailed: return "本地播放服务启动失败"
            }
        }
    }

    private let url: URL
    private let headers: [String: String]
    private let audioURL: URL?
    private let audioHeaders: [String: String]
    private let probe: StreamProbeResult
    private let audioProbe: StreamProbeResult?
    private let isLive: Bool
    // 起播预缓冲门槛（秒产出）：旧版 init+首片就交播放器，贴产出边缘零缓冲，
    // 源一抖就卡。点播攒够再起播；直播不适用（边缘即实时，攒了只增延迟）。
    private let prerollSeconds: Double
    var onPrerollProgress: ((Double, Double) -> Void)? = nil

    private var videoSource: RemuxByteSource?
    private var audioSource: RemuxByteSource?
    private var feedTasks: [Task<Void, Never>] = []
    private var listener: NWListener?
    private(set) var playlistURL: URL?
    private(set) var infoText = ""
    private(set) var duration: Double = 0
    var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
    private var writeFailed = false
    var pumpFailed: Bool {
        lock.lock(); defer { lock.unlock() }
        return writeFailed || (pumpDone && pumpResult < 0 && !stopped)
    }
    var producedDuration: Double {
        lock.lock(); defer { lock.unlock() }
        return segmentDurations.reduce(0, +)
    }

    private let lock = NSLock()
    private var mrSession: OpaquePointer?
    private var stopped = false
    private var pumpDone = false
    private var pumpResult: Int32 = 0
    private var pumpDiag = ""
    // 泵包/中途失败完整诊断：C 侧阶段/codec/pts/dts/包数/产出 + Swift 分片数/时长
    // + 源站供字节诊断，真机截图一图定位（旧版中途只显「重封装供流中断」）
    var pumpFailureText: String {
        lock.lock()
        let diag = pumpDiag
        let rc = pumpResult
        let segs = segmentDurations.count
        let produced = segmentDurations.reduce(0, +)
        let info = infoText
        lock.unlock()
        var parts = ["重封装供流中断"]
        if !diag.isEmpty { parts.append(diag) }
        else if rc != 0 { parts.append("rc=\(rc)") }
        if !info.isEmpty { parts.append(info) }
        parts.append("已产出分片 \(segs) 个/\(String(format: "%.1f", produced))s")
        if let videoSource { parts.append("视频源\(videoSource.diagnostic)") }
        if let audioSource { parts.append("音频源\(audioSource.diagnostic)") }
        return parts.joined(separator: "，")
    }

    // 分片存储
    private let tmpDir: URL
    private var initData: Data?
    private var segmentDurations: [Double] = []
    private var finished = false
    private var highestServed = -1
    private var timescale: Double = 90000

    // fMP4 box 切分状态
    private var pending = Data()
    private var currentSegment = Data()
    private var currentHasMoof = false

    init(url: URL, headers: [String: String], probe: StreamProbeResult,
         audioURL: URL? = nil, audioHeaders: [String: String] = [:],
         audioProbe: StreamProbeResult? = nil,
         isLive: Bool = false, prerollSeconds: Double = 12) {
        self.url = url
        self.headers = headers
        self.probe = probe
        self.audioURL = audioURL
        self.audioHeaders = audioHeaders
        self.audioProbe = audioProbe
        self.isLive = isLive
        self.prerollSeconds = prerollSeconds
        self.tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("merlin-remux-" + UUID().uuidString, isDirectory: true)
    }

    func start() async throws -> URL {
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        // seek 门控（片A P0）：直链先 Range 预探，206+总长可用才注册 seek；
        // HLS/探不过顺序模式。视频/分离音频并行探，不串行拖起播。
        let effectiveAudioURL = audioURL ?? probe.audioPlaylistURL
        var audioProbeResolved = audioProbe ?? StreamProbeResult()
        if probe.audioPlaylistURL != nil && effectiveAudioURL == probe.audioPlaylistURL {
            audioProbeResolved.isHLS = true
            audioProbeResolved.mediaPlaylistURL = probe.audioPlaylistURL
        }
        async let vGateTask: StreamProbe.RangeGate = probe.isHLS
            ? StreamProbe.RangeGate()
            : StreamProbe.probeRangeGate(url: url, headers: headers)
        async let aGateTask: StreamProbe.RangeGate = (effectiveAudioURL == nil || audioProbeResolved.isHLS)
            ? StreamProbe.RangeGate()
            : StreamProbe.probeRangeGate(url: effectiveAudioURL!, headers: audioHeaders)
        let vGate = await vGateTask
        let aGate = await aGateTask
        let vSource = RemuxByteSource()
        vSource.rangeSeekEnabled = vGate.seekable
        vSource.gateDiag = probe.isHLS ? "HLS 顺序供字节" : (vGate.seekable ? "Range 门控过 总长 \(vGate.totalLength)" : "Range 门控未过 顺序模式")
        if vGate.totalLength > 0 { vSource.setTotalLength(vGate.totalLength) }
        videoSource = vSource
        let feedURL = url
        let feedHeaders = headers
        let feedProbe = probe
        feedTasks.append(Task.detached(priority: .userInitiated) {
            await RemuxFeeder.feed(source: vSource, url: feedURL, headers: feedHeaders, probe: feedProbe)
        })
        var aSource: RemuxByteSource? = nil
        if let audioURL = effectiveAudioURL {
            let s = RemuxByteSource()
            aSource = s
            audioSource = s
            let ap = audioProbeResolved
            s.rangeSeekEnabled = aGate.seekable
            if aGate.totalLength > 0 { s.setTotalLength(aGate.totalLength) }
            let aHeaders = audioHeaders
            feedTasks.append(Task.detached(priority: .userInitiated) {
                await RemuxFeeder.feed(source: s, url: audioURL, headers: aHeaders, probe: ap)
            })
        }
        // mr_open 阻塞读（find_stream_info），放后台线程；带超时防慢源挂死
        let opened: (OpaquePointer, String, Double) = try await withCheckedThrowingContinuation { cont in
            let box = ResumeOnce(cont)
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var info = MRInfo()
                var err = [CChar](repeating: 0, count: 256)
                // seek 只在门控通过（Range 206+总长）时注册；其余顺序模式不注册，
                // FFmpeg 不会跳尾部索引被拒（片A P0）
                let session = mr_open(Unmanaged.passUnretained(vSource).toOpaque(),
                                      remuxReadFn, vSource.rangeSeekEnabled ? remuxSeekFn : nil,
                                      aSource.map { Unmanaged.passUnretained($0).toOpaque() },
                                      aSource == nil ? nil : remuxReadFn,
                                      (aSource?.rangeSeekEnabled ?? false) ? remuxSeekFn : nil,
                                      &info, &err, Int32(err.count))
                guard let session else {
                    box.resume(throwing: SessionError.openFailed(String(cString: err) + vSource.httpDiag))
                    return
                }
                let vCodec = info.video_codec.map { String(cString: $0) } ?? ""
                let aCodec = info.audio_codec.map { String(cString: $0) } ?? ""
                // codec 白名单门（片A P0）：空 codec 不放行（无视频流/探不到不泵到 -22 才死）；
                // C 侧 mr_open 同门选流，这里二次核对 info 口径
                if vCodec != "h264" && vCodec != "hevc" {
                    mr_close(session)
                    box.resume(throwing: SessionError.unsupportedCodec(vCodec))
                    return
                }
                // 音频只放行 AVPlayer fMP4 认的编码；分离音轨在场却无音频 codec 同样不过门
                if (!aCodec.isEmpty || aSource != nil)
                    && !["aac", "ac3", "eac3", "mp3", "alac"].contains(aCodec) {
                    mr_close(session)
                    box.resume(throwing: SessionError.unsupportedCodec(aCodec))
                    return
                }
                let text = "\(vCodec) \(info.width)x\(info.height) / \(aCodec)"
                if !box.resume(returning: (session, text, info.duration)) {
                    mr_close(session) // 已超时放弃，关掉免泄漏
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
                box.resume(throwing: SessionError.timeout)
            }
        }
        lock.lock()
        mrSession = opened.0
        infoText = opened.1
        duration = opened.2
        let wasStopped = stopped
        lock.unlock()
        if wasStopped {
            mr_cancel(opened.0)
            mr_close(opened.0)
            throw SessionError.timeout
        }
        try await startServer()
        // 泵包后台跑；write 回调切分片落盘
        let sessionPtr = opened.0
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var err = [CChar](repeating: 0, count: 512)
            let rc = mr_pump(sessionPtr, Unmanaged.passUnretained(self).toOpaque(), remuxWriteFn,
                             &err, Int32(err.count))
            flushRemainder()
            lock.lock()
            // segment-write 落盘失败先到者赢：writeFailed 已置位时保留其
            // pumpDiag/pumpResult（rc=-10 根因），泵线程收尾的连锁 rc
            // （stop 触发的取消等）不覆盖诊断
            if !writeFailed {
                pumpResult = rc
                pumpDiag = String(cString: err)
            }
            pumpDone = true
            finished = true
            if mrSession == sessionPtr { mrSession = nil }
            lock.unlock()
            mr_close(sessionPtr)
        }
        // 起播门槛：init 齐 + 产出攒够 prerollSeconds 再交播放器（直播/短片
        // 泵完即走，慢源 25 秒软上限到了有首片也先起播，不无限等）。
        let deadline = Date().addingTimeInterval(25)
        while true {
            lock.lock()
            let hasInit = initData != nil
            let produced = segmentDurations.reduce(0, +)
            let done = pumpDone
            lock.unlock()
            let target = isLive ? 0 : prerollSeconds
            if hasInit && produced > 0 {
                onPrerollProgress?(min(produced, target), target)
                if produced >= target || done, let playlistURL { return playlistURL }
                if Date() >= deadline, let playlistURL { return playlistURL }
            }
            if done { throw SessionError.pumpFailed(pumpFailureText) }
            if isStopped { throw SessionError.timeout }
            if Date() >= deadline {
                // init 已到但首片未产出（produced==0）也必须有出口：
                // 旧版三出口全不命中 while 空转无限等待、watchPump 未启动
                // 无兜底。有 init 先交播放器等首片（清单已生成），无 init 报错。
                if hasInit, let playlistURL { return playlistURL }
                throw SessionError.timeout
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock()
        if stopped { lock.unlock(); return }
        stopped = true
        let session = pumpDone ? nil : mrSession
        mrSession = nil
        lock.unlock()
        videoSource?.cancel()
        audioSource?.cancel()
        feedTasks.forEach { $0.cancel() }
        if let session { mr_cancel(session) }
        listener?.cancel()
        listener = nil
        // 临时分片延迟删：播放器可能还在读最后一片
        let dir = tmpDir
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: write 回调切分

    func ingest(_ data: Data, isInit: Bool) {
        lock.lock()
        pending.append(data)
        lock.unlock()
        drainBoxes()
    }

    private func drainBoxes() {
        while true {
            lock.lock()
            guard pending.count >= 8 else { lock.unlock(); return }
            let size32 = pending.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
            let type = String(bytes: pending[4..<8], encoding: .ascii) ?? ""
            var headerLen = 8
            var boxSize = Int(size32)
            if size32 == 1 {
                guard pending.count >= 16 else { lock.unlock(); return }
                let large = pending.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self).bigEndian
                }
                boxSize = Int(large)
                headerLen = 16
            } else if size32 == 0 {
                // size=0 表示到文件尾，流式下等 pump 结束 flushRemainder 处理
                lock.unlock(); return
            }
            guard boxSize >= headerLen else { lock.unlock(); return }
            guard pending.count >= boxSize else { lock.unlock(); return }
            let box = Data(pending.prefix(boxSize))
            pending.removeFirst(boxSize)
            pending = Data(pending) // 重置 startIndex，后续 pending[4..<8] 下标才对
            lock.unlock()
            handleBox(type: type, data: box)
        }
    }

    private func handleBox(type: String, data: Data) {
        switch type {
        case "ftyp", "moov":
            lock.lock()
            var initD = initData ?? Data()
            initD.append(data)
            initData = initD
            if type == "moov", let ts = Self.parseTimescale(moov: data) { timescale = ts }
            lock.unlock()
        case "styp", "moof":
            flushSegment()
            lock.lock()
            currentSegment.append(data)
            if type == "moof" { currentHasMoof = true }
            lock.unlock()
        case "mdat":
            lock.lock()
            currentSegment.append(data)
            lock.unlock()
            flushSegment()
        case "mfra", "free", "sidx":
            break // 索引/填充不进分片
        default:
            lock.lock()
            if currentHasMoof { currentSegment.append(data) }
            lock.unlock()
        }
    }

    private func flushSegment() {
        lock.lock()
        guard currentHasMoof, !currentSegment.isEmpty else {
            if !currentHasMoof { currentSegment.removeAll() }
            lock.unlock()
            return
        }
        let segment = currentSegment
        currentSegment.removeAll()
        currentHasMoof = false
        let index = segmentDurations.count
        let duration = Self.parseSegmentDuration(segment, timescale: timescale)
        lock.unlock()
        // 先落盘再进清单，防播放器按清单请求到还没写完的分片 404
        let file = tmpDir.appendingPathComponent("seg\(index).m4s")
        do {
            try segment.write(to: file, options: .atomic)
        } catch {
            // 落盘失败不进清单（播放器 404 死循环）：停泵并上报
            lock.lock(); pumpResult = -10; writeFailed = true
            pumpDiag = "阶段=segment-write rc=-10 (分片落盘失败 \(error.localizedDescription))"
            lock.unlock()
            stop()
            return
        }
        lock.lock()
        segmentDurations.append(duration)
        let served = highestServed
        lock.unlock()
        // 分片淘汰：播放器已越过 20 片以上的旧片删盘，长片不囤满磁盘
        if served > 20 {
            for old in max(0, served - 40)..<(served - 20) {
                try? FileManager.default.removeItem(
                    at: tmpDir.appendingPathComponent("seg\(old).m4s"))
            }
        }
        // 背压：产出领先播放器请求太多就停泵，防整集先下完占磁盘/带宽
        while !isStopped {
            lock.lock()
            let ahead = segmentDurations.count - 1 - highestServed
            lock.unlock()
            if ahead <= 40 { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private func flushRemainder() {
        drainBoxes()
        lock.lock()
        if !pending.isEmpty {
            currentSegment.append(pending)
            pending.removeAll()
        }
        lock.unlock()
        flushSegment()
    }

    // MARK: moov/moof 解析（timescale + 分片时长）

    static func childBoxes(_ data: Data, range: Range<Int>) -> [(String, Range<Int>)] {
        var out: [(String, Range<Int>)] = []
        var pos = range.lowerBound
        let bytes = [UInt8](data)
        while pos + 8 <= range.upperBound, pos + 8 <= bytes.count {
            var size = (Int(bytes[pos]) << 24) | (Int(bytes[pos + 1]) << 16)
                | (Int(bytes[pos + 2]) << 8) | Int(bytes[pos + 3])
            let type = String(bytes: bytes[(pos + 4)..<(pos + 8)], encoding: .ascii) ?? ""
            var header = 8
            if size == 1, pos + 16 <= bytes.count {
                var large: UInt64 = 0
                for i in 0..<8 { large = (large << 8) | UInt64(bytes[pos + 8 + i]) }
                size = Int(large)
                header = 16
            } else if size == 0 {
                size = range.upperBound - pos
            }
            guard size >= header, pos + size <= bytes.count else { break }
            out.append((type, (pos + header)..<(pos + size)))
            pos += size
        }
        return out
    }

    static func parseTimescale(moov: Data) -> Double? {
        // moov/trak/mdia/mdhd：取第一条轨（视频轨在前，与 mr_pump 建流顺序一致）
        for (type, range) in childBoxes(moov, range: 8..<moov.count) where type == "trak" {
            for (t2, r2) in childBoxes(moov, range: range) where t2 == "mdia" {
                for (t3, r3) in childBoxes(moov, range: r2) where t3 == "mdhd" {
                    let bytes = [UInt8](moov)
                    guard r3.lowerBound + 4 <= bytes.count else { return nil }
                    let version = bytes[r3.lowerBound]
                    let off = r3.lowerBound + (version == 1 ? 20 : 12)
                    guard off + 4 <= bytes.count else { return nil }
                    let ts = (UInt32(bytes[off]) << 24) | (UInt32(bytes[off + 1]) << 16)
                        | (UInt32(bytes[off + 2]) << 8) | UInt32(bytes[off + 3])
                    return ts > 0 ? Double(ts) : nil
                }
            }
        }
        return nil
    }

    static func parseSegmentDuration(_ segment: Data, timescale: Double) -> Double {
        // 只切 moof 头部解析：旧版整片（4K 可达数 MB）拷 [UInt8] 再 childBoxes
        // 又拷一遍，泵线程每片白搬两遍。先按 box 头定位 moof 范围再切。
        var moofData = segment
        var pos = segment.startIndex
        while pos + 8 <= segment.endIndex {
            let size = (Int(segment[pos]) << 24) | (Int(segment[pos + 1]) << 16)
                | (Int(segment[pos + 2]) << 8) | Int(segment[pos + 3])
            let type = String(bytes: segment[(pos + 4)..<(pos + 8)], encoding: .ascii) ?? ""
            if type == "moof" {
                let end = size >= 8 ? min(pos + size, segment.endIndex) : segment.endIndex
                moofData = Data(segment[pos..<end])
                break
            }
            guard size >= 8, pos + size <= segment.endIndex else { break }
            pos += size
        }
        let segment = moofData
        let bytes = [UInt8](segment)
        for (type, range) in childBoxes(segment, range: 0..<segment.count) where type == "moof" {
            for (t2, r2) in childBoxes(segment, range: range) where t2 == "traf" {
                var defaultDuration: UInt32 = 0
                var total: UInt64 = 0
                var sampleCount: UInt32 = 0
                for (t3, r3) in childBoxes(segment, range: r2) {
                    if t3 == "tfhd", r3.lowerBound + 8 <= bytes.count {
                        let flags = (UInt32(bytes[r3.lowerBound + 1]) << 16)
                            | (UInt32(bytes[r3.lowerBound + 2]) << 8) | UInt32(bytes[r3.lowerBound + 3])
                        var off = r3.lowerBound + 8 // version/flags + track_ID
                        if flags & 0x1 != 0 { off += 8 }
                        if flags & 0x2 != 0 { off += 4 }
                        if flags & 0x8 != 0, off + 4 <= bytes.count {
                            defaultDuration = (UInt32(bytes[off]) << 24) | (UInt32(bytes[off + 1]) << 16)
                                | (UInt32(bytes[off + 2]) << 8) | UInt32(bytes[off + 3])
                        }
                    } else if t3 == "trun", r3.lowerBound + 8 <= bytes.count {
                        let flags = (UInt32(bytes[r3.lowerBound + 1]) << 16)
                            | (UInt32(bytes[r3.lowerBound + 2]) << 8) | UInt32(bytes[r3.lowerBound + 3])
                        sampleCount = (UInt32(bytes[r3.lowerBound + 4]) << 24)
                            | (UInt32(bytes[r3.lowerBound + 5]) << 16)
                            | (UInt32(bytes[r3.lowerBound + 6]) << 8) | UInt32(bytes[r3.lowerBound + 7])
                        var off = r3.lowerBound + 8
                        if flags & 0x1 != 0 { off += 4 }
                        if flags & 0x4 != 0 { off += 4 }
                        let hasDuration = flags & 0x100 != 0
                        let fieldSize = (hasDuration ? 4 : 0) + (flags & 0x200 != 0 ? 4 : 0)
                            + (flags & 0x400 != 0 ? 4 : 0) + (flags & 0x800 != 0 ? 4 : 0)
                        if hasDuration {
                            for _ in 0..<sampleCount {
                                guard off + 4 <= bytes.count else { break }
                                total += UInt64((UInt32(bytes[off]) << 24) | (UInt32(bytes[off + 1]) << 16)
                                    | (UInt32(bytes[off + 2]) << 8) | UInt32(bytes[off + 3]))
                                off += fieldSize
                            }
                        }
                    }
                }
                if total == 0, defaultDuration > 0 {
                    total = UInt64(defaultDuration) * UInt64(sampleCount)
                }
                if total > 0, timescale > 0 {
                    return min(max(Double(total) / timescale, 0.5), 15)
                }
                return 2.0
            }
        }
        return 2.0
    }

    // MARK: 本地 HLS 服务

    // 异步等 listener ready：旧版 DispatchSemaphore.wait 同步阻塞调用线程，
    // start() 在视图 .task（主线程）里跑时最长冻 UI 5 秒，叉/pill 全点不动。
    private func startServer() async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        listener = l
        l.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global(qos: .userInitiated))
            self?.serve(conn, buffer: Data())
        }
        let ok: Bool = (try? await withCheckedThrowingContinuation { cont in
            let once = ResumeOnce(cont)
            l.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(returning: true)
                case .failed, .cancelled: once.resume(returning: false)
                default: break
                }
            }
            l.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                once.resume(returning: false)
            }
        }) ?? false
        guard ok, let port = l.port else { throw SessionError.serverFailed }
        playlistURL = URL(string: "http://127.0.0.1:\(port.rawValue)/live.m3u8")
    }

    private func serve(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, _ in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            let text = String(data: buf, encoding: .utf8) ?? ""
            if !text.contains("\r\n\r\n") && !isComplete && buf.count < 65536 {
                self.serve(conn, buffer: buf)
                return
            }
            let firstLine = text.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"
            let range = text.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("range:") }
                .map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
            let (status, contentType, body, extra) = self.response(for: path, range: range)
            var head = "HTTP/1.1 \(status)\r\n"
            head += "Content-Type: \(contentType)\r\n"
            head += "Content-Length: \(body.count)\r\n"
            head += "Accept-Ranges: bytes\r\n"
            for (k, v) in extra { head += "\(k): \(v)\r\n" }
            head += "Cache-Control: no-cache\r\nConnection: close\r\n\r\n"
            var payload = Data(head.utf8)
            payload.append(body)
            conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
        }
    }

    private func response(for path: String, range: String?) -> (String, String, Data, [String: String]) {
        func ranged(_ data: Data, _ type: String) -> (String, String, Data, [String: String]) {
            guard let range else { return ("200 OK", type, data, [:]) }
            guard let sliced = AdSkipProxy.slice(data, rangeHeader: range) else {
                return ("416 Range Not Satisfiable", "text/plain", Data(),
                        ["Content-Range": "bytes */\(data.count)"])
            }
            return ("206 Partial Content", type, sliced.0,
                    ["Content-Range": "bytes \(sliced.1)-\(sliced.2)/\(data.count)"])
        }
        let clean = path.split(separator: "?").first.map(String.init) ?? path
        if clean.hasSuffix("live.m3u8") {
            lock.lock()
            let durations = segmentDurations
            let done = finished
            lock.unlock()
            let target = max(4, Int((durations.max() ?? 2).rounded(.up)))
            var text = "#EXTM3U\n#EXT-X-VERSION:7\n"
            text += "#EXT-X-TARGETDURATION:\(target)\n"
            text += "#EXT-X-MEDIA-SEQUENCE:0\n"
            if !done { text += "#EXT-X-PLAYLIST-TYPE:EVENT\n" }
            text += "#EXT-X-MAP:URI=\"init.mp4\"\n"
            for (i, d) in durations.enumerated() {
                text += String(format: "#EXTINF:%.3f,\nseg%d.m4s\n", d, i)
            }
            if done { text += "#EXT-X-ENDLIST\n" }
            // 清单文本上限 1MB：超长片分片数极端时截断保护（正常片远达不到）
            if text.utf8.count > 1_048_576 {
                text = String(text.prefix(1_048_576))
            }
            return ("200 OK", "application/vnd.apple.mpegurl", Data(text.utf8), [:])
        }
        if clean.hasSuffix("init.mp4") {
            lock.lock()
            let data = initData
            lock.unlock()
            if let data { return ranged(data, "video/mp4") }
            return ("404 Not Found", "text/plain", Data(), [:])
        }
        if clean.hasSuffix(".m4s") {
            let name = (clean as NSString).lastPathComponent
            if let idx = Int(name.dropFirst(3).dropLast(4)) {
                lock.lock()
                if idx > highestServed { highestServed = idx }
                lock.unlock()
            }
            let file = tmpDir.appendingPathComponent(name)
            if let data = try? Data(contentsOf: file) {
                return ranged(data, "video/iso.segment")
            }
            return ("404 Not Found", "text/plain", Data(), [:])
        }
        return ("404 Not Found", "text/plain", Data(), [:])
    }
}

// continuation 只 resume 一次（打开超时与打开成功竞态）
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

// MARK: - 重封装播放视图
//
// 本地 HLS 交原生 AVPlayer 控制层（选集/清晰度/弹幕/进度/方向全复用），
// 内核菜单可选回 Aether/AVPlayer。自动路由进来的重封装失败自动降 Aether，
// 手动选的重封装失败显错误+按钮，不循环。

struct RemuxPlayerView: View {
    let url: URL
    var headers: [String: String] = [:]
    var audioURL: URL? = nil
    var audioHeaders: [String: String] = [:]
    let title: String
    // 弹幕在宿主 controller，本页只透传入口/信息/时钟
    var danmakuInfoText: String = "关"
    var danmakuOn: Bool = true
    var onToggleDanmaku: ((Bool) -> Void)? = nil
    var onOpenDanmakuPanel: (() -> Void)? = nil
    var onTime: ((Double) -> Void)? = nil
    var onPlayingChange: ((Bool) -> Void)? = nil
    var autoRouted = false
    var isLive = false
    // 错误页主出口文案：分离音轨回退只能无声播，文案须说清，不许写「切 Aether」误导
    var fallbackLabel = "切 Aether 播放"
    var failedKernels: [String] = []
    var onClose: () -> Void = {}
    var onKernelChange: (String) -> Void = { _ in }
    var onFallback: () -> Void = {}
    var progressKey: String = ""
    var episodeNames: [String] = []
    var currentEpisode: Int = 0
    var onSelectEpisode: ((Int) -> Void)? = nil
    var variantLabels: [String] = []
    var currentVariant: Int = 0
    var onSelectVariant: ((Int) -> Void)? = nil
    var onNext: (() -> Void)? = nil
    var onPrev: (() -> Void)? = nil
    var onFullscreenTap: (() -> Void)? = nil
    var inline = false
    var isFavorite: Bool? = nil
    var onToggleFavorite: (() -> Void)? = nil

    @State private var session: RemuxSession?
    @State private var localURL: URL?
    @State private var statusText = "探测流形态…"
    @State private var errorText: String?
    @State private var attempt = 0
    @State private var lastPlayerTime: Double = 0
    // BUG-21：干扰/断网期间泵停产是预期（后台拉不到流），不许误判供流中断
    // 降 Aether/错误页；网络恢复且会话已死则退避重建，位置经 resumeAt 续回。
    @Environment(\.scenePhase) private var scenePhase
    @State private var interruptionMonitor = PlaybackInterruptionMonitor()
    @State private var rebuildAttempts = 0

    // body 拆小：原先三分支+MerlinPlayerView 21 参数+双 task 挤在一个表达式，
    // Swift type-check 超时（1360 行报错）。子视图/闭包全部拆出并显式标注类型。
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            content
        }
        .task(id: startTaskID) {
            await start()
        }
        .task(id: pumpTaskID) {
            await watchPump()
        }
        .onAppear {
            interruptionMonitor.onResume = { reason in
                // 网络恢复：会话已死/已停产且贴边缘才重建，活着不打断；
                // 退避上限 3 次，超了走错误页重试（真重建）不无限循环
                guard reason == .networkLost else { return }
                let dead = session?.pumpFailed == true
                    || (session != nil && session?.isFinished == false
                        && (session?.producedDuration ?? 0) - lastPlayerTime < 2)
                if dead && rebuildAttempts < 3 {
                    rebuildAttempts += 1
                    attempt += 1
                }
            }
            interruptionMonitor.start()
        }
        .onChange(of: scenePhase) { phase in
            // 回前台泵已死（后台被系统杀供流）：重建续原位置，不冻最后一帧
            if phase == .active, session?.pumpFailed == true, rebuildAttempts < 3 {
                rebuildAttempts += 1
                attempt += 1
            }
        }
        .onDisappear {
            interruptionMonitor.stop()
            session?.stop()
            session = nil
        }
    }

    private var startTaskID: String {
        url.absoluteString + "|" + (audioURL?.absoluteString ?? "") + "|\(attempt)"
    }

    private var pumpTaskID: String {
        localURL?.absoluteString ?? ""
    }

    @ViewBuilder
    private var content: some View {
        if let localURL {
            playerView(localURL)
        } else if let errorText {
            errorView(errorText)
        } else {
            loadingView
        }
    }

    private func playerView(_ localURL: URL) -> some View {
        let remuxSession = session
        let kernelBinding: Binding<String> = Binding(
            get: { "remux" },
            set: { onKernelChange($0) }
        )
        var failureHandler: (() -> Void)? = nil
        if autoRouted {
            failureHandler = { onFallback() }
        }
        let stateProvider: () -> (duration: Double, finished: Bool) = {
            (duration: remuxSession?.duration ?? 0,
             finished: remuxSession?.isFinished ?? false)
        }
        var noticeText: String? = nil
        if audioURL != nil {
            noticeText = "分离音轨合流 · 重封装"
        }
        // 内层原生错误页与本视图错误页同文案同动作：走宿主 onFallback
        // （分离音轨无声 AV、其余 Aether，并记回退状态位），
        // 不许内层写死切 Aether 被强制路由顶回
        let errorFallback: () -> Void = { onFallback() }
        return MerlinPlayerView(
            url: localURL,
            headers: [:],
            title: title,
            danmakuInfoText: danmakuInfoText,
            danmakuOn: danmakuOn,
            onToggleDanmaku: onToggleDanmaku,
            onOpenDanmakuPanel: onOpenDanmakuPanel,
            onTime: { t in lastPlayerTime = t; onTime?(t) },
            onPlayingChange: onPlayingChange,
            kernel: kernelBinding,
            progressKey: progressKey,
            onPlaybackFailure: failureHandler,
            episodeNames: episodeNames,
            currentEpisode: currentEpisode,
            onSelectEpisode: onSelectEpisode,
            variantLabels: variantLabels,
            currentVariant: currentVariant,
            onSelectVariant: onSelectVariant,
            onNext: onNext, onPrev: onPrev,
            isLive: isLive,
            remuxState: stateProvider,
            notice: noticeText,
            fallbackLabel: fallbackLabel,
            failedKernels: failedKernels,
            currentKernelName: "remux",
            onErrorFallback: errorFallback,
            resumeAt: isLive ? 0 : lastPlayerTime,
            onFullscreenTap: onFullscreenTap, inline: inline,
            isFavorite: isFavorite, onToggleFavorite: onToggleFavorite
        )
        .ignoresSafeArea(edges: inline ? [] : .all)
        .id(localURL.absoluteString)
    }

    private func errorView(_ message: String) -> some View {
        // 紧凑排布同 Views2 失败层：内嵌小窗不被导航栏遮
        VStack(spacing: 8) {
            Image(systemName: "play.slash").font(.title3).foregroundStyle(.orange)
            Text(message).font(.footnote).foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center).padding(.horizontal, 32)
            KernelSwitchRow(current: "remux", failedKernels: failedKernels) { value in
                if value == "aether" { onFallback() }
                else { onKernelChange(value) }
            }
            HStack(spacing: 14) {
                if fallbackLabel != "切 Aether 播放" {
                    capsuleButton(fallbackLabel) { onFallback() }
                }
                capsuleButton("重试") { errorText = nil; attempt += 1 }
                capsuleButton("复制诊断") {
                    let text = "Fengplayer 播放诊断\n内核: Remux\n错误: \(message)\n地址: \(url.scheme ?? "")://\(url.host ?? "")\(url.port.map { ":\($0)" } ?? "")\(url.path)?\(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name).joined(separator: "&") ?? "")\nAdSkip: \(AdSkip.enabled ? "开" : "关")\nheaders键: \(headers.keys.sorted().joined(separator: ","))\n时间: \(Date())"
                    UIPasteboard.general.string = text
                }
                capsuleButton("关闭") { onClose() }
            }
        }
    }

    private var loadingView: some View {
        VStack(spacing: 16) {
            Text(title).font(.headline).foregroundStyle(.white)
                .lineLimit(1).padding(.horizontal, 32)
            ProgressView().tint(.white).controlSize(.large)
            Text(statusText).font(.footnote).foregroundStyle(.white.opacity(0.85))
            capsuleButton("取消") { onClose() }
        }
    }

    private func capsuleButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(label, action: action)
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
    }

    // 中途泵死信号：截断不当播完，自动路由降 Aether，手动显错误
    private func watchPump() async {
        guard localURL != nil else { return }
        var lastProduced: Double = -1
        var producedStall = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            // BUG-21 抑制：切后台/锁屏/中断/断网期间供流停滞是预期，
            // 不判供流中断、不降档；恢复由 onResume/scenePhase 重建或自愈。
            if interruptionMonitor.suppressesWatchdog
                || UIApplication.shared.applicationState != .active {
                producedStall = 0
                lastProduced = session?.producedDuration ?? lastProduced
                continue
            }
            // 产出停滞看门狗：泵没死但不出新片（供字节挂住/直播源断流），
            // 播放贴产出边缘 10 秒走回退/错误页，不冻在最后一帧点不动。
            // 背压暂停产出时产出领先播放远，不触发；已 finished 不触发。
            if let session, !session.isFinished {
                let produced = session.producedDuration
                if produced > lastProduced + 0.1 {
                    lastProduced = produced
                    producedStall = 0
                } else if produced > 0 && produced - lastPlayerTime < 2 {
                    producedStall += 1
                    if producedStall >= 10 {
                        let diag = session.pumpFailureText
                        session.stop()
                        if autoRouted {
                            onFallback()
                        } else {
                            localURL = nil
                            errorText = diag + "，产出停滞 10s 播放位 \(String(format: "%.1f", lastPlayerTime))s"
                        }
                        return
                    }
                } else {
                    producedStall = 0
                }
            }
            if session?.pumpFailed == true {
                let diag = session?.pumpFailureText ?? "重封装供流中断"
                session?.stop()
                if autoRouted {
                    onFallback()
                } else {
                    localURL = nil
                    errorText = diag
                }
                return
            }
            if session?.isFinished == true { return }
        }
    }

    private func start() async {
        session?.stop()
        session = nil
        localURL = nil
        errorText = nil
        statusText = "探测流形态…"
        let probe = await StreamProbe.probe(url: url, headers: headers, isLive: isLive)
        if Task.isCancelled { return }
        statusText = probe.reason.isEmpty ? "重封装中…" : "重封装中（\(probe.reason)）…"
        var audioProbe: StreamProbeResult? = nil
        if let audioURL {
            audioProbe = await StreamProbe.probe(url: audioURL, headers: audioHeaders, isLive: isLive)
        }
        let s = RemuxSession(url: url, headers: headers, probe: probe,
                             audioURL: audioURL, audioHeaders: audioHeaders, audioProbe: audioProbe,
                             isLive: isLive,
                             prerollSeconds: lastPlayerTime > 5 ? 6 : 12)
        if !isLive {
            s.onPrerollProgress = { produced, target in
                Task { @MainActor in
                    statusText = "预缓冲 \(String(format: "%.0f", produced))/\(String(format: "%.0f", target)) 秒…"
                }
            }
        }
        session = s
        do {
            // 脱离主线程：建目录/起服务/等首片都在后台，主线程只收结果刷 UI
            let local = try await Task.detached(priority: .userInitiated) { try await s.start() }.value
            if Task.isCancelled {
                s.stop()
                return
            }
            localURL = local
        } catch {
            s.stop()
            if Task.isCancelled { return }
            if autoRouted {
                // 自动路由失败不困死：降 Aether（能播优先），手动选才显错误
                onFallback()
            } else {
                errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}
