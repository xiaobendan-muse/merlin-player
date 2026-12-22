import Foundation

// 正则编译缓存：集号/大小/徽标/分组在详情 body 与排序比较器里被反复调用，
// 旧版每次现编译 NSRegularExpression（单次几十~上百微秒），滚动+匹配期
// body 重算时成千次编译是详情页轻微卡的主因。编译结果按 pattern 缓存复用
enum RegexCache {
    private static var cache: [String: NSRegularExpression] = [:]
    private static let lock = NSLock()
    static func regex(_ pattern: String) -> NSRegularExpression? {
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[pattern] { return hit }
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        cache[pattern] = re
        return re
    }
    static func matches(_ pattern: String, in text: String) -> Bool {
        guard let re = regex(pattern) else { return false }
        return re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
    static func firstRange(_ pattern: String, in text: String) -> Range<String.Index>? {
        guard let re = regex(pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return nil }
        return Range(m.range, in: text)
    }
}

/// 单条坏跳过不整页丢：数组逐条 try，坏的丢弃（旧版一条坏整页空）
struct Lossy<T: Decodable>: Decodable {
    var value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}
extension KeyedDecodingContainer {
    func lossyArray<T: Decodable>(_ type: T.Type, forKey key: Key, limit: Int) -> [T]? {
        guard let arr = (try? decodeIfPresent([Lossy<T>].self, forKey: key)) ?? nil else { return nil }
        return Array(arr.compactMap { $0.value }.prefix(limit))
    }
}
/// 缺 id 时稳定身份（标题+封面哈希），不用 UUID（每次解码都变、去重/历史全串）
func stableFallbackID(_ parts: [String?]) -> String {
    var hash: UInt64 = 1469598103934665603
    for part in parts {
        for byte in (part ?? "").utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        hash ^= 0x1f
        hash = hash &* 1099511628211
    }
    return "auto-" + String(hash, radix: 16)
}

// 容错字符串：数字/布尔自动转字符串
struct FlexString: Codable, Hashable {
    var value: String
    init(_ v: String) { value = v }
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { value = s }
        else if let n = try? c.decode(Double.self) {
            value = (n == n.rounded() && abs(n) < 9.0e15) ? String(Int64(n)) : String(n)
        } else if let b = try? c.decode(Bool.self) { value = String(b) }
        else { value = "" }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer(); try c.encode(value)
    }
}

extension KeyedDecodingContainer {
    func flexString(_ key: Key) -> String? {
        (try? decodeIfPresent(FlexString.self, forKey: key))??.value
    }
    // 首个非空：空串占位不许堵死后面的真封面（优酷类源海报全没嫌疑之一）
    func flexFirstNonEmpty(_ keys: [Key]) -> String? {
        for k in keys {
            if let v = flexString(k)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !v.isEmpty { return v }
        }
        return nil
    }
    func flexStringDict(_ key: Key) -> [String: String]? {
        guard let raw = (try? decodeIfPresent([String: FlexString].self, forKey: key)) ?? nil
        else { return nil }
        return raw.mapValues { $0.value }
    }
}

