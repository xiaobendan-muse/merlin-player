import Foundation
import Combine

struct ModuleImportResult {
    var title: String
    var isSubscription = false
    var installed = 0
    var updated = 0
    var removed = 0
    var skipped: [String] = []
    var failures: [String] = []
    /// 一行计数（正常更新 toast 用）：跳过同版/旧版是正常态，
    /// 只报个数，绝不逐条列名（0.3.122 用户令：正常不要弹窗，
    /// 截图新增 0 跳过 147 全正常还弹大窗逐条列跳过项）。
    var briefSummary: String {
        var parts = ["\(title)：新增 \(installed) 个"]
        if updated > 0 { parts.append("更新 \(updated) 个") }
        if removed > 0 { parts.append("移除 \(removed) 个") }
        if !skipped.isEmpty { parts.append("跳过旧版/同版 \(skipped.count) 个") }
        if !failures.isEmpty { parts.append("失败 \(failures.count) 个") }
        return parts.joined(separator: "，")
    }
    /// 异常弹窗用：计数 + 只列失败项，跳过项不列。
    var summary: String {
        var text = briefSummary
        if !failures.isEmpty {
            text += "\n失败 \(failures.count) 个（旧版保留）：\n" + failures.joined(separator: "\n")
        }
        return text
    }
    var hasFailure: Bool { !failures.isEmpty }
}

/// 订阅更新结果（0.3.122）：正常只 toast 一行计数，异常才弹窗。
/// hasFailure 含部分失败与清单身份变化；抛错路径仍是异常弹窗。
struct SubscriptionUpdateOutcome {
    var message: String
    var hasFailure: Bool
}

@MainActor
final class ModuleStore: ObservableObject {
    @Published var modules: [JSModule] = [] {
        didSet { groupedCache = nil }
    }
    private var groupedCache: [String: [JSModule]]?
    // 批量落盘（0.3.120 卡死修）：更新 147 源逐个 upsert 都 save()
    // 全量编码 338 模块含代码+复制备份槽，主线程堵死。批量期间
    // 只记脏，结束一次落盘。
    private var saveBatchDepth = 0
    private var saveDirty = false
    func beginSaveBatch() { saveBatchDepth += 1 }
    func endSaveBatch() {
        saveBatchDepth = max(0, saveBatchDepth - 1)
        if saveBatchDepth == 0, saveDirty { saveDirty = false; save() }
    }
    @Published var subscriptions: [SubscriptionRecord] = []
    @Published var importProgress: String?
    /// 数据文件损坏且备份也救不回时置位，界面提示用户（不静默当空覆盖，P0-6）
    @Published var dataWarning: String?
    private var importing = false
    /// 健康探活在飞集合（节流+防重复并发打站）
    private var probingIds: Set<String> = []
    private let key = "modules.v1"
    private var docsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    private var fileURL: URL { docsURL.appendingPathComponent("modules.json") }
    private var subscriptionsURL: URL { docsURL.appendingPathComponent("subscriptions.json") }

    init() { load() }

    // MARK: 安全落盘（双槽备份 + 损坏保留原文件，P0-6）

