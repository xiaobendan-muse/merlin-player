import Foundation
import SwiftUI

/// 继续观看来源详情身份：豆瓣/TMDB 匹配源播放时历史记的是匹配源，
/// 不带 origin 点卡只能回匹配源详情、回不了原详情（五类续播断点）。
/// kind=douban（id=豆瓣条目 id）/ tmdb（id=TMDB id，mediaType=tv/movie，
/// poster 存 poster_path 原样供 TMDBItem 重建）。
struct HistoryOrigin: Codable, Hashable {
    var kind: String
    var id: String
    var title: String
    var poster: String?
    var ref: JSONValue?
    var mediaType: String?
}

struct HistoryEntry: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var poster: String?
    var date: Date
    var progressKey: String?
    var moduleId: String?
    var itemId: String?
    var itemRef: JSONValue?
    var origin: HistoryOrigin?
    /// 稳定集身份（Emby 集 Id / 猫源集 key）：progressKey 末段集序会随
    /// 季/线路列表顺序变化漂移，定位优先认它，集序只作旧记录兜底
    var resumeEpisodeId: String?
}

@MainActor
final class HistoryStore: ObservableObject {
    static let shared = HistoryStore()
    @Published var entries: [HistoryEntry] = []
    private let key = "history.entries.v1"
    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([HistoryEntry].self, from: data) {
            // 存量封面可能带 api_key/token，先洗再用（备份导出也不带 token 出门）
            entries = list.map { var e = $0; e.poster = Self.scrub(e.poster); return e }
        }
    }
    /// 封面 URL 剥敏感查询参数（Emby api_key 等）
    static func scrub(_ urlString: String?) -> String? {
        guard let urlString, var comps = URLComponents(string: urlString),
              let items = comps.queryItems,
              items.contains(where: { ["api_key", "token", "access_token"].contains($0.name.lowercased()) })
        else { return urlString }
        comps.queryItems = items.filter {
            !["api_key", "token", "access_token"].contains($0.name.lowercased())
        }
        if comps.queryItems?.isEmpty == true { comps.queryItems = nil }
        return comps.string ?? urlString
    }
    func record(id: String, title: String, poster: String?, progressKey: String?, moduleId: String? = nil, itemId: String? = nil, itemRef: JSONValue? = nil,
                origin: HistoryOrigin? = nil, clearOrigin: Bool = false, resumeEpisodeId: String? = nil) {
        // 新记录 poster 为空（detail 没回图/folder 型合成条目）时保留旧图，
        // 旧版直接覆盖，继续观看越播越没图
        let keptPoster = (poster?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? Self.scrub(poster) : entries.first { $0.id == id }?.poster
        // 只按 id 去重：normTitle 同名不同片/季/源不许误删历史（4号必修），
        // 同片合并只在 mergedEntries 显示层做
        let old = entries.first { $0.id == id }
        entries.removeAll { $0.id == id }
        entries.insert(HistoryEntry(id: id, title: title, poster: keptPoster,
                                   date: Date(), progressKey: progressKey, moduleId: moduleId, itemId: itemId, itemRef: itemRef,
                                   origin: clearOrigin ? nil : (origin ?? old?.origin),
                                   resumeEpisodeId: resumeEpisodeId ?? old?.resumeEpisodeId), at: 0)
        entries = Array(entries.prefix(100))
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
    static func normTitle(_ t: String) -> String {
        var v = t.lowercased()
        // 季号进归一键（第1/2季不误合并），集号段整段剥（纯数字集名也合并）
        var season = ""
        if let r = v.range(of: #"第(\d{1,2})季"#, options: .regularExpression) {
            season = "s" + v[r].filter { $0.isNumber }
        }
        if let r = v.range(of: "·") { v = String(v[..<r.lowerBound]) }
        for sep in ["第", " ep"] {
            if let r = v.range(of: sep) { v = String(v[..<r.lowerBound]) }
        }
        return v.components(separatedBy: CharacterSet.alphanumerics.inverted).joined() + season
    }
    /// 同片合并组：组内按最近观看排序，组间按胜出条时间排序
    var mergedGroups: [[HistoryEntry]] {
        var groups: [String: [HistoryEntry]] = [:]
        for e in entries { groups[Self.normTitle(e.title), default: []].append(e) }
        return groups.values
            .map { $0.sorted { $0.date > $1.date } }
            .sorted { ($0.first?.date ?? .distantPast) > ($1.first?.date ?? .distantPast) }
    }
    /// 存量同片多条合并显示：取最近看的一条（重看/新集不被旧大进度盖）
    var mergedEntries: [HistoryEntry] { mergedGroups.compactMap(\.first) }
    /// 胜出条来源已删/停用时回落同组下一条可播的，不留死卡；
    /// 全组不可播才显胜出条（明说旧记录无来源）
    func mergedEntries(playable: (HistoryEntry) -> Bool) -> [HistoryEntry] {
        mergedGroups.compactMap { group in
            group.first(where: playable) ?? group.first
        }
    }
    func remove(_ e: HistoryEntry) {
        entries.removeAll { $0.id == e.id }
        persist()
    }
    /// 合并卡删除删整组：只删胜出条同名旧条会立刻回落冒出来，
    /// 用户删了等于没删
    func removeMerged(_ e: HistoryEntry) {
        // 删组不连带同组：只删这一条，同组其他来源保留（用户2026-12-22定）
        entries.removeAll { $0.id == e.id }
        persist()
    }
    private func persist() {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
    /// 猫源/Emby progressKey 末段是集序（cat|…|flag|集序、emby|…|集序），
    /// 继续观看带入时按它定位集，不靠扫进度表猜最近集
    func resumeEpisodeIndex(_ e: HistoryEntry) -> Int? {
        guard let k = e.progressKey,
              k.hasPrefix("cat|") || k.hasPrefix("emby|"),
              let last = k.split(separator: "|").last,
              let idx = Int(last), idx >= 0 else { return nil }
        return idx
    }
    /// 真进度比例：只认落盘总时长，没有就不显进度条、不估算
    func progressFraction(_ e: HistoryEntry) -> Double? {
        guard let s = progressSeconds(e), s > 0,
              let durs = UserDefaults.standard.dictionary(forKey: "progress.durations") as? [String: Int]
        else { return nil }
        if let k = e.progressKey, let d = durs[k], d > 0 {
            return min(1, Double(s) / Double(d))
        }
        return nil
    }
    /// 续播种子只认 progressKey 精确命中（同片同集）：exact 对不上
    /// （旧 key 形态/剧级 key/无 key）一律回 0，绝不前缀兜底——
    /// 前缀候选是别的集（取集序最大）甚至别的片的秒数，种子过去
    /// 就串集。force/resumeKey 定位与起播不依赖秒数，带 0 进详情
    /// 仍定位原集强制起播，播放器按本集 key 自读落盘进度；
    /// 关「记住进度」时 exact 命中的秒数仍经 force 通道带入不被吞。
    /// 首页继续观看与历史记录的猫源/Emby/模块详情共用此一机制。
    /// nonisolated：只读 UserDefaults 与入参、不碰实例状态，
    /// HistoryRouter.destination 等 nonisolated 同步上下文可直接调
    nonisolated func exactProgressSeconds(_ e: HistoryEntry) -> Int {
        guard let k = e.progressKey,
              let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress)
                as? [String: Int],
              let exact = dict[k], exact > 0 else { return 0 }
        return exact
    }
    /// 仅供继续观看卡显示「看到 mm:ss」/进度条：旧记录剧级 key
    /// 前缀兜底取集序最大一条。显示可兜底，续播种子不许用它
    /// （见 exactProgressSeconds），两条路不许再合并。
    func progressSeconds(_ e: HistoryEntry) -> Int? {
        guard let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int]
        else { return nil }
        if let k = e.progressKey {
            if let exact = dict[k] { return exact }
            // 旧记录只存到剧级 key（猫源缺 flag/集序），保存 key 是它的下级：取集序最大的一条兜底
            let candidates = dict.filter { $0.key.hasPrefix(k + "|") }
            if let best = candidates.max(by: {
                (Int($0.key.split(separator: "|").last ?? "") ?? -1, $0.value)
                    < (Int($1.key.split(separator: "|").last ?? "") ?? -1, $1.value)
            }) { return best.value }
            return nil
        }
        // 旧 Emby 记录 progressKey 为 nil，id 形如 emby|<itemId>，保存 key 形如 emby|<serverId>|<itemId>|<集序>
        if e.id.hasPrefix("emby|") {
            let itemId = String(e.id.dropFirst("emby|".count))
            let candidates = dict.filter {
                let parts = $0.key.split(separator: "|").map(String.init)
                return parts.count >= 4 && parts.first == "emby" && parts[parts.count - 2] == itemId
            }
            return candidates.max(by: { $0.value < $1.value })?.value
        }
        return nil
    }
}