struct JSModule: Codable, Identifiable, Hashable {
    var id: String          // meta.id
    var name: String
    var version: String
    var icon: String?
    var code: String
    var sourceURL: String?
    var configSchemaJSON: String?
    var capabilities: [String]?
    var envPaths: [String]?
    var readme: String?
    // hawk.actions 自定义按钮声明（JSON 数组 [{id,title,handler}]），旧数据无此字段为 nil
    var actionsJSON: String?
    var subscriptionId: String?
    var subscriptionName: String?
    var subscriptionURL: String?
    // 模块级开关：旧数据无此字段，nil 视为启用（兼容解码）
    var enabled: Bool?
    var isEnabled: Bool { enabled ?? true }
    // 协议 1.2.0：meta.supportSections（栏目布局）/ 订阅条目 supportSearch
    var supportSections: Bool?
    var supportSearch: Bool?
    // Python 蜘蛛：kind="python"（旧数据 nil=JS），ext 为订阅下传的 init 参数
    var kind: String?
    var ext: String?
    // 变量逐模块授权（0.3.113，0.3.115 收紧）：envRequestedPaths=probe 扫描
    // 落盘的请求槽；envGrants=已授权 canonical 键（nil=存量未建账，load 时
    // 迁移为现请求+30 天期限，不再无期限全放行；迁移前注入 fail-closed）；
    // envDenied=用户明确撤销的键，永不注入。envGrantsExpireAt 只管存量迁移
    // 账；envGrantsConfirmed=用户在环境页逐键亲自确认过的键，存量期限到后
    // 只剩确认键继续注入（点选一键不连带确认整账）。envGrantOrigin=来源指纹
    // （订阅直链|模块直链），换源重导指纹变即 grants 清空待重新点选。
    // 更新扩出的新键不在 grants 内即待授权，环境变量页点选放行，不弹窗。
    var envRequestedPaths: [String]?
    var envGrants: [String]?
    var envDenied: [String]?
    var envGrantsExpireAt: Date?
    var envGrantsConfirmed: [String]?
    var envGrantOrigin: String?
    // 媒体库移出/移回凭据（0.3.113）：detach 时记原订阅，移回只许回原属；
    // manuallyAttached=无凭据存量手动移入，订阅更新同步删除时只解除归属
    // 不删源清数据。
    var detachedFromSubscriptionId: String?
    var manuallyAttached: Bool?
}

// 订阅记录（映匣式一条订阅一张卡）：模块靠 subscriptionId 归属到这里，
// 开关/更新时间/排序存记录上，不动导入管线。
struct SubscriptionRecord: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var url: String?
    var enabled: Bool = true
    var updatedAt: Date?
    var lastError: String?
    var sortOrder: Int = 0
    // 健康检查（旧数据无此三字段，optional 解码回 nil 不炸存量）
    var lastAttemptAt: Date? = nil      // 上次更新尝试（成败都记）
    // 真探活结果（实拉订阅地址验 200+可解析）：没探过 probeAt=nil 显示「未验」，
    // 不许拿「上次更新成功」冒充现在正常
    var probeAt: Date? = nil
    var probeOK: Bool? = nil
    var probeError: String? = nil
    var probeDNSFailCount: Int? = nil
    var probeFailCount: Int? = nil  // 连续探活失败计数，满2才标红防单次抖动跳变  // DNS 连续失败计数，满3标红防死订阅假绿
    var probeOfflineAt: Date? = nil    // 离线探活尝试时间（节流用，不续命旧绿）
    var probeAttemptAt: Date? = nil    // 上次探活尝试（节流用；probeAt 只记成功，失败不续命）
    var lastModuleCount: Int? = nil     // 上次更新后模块数
    var prevModuleCount: Int? = nil     // 再上一次模块数，算增减
    /// 模块数变化（无历史回 nil 不编数）
    var moduleCountDelta: Int? {
        guard let last = lastModuleCount, let prev = prevModuleCount else { return nil }
        return last - prev
    }
    enum Health { case ok, bad, unverified }
    /// 健康三态：只认探活结果；探活失败或上次更新报错=异常，没探过=未验
    var health: Health {
        // 已知异常不因探活过期被藏：过期只把旧绿降未验，error 恒显红
        if probeOK == false { return .bad }
        // 探活刚成功：旧 lastError 不再恒红（部分失败在 setProbe 降未验，不进此路）
        if probeOK == true {
            // 无成功时间不许永久绿；旧绿按上次成功时间 7 天过期，
            // 单次失败保留绿但不刷新 probeAt（不续命）
            guard let probeAt else { return .unverified }
            if Date().timeIntervalSince(probeAt) > 7 * 86400 {
                return .unverified
            }
            return .ok
        }
        // 部分失败降未验不标红（探活通、个别模块失败）
        if probeError?.hasPrefix("部分失败") == true { return .unverified }
        if lastError?.isEmpty == false { return .bad }
        return .unverified
    }
    /// 失效判定：上次更新报错 / 启用却 0 模块 / 超 30 天没更新成功
    func isStale(moduleCount: Int, now: Date = Date()) -> Bool {
        if lastError?.isEmpty == false { return true }
        if enabled && moduleCount == 0 && updatedAt != nil { return true }
        if let updatedAt, now.timeIntervalSince(updatedAt) > 30 * 86400 { return true }
        return false
    }
}

