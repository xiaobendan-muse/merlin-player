import Foundation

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
    var lastModuleCount: Int? = nil     // 上次更新后模块数
    var prevModuleCount: Int? = nil     // 再上一次模块数，算增减
    /// 模块数变化（无历史回 nil 不编数）
    var moduleCountDelta: Int? {
        guard let last = lastModuleCount, let prev = prevModuleCount else { return nil }
        return last - prev
    }
    /// 失效判定：上次更新报错 / 启用却 0 模块 / 超 30 天没更新成功
    func isStale(moduleCount: Int, now: Date = Date()) -> Bool {
        if lastError?.isEmpty == false { return true }
        if enabled && moduleCount == 0 && updatedAt != nil { return true }
        if let updatedAt, now.timeIntervalSince(updatedAt) > 30 * 86400 { return true }
        return false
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
        filters = (try? c.decodeIfPresent([Filter].self, forKey: .filters)) ?? nil
            ?? (try? c.decodeIfPresent([Filter].self, forKey: .filter)) ?? nil
        if filters?.isEmpty == true { filters = nil }
        children = (try? c.decodeIfPresent([Category].self, forKey: .children)) ?? nil
            ?? (try? c.decodeIfPresent([Category].self, forKey: .subcategories)) ?? nil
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
        var id: String { key }
        enum CodingKeys: String, CodingKey { case key, name, options, value }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = c.flexString(.key) ?? ""
            name = c.flexString(.name) ?? key
            // 官方 options:[{value,name}]；容忍猫源式 value:[{n,v}]
            options = (try? c.decodeIfPresent([Option].self, forKey: .options)) ?? nil
                ?? (try? c.decodeIfPresent([Option].self, forKey: .value)) ?? nil ?? []
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(key, forKey: .key); try c.encode(name, forKey: .name)
            try c.encode(options, forKey: .options)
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
    enum CodingKeys: String, CodingKey { case id, title, poster, cover, image, pic, thumbnail, backdrop, summary, status, genres, genre, type, category, ref, aspectRatio }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexString(.id) ?? UUID().uuidString
        title = c.flexString(.title) ?? ""
        poster = c.flexString(.poster) ?? c.flexString(.cover) ?? c.flexString(.image) ?? c.flexString(.pic) ?? c.flexString(.thumbnail); backdrop = c.flexString(.backdrop)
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

struct HomeResult: Codable {
    var categories: [Category]
    var items: [Item]
    var filters: [Category.Filter]?
    enum CodingKeys: String, CodingKey { case categories, items, filters }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        categories = try c.decodeIfPresent([Category].self, forKey: .categories) ?? []
        items = try c.decodeIfPresent([Item].self, forKey: .items) ?? []
        filters = try? c.decodeIfPresent([Category.Filter].self, forKey: .filters) ?? nil
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(categories, forKey: .categories)
        try c.encode(items, forKey: .items)
        try c.encodeIfPresent(filters, forKey: .filters)
    }
}

struct ListResult: Codable {
    var items: [Item]
    var page: Int
    var categories: [Category]?
    var filters: [Category.Filter]?
    enum CodingKeys: String, CodingKey { case items, page, categories, filters }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = (try? c.decodeIfPresent([Item].self, forKey: .items)) ?? nil ?? []
        page = Int(c.flexString(.page) ?? "") ?? 1
        categories = try? c.decodeIfPresent([Category].self, forKey: .categories) ?? nil
        filters = try? c.decodeIfPresent([Category.Filter].self, forKey: .filters) ?? nil
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(items, forKey: .items); try c.encode(page, forKey: .page)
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
        case id, title, poster, cover, image, pic, thumbnail, backdrop, previewPoster, summary, year, status, genres, genre, type, category, actors, cast, sources
        case rating, score, vote_average, doubanRating, douban_score
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexString(.id) ?? ""
        title = c.flexString(.title) ?? ""
        poster = c.flexString(.poster) ?? c.flexString(.cover) ?? c.flexString(.image) ?? c.flexString(.pic) ?? c.flexString(.thumbnail); backdrop = c.flexString(.backdrop)
        previewPoster = c.flexString(.previewPoster); summary = c.flexString(.summary)
        year = c.flexString(.year); status = c.flexString(.status)
        genres = c.flexGenres([.genres, .genre, .type, .category])
        rating = [c.flexString(.rating), c.flexString(.score), c.flexString(.vote_average)]
            .compactMap { $0.flatMap(Double.init) }.first { $0 > 0 }
        doubanRating = [c.flexString(.doubanRating), c.flexString(.douban_score)]
            .compactMap { $0.flatMap(Double.init) }.first { $0 > 0 }
        actors = try? c.decodeIfPresent([String].self, forKey: .actors) ?? nil
        cast = try? c.decodeIfPresent([CastMember].self, forKey: .cast) ?? nil
        sources = (try? c.decodeIfPresent([Source].self, forKey: .sources)) ?? nil ?? []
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
            episodes = (try? c.decodeIfPresent([Episode].self, forKey: .episodes)) ?? nil ?? []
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
        enum CodingKeys: String, CodingKey { case id, name, ref, still, still_path, poster, thumbnail, previewPoster, image }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.flexString(.name) ?? ""
            id = c.flexString(.id) ?? name
            ref = try? c.decodeIfPresent(JSONValue.self, forKey: .ref) ?? nil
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
    enum CodingKeys: String, CodingKey { case url, headers, type, kernel, format, parse, variants, audio, danmaku, subtitles }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = c.flexString(.url) ?? ""
        headers = c.flexStringDict(.headers)
        type = c.flexString(.type); kernel = c.flexString(.kernel); format = c.flexString(.format)
        parse = c.flexString(.parse)
        variants = try? c.decodeIfPresent([Variant].self, forKey: .variants) ?? nil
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
        subtitles = try? c.decodeIfPresent([Subtitle].self, forKey: .subtitles) ?? nil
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
    }
    var subtitles: [Subtitle]?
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
