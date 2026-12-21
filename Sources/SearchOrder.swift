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