/// 源落地统一口径（用户定版）：推荐优先、无推荐首分类。
/// 五类宿主（py/Hamo JS/Rex JS/drpy/猫源）home 都归一成 categories+items，
/// 落地选择只在壳侧做一处，不靠各源 home 返回顺序（久久网首分类日本无码案）。
extension Category {
    var isRecommendedLanding: Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.contains("推荐") || n == "首页" || n == "精选推荐" { return true }
        let i = id.lowercased()
        return i == "recommend" || i == "recommended" || i == "home" || i == "index"
    }
    /// 返回 (父分类, 子分类?)：顶层推荐优先，其次子分类推荐，最后首分类
    static func landing(in categories: [Category]) -> (Category, Category?)? {
        if let top = categories.first(where: { $0.isRecommendedLanding }) {
            return (top, nil)
        }
        for parent in categories {
            if let child = parent.children?.first(where: { $0.isRecommendedLanding }) {
                return (parent, child)
            }
        }
        return categories.first.map { ($0, nil) }
    }
}

struct Category: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var filters: [Filter]?
    // 二级分类（FEAT-05）：官方协议二级靠 filters，宿主另容忍 children/subcategories
    // 分类树，模块按站方栏目给树时渲染第二行，点子分类以子 id 调 category
    var children: [Category]?
    enum CodingKeys: String, CodingKey { case id, name, filters, filter, children, subcategories }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = c.flexString(.name) ?? ""
        id = c.flexString(.id) ?? name
        filters = c.lossyArray(Filter.self, forKey: .filters, limit: 30)
            ?? c.lossyArray(Filter.self, forKey: .filter, limit: 30)
        if filters?.isEmpty == true { filters = nil }
        children = c.lossyArray(Category.self, forKey: .children, limit: 100)
            ?? c.lossyArray(Category.self, forKey: .subcategories, limit: 100)
        if children?.isEmpty == true { children = nil }
    }
    // 手写 encode 只编 canonical 键：CodingKeys 含别名 case（filter/subcategories）
    // 无存储属性，合成 Encodable 编不过（监工 00:49 编译阻断）
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
        try c.encodeIfPresent(filters, forKey: .filters)
        try c.encodeIfPresent(children, forKey: .children)
    }
    struct Filter: Codable, Identifiable, Hashable {
        var key: String
        var name: String
        var options: [Option]
        var defaultValue: String?
        var id: String { key }
        enum CodingKeys: String, CodingKey { case key, name, options, value, `default`, defaultValue, initValue }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = c.flexString(.key) ?? ""
            name = c.flexString(.name) ?? key
            defaultValue = c.flexString(.default) ?? c.flexString(.defaultValue) ?? c.flexString(.initValue)
            // 官方 options:[{value,name}]；容忍猫源式 value:[{n,v}]
            options = c.lossyArray(Option.self, forKey: .options, limit: 100)
                ?? c.lossyArray(Option.self, forKey: .value, limit: 100) ?? []
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(key, forKey: .key); try c.encode(name, forKey: .name)
            try c.encode(options, forKey: .options)
            try c.encodeIfPresent(defaultValue, forKey: .default)
        }
        struct Option: Codable, Identifiable, Hashable {
            var value: String
            var name: String
            var id: String { value + "|" + name }
            enum CodingKeys: String, CodingKey { case value, name, v, n }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                value = c.flexString(.value) ?? c.flexString(.v) ?? ""
                name = c.flexString(.name) ?? c.flexString(.n) ?? value
            }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(value, forKey: .value); try c.encode(name, forKey: .name)
            }
        }
    }
}

