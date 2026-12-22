import SwiftUI
import UniformTypeIdentifiers
import UIKit

// MARK: - 备份导出/导入（0.3.0）
// 打包：订阅/模块（含开关）文件 + 环境变量/网盘 Cookie/模块配置/TMDB Key
// 等设置 + 播放历史/待看收藏。备份文件含明文敏感值，导出时明示风险。
// 导入：先预览条数，确认后恢复；恢复前自动备份当前数据，可一键回滚。

struct FengBackup: Codable {
    var app: String = "Fengplayer"
    var formatVersion: Int = 1
    var exportedAt: Date = Date()
    var appVersion: String = ""
    /// Documents 下数据文件原文（modules.json / subscriptions.json / library-layout.json）
    var files: [String: String] = [:]
    /// UserDefaults 白名单键，值以 plist 二进制 base64 存（保类型）
    var defaults: [String: String] = [:]

    var summaryLines: [String] {
        var lines: [String] = []
        if let raw = files["subscriptions.json"],
           let list = try? JSONDecoder().decode([SubscriptionRecord].self, from: Data(raw.utf8)) {
            lines.append("订阅 \(list.count) 条")
        }
        if let raw = files["modules.json"],
           let list = try? JSONDecoder().decode([JSModule].self, from: Data(raw.utf8)) {
            lines.append("模块 \(list.count) 个")
        }
        let envCount = defaults.keys.filter { $0.hasPrefix("env.custom.") }.count
        if envCount > 0 { lines.append("环境变量 \(envCount) 项") }
        let cookieCount = defaults.keys.filter { $0.hasPrefix("cookie.") }.count
        if cookieCount > 0 { lines.append("网盘 Cookie \(cookieCount) 项") }
        if defaults["history.entries.v1"] != nil { lines.append("播放历史（整包）") }
        if defaults.keys.contains(where: { $0.hasPrefix("watchlist") }) {
            lines.append("待看/收藏（整包）")
        }
        if defaults["settings.tmdbKey"] != nil { lines.append("TMDB Key 与播放设置") }
        if defaults["emby.servers.v1"] != nil { lines.append("Emby 服务器（含 token）") }
        if let modules = files["modules.json"] {
            lines.append("注意：含模块代码，恢复后模块即可运行，只恢复自己导出的备份")
            if !modules.contains("\"ext\"") {
                lines.append("注意：备份未含模块 ext 配置（默认剥离防凭据外泄），恢复后需在网盘配置中心/模块配置里重填")
            }
        }
        lines.append("导出于 \(exportedAt.formatted(date: .abbreviated, time: .shortened))")
        return lines
    }
}

@MainActor
enum BackupService {
    private static var docsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    private static let fileNames = ["modules.json", "subscriptions.json", "library-layout.json"]
    private static let defaultPrefixes = [
        "settings.", "env.custom.", "cookie.", "moduleConfig.", "match.",
        "watchlist", "history.", "progress", "danmaku", "home.",
        "skipIntro.", "skipOutro.", "aether.",
    ]
    private static let defaultExact: Set<String> = [
        "catBase", "seekSeconds", "controlHide",
    ]