// 续播写盘门控：起播追赶期（从 0 推进、seek 未落地）小值不许覆盖已存进度。
// 同 key 首次倒退写记时，60 秒内拦；超时放行（用户手动拖回重看）。落地后正常写。
enum ProgressGate {
    private static var firstBackward: [String: Date] = [:]
    static func shouldWrite(key: String, t: Int) -> Bool {
        let saved = (UserDefaults.standard.dictionary(forKey: SettingsKey.progress)
                     as? [String: Int] ?? [:])[key] ?? 0
        guard saved > 5, t < saved - 2 else { firstBackward[key] = nil; return true }
        if let since = firstBackward[key] {
            if Date().timeIntervalSince(since) > 60 { return true }
            return false
        }
        firstBackward[key] = Date()
        return false
    }
}

/// 继续观看/历史记录共用路由：origin（豆瓣/TMDB）优先回原详情并带
/// resumeKey+exact 秒数+force；无 origin 按猫源/Emby/源回各自详情。
/// 两处入口共用一份，不许再各写一套漂移。
enum HistoryRouter {
    static func playable(_ e: HistoryEntry, modules: [JSModule],
                         isEnabled: (JSModule) -> Bool,
                         embyServers: [EmbyServer], catBase: String) -> Bool {
        if let origin = e.origin {
            if origin.kind == "tmdb" { return Int(origin.id) != nil }
            if origin.kind == "douban" {
                return modules.contains { $0.id == "lab.douban-discover" && isEnabled($0) }
            }
        }
        guard let mid = e.moduleId, e.itemId != nil else { return false }
        if mid.hasPrefix("cat|") {
            return CatSite.fromHistory(moduleId: mid, currentBase: catBase) != nil
        }
        if mid.hasPrefix("emby|") {
            return embyServers.contains { "emby|" + $0.id == mid }
        }
        return modules.contains { $0.id == mid && isEnabled($0) }
    }