extension KeyedDecodingContainer {
    // genres 兼容：数组 ["剧情"] / 字符串 "剧情,爱情" / type/category/genre 单字段
    func flexGenres(_ keys: [Key]) -> [String]? {
        for k in keys {
            if let arr = (try? decodeIfPresent([String].self, forKey: k)) ?? nil, !arr.isEmpty { return arr }
            if let str = flexString(k), !str.isEmpty {
                let parts = str.split(whereSeparator: { ",，/、|".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if !parts.isEmpty { return parts }
            }
        }
        return nil
    }
}

struct Item: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    enum CodingKeys: String, CodingKey { case id, title, poster, cover, image, pic, thumbnail, backdrop, summary, status, genres, genre, type, category, ref, aspectRatio, vod_pic, posterUrl, coverUrl, img, thumb }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = c.flexString(.title) ?? ""
        poster = c.flexFirstNonEmpty([.poster, .cover, .image, .pic, .thumbnail, .vod_pic, .posterUrl, .coverUrl, .img, .thumb]); backdrop = c.flexFirstNonEmpty([.backdrop])
        id = c.flexString(.id) ?? stableFallbackID([title, poster])
        summary = c.flexString(.summary); status = c.flexString(.status)
        genres = c.flexGenres([.genres, .genre, .type, .category])
        ref = try? c.decodeIfPresent(JSONValue.self, forKey: .ref) ?? nil
        aspectRatio = try? c.decodeIfPresent(Double.self, forKey: .aspectRatio) ?? nil
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(title, forKey: .title)
        try c.encodeIfPresent(poster, forKey: .poster)
        try c.encodeIfPresent(backdrop, forKey: .backdrop)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encodeIfPresent(genres, forKey: .genres)
        try c.encodeIfPresent(ref, forKey: .ref)
        try c.encodeIfPresent(aspectRatio, forKey: .aspectRatio)
    }
    var poster: String?
    var backdrop: String?
    var summary: String?
    var status: String?
    var genres: [String]?
    var ref: JSONValue?
    var aspectRatio: Double?
    init(id: String, title: String, poster: String? = nil) {
        self.id = id; self.title = title; self.poster = poster
    }
}

struct HomeSection: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var layout: String?
    var categoryId: String?
    var limit: Int?
    var items: [Item]?
}
struct HomeResult: Codable {
    var categories: [Category]
    var items: [Item]
    var filters: [Category.Filter]?
    var sections: [HomeSection]?
    var hero: [Item]?
    enum CodingKeys: String, CodingKey { case categories, items, filters, sections, hero }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        categories = c.lossyArray(Category.self, forKey: .categories, limit: 100) ?? []
        items = c.lossyArray(Item.self, forKey: .items, limit: 1000) ?? []
        filters = c.lossyArray(Category.Filter.self, forKey: .filters, limit: 30)
        sections = c.lossyArray(HomeSection.self, forKey: .sections, limit: 30)
        hero = c.lossyArray(Item.self, forKey: .hero, limit: 20)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(categories, forKey: .categories)
        try c.encode(items, forKey: .items)
        try c.encodeIfPresent(filters, forKey: .filters)
        try c.encodeIfPresent(sections, forKey: .sections)
        try c.encodeIfPresent(hero, forKey: .hero)
    }
}

struct ListResult: Codable {
    var items: [Item]
    var page: Int
    var pageCount: Int?
    var total: Int?
    var categories: [Category]?
    var filters: [Category.Filter]?
    enum CodingKeys: String, CodingKey { case items, page, pageCount, pagecount, total, categories, filters }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = c.lossyArray(Item.self, forKey: .items, limit: 1000) ?? []
        page = Int(c.flexString(.page) ?? "") ?? 1
        pageCount = Int(c.flexString(.pageCount) ?? "") ?? Int(c.flexString(.pagecount) ?? "")
        total = Int(c.flexString(.total) ?? "")
        categories = c.lossyArray(Category.self, forKey: .categories, limit: 100)
        filters = c.lossyArray(Category.Filter.self, forKey: .filters, limit: 30)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(items, forKey: .items); try c.encode(page, forKey: .page)
        try c.encodeIfPresent(pageCount, forKey: .pageCount)
        try c.encodeIfPresent(total, forKey: .total)
        try c.encodeIfPresent(categories, forKey: .categories)
        try c.encodeIfPresent(filters, forKey: .filters)
    }
}