    static func makeBackup(includeSensitive: Bool = false) -> FengBackup {
        var backup = FengBackup()
        backup.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        for name in fileNames {
            if let data = try? Data(contentsOf: docsURL.appendingPathComponent(name)),
               let text = String(data: data, encoding: .utf8) {
                // 朋友原版细节：默认（不含敏感）导出时订阅 URL 去 query/
                // fragment/user/password，防 token 查询串随备份外泄；
                // 勾选含敏感才保留完整地址。模块内 subscriptionURL 同理。
                backup.files[name] = includeSensitive ? text : Self.stripURLSecrets(text, fileName: name)
            }
        }
        let all = UserDefaults.standard.dictionaryRepresentation()
        for (key, value) in all {
            guard defaultExact.contains(key)
                    || defaultPrefixes.contains(where: { key.hasPrefix($0) }) else { continue }
            if SecureStore.isSensitiveKey(key) { continue }  // 敏感值下面从 Keychain 取
            // F-08：默认不带敏感项（环境变量/Cookie/TMDB Key/模块配置凭据）
            if !includeSensitive,
               key.hasPrefix("env.custom.") || key.hasPrefix("cookie.")
               || key.hasPrefix("moduleConfig.")
               || key == "settings.tmdbKey" || key == "settings.danmakuBase"
               || key == "catBase" { continue }
            if let data = try? PropertyListSerialization.data(
                fromPropertyList: value, format: .binary, options: 0) {
                backup.defaults[key] = data.base64EncodedString()
            }
        }
        // Keychain 凭据仅勾选时打包（F-08 默认排除）
        for key in includeSensitive ? SecureStore.exportableKeys() : [] {
            if key == "emby.servers.v1" {
                if let data = SecureStore.getData(key),
                   let plist = try? PropertyListSerialization.data(
                       fromPropertyList: data, format: .binary, options: 0) {
                    backup.defaults[key] = plist.base64EncodedString()
                }
            } else if let value = SecureStore.get(key), !value.isEmpty,
                      let plist = try? PropertyListSerialization.data(
                          fromPropertyList: value, format: .binary, options: 0) {
                backup.defaults[key] = plist.base64EncodedString()
            }
        }
        return backup
    }