    @ViewBuilder
    static func destination(_ e: HistoryEntry, modules: [JSModule],
                            isEnabled: (JSModule) -> Bool,
                            embyServers: [EmbyServer], catBase: String) -> some View {
        let store = HistoryStore.shared
        if let origin = e.origin, origin.kind == "tmdb", let tid = Int(origin.id) {
            TMDBDetailView(item: {
                var it = TMDBItem(id: tid, media_type: origin.mediaType)
                if origin.mediaType == "tv" { it.name = origin.title } else { it.title = origin.title }
                it.poster_path = origin.poster
                return it
            }(), resumeKey: e.progressKey,
               resumeSeconds: store.exactProgressSeconds(e), forcePlay: true)
        } else if let origin = e.origin, origin.kind == "douban",
                  let m = modules.first(where: { $0.id == "lab.douban-discover" }), isEnabled(m) {
            DetailView(module: m, item: {
                var it = Item(id: origin.id, title: origin.title, poster: origin.poster ?? e.poster)
                it.ref = origin.ref
                return it
            }(), resumeKey: e.progressKey, resumeSeconds: store.exactProgressSeconds(e))
        } else if let mid = e.moduleId, mid.hasPrefix("cat|"), let iid = e.itemId,
                  let rec = CatSite.fromHistory(moduleId: mid, currentBase: catBase) {
            CatDetailView(base: rec.base, site: rec.site,
                          item: CatItem(vod_id: iid, vod_name: e.title, vod_pic: e.poster, vod_remarks: nil, vod_year: nil, vod_content: nil, vod_play_from: nil, vod_play_url: nil),
                          resumeKey: e.progressKey,
                          resumeSeconds: store.exactProgressSeconds(e),
                          forcePlay: true,
                          resumeEpisodeId: e.resumeEpisodeId)
        } else if let mid = e.moduleId, mid.hasPrefix("emby|"), let iid = e.itemId,
                  let server = embyServers.first(where: { "emby|" + $0.id == mid }) {
            EmbyDetailView(server: server,
                           item: EmbyItem(Id: iid, Name: e.title,
                                          type: { if case .string(let t)? = e.itemRef { return t }; return nil }()),
                           resumeKey: e.progressKey,
                           resumeSeconds: store.exactProgressSeconds(e),
                           forcePlay: true,
                           resumeEpisodeId: e.resumeEpisodeId)
        } else if let mid = e.moduleId, let iid = e.itemId,
                  let m = modules.first(where: { $0.id == mid }), isEnabled(m) {
            DetailView(module: m, item: { var it = Item(id: iid, title: e.title, poster: e.poster); it.ref = e.itemRef; return it }(),
                       resumeKey: e.progressKey, resumeSeconds: store.exactProgressSeconds(e))
        } else {
            Text("旧记录无来源，重新播放一次即可续播").foregroundStyle(.secondary)
        }
    }
}

