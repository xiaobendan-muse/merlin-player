import Foundation
import SwiftUI

// 搜索顺序：管理页拖动模块顺序，全局搜索靠前先搜、结果靠前排。
enum SearchOrderStore {
    static var order: [String] {
        get { UserDefaults.standard.stringArray(forKey: "search.moduleOrder") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "search.moduleOrder") }
    }
    static func sorted(_ modules: [JSModule]) -> [JSModule] {
        let o = order
        guard !o.isEmpty else { return modules }
        return modules.sorted {
            (o.firstIndex(of: $0.id) ?? 9999) < (o.firstIndex(of: $1.id) ?? 9999)
        }
    }
}

struct SearchOrderView: View {
    @EnvironmentObject var store: ModuleStore
    @State private var modules: [JSModule] = []
    var body: some View {
        List {
            Section {
                ForEach(modules) { m in
                    HStack {
                        Text(m.name).lineLimit(1)
                        Spacer()
                        if let i = modules.firstIndex(where: { $0.id == m.id }) {
                            Text("\(i + 1)").foregroundStyle(.secondary)
                        }
                    }
                }
                .onMove { from, to in
                    modules.move(fromOffsets: from, toOffset: to)
                    SearchOrderStore.order = modules.map { $0.id }
                }
            } footer: {
                Text("靠前的源先搜，结果也排前面。长按拖动调整。")
            }
        }
        .navigationTitle("搜索顺序")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { EditButton() }
        .onAppear { modules = SearchOrderStore.sorted(store.enabledModules) }
    }
}

// DoH（加密 DNS）：开关打开后，模块 $http 域名解析失败时改走 DoH
// 解析出 IP 再直连（带 Host 头），抗 DNS 污染/劫持。只作解析失败
// 兜底，正常请求不绕路。
enum DoHStore {
    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "doh.enabled") }
        set { UserDefaults.standard.set(newValue, forKey: "doh.enabled") }
    }
    static var endpoint: String {
        get {
            let v = UserDefaults.standard.string(forKey: "doh.endpoint") ?? ""
            return v.isEmpty ? "https://dns.alidns.com/dns-query" : v
        }
        set { UserDefaults.standard.set(newValue, forKey: "doh.endpoint") }
    }
    static let presets: [(String, String)] = [
        ("阿里", "https://dns.alidns.com/dns-query"),
        ("腾讯", "https://doh.pub/dns-query"),
        ("Cloudflare", "https://cloudflare-dns.com/dns-query"),
        ("Google", "https://dns.google/resolve"),
    ]

    /// DoH JSON 查询 A 记录，返回第一个 IPv4。
    static func resolveA(_ host: String) async -> String? {
        var comps = URLComponents(string: endpoint)
        comps?.queryItems = [URLQueryItem(name: "name", value: host),
                             URLQueryItem(name: "type", value: "A")]
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 6
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answers = obj["Answer"] as? [[String: Any]] else { return nil }
        for a in answers where (a["type"] as? NSNumber)?.intValue == 1 {
            if let ip = a["data"] as? String, !ip.isEmpty { return ip }
        }
        return nil
    }
}

struct DoHSettingsView: View {
    @AppStorage("doh.enabled") private var enabled = false
    @AppStorage("doh.endpoint") private var endpoint = "https://dns.alidns.com/dns-query"
    @State private var testResult: String?
    @State private var testing = false
    var body: some View {
        Form {
            Section {
                Toggle("启用 DoH", isOn: $enabled)
                Picker("解析服务", selection: $endpoint) {
                    ForEach(DoHStore.presets, id: \.1) { p in
                        Text(p.0).tag(p.1)
                    }
                }
            } footer: {
                Text("域名解析失败时改走加密 DNS 解析再直连，抗污染。正常请求不绕路。")
            }
            Section {
                Button(testing ? "测试中…" : "测试解析") {
                    testing = true
                    Task {
                        let ip = await DoHStore.resolveA("example.com")
                        testResult = ip.map { "example.com → \($0)" } ?? "解析失败，换个服务试试"
                        testing = false
                    }
                }.disabled(testing)
                if let testResult {
                    Text(testResult).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("DoH")
        .navigationBarTitleDisplayMode(.inline)
    }
}