struct DetailResult: Codable {
    var id: String
    var title: String
    var poster: String?
    var backdrop: String?
    var previewPoster: String?
    var summary: String?
    var year: String?
    var status: String?
    var genres: [String]?
    // 站方评分（模块可选给）：rating/score/vote_average 任一，豆瓣分 doubanRating
    var rating: Double?
    var doubanRating: Double?
    var actors: [String]?
    var cast: [CastMember]?
    struct CastMember: Codable, Hashable { var id: String?; var name: String; var avatar: String?; var character: String?; var ref: JSONValue? }
    var sources: [Source]
    enum CodingKeys: String, CodingKey {
        case id, title, poster, cover, image, pic, thumbnail, backdrop, previewPoster, summary, year, status, genres, genre, type, category, actors, cast, sources, vod_pic, posterUrl, coverUrl, img, thumb
        case rating, score, vote_average, doubanRating, douban_score
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexString(.id) ?? ""
        title = c.flexString(.title) ?? ""
        poster = c.flexFirstNonEmpty([.poster, .cover, .image, .pic, .thumbnail, .vod_pic, .posterUrl, .coverUrl, .img, .thumb]); backdrop = c.flexFirstNonEmpty([.backdrop])
        previewPoster = c.flexString(.previewPoster); summary = c.flexString(.summary)
        year = c.flexString(.year); status = c.flexString(.status)
        genres = c.flexGenres([.genres, .genre, .type, .category])
        rating = [c.flexString(.rating), c.flexString(.score), c.flexString(.vote_average)]
            .compactMap { $0.flatMap(Double.init) }.first { $0 > 0 }
        doubanRating = [c.flexString(.doubanRating), c.flexString(.douban_score)]
            .compactMap { $0.flatMap(Double.init) }.first { $0 > 0 }
        actors = c.lossyArray(String.self, forKey: .actors, limit: 100)
        cast = c.lossyArray(CastMember.self, forKey: .cast, limit: 200)
        sources = c.lossyArray(Source.self, forKey: .sources, limit: 100) ?? []
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(title, forKey: .title)
        try c.encodeIfPresent(poster, forKey: .poster)
        try c.encodeIfPresent(backdrop, forKey: .backdrop)
        try c.encodeIfPresent(previewPoster, forKey: .previewPoster)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(year, forKey: .year)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encodeIfPresent(genres, forKey: .genres)
        try c.encodeIfPresent(rating, forKey: .rating)
        try c.encodeIfPresent(doubanRating, forKey: .doubanRating)
        try c.encodeIfPresent(actors, forKey: .actors)
        try c.encodeIfPresent(cast, forKey: .cast)
        try c.encode(sources, forKey: .sources)
    }
    struct Source: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var episodes: [Episode]
        enum CodingKeys: String, CodingKey { case id, name, episodes }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.flexString(.name) ?? "线路"
            id = c.flexString(.id) ?? name
            episodes = c.lossyArray(Episode.self, forKey: .episodes, limit: 10000) ?? []
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
            try c.encode(episodes, forKey: .episodes)
        }
    }
    struct Episode: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var ref: JSONValue?
        var still: String?
        var duration: Double?
        enum CodingKeys: String, CodingKey { case id, name, ref, still, still_path, poster, thumbnail, previewPoster, image, duration, runtime }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.flexString(.name) ?? ""
            id = c.flexString(.id) ?? name
            ref = try? c.decodeIfPresent(JSONValue.self, forKey: .ref) ?? nil
            duration = [c.flexString(.duration), c.flexString(.runtime)].compactMap { $0.flatMap(Double.init) }.first
            still = [c.flexString(.still), c.flexString(.still_path), c.flexString(.poster),
                     c.flexString(.thumbnail), c.flexString(.previewPoster), c.flexString(.image)]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
            try c.encodeIfPresent(ref, forKey: .ref)
            try c.encodeIfPresent(still, forKey: .still)
        }
    }
}

