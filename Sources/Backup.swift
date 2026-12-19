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
        "catBase", "seekSeconds", "controlHide", "showShortcuts",
    ]

    static func makeBackup() -> FengBackup {
        var backup = FengBackup()
        backup.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        for name in fileNames {
            if let data = try? Data(contentsOf: docsURL.appendingPathComponent(name)),
               let text = String(data: data, encoding: .utf8) {
                backup.files[name] = text
            }
        }
        let all = UserDefaults.standard.dictionaryRepresentation()
        for (key, value) in all {
            guard defaultExact.contains(key)
                    || defaultPrefixes.contains(where: { key.hasPrefix($0) }) else { continue }
            if let data = try? PropertyListSerialization.data(
                fromPropertyList: value, format: .binary, options: 0) {
                backup.defaults[key] = data.base64EncodedString()
            }
        }
        return backup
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
        return backup
    }

    /// 恢复前自动备份当前数据，返回回滚文件 URL
    static func snapshotCurrent() -> URL? {
        let stamp = Int(Date().timeIntervalSince1970)
        let url = docsURL.appendingPathComponent("pre-import-backup-\(stamp).json")
        guard let data = try? encode(makeBackup()) else { return nil }
        try? data.write(to: url, options: .atomic)
        return url
    }

    static var latestSnapshot: URL? {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: docsURL, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.lastPathComponent.hasPrefix("pre-import-backup-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }.first
    }

    static func restore(_ backup: FengBackup, store: ModuleStore) {
        for (name, text) in backup.files where fileNames.contains(name) {
            try? Data(text.utf8).write(to: docsURL.appendingPathComponent(name),
                                       options: .atomic)
        }
        for (key, base64) in backup.defaults {
            guard let data = Data(base64Encoded: base64),
                  let value = try? PropertyListSerialization.propertyList(
                    from: data, options: [], format: nil) else { continue }
            UserDefaults.standard.set(value, forKey: key)
        }
        store.load()
    }
}

struct BackupView: View {
    @EnvironmentObject var store: ModuleStore
    @State private var exportURL: URL?
    @State private var showExportWarning = false
    @State private var showImporter = false
    @State private var pending: FengBackup?
    @State private var message: String?
    @State private var clipboardBusy = false

    var body: some View {
        Form {
            Section("导出备份") {
                Text("打包订阅、模块开关与配置、环境变量、网盘 Cookie、播放历史、待看/收藏、TMDB Key 等设置为一个文件。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("导出备份文件") { showExportWarning = true }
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
                            BackupService.restore(backup, store: store)
                            message = "已回滚到导入前数据"
                        } else {
                            message = "回滚文件读取失败"
                        }
                    }
                }
            }
            Section("剪贴板导入") {
                Button(clipboardBusy ? "导入中…" : "识别剪贴板里的订阅链接并导入") {
                    importFromClipboard()
                }
                .disabled(clipboardBusy)
                Text("复制订阅/模块链接后点这里，自动识别第一个 http(s) 链接导入。")
                    .font(.footnote).foregroundStyle(.secondary)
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
                    _ = BackupService.snapshotCurrent()
                    BackupService.restore(pending, store: store)
                    message = "已恢复。订阅/模块已生效，播放历史与待看重启 App 后生效；不满意可在本页回滚。"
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
            let data = try BackupService.encode(BackupService.makeBackup())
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

    private func importFromClipboard() {
        guard let text = UIPasteboard.general.string,
              let range = text.range(of: #"https?://[^\s"'<>]+"#,
                                     options: .regularExpression) else {
            message = "剪贴板里没有 http(s) 链接"
            return
        }
        let link = String(text[range])
        clipboardBusy = true
        Task {
            do {
                let result = try await store.importURL(link)
                message = result.summary
            } catch {
                message = "导入失败：\(error.localizedDescription)"
            }
            clipboardBusy = false
        }
    }
}