    /// 字段级剥订阅 URL 密钥（2号复核 P0）：只动 url/subscriptionURL/
    /// sourceURL/ext/icon 字段，绝不全文正则——模块 code 字符串里的 URL
    /// 被剥会吞转义引号、JSON 提前终止、恢复全丢。
    /// fail-closed：JSON 解析/再序列化失败回空数组 JSON，绝不回原文
    /// （原文可能带 token 查询串）；字段值解析不成 URL 直接剥掉该字段。
    static func stripURLSecrets(_ text: String, fileName: String) -> String {
        switch fileName {
        // library-layout 同剥（旧版原样导出，布局里若嵌 url/凭据键全漏）
        case "subscriptions.json", "modules.json", "library-layout.json": break
        default: return text
        }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8))
        else { return "[]" }
        // ext 整字段剥（2号复核）：ext 形态任意（裸 token/JSON 串/嵌套对象），
        // 无法核清凭据面，备份默认不带；恢复后模块 ext 为空、配置中心可重填。
        // url 类字段递归剥嵌套同名字段；路径内嵌 token（长 hex/UUID/
        // base64 段、token=/auth 段）整字段删，不只剥 query。
        // 键名拆段：-_. 与 camelCase 都切（accessToken/apiKey/sessionId
        // 不漏），整段匹配防 author/design 误杀
        func keyParts(_ key: String) -> [String] {
            var spaced = ""
            let chars = Array(key)
            for (i, ch) in chars.enumerated() {
                // camelCase + 缩略词边界：accessToken、JWTToken 都切开
                if ch.isUppercase, i > 0,
                   chars[i - 1].isLowercase || chars[i - 1].isNumber
                   || (chars[i - 1].isUppercase && i + 1 < chars.count
                       && chars[i + 1].isLowercase) {
                    spaced.append("-")
                }
                spaced.append(ch)
            }
            return spaced.lowercased()
                .split(whereSeparator: { "-_.".contains($0) }).map(String.init)
        }
        let credMarks: Set<String> = ["token", "auth", "secret", "password",
            "passwd", "pwd", "cookie", "credential", "credentials",
            "authorization", "authentication", "apikey", "accesskey",
            "privatekey", "session", "signature", "sign", "oauth", "jwt",
            "captcha", "otp", "passphrase", "verifycode"]
        let credCompounds: Set<String> = ["apikey", "accesskey",
            "privatekey", "accesstoken", "refreshtoken", "authtoken",
            "authkey", "sessionid", "sessionkey", "secretkey", "signkey",
            "xapikey", "jwttoken", "verifycode", "captchacode", "otpcode"]
        func keyIsCredential(_ key: String) -> Bool {
            let parts = keyParts(key)
            if parts.isEmpty { return false }
            // sign-in/sign-up 是登录页不是签名，不误杀
            if ["signin", "signup", "signout"].contains(parts.joined()) {
                return false
            }
            // 复数/数字后缀归一：tokens/secrets/token2/oauth2
            let norm = parts.map { p -> String in
                var q = p
                while q.last?.isNumber == true { q.removeLast() }
                // 只剥已知复数（tokens->token），access/pass 不剥尾 s，
                // 否则 accessKey 拆段后 pair [access,key] 对不上漏剥
                if q.hasSuffix("s"),
                   credMarks.contains(String(q.dropLast()))
                    || credCompounds.contains(String(q.dropLast()))
                    || q == "keys" {
                    q.removeLast()
                }
                return q
            }
            if credCompounds.contains(norm.joined()) { return true }
            // 相邻段组合：x-api-key（api+key）、api_key_id
            let pairs: Set<[String]> = [["api", "key"], ["access", "key"],
                ["private", "key"], ["sign", "value"], ["user", "code"]]
            for i in norm.indices.dropLast()
            where pairs.contains([norm[i], norm[i + 1]]) { return true }
            return norm.contains(where: { credMarks.contains($0) })
        }
        func pathHasToken(_ path: String) -> Bool {
            for seg in path.split(separator: "/").map(String.init) {
                // 段内形态 foo=token、token:abc、;token=值 都查键和值
                let pieces = seg.split(whereSeparator: { "=:;".contains($0) })
                    .map(String.init)
                if pieces.contains(where: keyIsCredential) {
                    return true
                }
                // 扩展名段：<32hex>.json / <token>.m3u8 剥扩展名再判
                var base = seg.lowercased()
                if let dot = seg.lastIndex(of: "."),
                   seg.distance(from: dot, to: seg.endIndex) <= 6 {
                    base = String(seg[..<dot]).lowercased()
                }
                if base.count >= 32,
                   base.range(of: "^[0-9a-f]{32,}$", options: .regularExpression) != nil
                    || base.range(of: "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$",
                                 options: .regularExpression) != nil
                    || (base.range(of: "^[a-z0-9_+\\-/=]+$", options: .regularExpression) != nil
                        && base.contains(where: \.isNumber)
                        && base.contains(where: \.isLetter)) {
                    return true
                }
                // JWT 段（eyJ…两点）整段删
                if seg.lowercased().hasPrefix("eyj"), seg.filter({ $0 == "." }).count == 2 {
                    return true
                }
            }
            return false
        }
        func clean(_ value: Any) -> Any {
            if var dict = value as? [String: Any] {
                for key in Array(dict.keys) {
                    if key.lowercased() == "ext" { dict.removeValue(forKey: key); continue }
                    // 嵌套凭据键整删（cookie/token/auth 等拆段命中，
                    // author/design 整段不误杀）
                    if keyIsCredential(key) {
                        dict.removeValue(forKey: key); continue
                    }
                    // url 类键全集（旧版只认 4 个，api/base/poster/link 等
                    // 带 token 查询串原样漏出）
                    if ["url", "subscriptionurl", "sourceurl", "icon",
                        "api", "apiurl", "base", "baseurl", "home", "homepage",
                        "poster", "cover", "link", "href", "src", "image",
                        "avatar", "logo", "endpoint", "host", "server",
                        "address", "downloadurl", "playurl", "streamurl"]
                        .contains(key.lowercased()) {
                        guard let raw = dict[key] as? String,
                              var c = URLComponents(string: raw),
                              !pathHasToken(c.path) else {
                            dict.removeValue(forKey: key); continue
                        }
                        c.query = nil; c.fragment = nil
                        c.user = nil; c.password = nil
                        if let v = c.string { dict[key] = v }
                        else { dict.removeValue(forKey: key) }
                        continue
                    }
                    dict[key] = clean(dict[key]!)
                }
                return dict
            }
            if let list = value as? [Any] { return list.map(clean) }
            return value
        }
        let cleaned = clean(obj)
        guard JSONSerialization.isValidJSONObject(cleaned),
              let data = try? JSONSerialization.data(
                withJSONObject: cleaned, options: [.sortedKeys]),
              let out = String(data: data, encoding: .utf8) else { return "[]" }
        return out
    }

    static func encode(_ backup: FengBackup) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(backup)
    }

    static func decode(_ data: Data) throws -> FengBackup {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let backup = try decoder.decode(FengBackup.self, from: data)
        guard backup.app == "Fengplayer" else {
            throw NSError(domain: "FengBackup", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "不是 Fengplayer 备份文件"])
        }
        guard backup.formatVersion == 1 else {
            throw NSError(domain: "FengBackup", code: 2,
                          userInfo: [NSLocalizedDescriptionKey:
                              "备份格式版本 \(backup.formatVersion) 不支持（只认 1）"])
        }
        return backup
    }

    /// 恢复前自动备份当前数据，返回回滚文件 URL
    static func snapshotCurrent() -> URL? {
        let stamp = Int(Date().timeIntervalSince1970)
        let url = docsURL.appendingPathComponent("pre-import-backup-\(stamp).json")
        // 本机回滚快照含凭据，不出设备
        guard let data = try? encode(makeBackup(includeSensitive: true)) else { return nil }
        do { try data.write(to: url, options: .atomic) } catch { return nil }
        // 只保留最近 3 份快照
        let items = ((try? FileManager.default.contentsOfDirectory(
            at: docsURL, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("pre-import-backup-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in items.dropFirst(3) {
            try? FileManager.default.removeItem(at: old)
        }
        return url
    }

    static var latestSnapshot: URL? {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: docsURL, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.lastPathComponent.hasPrefix("pre-import-backup-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }.first
    }

    /// 返回 (成功项数, 失败项描述)：据实报，不假成功。
    /// 白名单外键一律不写（防 cat.profile 等注入）。
    @discardableResult
    static func restore(_ backup: FengBackup, store: ModuleStore) -> (Int, [String]) {
        var written = 0
        var failures: [String] = []
        for (name, text) in backup.files {
            guard fileNames.contains(name) else {
                failures.append("跳过白名单外文件 \(name)")
                continue
            }
            do {
                try Data(text.utf8).write(to: docsURL.appendingPathComponent(name),
                                          options: .atomic)
                written += 1
            } catch {
                failures.append("写入 \(name) 失败：\(error.localizedDescription)")
            }
        }
        for (key, base64) in backup.defaults {
            guard defaultExact.contains(key)
                    || defaultPrefixes.contains(where: { key.hasPrefix($0) })
                    || SecureStore.isSensitiveKey(key) else {
                failures.append("跳过白名单外键 \(key)")
                continue
            }
            guard let data = Data(base64Encoded: base64),
                  let value = try? PropertyListSerialization.propertyList(
                    from: data, options: [], format: nil) else {
                failures.append("键 \(key) 数据损坏，已跳过")
                continue
            }
            if SecureStore.isSensitiveKey(key) {
                if key == "emby.servers.v1", let raw = value as? Data {
                    SecureStore.setData(raw, forKey: key)
                } else if let text = value as? String {
                    SecureStore.set(text, forKey: key)
                } else {
                    failures.append("键 \(key) 类型不对，已跳过")
                    continue
                }
            } else {
                UserDefaults.standard.set(value, forKey: key)
            }
            written += 1
        }
        store.load()
        return (written, failures)
    }
}

struct BackupView: View {
    @EnvironmentObject var store: ModuleStore
    @State private var exportURL: URL?
    @State private var showExportWarning = false
    @State private var includeSensitive = false
    @State private var showImporter = false
    @State private var pending: FengBackup?
    @State private var message: String?

    var body: some View {
        Form {
            Section("导出备份") {
                Text("打包订阅、模块开关与配置、环境变量、网盘 Cookie、播放历史、待看/收藏、TMDB Key 等设置为一个文件。")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle("包含敏感凭据（环境变量/Cookie/TMDB Key/Emby token）",
                       isOn: $includeSensitive)
                    .font(.footnote)
                Text("默认不包含，备份文件丢了也不漏凭据；换机恢复凭据才需要打开。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("导出备份文件") {
                    if includeSensitive { showExportWarning = true } else { makeExportFile() }
                }
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("分享 / 存到文件", systemImage: "square.and.arrow.up")
                    }
                }
            }
            Section("导入备份") {
                Button("从文件导入…") { showImporter = true }
                Text("导入先预览条数，确认后才恢复；恢复前会自动备份当前数据，可回滚。历史/待看恢复后重启 App 生效。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let snapshot = BackupService.latestSnapshot {
                    Button("回滚到导入前（\(snapshot.lastPathComponent)）", role: .destructive) {
                        if let data = try? Data(contentsOf: snapshot),
                           let backup = try? BackupService.decode(data) {
                            let (written, failures) = BackupService.restore(backup, store: store)
                            message = failures.isEmpty
                                ? "已回滚到导入前数据（\(written) 项）"
                                : "回滚部分失败（成功 \(written) 项）：\n" + failures.joined(separator: "\n")
                        } else {
                            message = "回滚文件读取失败"
                        }
                    }
                }
            }
        }
        .navigationTitle("备份与导入")
        .alert("备份含明文敏感值", isPresented: $showExportWarning) {
            Button("取消", role: .cancel) {}
            Button("继续导出") { makeExportFile() }
        } message: {
            Text("备份文件里环境变量、网盘 Cookie、TMDB Key 是明文，谁拿到文件谁就能用。只存到自己可信的位置，不要发给别人。")
        }
        .alert("提示", isPresented: Binding(get: { message != nil },
                                          set: { if !$0 { message = nil } })) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.json, .data]) { result in
            switch result {
            case .success(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    pending = try BackupService.decode(data)
                } catch {
                    message = "备份文件读不了：\(error.localizedDescription)"
                }
            case .failure(let error):
                message = "选择文件失败：\(error.localizedDescription)"
            }
        }
        .alert("确认恢复这份备份？",
               isPresented: Binding(get: { pending != nil },
                                    set: { if !$0 { pending = nil } })) {
            Button("取消", role: .cancel) { pending = nil }
            Button("恢复", role: .destructive) {
                if let pending {
                    let snapshot = BackupService.snapshotCurrent()
                    let (written, failures) = BackupService.restore(pending, store: store)
                    var text = failures.isEmpty
                        ? "已恢复（\(written) 项）。订阅/模块已生效，播放历史与待看重启 App 后生效；不满意可在本页回滚。"
                        : "恢复部分失败（成功 \(written) 项）：\n" + failures.joined(separator: "\n")
                    if snapshot == nil {
                        text += "\n注意：恢复前自动备份失败，本次无回滚点。"
                    }
                    message = text
                }
                pending = nil
            }
        } message: {
            Text((pending?.summaryLines ?? []).joined(separator: "\n")
                 + "\n恢复会覆盖当前同类数据，恢复前已自动备份可回滚。")
        }
    }

    private func makeExportFile() {
        do {
            let data = try BackupService.encode(BackupService.makeBackup(includeSensitive: includeSensitive))
            let stamp = Date().formatted(.dateTime.year().month().day().hour().minute())
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: " ", with: "_")
                .replacingOccurrences(of: ":", with: "")
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("Fengplayer备份-\(stamp).json")
            try data.write(to: url, options: .atomic)
            exportURL = url
            message = "备份已生成，点「分享 / 存到文件」保存"
        } catch {
            message = "导出失败：\(error.localizedDescription)"
        }
    }

}