    private func loadJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        let fm = FileManager.default
        let bak = url.appendingPathExtension("bak")
        if let data = try? Data(contentsOf: url),
           let value = try? JSONDecoder().decode(type, from: data) {
            return value
        }
        // 主文件坏/缺：试备份槽，救回后回写主文件
        if let data = try? Data(contentsOf: bak),
           let value = try? JSONDecoder().decode(type, from: data) {
            try? data.write(to: url, options: .atomic)
            return value
        }
        // 两槽都救不回且文件存在：把坏文件改名保留，绝不静默覆盖
        if fm.fileExists(atPath: url.path) {
            let stamp = Int(Date().timeIntervalSince1970)
            let kept = url.appendingPathExtension("corrupt-\(stamp)")
            try? fm.moveItem(at: url, to: kept)
            dataWarning = "数据文件 \(url.lastPathComponent) 损坏，已保留为 \(kept.lastPathComponent)，本次以空数据启动。可从备份恢复。"
        }
        return nil
    }

    private func saveJSON<T: Encodable>(_ value: T, to url: URL) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        let fm = FileManager.default
        let bak = url.appendingPathExtension("bak")
        // 先把现行主文件复制到备份槽，再原子替换主文件
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: bak)
            try? fm.copyItem(at: url, to: bak)
        }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            dataWarning = "保存 \(url.lastPathComponent) 失败：\(error.localizedDescription)"
        }
    }

    func load() {
        if let list = loadJSON([JSModule].self, from: fileURL) {
            modules = list
        } else if let data = UserDefaults.standard.data(forKey: key),
                  let list = try? JSONDecoder().decode([JSModule].self, from: data) {
            // 旧版 UserDefaults 迁移后删旧键，防删模块后旧数据复活
            modules = list; save()
            UserDefaults.standard.removeObject(forKey: key)
        }
        subscriptions = loadJSON([SubscriptionRecord].self, from: subscriptionsURL) ?? []
        migrateSubscriptions()
        migrateEnvGrantsAndCredentials()
        installBuiltinDouban()
    }
    /// 存量授权账迁移（0.3.115/116）：nil 账按现请求建账、非 nil 但无
    /// 来源指纹的旧账（0.3.113/114 首装自动全授权/点选整账建账，未逐键
    /// 确认）同给 30 天期限，到期未逐键确认即停注入，不无期限全放行；
    /// 空账只补绑来源指纹。移回凭据指向已删订阅的当场清掉，
    /// 不让模块永远移不回、也不让同 id 新订阅冒领旧凭据。
    private func migrateEnvGrantsAndCredentials() {
        var changed = false
        let liveSubIds = Set(subscriptions.map { $0.id })
        for i in modules.indices {
            if modules[i].envGrants == nil {
                let denied = Set(modules[i].envDenied ?? [])
                modules[i].envGrants = EnvAccess.requests(module: modules[i])
                    .map { $0.canonical }
                    .filter { !denied.contains($0) }
                modules[i].envGrantsExpireAt = Date().addingTimeInterval(
                    Double(EnvAccess.legacyGrantDays) * 86400)
                modules[i].envGrantsConfirmed = []
                modules[i].envGrantOrigin =
                    EnvAccess.originFingerprint(module: modules[i])
                changed = true
            } else if modules[i].envGrantOrigin == nil {
                // 非 nil 旧账同样是存量：有键未确认就给期限，不许因
                // 0.3.113 已建账而无期限；空账无可放行，只绑来源
                if !(modules[i].envGrants ?? []).isEmpty,
                   modules[i].envGrantsExpireAt == nil {
                    modules[i].envGrantsExpireAt = Date()
                        .addingTimeInterval(
                            Double(EnvAccess.legacyGrantDays) * 86400)
                    if modules[i].envGrantsConfirmed == nil {
                        modules[i].envGrantsConfirmed = []
                    }
                }
                modules[i].envGrantOrigin =
                    EnvAccess.originFingerprint(module: modules[i])
                changed = true
            }
            if let origin = modules[i].detachedFromSubscriptionId,
               !liveSubIds.contains(origin) {
                modules[i].detachedFromSubscriptionId = nil
                changed = true
            }
            if modules[i].subscriptionId == nil,
               modules[i].manuallyAttached == true {
                modules[i].manuallyAttached = nil
                changed = true
            }
        }
        if changed { save() }
    }
    /// 内置豆瓣发现（大老板定：打开就能用）：包内脚本首启装入，
    /// 已有同 id 不覆盖用户版；删掉后下次启动会再装（内置件口径）。
    private func installBuiltinDouban() {
        guard let url = Bundle.main.url(forResource: "douban-discover", withExtension: "js"),
              let code = try? String(contentsOf: url, encoding: .utf8) else { return }
        // 内置件随 App 升级覆盖旧版（旧版只首装不覆盖，分类/详情修复到不了存量）
        if let i = modules.firstIndex(where: { $0.id == "lab.douban-discover" }) {
            guard modules[i].sourceURL == nil,
                  Self.compareVersions(modules[i].version, "1.1.2") < 0 else { return }
            modules[i].code = code
            modules[i].version = "1.1.2"
            save()
            return
        }
        modules.append(JSModule(
            id: "lab.douban-discover", name: "豆瓣发现", version: "1.1.2",
            icon: nil, code: code, sourceURL: nil,
            capabilities: ["home", "category", "detail"],
            supportSections: true, supportSearch: false,
            envGrants: [], envGrantOrigin: "local"))
        save()
    }
    private func save() {
        if saveBatchDepth > 0 { saveDirty = true; return }
        saveJSON(modules, to: fileURL)
    }
    /// 文件夹里的源拖到媒体库外层：解除订阅归属成独立模块。
    /// 移回凭据只给真成员铸：手动移入/直链不一致的外来模块 detach
    /// 不许洗白成原属成员（旧版 detach 一律铸凭据+清手动标记，
    /// attach 回去就变真成员，订阅同步删除能删源清数据）。
    func detachModule(_ id: String) {
        guard let i = modules.firstIndex(where: { $0.id == id }) else { return }
        if let sid = modules[i].subscriptionId, !sid.isEmpty,
           subscriptions.contains(where: { $0.id == sid }),
           !isForeign(modules[i], inSubscription: sid) {
            modules[i].detachedFromSubscriptionId = sid
        } else if modules[i].subscriptionId != nil {
            // 外来模块移出：不铸凭据；旧凭据若指别的订阅保留原样
            if modules[i].detachedFromSubscriptionId
                == modules[i].subscriptionId {
                modules[i].detachedFromSubscriptionId = nil
            }
        }
        modules[i].subscriptionId = nil
        modules[i].manuallyAttached = nil
        save()
    }
    /// 移回合格目标：有凭据只许原属订阅（原属被禁用也列：移回后随
    /// 订阅禁用，不卡死、不必清凭据洗白）；无凭据任意启用订阅可移，
    /// 打手动移入标记，更新同步删除时只解除不删。
    func attachTargets(for module: JSModule) -> [SubscriptionRecord] {
        if let origin = module.detachedFromSubscriptionId {
            return subscriptions.filter { $0.id == origin }
        }
        return subscriptions.filter { $0.enabled }
    }
    /// 移出的源移回文件夹：验归属——已在某订阅里的不许直移（先 detach）、
    /// 有凭据只回原属、无凭据只进启用订阅。原直链不覆盖：存量误移模块
    /// 的 subscriptionURL 是来源证据，覆盖掉就洗白成目标订阅成员。
    @discardableResult
    func attachModule(_ id: String, toSubscription subId: String) -> Bool {
        guard let sub = subscriptions.first(where: { $0.id == subId }),
              let i = modules.firstIndex(where: { $0.id == id })
        else { return false }
        // 已归属现存订阅：拒绝直移，防绕过 detach 凭据校验换文件夹
        if let current = modules[i].subscriptionId, !current.isEmpty,
           subscriptions.contains(where: { $0.id == current }) {
            return false
        }
        if let origin = modules[i].detachedFromSubscriptionId {
            guard origin == subId else { return false }
            modules[i].manuallyAttached = nil
        } else {
            guard sub.enabled else { return false }
            modules[i].manuallyAttached = true
        }
        modules[i].detachedFromSubscriptionId = nil
        modules[i].subscriptionId = subId
        modules[i].subscriptionName = sub.name
        if (modules[i].subscriptionURL ?? "").isEmpty, let url = sub.url {
            modules[i].subscriptionURL = url
        }
        save()
        return true
    }
    /// 外来模块判定（手动移入/凭据原属≠本订阅/存量误移的直链不一致）：
    /// 订阅更新同步删除与删订阅时只解除归属，永不删源清数据。
    private func isForeign(_ m: JSModule, inSubscription subId: String) -> Bool {
        if m.manuallyAttached == true { return true }
        if let origin = m.detachedFromSubscriptionId, origin != subId { return true }
        if let mURL = m.subscriptionURL, !mURL.isEmpty,
           let subURL = subscriptions.first(where: { $0.id == subId })?.url,
           !subURL.isEmpty, mURL != subURL { return true }
        return false
    }
    /// 同步删除：清单外本订阅模块删源清数据；外来模块只解除归属保留。
    /// 返回真删除数。
    @discardableResult
    private func pruneSubscriptionModules(subId: String,
                                          presentIds: Set<String>) -> Int {
        var removed = 0
        var kept: [JSModule] = []
        for m in modules {
            guard m.subscriptionId == subId, !presentIds.contains(m.id) else {
                kept.append(m); continue
            }
            if isForeign(m, inSubscription: subId) {
                var detached = m
                detached.subscriptionId = nil
                detached.manuallyAttached = nil
                // 凭据指本订阅的外来件（直链不一致）：凭据随解除清掉，
                // 不留指向本订阅的假原属
                if detached.detachedFromSubscriptionId == subId {
                    detached.detachedFromSubscriptionId = nil
                }
                kept.append(detached)
            } else {
                cleanupModuleData(m)
                removed += 1
            }
        }
        modules = kept
        return removed
    }
    /// 逐模块变量授权开关（环境变量页点选）：点选只确认这一键，
    /// 不连带清整账存量期限（其余存量键到期仍停）；来源已变（指纹
    /// 对不上）先清旧账再记本次点选。nil/未迁移旧账不整账放行。
    func setEnvGrant(moduleId: String, canonical: String, granted: Bool) {
        guard let i = modules.firstIndex(where: { $0.id == moduleId }) else { return }
        let origin = EnvAccess.originFingerprint(module: modules[i])
        if modules[i].envGrants == nil
            || (modules[i].envGrantOrigin == nil
                && !(modules[i].envGrants ?? []).isEmpty
                && modules[i].envGrantsExpireAt == nil)
            || (modules[i].envGrantOrigin != nil
                && modules[i].envGrantOrigin != origin) {
            modules[i].envGrants = []
            modules[i].envGrantsConfirmed = []
            modules[i].envGrantsExpireAt = nil
        }
        var grants = Set(modules[i].envGrants ?? [])
        var denied = Set(modules[i].envDenied ?? [])
        var confirmed = Set(modules[i].envGrantsConfirmed ?? [])
        if granted {
            grants.insert(canonical); denied.remove(canonical)
            confirmed.insert(canonical)
        } else {
            grants.remove(canonical); denied.insert(canonical)
            confirmed.remove(canonical)
        }
        modules[i].envGrants = grants.sorted()
        modules[i].envDenied = denied.sorted()
        modules[i].envGrantsConfirmed = confirmed.sorted()
        // 存量键全确认完才清期限；只确认一键时期限保留管其余键
        if grants.isSubset(of: confirmed) {
            modules[i].envGrantsExpireAt = nil
        }
        modules[i].envGrantOrigin = origin
        save()
    }
    private func saveSubscriptions() { saveJSON(subscriptions, to: subscriptionsURL) }

    // MARK: 订阅记录

    /// 存量迁移：按模块现成的 subscriptionId 分组补订阅记录，不用重导。
    private func migrateSubscriptions() {
        var changed = false
        var nextOrder = (subscriptions.map { $0.sortOrder }.max() ?? -1) + 1
        for m in modules {
            guard let subId = m.subscriptionId, !subId.isEmpty,
                  !subscriptions.contains(where: { $0.id == subId }) else { continue }
            subscriptions.append(SubscriptionRecord(
                id: subId,
                name: m.subscriptionName ?? "订阅",
                url: m.subscriptionURL,
                enabled: true, updatedAt: nil, lastError: nil, sortOrder: nextOrder))
            nextOrder += 1
            changed = true
        }
        // 补齐已有记录缺失的 url
        for i in subscriptions.indices where subscriptions[i].url == nil {
            if let url = modules.first(where: { $0.subscriptionId == subscriptions[i].id })?.subscriptionURL {
                subscriptions[i].url = url
                changed = true
            }
        }
        subscriptions.sort { $0.sortOrder < $1.sortOrder }
        if changed { saveSubscriptions() }
    }

    func modules(in sub: SubscriptionRecord) -> [JSModule] {
        // 分组缓存（338 源页每 body 对每订阅全表 filter 是重复计算）
        if groupedCache == nil {
            groupedCache = Dictionary(grouping: modules) { $0.subscriptionId ?? "" }
        }
        return groupedCache?[sub.id] ?? []
    }
    /// 不属于任何订阅的散装模块
    var looseModules: [JSModule] {
        modules.filter { m in
            guard let subId = m.subscriptionId, !subId.isEmpty else { return true }
            return !subscriptions.contains { $0.id == subId }
        }
    }
    func subscription(for module: JSModule) -> SubscriptionRecord? {
        guard let subId = module.subscriptionId else { return nil }
        return subscriptions.first { $0.id == subId }
    }
    func isModuleEnabled(_ m: JSModule) -> Bool {
        guard m.isEnabled else { return false }
        // 换源/删订阅留下的孤儿（subscriptionId 指向不存在的订阅）判停用：
        // 旧版查不到订阅就当散装启用，来源已没了还进搜索/媒体库。
        // 管理页 looseModules 仍可见，可 detach 成散装或移回恢复。
        if let subId = m.subscriptionId, !subId.isEmpty {
            guard let sub = subscriptions.first(where: { $0.id == subId })
            else { return false }
            if !sub.enabled { return false }
        }
        return true
    }
    /// 参与搜索/展示的模块（订阅关或模块关都不进）
    var enabledModules: [JSModule] { modules.filter { isModuleEnabled($0) } }

    func setSubscriptionEnabled(_ id: String, _ on: Bool) {
        guard let i = subscriptions.firstIndex(where: { $0.id == id }) else { return }
        subscriptions[i].enabled = on
        saveSubscriptions()
    }
    func setModuleEnabled(_ id: String, _ on: Bool) {
        guard let i = modules.firstIndex(where: { $0.id == id }) else { return }
        modules[i].enabled = on
        save()
    }
    /// 删模块联动清：配置/KV/下载文件目录（旧版全留孤儿）
    private func cleanupModuleData(_ m: JSModule) {
        UserDefaults.standard.removeObject(forKey: "moduleConfig.\(m.id)")
        KVStore().clearAll(module: m.id)
        try? FileManager.default.removeItem(
            at: HamoFile.dir(moduleId: m.id, version: m.version))
    }
    func deleteSubscription(_ id: String) {
        // 外来手动移入模块只解除归属，不随订阅陪葬清数据
        pruneSubscriptionModules(subId: id, presentIds: [])
        modules.removeAll { $0.subscriptionId == id }
        // 原属订阅已删：指向它的移回凭据当场清（不卡死散装模块，
        // 也不让日后同 id 新订阅冒领旧凭据）。禁用不清凭据：
        // attach 允许移回禁用原属，禁用是可逆开关不该洗白归属。
        for i in modules.indices
        where modules[i].detachedFromSubscriptionId == id {
            modules[i].detachedFromSubscriptionId = nil
        }
        subscriptions.removeAll { $0.id == id }
        save(); saveSubscriptions()
    }
    func moveSubscription(from source: IndexSet, to destination: Int) {
        let moving = source.sorted().map { subscriptions[$0] }
        for i in source.sorted(by: >) { subscriptions.remove(at: i) }
        let insertAt = min(destination - source.filter { $0 < destination }.count, subscriptions.count)
        subscriptions.insert(contentsOf: moving, at: max(0, insertAt))
        for i in subscriptions.indices { subscriptions[i].sortOrder = i }
        saveSubscriptions()
    }

    private func upsertSubscriptionRecord(id: String, name: String, url: String?,
                                          error: String?,
                                          preserveHealth: Bool = false,
                                          dnsFailure: Bool = false) {
        // 健康检查：调用时模块已落表，现数即更新后模块数；旧数挪 prev 算增减
        let count = modules.filter { $0.subscriptionId == id }.count
        if let i = subscriptions.firstIndex(where: { $0.id == id }) {
            subscriptions[i].name = name
            if let url { subscriptions[i].url = url }
            // 部分 transient 失败：不刷新 updatedAt、不清旧错，旧绿不续命
            if !preserveHealth { subscriptions[i].updatedAt = Date() }
            subscriptions[i].lastAttemptAt = Date()
            subscriptions[i].prevModuleCount = subscriptions[i].lastModuleCount
            subscriptions[i].lastModuleCount = count
            if !preserveHealth {
                subscriptions[i].lastError = error.map { Self.humanImportError(JSError.message($0)) }
            }
            if dnsFailure {
                // 部分 DNS 也累计，长期半死攒满 3 次标红，不永远洗绿
                let n = (subscriptions[i].probeDNSFailCount ?? 0) + 1
                subscriptions[i].probeDNSFailCount = n
                if n >= 3 {
                    subscriptions[i].probeOK = false
                    subscriptions[i].probeError = "域名解析失败（连续 \(n) 次，订阅地址可能已失效）"
                }
            } else {
                // 本轮 DNS 不占多数（有成功拉到）：清累计，不让偶发单站
                // DNS 跨轮攒满标红
                subscriptions[i].probeDNSFailCount = 0
            }
        } else {
            let order = (subscriptions.map { $0.sortOrder }.max() ?? -1) + 1
            subscriptions.append(SubscriptionRecord(
                id: id, name: name, url: url, enabled: true,
                updatedAt: Date(), lastError: error.map { Self.humanImportError(JSError.message($0)) }, sortOrder: order,
                lastAttemptAt: Date(), probeDNSFailCount: dnsFailure ? 1 : 0,
                lastModuleCount: count, prevModuleCount: nil))
        }
        subscriptions.sort { $0.sortOrder < $1.sortOrder }
        saveSubscriptions()
    }


    /// DNS 失败占多数才算订阅级 DNS 故障累计：99 成功+1 DNS 是单站
    /// 偶发，不攒满 3 次把整订阅标红（overshoot）；全灭/多数失败才累计。
    static func dnsDominant<K>(_ downloaded: [K: Result<Data, Error>]) -> Bool {
        var dns = 0, ok = 0
        for v in downloaded.values {
            switch v {
            case .success: ok += 1
            case .failure(let e):
                if [.cannotFindHost, .dnsLookupFailed].contains((e as? URLError)?.code) { dns += 1 }
            }
        }
        return dns > 0 && dns >= ok
    }

    /// 离线/DNS 类错误：本机网络问题不等于订阅坏，不标红（DNS 解析
    /// 失败同理豁免，cannotConnectToHost 是真连不上主机、不豁免）。
    static func isOfflineOrDNSError(_ error: Error) -> Bool {
        let code: URLError.Code?
        if let urlError = error as? URLError {
            code = urlError.code
        } else {
            let ns = error as NSError
            code = ns.domain == NSURLErrorDomain
                ? URLError.Code(rawValue: ns.code) : nil
        }
        guard let code else { return false }
        // DNS 类（cannotFindHost/dnsLookupFailed 含 NXDOMAIN）不在此豁免：
        // 死订阅域名永远解析不了，豁免=旧绿永久保留。DNS 单独计数升级。
        // .cancelled 也不豁免推进 probeAt（取消不压住重探）。
        return [.notConnectedToInternet, .dataNotAllowed,
                .networkConnectionLost].contains(code)
    }

    /// 离线豁免只记离线尝试时间节流，不推进 probeAt——推进会续命
    /// 旧绿（反复离线永久假绿）；probeAt 过期后旧绿自然降未验。
    private func advanceProbeAt(id: String) {
        guard let i = subscriptions.firstIndex(where: { $0.id == id }) else { return }
        subscriptions[i].probeOfflineAt = Date()
        saveSubscriptions()
    }

    /// 子层下载错误归类：全部模块因取消/DNS/离线失败时原样抛
    /// URLError，不包装成 JSError——包装后手动更新守卫认不出、
    /// 一次取消/DNS 就标红。任一取消优先抛取消。
    static func transientDownloadError(
        _ downloaded: [Int: Result<Data, Error>]) -> Error? {
        let failures: [Error] = downloaded.values.compactMap {
            if case .failure(let e) = $0 { return e }; return nil
        }
        guard !failures.isEmpty else { return nil }
        let allTransient = failures.allSatisfy { e in
            if e is CancellationError { return true }
            guard let code = (e as? URLError)?.code else { return false }
            return [.cancelled, .cannotFindHost, .dnsLookupFailed,
                    .notConnectedToInternet, .dataNotAllowed,
                    .networkConnectionLost].contains(code)
        }
        guard allTransient else { return nil }
        // 分类确定性：取消 > DNS > 离线，不取 Dictionary 顺序的 first
        // （混合 DNS+离线时而计数时而豁免是假随机）
        if let e = failures.first(where: {
            ($0 as? URLError)?.code == .cancelled || $0 is CancellationError
        }) { return e }
        if let e = failures.first(where: {
            [.cannotFindHost, .dnsLookupFailed].contains(($0 as? URLError)?.code)
        }) { return e }
        return failures.first
    }

    static func isTransientError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        guard let code = (error as? URLError)?.code else { return false }
        return [.cancelled, .cannotFindHost, .dnsLookupFailed,
                .notConnectedToInternet, .dataNotAllowed,
                .networkConnectionLost].contains(code)
    }

    /// 真探活：实拉订阅地址验 HTTP 200 + 内容是可解析的订阅清单，
    /// 结果落盘三态（正常/异常+原因/未验）。超时/失败都记异常原因，不假绿。
    /// 健康探活节流：10 分钟内探过/离线试过的不重复探（详情页 .task
    /// 每次进页都调，旧版无节流反复打站）；force 只给手动刷新。
    /// 在飞同 id 直接返回，批量与详情并发不双打。
    func probeSubscription(_ sub: SubscriptionRecord,
                           force: Bool = false) async {
        // 以现行记录为准（快照可能已删/已换直链）
        guard let current = subscriptions.first(where: { $0.id == sub.id }),
              let url = current.url, !url.isEmpty else { return }
        if !force {
            let recent = [current.probeAttemptAt, current.probeOfflineAt]
                .compactMap { $0 }
                .contains { Date().timeIntervalSince($0) <= 600 }
            if recent { return }
        }
        guard !probingIds.contains(sub.id) else { return }
        probingIds.insert(sub.id)
        defer { probingIds.remove(sub.id) }
        do {
            let data = try await download(url, maxBytes: 1_500_000, timeout: 10)
            guard Self.looksLikeSubscription(data) || DrpyAdapter.isYingxiaSubscription(data) else {
                throw JSError.message("地址能打开但内容不是订阅清单")
            }
            setProbe(id: sub.id, ok: true, error: nil, clearLastError: true)
        } catch {
            // 离线/DNS/取消不记异常（对照映匣审计）：断网不把全订阅
            // 判死；推进 probeAt 防反复进页反复探
            if Self.isOfflineOrDNSError(error) {
                advanceProbeAt(id: sub.id)
                return
            }
            if let code = (error as? URLError)?.code,
               code == .cannotFindHost || code == .dnsLookupFailed {
                // DNS 连续失败：保留旧绿但不刷新 probeAt 不续命、错误外显，
                // 满 3 次标红（与普通失败保留绿同口径）
                if let i = subscriptions.firstIndex(where: { $0.id == sub.id }) {
                    let n = (subscriptions[i].probeDNSFailCount ?? 0) + 1
                    subscriptions[i].probeDNSFailCount = n
                    subscriptions[i].probeAttemptAt = Date()
                    if n >= 3 {
                        subscriptions[i].probeOK = false
                        subscriptions[i].probeError = "域名解析失败（连续 \(n) 次，订阅地址可能已失效）"
                    } else {
                        subscriptions[i].probeError = "域名解析失败（连续 \(n) 次）"
                    }
                    saveSubscriptions()
                }
                return
            }
            if (error as? URLError)?.code == .cancelled { return }
            let msg = (error as? URLError)?.code == .timedOut
                ? "探活超时（10 秒无响应）" : Self.humanImportError(error)
            setProbe(id: sub.id, ok: false, error: msg)
        }
    }

    private func setProbe(id: String, ok: Bool, error: String?,
                          clearLastError: Bool = false) {
        guard let i = subscriptions.firstIndex(where: { $0.id == id }) else { return }
        subscriptions[i].probeAttemptAt = Date()
        // probeAt 只记探活成功：单次失败保留旧绿时不刷新、不续命 7 天，
        // 错误写 probeError 外显（卡片警告行），连续 2 次失败标红
        if ok, subscriptions[i].lastError?.contains("失败") ?? false {
            // 部分失败（lastError 记着失败 N 个）探活成功不洗全绿
            subscriptions[i].probeOK = nil
            subscriptions[i].probeError = "部分失败：" + (subscriptions[i].lastError ?? "")
            subscriptions[i].probeFailCount = 0
        } else if !ok, subscriptions[i].probeOK == true,
                  (subscriptions[i].probeFailCount ?? 0) + 1 < 2 {
            subscriptions[i].probeFailCount = (subscriptions[i].probeFailCount ?? 0) + 1
            subscriptions[i].probeError = error
        } else {
            subscriptions[i].probeOK = ok
            subscriptions[i].probeError = error
            subscriptions[i].probeFailCount = ok ? 0 : (subscriptions[i].probeFailCount ?? 0) + 1
            if ok { subscriptions[i].probeAt = Date() }
        }
        if ok {
            subscriptions[i].probeDNSFailCount = 0
            subscriptions[i].probeOfflineAt = nil
            // 清 lastError 只限真探活/全成功更新：部分失败刚写的
            // 「失败 N 个」不许被共用 setProbe 洗成全绿
            // 部分失败写的「失败 N 个」探活成功也不洗：清单能拉到
            // 不等于模块全好，洗掉就假绿
            if clearLastError,
               !(subscriptions[i].lastError?.contains("失败") ?? false) {
                subscriptions[i].lastError = nil
            }
        }
        saveSubscriptions()
    }

    /// 进点播源页批量探活：节流在 probeSubscription 内统一管，
    /// 这里只选启用且有直链的，force 透传给手动刷新。
    func probeAllSubscriptions(force: Bool = false) async {
        let targets = subscriptions.filter {
            $0.enabled && !($0.url ?? "").isEmpty
        }
        // 并发上限4滑窗，不全订阅齐发打站
        var queue = targets
        await withTaskGroup(of: Void.self) { group in
            var running = 0
            while running < 4, !queue.isEmpty {
                let sub = queue.removeFirst(); running += 1
                group.addTask { await self.probeSubscription(sub, force: force) }
            }
            for await _ in group {
                if !queue.isEmpty {
                    let sub = queue.removeFirst()
                    group.addTask { await self.probeSubscription(sub, force: force) }
                }
            }
        }
    }

    func updateSubscription(_ sub: SubscriptionRecord) async throws -> SubscriptionUpdateOutcome {
        guard let url = sub.url, !url.isEmpty else {
            throw JSError.message("这条订阅没有直链，无法更新（当初是文件/粘贴导入）")
        }
        do {
            let result = try await importURL(url)
            // 身份核对：清单 id 变了会新建订阅、旧记录变孤儿，明说不假装
            // 原地更新；孤儿旧记录不标绿清错。身份变化属异常，弹窗。
            if !subscriptions.contains(where: { $0.id == sub.id && $0.url == url }) {
                return SubscriptionUpdateOutcome(
                    message: result.summary
                        + "\n注意：订阅清单身份已变化（id 变更），已按新订阅导入，旧订阅记录可手动删除。",
                    hasFailure: true)
            }
            // 部分失败不洗全绿：有 failures 时不清 lastError、不标 ok
            if result.failures.isEmpty {
                setProbe(id: sub.id, ok: true, error: nil,
                         clearLastError: true)
            }
            // 正常（含全跳过同版）只给一行计数走 toast；有失败才弹窗列失败项
            return SubscriptionUpdateOutcome(
                message: result.hasFailure ? result.summary : result.briefSummary,
                hasFailure: result.hasFailure)
        } catch {
            // 手动更新被取消（切页/任务取消）：不推进、不标红、不记错，
            // 与探活 cancelled 口径一致（2号复核旁路残口）
            if (error as? URLError)?.code == .cancelled
                || error is CancellationError {
                throw error
            }
            // 手动更新遇 DNS 与探活同口径：计数升级，满3才标红
            if let code = (error as? URLError)?.code,
               code == .cannotFindHost || code == .dnsLookupFailed {
                if let i = subscriptions.firstIndex(where: { $0.id == sub.id }) {
                    let n = (subscriptions[i].probeDNSFailCount ?? 0) + 1
                    subscriptions[i].probeDNSFailCount = n
                    subscriptions[i].probeAttemptAt = Date()
                    subscriptions[i].lastAttemptAt = Date()
                    if n >= 3 {
                        subscriptions[i].probeOK = false
                        subscriptions[i].probeError = "域名解析失败（连续 \(n) 次，订阅地址可能已失效）"
                    } else {
                        // 保留旧绿不续命，错误外显
                        subscriptions[i].probeError = "域名解析失败（连续 \(n) 次）"
                    }
                    saveSubscriptions()
                }
                throw error
            }
            // 手动更新遇离线不标红：只记尝试时间+推进 probeAt，
            // 不写 lastError/probe 异常（错误仍抛给 UI 当场提示）
            if Self.isOfflineOrDNSError(error) {
                if let i = subscriptions.firstIndex(where: { $0.id == sub.id }) {
                    subscriptions[i].lastAttemptAt = Date()
                    saveSubscriptions()
                }
                advanceProbeAt(id: sub.id)
                throw error
            }
            if let i = subscriptions.firstIndex(where: { $0.id == sub.id }) {
                subscriptions[i].lastError = Self.humanImportError(error)
                subscriptions[i].lastAttemptAt = Date()
                saveSubscriptions()
            }
            setProbe(id: sub.id, ok: false, error: Self.humanImportError(error))
            throw error
        }
    }

    /// 全部更新：只更新已启用且有直链的订阅，逐条汇总成败。
    func updateAllSubscriptions() async -> SubscriptionUpdateOutcome {
        let targets = subscriptions.filter { $0.enabled && !($0.url ?? "").isEmpty }
        guard !targets.isEmpty else {
            return SubscriptionUpdateOutcome(
                message: "没有可更新的订阅（已启用且有直链的为 0 条）",
                hasFailure: true)
        }
        var ok = 0
        var failed: [String] = []
        for (index, sub) in targets.enumerated() {
            importProgress = "全部更新 \(index + 1)/\(targets.count)：\(sub.name)"
            do {
                let outcome = try await updateSubscription(sub)
                if outcome.hasFailure {
                    // 部分失败/身份变化也算异常，弹窗列该条失败项，不洗全绿
                    failed.append(outcome.message)
                } else {
                    ok += 1
                }
            } catch {
                failed.append("\(sub.name)：\(error.localizedDescription)")
            }
        }
        importProgress = nil
        var text = "全部更新完成：成功 \(ok)/\(targets.count) 条"
        if !failed.isEmpty {
            text += "\n异常 \(failed.count) 条（旧版保留）：\n" + failed.joined(separator: "\n\n")
        }
        return SubscriptionUpdateOutcome(message: text, hasFailure: !failed.isEmpty)
    }

    /// 订阅自动更新：设置开且距上次自动更新满 24 小时，启动时静默全部更新，失败只标红不打扰
    func autoUpdateSubscriptionsIfDue() async {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "subscriptions.autoUpdate") else { return }
        let last = defaults.double(forKey: "subscriptions.autoUpdateAt")
        guard Date().timeIntervalSince1970 - last > 86400 else { return }
        defaults.set(Date().timeIntervalSince1970, forKey: "subscriptions.autoUpdateAt")
        _ = await updateAllSubscriptions()
        importProgress = nil
    }

    enum UpsertOutcome {
        case installed
        case updated
        case skipped(existingVersion: String)
    }

    /// 哈希版（drpy-/py-/maccms- 前缀，可带 v）：无大小序，代码不同即替换。
    /// py/maccms 无真实版本号，旧版写死 1.0.0/maccms-1 同版吞更新，
    /// 现与 drpy 同口径用内容哈希作版本。代价：哈希版无法区分新旧，
    /// 订阅回退旧代码也会替换（与 drpy 既有取舍一致）；数字版的
    /// 倒退保护不变（旧版数字重导仍跳过）。
    static func isHashVersion(_ v: String) -> Bool {
        var s = v.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("v") { s.removeFirst() }
        return s.hasPrefix("drpy-") || s.hasPrefix("py-")
            || s.hasPrefix("maccms-")
    }

    /// 版本比较：容忍 v 前缀、x.y.z、缺段补 0、非数字段按数字前缀+字符串兜底。
    /// 返回 -1（a<b）/ 0（相等）/ 1（a>b）。
    static func compareVersions(_ a: String, _ b: String) -> Int {
        func segments(_ v: String) -> [String] {
            var s = v.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if s.hasPrefix("v") { s.removeFirst() }
            if s.isEmpty { return ["0"] }
            return s.split(separator: ".").map(String.init)
        }
        // 预发布后缀（-beta 等）单独比：主版本相等时无后缀 > 有后缀
        func splitPre(_ v: String) -> (String, String?) {
            let s = v.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let dash = s.firstIndex(of: "-") else { return (s, nil) }
            return (String(s[..<dash]), String(s[s.index(after: dash)...]).lowercased())
        }
        let (mainA, preA) = splitPre(a)
        let (mainB, preB) = splitPre(b)
        func leadingNumber(_ s: String) -> (Int?, String) {
            let digits = s.prefix(while: { $0.isNumber })
            return (Int(digits), String(s.dropFirst(digits.count)))
        }
        let sa = segments(mainA), sb = segments(mainB)
        for i in 0..<max(sa.count, sb.count) {
            let x = i < sa.count ? sa[i] : "0"
            let y = i < sb.count ? sb[i] : "0"
            if x == y { continue }
            let (nx, rx) = leadingNumber(x)
            let (ny, ry) = leadingNumber(y)
            if let nx, let ny {
                if nx != ny { return nx < ny ? -1 : 1 }
                if rx != ry { return rx < ry ? -1 : 1 }
            } else {
                return x < y ? -1 : 1
            }
        }
        switch (preA, preB) {
        case (nil, nil): return 0
        case (nil, _): return 1
        case (_, nil): return -1
        case let (x?, y?): return x == y ? 0 : (x < y ? -1 : 1)
        }
    }

    /// 版本择优落盘：同 id 现行版 >= 传入版时不覆盖（旧不盖新、同版不刷新代码），
    /// 只有传入版严格更高才更新。effectiveVersion 为实际比较口径（订阅取清单/脚本两者较低者）。
    @discardableResult
    /// 重导归属校验：订阅清单不许认领已在别的现存订阅里的同 id 模块
    /// （自动更新的清单 id 撞车会把别家模块偷走、连授权一起带走）；
    /// 散装件有移回凭据时只许原属订阅认领。手动导入（无订阅）不认领、
    /// 保留原归属。孤儿（原订阅已不存在）可被新订阅认领修复。
    private func claimAllowed(existing: JSModule,
                              incomingSubId: String?) -> Bool {
        guard let incomingSubId, !incomingSubId.isEmpty else { return true }
        if let current = existing.subscriptionId, !current.isEmpty {
            if current == incomingSubId { return true }
            return !subscriptions.contains { $0.id == current }
        }
        if let origin = existing.detachedFromSubscriptionId {
            return origin == incomingSubId
        }
        return true
    }
    /// 授权账跨重导携带：来源指纹同才带 grants（含存量期限），
    /// 换源 grants 清空待环境页重新点选；denied 永远保留。
    /// 存量 nil 账只在同来源时按旧请求迁移+30 天期限。
    private func carryEnvGrants(next: inout JSModule, existing: JSModule) {
        let nextOrigin = EnvAccess.originFingerprint(module: next)
        let sameOrigin = nextOrigin
            == EnvAccess.originFingerprint(module: existing)
        if let grants = existing.envGrants {
            next.envGrants = sameOrigin ? grants : []
            next.envGrantsExpireAt = sameOrigin
                ? existing.envGrantsExpireAt : nil
            next.envGrantsConfirmed = sameOrigin
                ? existing.envGrantsConfirmed : []
            // 未迁移旧账（无来源指纹的非 nil 账）跨重导不许洗成无期限
            if sameOrigin, existing.envGrantOrigin == nil,
               !grants.isEmpty, next.envGrantsExpireAt == nil {
                next.envGrantsExpireAt = Date().addingTimeInterval(
                    Double(EnvAccess.legacyGrantDays) * 86400)
                if next.envGrantsConfirmed == nil {
                    next.envGrantsConfirmed = []
                }
            }
        } else if sameOrigin {
            let denied = Set(existing.envDenied ?? [])
            next.envGrants = EnvAccess.requests(module: existing)
                .map { $0.canonical }
                .filter { !denied.contains($0) }
            next.envGrantsExpireAt = Date().addingTimeInterval(
                Double(EnvAccess.legacyGrantDays) * 86400)
            next.envGrantsConfirmed = []
        } else {
            next.envGrants = []
            next.envGrantsExpireAt = nil
            next.envGrantsConfirmed = []
        }
        next.envDenied = existing.envDenied
        next.envGrantOrigin = nextOrigin
    }

    func upsertVersioned(_ m: JSModule, effectiveVersion: String? = nil) -> UpsertOutcome {
        let incoming = effectiveVersion ?? m.version
        if let i = modules.firstIndex(where: { $0.id == m.id }) {
            let existing = modules[i]
            // 归属校验不过：整件跳过（不换代码、不改归属、不带授权）
            guard claimAllowed(existing: existing,
                               incomingSubId: m.subscriptionId) else {
                return .skipped(existingVersion: existing.version)
            }
            // 哈希版（drpy-/py-/maccms-）无大小序：代码不同即替换，
            // 不拿哈希字典序比新旧（夜社新哈希更小被永久跳过根因）
            let hashReplace = (Self.isHashVersion(existing.version)
                               || Self.isHashVersion(incoming))
                && existing.code != m.code
            guard hashReplace || Self.compareVersions(existing.version, incoming) < 0 else {
                // 同版订阅重导只补订阅归属（长按更新入口/同步删除），不换代码；旧版不认领
                if Self.compareVersions(existing.version, incoming) == 0 {
                    var changed = false
                    if let subId = m.subscriptionId {
                        modules[i].subscriptionId = subId
                        modules[i].subscriptionName = m.subscriptionName
                        // 文件/粘贴重导无直链（subscriptionURL=nil）不冲掉已存订阅直链，
                        // 否则长按「更新订阅」入口丢失（FEAT-04 边界）
                        if let url = m.subscriptionURL {
                            modules[i].subscriptionURL = url
                        }
                        // 清单正式收录：手动移入/移回凭据使命完成，清标记
                        // （否则真成员永远按外来件保护、同步删除删不掉）
                        modules[i].manuallyAttached = nil
                        if modules[i].detachedFromSubscriptionId == subId {
                            modules[i].detachedFromSubscriptionId = nil
                        }
                        changed = true
                    }
                    // 同版重导补齐全部元数据（不换代码）：旧版只补 actions
                    if modules[i].actionsJSON == nil, let actions = m.actionsJSON {
                        modules[i].actionsJSON = actions; changed = true
                    }
                    if modules[i].icon == nil, let icon = m.icon {
                        modules[i].icon = icon; changed = true
                    }
                    if modules[i].capabilities == nil, let caps = m.capabilities {
                        modules[i].capabilities = caps; changed = true
                    }
                    // 同版重导刷新请求清单前先结授权账（同来源迁移带期限/
                    // 换源清空），新声明键不借刷新直接注入
                    var settled = modules[i]
                    carryEnvGrants(next: &settled, existing: existing)
                    if settled.envGrants != modules[i].envGrants
                        || settled.envGrantsExpireAt
                            != modules[i].envGrantsExpireAt
                        || settled.envGrantsConfirmed
                            != modules[i].envGrantsConfirmed
                        || settled.envGrantOrigin != modules[i].envGrantOrigin {
                        modules[i].envGrants = settled.envGrants
                        modules[i].envGrantsExpireAt =
                            settled.envGrantsExpireAt
                        modules[i].envGrantsConfirmed =
                            settled.envGrantsConfirmed
                        modules[i].envGrantOrigin = settled.envGrantOrigin
                        changed = true
                    }
                    if modules[i].envPaths != m.envPaths {
                        modules[i].envPaths = m.envPaths; changed = true
                    }
                    if modules[i].envRequestedPaths != m.envRequestedPaths {
                        modules[i].envRequestedPaths = m.envRequestedPaths
                        changed = true
                    }
                    if modules[i].readme == nil, let readme = m.readme {
                        modules[i].readme = readme; changed = true
                    }
                    if modules[i].configSchemaJSON == nil, let schema = m.configSchemaJSON {
                        modules[i].configSchemaJSON = schema; changed = true
                    }
                    if modules[i].sourceURL == nil, let src = m.sourceURL {
                        modules[i].sourceURL = src; changed = true
                    }
                    if changed { save() }
                }
                return .skipped(existingVersion: existing.version)
            }
            var next = m
            next.enabled = existing.enabled  // 更新不冲掉用户开关（旧版更新后自动启用）
            if next.subscriptionId == nil {
                // 手动文件更新订阅模块：保留归属，不静默 detach
                next.subscriptionId = existing.subscriptionId
                next.subscriptionName = existing.subscriptionName
                next.subscriptionURL = existing.subscriptionURL
                next.detachedFromSubscriptionId =
                    existing.detachedFromSubscriptionId
                next.manuallyAttached = existing.manuallyAttached
            } else {
                // 清单正式收录本订阅：清手动/凭据标记（见同版分支）
                next.manuallyAttached = nil
                next.detachedFromSubscriptionId =
                    existing.detachedFromSubscriptionId == next.subscriptionId
                    ? nil : existing.detachedFromSubscriptionId
                if next.subscriptionURL == nil {
                    next.subscriptionURL = existing.subscriptionURL
                }
            }
            // 变量授权跨版本保留的前提是同来源；新版扩出的键不在
            // grants 内即待授权，环境页点选放行（不弹窗卡播放）
            carryEnvGrants(next: &next, existing: existing)
            modules[i] = next
            save()
            return .updated
        }
        // 首装不自动全授权：建空账绑来源，环境页逐键放行才注入
        var fresh = m
        if fresh.envGrants == nil { fresh.envGrants = [] }
        if fresh.envGrantsConfirmed == nil {
            fresh.envGrantsConfirmed = []
        }
        fresh.envGrantOrigin = EnvAccess.originFingerprint(module: fresh)
        modules.append(fresh)
        save()
        return .installed
    }
    func remove(_ m: JSModule) {
        cleanupModuleData(m)
        modules.removeAll { $0.id == m.id }
        save()
    }

    nonisolated private func probeModule(code: String, sourceURL: String?,
                             subscriptionId: String? = nil,
                             subscriptionName: String? = nil,
                             subscriptionURL: String? = nil,
                             kind: String? = nil, ext: String? = nil,
                             forcedId: String? = nil, forcedName: String? = nil,
                             forcedVersion: String? = nil) async throws -> JSModule {
        // 一次性随机 id：probe 期 KV/文件与真模块隔离，不串真数据。
        // Python 源无 meta.id，身份由导入方给（forcedId），probe 用真 id
        // 让 Spider 实例缓存与正式调用同一份。
        let probeId = forcedId ?? ("probe." + UUID().uuidString)
        let probe = JSModule(id: probeId, name: forcedName ?? "probe",
                             version: forcedVersion ?? "0", icon: nil, code: code,
                             sourceURL: sourceURL, kind: kind, ext: ext)
        let meta = try await ModuleHost(module: probe).meta()
        // 变量请求清单 host 侧扫描落盘（不执行代码、不注入）：声明 ∪ 锚定
        // 引用槽。Python 由此第一次有 envPaths，环境页能生成填写行。
        var draft = JSModule(id: forcedId ?? meta.id,
                             name: forcedName ?? meta.name,
                             version: forcedVersion ?? meta.version,
                             icon: meta.icon, code: code, sourceURL: sourceURL,
                             configSchemaJSON: meta.configSchemaJSON,
                             capabilities: meta.capabilities,
                             envPaths: meta.envPaths, readme: meta.readme,
                             actionsJSON: meta.actionsJSON,
                             subscriptionId: subscriptionId,
                             subscriptionName: subscriptionName,
                             subscriptionURL: subscriptionURL,
                             supportSections: meta.supportSections,
                             kind: kind, ext: ext)
        let requested = EnvAccess.requests(module: draft)
        let slots = requested.flatMap { $0.slots }.map {
            $0.hasPrefix("environ:") ? "custom." + String($0.dropFirst(8)) : $0
        }
        draft.envRequestedPaths = Array(Set(slots)).sorted()
        draft.envPaths = Array(Set((meta.envPaths ?? []) + slots)).sorted()
        if draft.envPaths?.isEmpty == true { draft.envPaths = nil }
        return draft
    }

    /// 并行 probe（窗口 4）：单模块 meta 可堵 ~90s，串行整订阅会被一个慢模块拖死；
    /// probe 已 nonisolated 且一次性 id 隔离，upsert 仍串行保序。
    private func probeAll(
        _ jobs: [(index: Int, code: String, sourceURL: String?, kind: String?,
                  ext: String?, forcedId: String?, forcedName: String?,
                  forcedVersion: String?)],
        subscriptionId: String?, subscriptionName: String?, subscriptionURL: String?
    ) async -> [Int: Result<JSModule, Error>] {
        var out: [Int: Result<JSModule, Error>] = [:]
        await withTaskGroup(of: (Int, Result<JSModule, Error>).self) { group in
            var iterator = jobs.makeIterator()
            func enqueue() {
                guard let job = iterator.next() else { return }
                // detached（0.3.120 卡死修）：ModuleStore 是 MainActor，
                // task group 子任务继承主 actor，py meta 骨架扫描+
                // 正则全在主线程串行跑 109 件。detached 真后台并行。
                group.addTask {
                    await Task.detached(priority: .userInitiated) {
                    do {
                        return (job.index, .success(try await self.probeModule(
                            code: job.code, sourceURL: job.sourceURL,
                            subscriptionId: subscriptionId,
                            subscriptionName: subscriptionName,
                            subscriptionURL: subscriptionURL,
                            kind: job.kind, ext: job.ext,
                            forcedId: job.forcedId, forcedName: job.forcedName,
                            forcedVersion: job.forcedVersion)))
                    } catch {
                        return (job.index, .failure(error))
                    }
                    }.value
                }
            }
            for _ in 0..<min(4, jobs.count) { enqueue() }
            for await (index, outcome) in group {
                out[index] = outcome
                enqueue()
            }
        }
        return out
    }

    /// 手动单导入与订阅同口径版本择优：旧版/同版不覆盖现行版，明细报跳过。
    func importCode(_ code: String, sourceURL: String?) async throws -> ModuleImportResult {
        var code = code
        // Python 蜘蛛单文件：class Spider + homeContent 等，CPython 内嵌跑
        if PythonModuleHost.isPythonCode(code, sourceURL: sourceURL) {
            let base = sourceURL.flatMap {
                URL(string: $0)?.deletingPathExtension().lastPathComponent
            } ?? "python"
            let m: JSModule
            do {
                m = try await probeModule(code: code, sourceURL: sourceURL,
                                          kind: "python",
                                          forcedId: "py." + base,
                                          forcedName: nil,
                                          forcedVersion: DrpyAdapter.hashVersion(
                                              prefix: "py", seed: code))
            } catch {
                throw JSError.message(Self.humanImportError(error))
            }
            var result = ModuleImportResult(title: m.name)
            if let i = modules.firstIndex(where: { $0.id == m.id }) {
                // 手动重导 py 文件即换新代码（无版本号可比），保留开关/订阅归属
                var next = m
                next.enabled = modules[i].enabled
                next.subscriptionId = modules[i].subscriptionId
                next.subscriptionName = modules[i].subscriptionName
                next.subscriptionURL = modules[i].subscriptionURL
                // 重导授权账同来源才带（换源清空待点选、撤销永保留）、
                // 移回凭据保留（不许抹撤销全放行，也不许换源带授权）
                carryEnvGrants(next: &next, existing: modules[i])
                next.detachedFromSubscriptionId = modules[i].detachedFromSubscriptionId
                next.manuallyAttached = modules[i].manuallyAttached
                modules[i] = next
                save()
                result.updated = 1
            } else {
                var fresh = m
                if fresh.envGrants == nil { fresh.envGrants = [] }
                if fresh.envGrantsConfirmed == nil {
                    fresh.envGrantsConfirmed = []
                }
                fresh.envGrantOrigin =
                    EnvAccess.originFingerprint(module: fresh)
                modules.append(fresh)
                save()
                result.installed = 1
            }
            return result
        }
        if DrpyAdapter.isDrpy(code) {
            let base = sourceURL.flatMap { URL(string: $0)?.deletingPathExtension().lastPathComponent }
                ?? "drpy"
            code = DrpyAdapter.wrap(code: code, id: "drpy." + base, name: base)
        }
        let m: JSModule
        do {
            m = try await probeModule(code: code, sourceURL: sourceURL)
        } catch {
            throw JSError.message(Self.humanImportError(error))
        }
        var result = ModuleImportResult(title: m.name)
        switch upsertVersioned(m) {
        case .installed: result.installed = 1
        case .updated: result.updated = 1
        case .skipped(let existing):
            result.skipped.append("\(m.name)（\(m.id)）：现行 v\(existing) ≥ 导入 v\(m.version)，跳过保留现行")
        }
        return result
    }

    nonisolated private func download(_ urlString: String, maxBytes: Int, timeout: TimeInterval = 30) async throws -> Data {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host != nil, url.user == nil, url.password == nil else {
            throw JSError.message("链接无效（须为 http/https 直链）")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        // 订阅更新不吃 URLSession 默认缓存（旧清单缓存会假装已更新）
        req.cachePolicy = .reloadIgnoringLocalCacheData
        // 流式限大小：边下边数，超限即断（旧版全量下完才查）
        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw JSError.message("下载失败 HTTP \(http.statusCode)")
        }
        var data = Data()
        data.reserveCapacity(min(maxBytes, 1 << 20))
        for try await byte in bytes {
            data.append(byte)
            if data.count > maxBytes {
                throw JSError.message("文件过大（超过上限 \(maxBytes) 字节，已中断下载）")
            }
        }
        guard !data.isEmpty else { throw JSError.message("下载内容为空") }
        return data
    }

    /// 直链导入：自动识别单个 .js 模块与 .hawk 订阅清单（JSON）。
    func importURL(_ urlString: String) async throws -> ModuleImportResult {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = try await download(trimmed, maxBytes: 1_500_000)
        return try await importAny(data: data, sourceURL: trimmed)
    }

    /// 粘贴导入：代码或订阅清单 JSON 均可。
    func importAnyCode(_ text: String) async throws -> ModuleImportResult {
        guard let data = text.data(using: .utf8), !data.isEmpty else {
            throw JSError.message("内容为空")
        }
        guard data.count <= 1_500_000 else {
            throw JSError.message("粘贴内容过大（\(data.count) 字节，上限 1,500,000）")
        }
        return try await importAny(data: data, sourceURL: nil)
    }

    /// 文件/直链/粘贴共用入口：带 schemaVersion+modules 的 JSON 按订阅处理，其余按单模块。
    func importAny(data: Data, sourceURL: String?) async throws -> ModuleImportResult {
        guard data.count <= 1_500_000 else {
            throw JSError.message("文件过大（\(data.count) 字节，上限 1,500,000）")
        }
        guard !importing else { throw JSError.message("正在导入中，请稍候") }
        importing = true
        defer { importing = false; importProgress = nil }
        if Self.looksLikeSubscription(data) {
            return try await importSubscription(data: data, sourceURL: sourceURL)
        }
        if DrpyAdapter.isYingxiaSubscription(data) {
            return try await importYingxiaSubscription(data: data, sourceURL: sourceURL)
        }
        // JSON 但不是已知订阅格式：人话提示，不当 JS 解析抛 SyntaxError
        let head = String(data: data.prefix(64), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if head.hasPrefix("{") || head.hasPrefix("[") {
            throw JSError.message("格式不支持：这是 JSON 文件，但不是 Hamo 订阅（.hawk）也不是映匣订阅（sites 列表）。请确认订阅链接是否正确。")
        }
        guard let code = String(data: data, encoding: .utf8),
              !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw JSError.message("内容不是 UTF-8 文本")
        }
        return try await importCode(code, sourceURL: sourceURL)
    }

    private static func looksLikeSubscription(_ data: Data) -> Bool {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return false
        }
        return obj["schemaVersion"] != nil && obj["modules"] != nil
    }

    private struct SubscriptionManifest: Decodable {
        var schemaVersion: Int
        var id: String
        var name: String
        var modules: [Entry]
        struct Entry: Decodable {
            var id: String
            var name: String
            var type: String
            var version: String
            var url: String
            var apiVersion: Int?
            var category: String?
            var icon: String?
            var supportSections: Bool?
            var supportSearch: Bool?
        }
    }

    /// .hawk 订阅：逐项下载+校验脚本 meta.id 与清单一致后才落盘；
    /// 同订阅重导同步新增/更新/删除，失败项保留旧版不误删。
    static func humanImportError(_ error: Error) -> String {
        let msg = error.localizedDescription
        if msg.contains("SyntaxError") || msg.contains("Unexpected token") {
            return "格式不支持：文件不是 Hamo 模块（apiVersion 3），也不是可适配的映匣 drpy 模块。请确认链接指向模块/订阅文件本身。"
        }
        return msg
    }

    /// 映匣订阅（yingxia.json sites 列表）：逐站下载 drpy 模块包适配层导入，
    /// 跑不了的逐条人话报因，不抛 SyntaxError 原文。
    func importYingxiaSubscription(data: Data, sourceURL: String?) async throws -> ModuleImportResult {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sites = obj["sites"] as? [[String: Any]] else {
            throw JSError.message("映匣订阅格式不对：缺 sites 列表")
        }
        // 同 host 两条映匣订阅不撞 id：完整 URL 哈希；同 URL 已有旧 host 形态记录则复用防孤儿
        let subId: String
        if let sourceURL, let existing = subscriptions.first(where: { $0.url == sourceURL }) {
            subId = existing.id
        } else if let sourceURL {
            subId = "yingxia." + String(stableFallbackID([sourceURL]).dropFirst(5))
        } else {
            subId = "yingxia.local"
        }
        let subName = "映匣订阅"
        var result = ModuleImportResult(title: subName, isSubscription: true)
        // TVBox 形态分类：type0/1=MacCMS 接口、type3+http=drpy JS、type3+csp_=jar 蜘蛛不支持；
        // ext 可能是对象/数组须序列化，api 相对路径按订阅地址解析，hide=1 跳过
        var unsupported: [String] = []
        let entries: [(key: String, name: String, api: String, ext: String, kind: String)] =
            sites.compactMap { site in
            guard var api = site["api"] as? String, !api.isEmpty else { return nil }
            if (site["hide"] as? NSNumber)?.intValue == 1 { return nil }
            let key = (site["key"] as? String) ?? (site["name"] as? String) ?? api
            let name = (site["name"] as? String) ?? key
            let type = (site["type"] as? NSNumber)?.intValue ?? 3
            if !api.hasPrefix("http://") && !api.hasPrefix("https://") {
                if api.hasPrefix("csp_") {
                    unsupported.append("\(name)：jar 蜘蛛（\(api)）暂不支持")
                    return nil
                }
                if let base = sourceURL, let resolved = URL(string: api, relativeTo: URL(string: base)) {
                    api = resolved.absoluteString
                } else {
                    unsupported.append("\(name)：api 不是可访问地址（\(api)）")
                    return nil
                }
            }
            var ext = ""
            if let e = site["ext"] as? String { ext = e }
            else if let e = site["ext"],
                    let d = try? JSONSerialization.data(withJSONObject: e),
                    let str = String(data: d, encoding: .utf8) { ext = str }
            let isPy = URL(string: api)?.pathExtension.lowercased() == "py"
            return (key, name, api, ext, isPy ? "python" : (type == 3 ? "js" : "maccms"))
        }
        // 缺 api 的 site 不静默丢弃：计 failure（hide=1 除外）
        for site in sites where (site["hide"] as? NSNumber)?.intValue != 1 {
            if ((site["api"] as? String) ?? "").isEmpty {
                unsupported.append("\((site["name"] as? String) ?? "未命名")：缺 api，已跳过")
            }
        }
        result.failures.append(contentsOf: unsupported)
        // transientOnly 按来源打标：unsupported/probe 失败是非 transient，
        // 不许靠 failures 计数垫数把真失败洗掉
        var nonTransientFailures = unsupported.count
        guard !entries.isEmpty else {
            throw JSError.message("映匣订阅里没有可导入的站点（sites 缺 api）")
        }
        var downloaded: [Int: Result<Data, Error>] = [:]
        var doneCount = 0
        importProgress = "导入映匣订阅 0/\(entries.count)（并行下载）"
        await withTaskGroup(of: (Int, Result<Data, Error>).self) { group in
            var iterator = Array(entries.enumerated()).makeIterator()
            func enqueue() {
                guard let item = iterator.next() else { return }
                group.addTask {
                    do {
                        return (item.offset, .success(
                            try await self.download(item.element.api, maxBytes: 1_500_000)))
                    } catch {
                        return (item.offset, .failure(error))
                    }
                }
            }
            for _ in 0..<min(8, entries.count) { enqueue() }
            for await (index, outcome) in group {
                downloaded[index] = outcome
                doneCount += 1
                if doneCount % 8 == 0 || doneCount == entries.count {
                    importProgress = "导入映匣订阅 \(doneCount)/\(entries.count)（并行下载）"
                }
                enqueue()
            }
        }
        var probeJobs: [(index: Int, code: String, sourceURL: String?, kind: String?,
                         ext: String?, forcedId: String?, forcedName: String?,
                         forcedVersion: String?)] = []
        for (index, entry) in entries.enumerated() {
            do {
                guard let outcome = downloaded[index] else {
                    throw JSError.message("下载未完成")
                }
                var code: String
                if entry.kind == "maccms",
                   case .failure(let e) = downloaded[index] ?? .success(Data()) {
                    // maccms api 拉不到不吞：计失败不进 probe，不洗全绿
                    if !Self.isTransientError(e) { nonTransientFailures += 1 }
                    result.failures.append(
                        "\(entry.name)：MacCMS 接口拉取失败（\(Self.humanImportError(e))）")
                    continue
                }
                if entry.kind == "maccms" {
                    code = DrpyAdapter.wrapMaccms(api: entry.api, id: "maccms." + entry.key,
                                                  name: entry.name)
                } else {
                    let codeData = try outcome.get()
                    guard let raw = String(data: codeData, encoding: .utf8), !raw.isEmpty else {
                        throw JSError.message("脚本不是 UTF-8 文本（可能是加密模块）")
                    }
                    code = raw
                    if entry.kind != "python" && DrpyAdapter.isDrpy(code) {
                        code = DrpyAdapter.wrap(code: code, id: "drpy." + entry.key,
                                                name: entry.name, ext: entry.ext)
                    }
                }
                probeJobs.append((index: index, code: code, sourceURL: entry.api,
                                  kind: entry.kind == "python" ? "python" : nil,
                                  ext: entry.kind == "python" ? entry.ext : nil,
                                  forcedId: entry.kind == "python" ? "py." + entry.key : nil,
                                  forcedName: entry.kind == "python" ? entry.name : nil,
                                  forcedVersion: entry.kind == "python"
                                      ? DrpyAdapter.hashVersion(prefix: "py",
                                                                seed: code)
                                      : nil))
            } catch {
                // 下载 transient 失败不计非 transient；maccms 不取
                // outcome，下载失败在此不算失败（wrap 后 probe 判）
                if entry.kind != "maccms",
                   case .failure(let e) = downloaded[index] ?? .success(Data()),
                   Self.isTransientError(e) {
                } else if entry.kind != "maccms" {
                    nonTransientFailures += 1
                }
                result.failures.append(
                    "\(entry.name)：映匣模块暂跑不了（\(Self.humanImportError(error))）")
            }
        }
        let probed = await probeAll(probeJobs, subscriptionId: subId,
                                     subscriptionName: subName, subscriptionURL: sourceURL)
        beginSaveBatch()
        defer { endSaveBatch() }
        for (index, entry) in entries.enumerated() where probed[index] != nil {
            do {
                let m = try probed[index]!.get()
                switch upsertVersioned(m) {
                case .installed: result.installed += 1
                case .updated: result.updated += 1
                case .skipped: result.skipped.append("\(entry.name)：已导入，跳过")
                }
            } catch {
                nonTransientFailures += 1
                result.failures.append(
                    "\(entry.name)：映匣模块暂跑不了（\(Self.humanImportError(error))）")
            }
        }
        guard result.installed + result.updated + result.skipped.count > 0 else {
            // 全灭只在无非下载真失败时才抛 transient，不遮 probe/unsupported
            if nonTransientFailures == 0,
               let t = Self.transientDownloadError(downloaded) { throw t }
            throw JSError.message(
                "映匣订阅导入失败：\(entries.count) 个站点都跑不了。\n"
                + result.failures.prefix(5).joined(separator: "\n"))
        }
        // 同步删除：清单里已移除/隐藏的站删掉（失败站仍在 entries 里，保留旧版）；
        // 外来手动移入模块只解除归属，不误删源清数据
        let presentIds = Set(entries.flatMap { ["drpy." + $0.key, "maccms." + $0.key, "py." + $0.key] })
        result.removed = pruneSubscriptionModules(subId: subId,
                                                  presentIds: presentIds)
        save()
        // 失败全是子层取消/DNS/离线：不写 lastError 标红
        let transientOnly = nonTransientFailures == 0
            && Self.transientDownloadError(downloaded) != nil
        upsertSubscriptionRecord(id: subId, name: subName, url: sourceURL,
                                 error: result.failures.isEmpty || transientOnly
                                     ? nil
                                     : "失败 \(result.failures.count) 个",
                                 preserveHealth: transientOnly && !result.failures.isEmpty,
                                 dnsFailure: Self.dnsDominant(downloaded))
        return result
    }

    func importSubscription(data: Data, sourceURL: String?) async throws -> ModuleImportResult {
        guard data.count <= 1_500_000 else {
            throw JSError.message("订阅文件过大（上限 1,500,000 字节）")
        }
        let manifest: SubscriptionManifest
        do {
            manifest = try JSONDecoder().decode(SubscriptionManifest.self, from: data)
        } catch {
            throw JSError.message("订阅清单格式不对：\(error.localizedDescription)")
        }
        let subId = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let subName = manifest.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard manifest.schemaVersion == 1 else {
            throw JSError.message("不支持的订阅 schemaVersion \(manifest.schemaVersion)（只认 1）")
        }
        guard !subId.isEmpty, !subName.isEmpty, !manifest.modules.isEmpty else {
            throw JSError.message("订阅清单缺 id/name/modules")
        }
        guard manifest.modules.count <= 500 else {
            throw JSError.message("订阅模块数超限（\(manifest.modules.count) > 500）")
        }
        var seen = Set<String>()
        for e in manifest.modules {
            let eid = e.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !eid.isEmpty, !e.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !e.type.isEmpty, !e.version.isEmpty, !e.url.isEmpty else {
                throw JSError.message("订阅条目缺必填字段（id/name/type/version/url）")
            }
            guard seen.insert(eid).inserted else {
                throw JSError.message("订阅条目 id 重复：\(eid)")
            }
        }

        var result = ModuleImportResult(title: subName, isSubscription: true)
        // 增量跳过：现行版已 >= 清单版且归属本订阅的条目不下载不探测
        // （同版重导本就不换代码，跳过下载结果一致，只省时间）
        var toFetch: [(index: Int, entry: SubscriptionManifest.Entry)] = []
        for (index, entry) in manifest.modules.enumerated() {
            let eid = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let isPythonEntry = entry.type == "python"
                || URL(string: entry.url)?.pathExtension.lowercased() == "py"
            if entry.type != "source" && !isPythonEntry {
                result.failures.append("\(entry.name)：不支持的类型 \(entry.type)，已跳过")
                continue
            }
            if !isPythonEntry, let api = entry.apiVersion, api != 3 {
                result.failures.append("\(entry.name)：apiVersion \(api) 不支持（只认 3），已跳过")
                continue
            }
            if let cat = entry.category, !["video", "music", "audiobook"].contains(cat) {
                result.failures.append("\(entry.name)：category \(cat) 不合法，已跳过")
                continue
            }
            // 增量跳过须双侧看哈希版：存量是哈希版（drpy/py/maccms）、
            // 清单是数字版时 compareVersions 会把哈希版判成更大而永久
            // 跳过不下载；任一侧哈希版且版本串不同就必须下载走 upsert
            // 代码比对，同串才可跳过。
            let existingModule = modules.first(where: { $0.id == eid })
            let hashMismatch = (Self.isHashVersion(existingModule?.version ?? "")
                                || Self.isHashVersion(entry.version))
                && existingModule?.version.lowercased()
                    != entry.version.lowercased()
            if let existing = existingModule,
               existing.subscriptionId == subId,
               Self.compareVersions(existing.version, entry.version) >= 0,
               !hashMismatch {
                // 增量跳过不下载，但订阅换源（同 id 换直链）必须结授权账：
                // 更新模块订阅直链、旧来源 grants 清空待重新点选，
                // 不许跳过路径绕过授权绑来源
                if let sourceURL, existing.subscriptionURL != sourceURL,
                   let mi = modules.firstIndex(where: { $0.id == eid }) {
                    modules[mi].subscriptionURL = sourceURL
                    var settled = modules[mi]
                    carryEnvGrants(next: &settled, existing: existing)
                    modules[mi].envGrants = settled.envGrants
                    modules[mi].envGrantsExpireAt = settled.envGrantsExpireAt
                    modules[mi].envGrantsConfirmed =
                        settled.envGrantsConfirmed
                    modules[mi].envGrantOrigin = settled.envGrantOrigin
                    save()
                }
                result.skipped.append("\(entry.name)（\(eid)）：现行 v\(existing.version) ≥ 清单 v\(entry.version)，增量跳过未下载")
                continue
            }
            toFetch.append((index, entry))
        }
        // 并行下载（窗口 8）：113 个模块串行太慢；探测 meta 本地快，下载后串行做
        var downloaded: [Int: Result<Data, Error>] = [:]
        var doneCount = 0
        importProgress = "导入订阅 0/\(toFetch.count)（并行下载，增量跳过 \(result.skipped.count) 个）"
        await withTaskGroup(of: (Int, Result<Data, Error>).self) { group in
            var iterator = toFetch.makeIterator()
            func enqueue() {
                guard let item = iterator.next() else { return }
                let entry = item.entry
                group.addTask {
                    do {
                        let entryURL: String
                        if let u = URL(string: entry.url), u.scheme != nil {
                            entryURL = entry.url
                        } else if let sourceURL, let base = URL(string: sourceURL),
                                  let resolved = URL(string: entry.url, relativeTo: base)?.absoluteURL {
                            entryURL = resolved.absoluteString
                        } else {
                            throw JSError.message("条目 URL 是相对地址且订阅无直链基准：\(entry.url)")
                        }
                        return (item.index, .success(try await self.download(entryURL, maxBytes: 1_500_000)))
                    } catch {
                        return (item.index, .failure(error))
                    }
                }
            }
            for _ in 0..<min(8, toFetch.count) { enqueue() }
            for await (index, outcome) in group {
                downloaded[index] = outcome
                doneCount += 1
                importProgress = "导入订阅 \(doneCount)/\(toFetch.count)（并行下载，增量跳过 \(result.skipped.count) 个）"
                enqueue()
            }
        }
        var probeJobs: [(index: Int, code: String, sourceURL: String?, kind: String?,
                         ext: String?, forcedId: String?, forcedName: String?,
                         forcedVersion: String?)] = []
        var nonTransientFailures = result.failures.count
        for item in toFetch {
            let entry = item.entry
            do {
                guard let outcome = downloaded[item.index] else {
                    throw JSError.message("下载未完成")
                }
                let codeData = try outcome.get()
                guard let code = String(data: codeData, encoding: .utf8), !code.isEmpty else {
                    throw JSError.message("脚本不是 UTF-8 文本")
                }
                let entryURL: String
                if let u = URL(string: entry.url), u.scheme != nil {
                    entryURL = entry.url
                } else if let base = sourceURL.flatMap({ URL(string: $0) }),
                          let resolved = URL(string: entry.url, relativeTo: base)?.absoluteURL {
                    entryURL = resolved.absoluteString
                } else {
                    throw JSError.message("条目 URL 是相对地址且订阅无直链基准：\(entry.url)")
                }
                let isPy = entry.type == "python"
                    || URL(string: entryURL)?.pathExtension.lowercased() == "py"
                probeJobs.append((index: item.index, code: code, sourceURL: entryURL,
                                  kind: isPy ? "python" : nil, ext: nil,
                                  forcedId: isPy ? entry.id : nil,
                                  forcedName: isPy ? entry.name : nil,
                                  forcedVersion: isPy ? entry.version : nil))
            } catch {
                if case .failure(let e) = downloaded[item.index] ?? .success(Data()),
                   Self.isTransientError(e) {
                } else {
                    nonTransientFailures += 1
                }
                result.failures.append("\(entry.name)：\(error.localizedDescription)")
            }
        }
        let probed = await probeAll(probeJobs, subscriptionId: subId,
                                     subscriptionName: subName, subscriptionURL: sourceURL)
        var fetched: [(module: JSModule, manifestVersion: String)] = []
        for item in toFetch where probed[item.index] != nil {
            let entry = item.entry
            let eid = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                var m = try probed[item.index]!.get()
                guard m.id == eid else {
                    throw JSError.message("脚本 meta.id \(m.id) 与清单 \(eid) 不一致")
                }
                if m.icon == nil { m.icon = entry.icon }
                // 订阅条目声明（1.2.0）：supportSearch 以条目为准，supportSections 条目补 meta 缺省
                if let ss = entry.supportSearch { m.supportSearch = ss }
                if m.supportSections == nil { m.supportSections = entry.supportSections }
                fetched.append((module: m, manifestVersion: entry.version))
            } catch {
                nonTransientFailures += 1
                result.failures.append("\(entry.name)：\(error.localizedDescription)")
            }
        }
        // 全部增量跳过（无新版）也算成功，不报空
        if fetched.isEmpty && !result.skipped.isEmpty && result.failures.isEmpty {
            upsertSubscriptionRecord(id: subId, name: subName, url: sourceURL, error: nil)
            return result
        }
        guard !fetched.isEmpty else {
            if nonTransientFailures == 0,
               let t = Self.transientDownloadError(downloaded) { throw t }
            throw JSError.message(result.summary)
        }

        // 版本择优：比较口径取清单 version 与脚本 meta.version 较低者，
        // 现行版 >= 该口径即跳过不覆盖（旧订阅重导不降版），逐个报明
        beginSaveBatch()
        defer { endSaveBatch() }
        for item in fetched {
            let m = item.module
            let effective = Self.compareVersions(item.manifestVersion, m.version) <= 0
                ? item.manifestVersion : m.version
            switch upsertVersioned(m, effectiveVersion: effective) {
            case .installed: result.installed += 1
            case .updated: result.updated += 1
            case .skipped(let existing):
                result.skipped.append("\(m.name)（\(m.id)）：现行 v\(existing) ≥ 订阅 v\(effective)（清单 v\(item.manifestVersion) / 脚本 v\(m.version)），跳过保留现行")
            }
        }
        // 同步删除：清单里已移除的本订阅模块删掉；清单内失败/跳过项保留旧版；
        // 外来手动移入模块只解除归属，不误删源清数据
        let manifestIds = Set(manifest.modules.map { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) })
        result.removed = pruneSubscriptionModules(subId: subId,
                                                  presentIds: manifestIds)
        save()
        let transientOnly = nonTransientFailures == 0
            && Self.transientDownloadError(downloaded) != nil
        upsertSubscriptionRecord(id: subId, name: subName, url: sourceURL,
                                 error: result.failures.isEmpty || transientOnly
                                     ? nil
                                     : "失败 \(result.failures.count) 个（旧版保留）",
                                 preserveHealth: transientOnly && !result.failures.isEmpty,
                                 dnsFailure: Self.dnsDominant(downloaded))
        return result
    }
}