struct ResolveResult: Codable {
    var url: String
    enum CodingKeys: String, CodingKey { case url, headers, type, kernel, format, parse, variants, audio, danmaku, subtitles, decryptKey }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = c.flexString(.url) ?? ""
        headers = c.flexStringDict(.headers)
        type = c.flexString(.type); kernel = c.flexString(.kernel); format = c.flexString(.format)
        parse = c.flexString(.parse)
        variants = c.lossyArray(Variant.self, forKey: .variants, limit: 100)
        audio = try? c.decodeIfPresent(AudioTrack.self, forKey: .audio) ?? nil
        // danmaku 形态：字符串 / [字符串] / [{url|api}] / {url|api}
        if let s = c.flexString(.danmaku), s.hasPrefix("http") { danmaku = s }
        else if let a = (try? c.decodeIfPresent([FlexString].self, forKey: .danmaku)) ?? nil,
                let first = a.first?.value, first.hasPrefix("http") {
            danmaku = first
        } else if let a = (try? c.decodeIfPresent([[String: FlexString]].self, forKey: .danmaku)) ?? nil {
            danmaku = a.first?["url"]?.value ?? a.first?["api"]?.value
        } else if let d = (try? c.decodeIfPresent([String: FlexString].self, forKey: .danmaku)) ?? nil {
            danmaku = d["url"]?.value ?? d["api"]?.value
        } else { danmaku = nil }
        subtitles = c.lossyArray(Subtitle.self, forKey: .subtitles, limit: 100)
        decryptKey = c.flexString(.decryptKey)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(url, forKey: .url)
        try c.encodeIfPresent(headers, forKey: .headers)
        try c.encodeIfPresent(type, forKey: .type)
        try c.encodeIfPresent(kernel, forKey: .kernel)
        try c.encodeIfPresent(format, forKey: .format)
        try c.encodeIfPresent(parse, forKey: .parse)
        try c.encodeIfPresent(variants, forKey: .variants)
        try c.encodeIfPresent(audio, forKey: .audio)
        try c.encodeIfPresent(danmaku, forKey: .danmaku)
        try c.encodeIfPresent(subtitles, forKey: .subtitles)
        try c.encodeIfPresent(decryptKey, forKey: .decryptKey)
    }
    var subtitles: [Subtitle]?
    // CENC AES-CTR 密钥 hex（红果加密流）：宿主走 FS decryption_key 解密
    var decryptKey: String?
    struct Subtitle: Codable, Identifiable, Hashable {
        // 协议必填 id/name/url；旧模块用 label。双读，id 缺失回落 url。
        var subtitleId: String?
        var id: String { subtitleId ?? url }
        var label: String?
        var url: String
        var headers: [String: String]?
        enum CodingKeys: String, CodingKey { case id, name, label, url, headers }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            subtitleId = c.flexString(.id)
            label = c.flexString(.name) ?? c.flexString(.label)
            url = c.flexString(.url) ?? ""
            headers = c.flexStringDict(.headers)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(subtitleId, forKey: .id)
            try c.encodeIfPresent(label, forKey: .name)
            try c.encode(url, forKey: .url)
            try c.encodeIfPresent(headers, forKey: .headers)
        }
    }
    var headers: [String: String]?
    var type: String?
    var kernel: String?
    var format: String?
    var parse: String?
    // parse:1 = url 是播放页不是直链，须网页嗅探（旧版解码层丢弃，HTML 当流播）
    var needsParse: Bool { ["1", "true"].contains(parse?.lowercased() ?? "") }
    var variants: [Variant]?
    var danmaku: String?
    var audio: AudioTrack?
    struct Variant: Codable, Identifiable, Hashable {
        var id: String
        var label: String
        var url: String
        var headers: [String: String]?
        enum CodingKeys: String, CodingKey { case id, label, name, url, headers }
        init(id: String, label: String, url: String, headers: [String: String]? = nil) {
            self.id = id; self.label = label; self.url = url; self.headers = headers
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            url = c.flexString(.url) ?? ""
            label = c.flexString(.label) ?? c.flexString(.name) ?? "清晰度"
            id = c.flexString(.id) ?? stableFallbackID([label, url])
            headers = c.flexStringDict(.headers)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id); try c.encode(label, forKey: .label)
            try c.encode(url, forKey: .url)
            try c.encodeIfPresent(headers, forKey: .headers)
        }
    }
    struct AudioTrack: Codable, Hashable {
        var url: String
        var headers: [String: String]?
    }
}

enum JSONValue: Codable, Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else { self = .null }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
    var foundation: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .number(let v): return v
        case .string(let v): return v
        case .array(let v): return v.map { $0.foundation }
        case .object(let v): return v.mapValues { $0.foundation }
        }
    }
}