struct HistoryView: View {
    @ObservedObject var store = HistoryStore.shared
    @EnvironmentObject var modules: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @AppStorage("catBase") private var catBase = ""
    private func playable(_ e: HistoryEntry) -> Bool {
        HistoryRouter.playable(e, modules: modules.modules,
                               isEnabled: { modules.isModuleEnabled($0) },
                               embyServers: embyStore.servers, catBase: catBase)
    }
    var body: some View {
        List {
            ForEach(store.mergedEntries(playable: playable)) { e in
            if playable(e) {
                NavigationLink {
                    HistoryRouter.destination(e, modules: modules.modules,
                                              isEnabled: { modules.isModuleEnabled($0) },
                                              embyServers: embyStore.servers, catBase: catBase)
                } label: { row(e) }
            } else { row(e) }
            }
            .onDelete { offsets in
                let merged = store.mergedEntries(playable: playable)
                for i in offsets where merged.indices.contains(i) { store.removeMerged(merged[i]) }
            }
        }
        .overlay {
            if store.entries.isEmpty {
                Text("还没有观看记录").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("历史记录")
        .navigationBarTitleDisplayMode(.inline)
    }
    @ViewBuilder private func row(_ e: HistoryEntry) -> some View {
        HStack(spacing: 12) {
            PosterImage(urlString: e.poster,
                        module: e.moduleId.flatMap { mid in modules.modules.first { $0.id == mid } },
                        baseURL: (e.moduleId?.hasPrefix("cat|") == true) ? catBase : nil)
                .frame(width: 46, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
            VStack(alignment: .leading, spacing: 4) {
                Text(e.title).font(.subheadline.bold()).lineLimit(2)
                Text(e.date, style: .relative).font(.caption).foregroundStyle(.secondary)
                if let s = store.progressSeconds(e), s > 0 {
                    Text("看到 \(s / 60):\(String(format: "%02d", s % 60))")
                        .font(.caption).foregroundStyle(Theme.accent)
                }
            }
        }
    }
}
