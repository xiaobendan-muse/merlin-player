
import SwiftUI

struct PersonView: View {
    let name: String
    var personId: Int? = nil
    private var tmdbKey: String { SecureStore.get(SettingsKey.tmdbKey) ?? "" }
    @State private var person: TMDBPerson?
    @State private var credits: [TMDBItem] = []
    @State private var loading = true
    @State private var loadError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if loading { ProgressView().frame(maxWidth: .infinity) }
                if let person {
                    HStack(alignment: .top, spacing: 16) {
                        PosterImage(urlString: person.profile_path.map { "https://image.tmdb.org/t/p/w185" + $0 })
                            .frame(width: 110, height: 150)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                        VStack(alignment: .leading, spacing: 8) {
                            Text(person.name).font(.title2.bold())
                            if let known = person.known_for_department {
                                Text(known).foregroundStyle(.secondary)
                            }
                            if let birthday = person.birthday {
                                Text("生日 \(birthday)").font(.subheadline).foregroundStyle(.secondary)
                            }
                            if let place = person.place_of_birth {
                                Text(place).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let bio = person.biography, !bio.isEmpty {
                        Text(bio).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if !credits.isEmpty {
                    Text("出演作品").font(.title3.bold())
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                        GridItem(.flexible(), spacing: 12),
                                        GridItem(.flexible(), spacing: 12)], spacing: 16) {
                        ForEach(credits) { item in
                            NavigationLink { TMDBDetailView(item: item) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    PosterImage(urlString: item.posterURL)
                                        .aspectRatio(2 / 3, contentMode: .fit)
                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                    Text(item.displayTitle).font(.caption.bold())
                                        .lineLimit(1).foregroundStyle(.primary)
                                    Text(item.year).font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else if !loading {
                    VStack(spacing: 10) {
                        Text(loadError ?? "没查到这位演员的资料").foregroundStyle(.secondary)
                        Button("重试") { Task { loading = true; await load() } }
                    }
                }
            }
            .padding(20)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .edgeSwipeBack()
        .task { await load() }
    }

    private func load() async {
        defer { loading = false }
        loadError = nil
        guard !tmdbKey.isEmpty else {
            loadError = "未填 TMDB Key，演员资料不可用"
            return
        }
        // 详情页演员行带 TMDB person id 直达，不按名字搜（同名误配）；无 id 才走搜索
        let first: TMDBPerson
        if let personId {
            first = TMDBPerson(id: personId, name: name, profile_path: nil,
                               known_for_department: nil, birthday: nil,
                               place_of_birth: nil, biography: nil)
        } else {
            let q = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
            guard let url = URL(string: "https://api.themoviedb.org/3/search/person?api_key=\(tmdbKey)&language=zh-CN&query=\(q)") else { return }
            do {
                let (data, resp) = try await URLSession.shared.data(from: url)
                if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                    loadError = "演员搜索失败 HTTP \(http.statusCode)，检查 TMDB Key"
                    return
                }
                let search = try JSONDecoder().decode(TMDBSearchPerson.self, from: data)
                guard let hit = search.results.first else {
                    loadError = "没查到这位演员的资料"
                    return
                }
                first = hit
            } catch {
                loadError = "演员搜索失败：\(error.localizedDescription)"
                return
            }
        }
        if let detailURL = URL(string: "https://api.themoviedb.org/3/person/\(first.id)?api_key=\(tmdbKey)&language=zh-CN"),
           let (d, _) = try? await URLSession.shared.data(from: detailURL) {
            person = try? JSONDecoder().decode(TMDBPerson.self, from: d)
        } else { person = first }
        if let creditsURL = URL(string: "https://api.themoviedb.org/3/person/\(first.id)/combined_credits?api_key=\(tmdbKey)&language=zh-CN"),
           let (d, _) = try? await URLSession.shared.data(from: creditsURL),
           let decoded = try? JSONDecoder().decode(TMDBCredits.self, from: d) {
            credits = decoded.cast
                .sorted { ($0.popularity ?? 0) > ($1.popularity ?? 0) }
        }
    }
}

struct TMDBSearchPerson: Codable { var results: [TMDBPerson] }
struct TMDBPerson: Codable, Identifiable {
    var id: Int
    var name: String
    var profile_path: String?
    var known_for_department: String?
    var birthday: String?
    var place_of_birth: String?
    var biography: String?
}
struct TMDBCredits: Codable { var cast: [TMDBItem] }

// MARK: - Hamo person / personCredits
struct PersonResult: Codable {
    var id: String?
    var name: String?
    var avatar: String?
    var summary: String?
    enum CodingKeys: String, CodingKey { case id, name, avatar, summary }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexString(.id); name = c.flexString(.name)
        avatar = c.flexString(.avatar); summary = c.flexString(.summary)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(id, forKey: .id)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(avatar, forKey: .avatar)
        try c.encodeIfPresent(summary, forKey: .summary)
    }
}
struct PersonCreditsResult: Codable {
    var items: [Item]
    var page: Int?
    var totalPages: Int?
    enum CodingKeys: String, CodingKey { case items, page, totalPages }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = (try? c.decodeIfPresent([Item].self, forKey: .items)) ?? nil ?? []
        page = try? c.decodeIfPresent(Int.self, forKey: .page) ?? nil
        totalPages = try? c.decodeIfPresent(Int.self, forKey: .totalPages) ?? nil
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(items, forKey: .items)
        try c.encodeIfPresent(page, forKey: .page)
        try c.encodeIfPresent(totalPages, forKey: .totalPages)
    }
}

struct ModulePersonView: View {
    let module: JSModule
    let cast: DetailResult.CastMember
    @State private var person: PersonResult?
    @State private var credits: [Item] = []
    @State private var page = 1
    // 协议 6.3：分页结束只看空页，totalPages 非必填；
    // 旧版默认 totalPages=1，模块不回 totalPages 就永远只拉第一页
    @State private var hasMore = false
    @State private var loading = true
    @State private var loadingMore = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if loading { ProgressView().frame(maxWidth: .infinity) }
                HStack(alignment: .top, spacing: 16) {
                    PosterImage(urlString: person?.avatar ?? cast.avatar, module: module)
                        .frame(width: 110, height: 150)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(person?.name ?? cast.name).font(.title2.bold())
                        if let s = person?.summary, !s.isEmpty {
                            Text(s).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
                if !credits.isEmpty {
                    Text("出演作品").font(.title3.bold())
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                        GridItem(.flexible(), spacing: 12),
                                        GridItem(.flexible(), spacing: 12)], spacing: 16) {
                        ForEach(Array(credits.enumerated()), id: \.element.id) { idx, item in
                            NavigationLink { DetailView(module: module, item: item) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    PosterImage(urlString: item.poster, module: module)
                                        .aspectRatio(2 / 3, contentMode: .fit)
                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                    Text(item.title).font(.caption.bold())
                                        .lineLimit(2).foregroundStyle(.primary)
                                }
                            }
                            .buttonStyle(.plain)
                            .onAppear {
                                if idx >= credits.count - 9, hasMore {
                                    Task { await loadCredits(page + 1) }
                                }
                            }
                        }
                    }
                    if loadingMore { ProgressView().frame(maxWidth: .infinity) }
                    else if hasMore {
                        Button("加载更多") { Task { await loadCredits(page + 1) } }
                            .frame(maxWidth: .infinity)
                    }
                } else if !loading {
                    Text("没查到作品").foregroundStyle(.secondary)
                }
            }
            .padding(20)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(cast.name)
        .navigationBarTitleDisplayMode(.inline)
        .edgeSwipeBack()
        .task { await load() }
    }

    private func params(_ page: Int) -> [String: Any] {
        var p: [String: Any] = ["personId": cast.id ?? "", "page": page, "extra": [:]]
        p["ref"] = cast.ref?.foundation ?? [:]
        return p
    }
    private func load() async {
        defer { loading = false }
        let host = JSModuleHost(module: module)
        // capabilities 已声明时按声明门控，未声明存量照调
        let caps = module.capabilities
        async let p: PersonResult? = (caps == nil || caps!.contains("person"))
            ? try? await host.call("person", params: params(1)) : nil
        async let c: PersonCreditsResult? = (caps == nil || caps!.contains("personCredits"))
            ? try? await host.call("personCredits", params: params(1)) : nil
        person = await p
        if let c = await c {
            credits = c.items
            hasMore = !c.items.isEmpty && (c.totalPages.map { 1 < $0 } ?? true)
        }
    }
    private func loadCredits(_ next: Int) async {
        guard hasMore, !loadingMore, next == page + 1,
              module.capabilities == nil || module.capabilities!.contains("personCredits")
        else { return }
        loadingMore = true
        defer { loadingMore = false }
        guard let c: PersonCreditsResult = try? await JSModuleHost(module: module)
            .call("personCredits", params: params(next)) else { return }
        page = next
        let known = Set(credits.map { $0.id })
        let fresh = c.items.filter { !known.contains($0.id) }
        credits += fresh
        hasMore = !fresh.isEmpty && (c.totalPages.map { next < $0 } ?? true)
    }
}
