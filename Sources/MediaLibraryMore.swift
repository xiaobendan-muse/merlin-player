import SwiftUI
import UniformTypeIdentifiers

// MARK: - 媒体库（图标网格，借映匣形态重写）
// 点播源管订阅卡，媒体库管网格入口：Emby/网盘/猫源入口、订阅成文件夹、
// 单个模块大图标。映匣专属入口（独播库等）底板没有，不硬造。

private struct MediaGridCell<Icon: View>: View {
    let title: String
    @ViewBuilder var icon: () -> Icon
    var body: some View {
        VStack(spacing: 6) {
            icon()
                .frame(width: 64, height: 64)
                .background(Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 16))
            Text(title)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(height: 30, alignment: .top)
        }
    }
}

private struct ModuleIconView: View {
    let module: JSModule
    var size: CGFloat = 44
    var body: some View {
        if let icon = module.icon, let url = URL(string: icon) {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFit()
                } else {
                    letter
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
        } else {
            letter
        }
    }
    private var letter: some View {
        Text(String(module.name.prefix(1)))
            .font(.system(size: size * 0.45, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Theme.accent,
                        in: RoundedRectangle(cornerRadius: size * 0.22))
    }
}

struct MediaLibraryView: View {
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @AppStorage("catBase") private var catBase = ""
    @State private var searchText = ""
    @State private var showFolderSettings = false
    @State private var showAddEmby = false

    @State private var draggingId: String?
    private var enabledSubs: [SubscriptionRecord] {
        let order = UserDefaults.standard.stringArray(forKey: "media.subOrder") ?? []
        return store.subscriptions.filter { $0.enabled }.sorted {
            (order.firstIndex(of: $0.id) ?? 999, $0.sortOrder)
                < (order.firstIndex(of: $1.id) ?? 999, $1.sortOrder)
        }
    }
    private func moveSub(_ dragged: String, onto target: String) {
        var ids = enabledSubs.map(\.id)
        guard let from = ids.firstIndex(of: dragged),
              let to = ids.firstIndex(of: target), from != to else { return }
        ids.move(fromOffsets: IndexSet(integer: from),
                 toOffset: to > from ? to + 1 : to)
        UserDefaults.standard.set(ids, forKey: "media.subOrder")
    }
    private func moveModule(_ dragged: String, onto target: String) {
        var ids = standaloneModules.map(\.id)
        guard let from = ids.firstIndex(of: dragged),
              let to = ids.firstIndex(of: target), from != to else { return }
        ids.move(fromOffsets: IndexSet(integer: from),
                 toOffset: to > from ? to + 1 : to)
        UserDefaults.standard.set(ids, forKey: "media.modOrder")
    }
    private var standaloneModules: [JSModule] {
        let order = UserDefaults.standard.stringArray(forKey: "media.modOrder") ?? []
        return store.modules.filter { m in
            guard store.isModuleEnabled(m) else { return false }
            guard let sid = m.subscriptionId else { return true }
            return !store.subscriptions.contains { $0.id == sid }
        }.sorted {
            (order.firstIndex(of: $0.id) ?? 999) < (order.firstIndex(of: $1.id) ?? 999)
        }
    }
    private func matches(_ name: String) -> Bool {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || name.localizedCaseInsensitiveContains(q)
    }
    // 模块搜索面：名字+id+订阅名（英文名模块搜中文订阅名也能中）
    private func matchesModule(_ m: JSModule) -> Bool {
        matches(m.name) || matches(m.id)
            || matches(m.subscriptionName ?? "")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索媒体库", text: $searchText)
                        .autocorrectionDisabled()
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 16).padding(.top, 8)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 4),
                          spacing: 18) {
                    ForEach(embyStore.servers.filter { matches($0.name) }) { server in
                        NavigationLink {
                            EmbyHomeView(server: server)
                        } label: {
                            MediaGridCell(title: server.name) {
                                Image(systemName: "play.tv.fill")
                                    .font(.system(size: 30))
                                    .foregroundStyle(.green)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    if embyStore.servers.isEmpty && matches("Emby") {
                        Button { showAddEmby = true } label: {
                            MediaGridCell(title: "Emby") {
                                Image(systemName: "play.tv.fill")
                                    .font(.system(size: 30))
                                    .foregroundStyle(.green)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    // 网盘媒体库入口保留：这是媒体库网格的直达口，
                    // 与设置页顶部配置入口分工不同，不算重复
                    if matches("网盘") {
                        NavigationLink {
                            NetdiskView()
                        } label: {
                            MediaGridCell(title: "网盘") {
                                Image(systemName: "externaldrive.fill.badge.icloud")
                                    .font(.system(size: 28))
                                    .foregroundStyle(.blue)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    if !catBase.isEmpty && matches("猫源") {
                        NavigationLink {
                            CatHomeView(base: catBase)
                        } label: {
                            MediaGridCell(title: "猫源") {
                                Image(systemName: "cat.fill")
                                    .font(.system(size: 28))
                                    .foregroundStyle(.orange)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    // 订阅成文件夹：九宫格小图标预览 + 名字，点进该订阅模块列表
                    ForEach(enabledSubs.filter { matches($0.name) }) { sub in
                        NavigationLink {
                            SubscriptionModulesGridView(subscription: sub)
                        } label: {
                            MediaGridCell(title: sub.name) {
                                let mods = Array(store.modules(in: sub).filter { store.isModuleEnabled($0) }.prefix(9))
                                LazyVGrid(columns: Array(repeating: GridItem(.fixed(16), spacing: 3), count: 3),
                                          spacing: 3) {
                                    ForEach(mods) { m in
                                        ModuleIconView(module: m, size: 16)
                                    }
                                }
                                .padding(6)
                            }
                        }
                        .buttonStyle(.plain)
                        .onDrag { draggingId = sub.id
                            return NSItemProvider(object: sub.id as NSString) }
                        .onDrop(of: [.text], isTargeted: nil) { _ in
                            if let d = draggingId {
                                // 拖的是独立源=移回这个文件夹；拖的是订阅=排序
                                if store.modules.contains(where: { $0.id == d }) {
                                    store.attachModule(d, toSubscription: sub.id)
                                } else { moveSub(d, onto: sub.id) }
                            }
                            draggingId = nil
                            return true
                        }
                    }
                    // 搜索时直达源：订阅文件夹里的模块也按名搜（旧版只搜
                    // 文件夹名+散装模块，源在订阅里永远搜不到）
                    if !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                        // 停用的也显（灰+已停用），不许搜不到没线索（优酷案）；
                        // 点停用只提示去开启，不进模块不播放
                        ForEach(store.modules.filter { matchesModule($0) }) { module in
                            if store.isModuleEnabled(module) {
                                NavigationLink {
                                    ModuleHomeView(module: module)
                                } label: {
                                    MediaGridCell(title: module.name) {
                                        ModuleIconView(module: module, size: 48)
                                    }
                                }
                                .buttonStyle(.plain)
                            } else {
                                Button {
                                    NotificationCenter.default.post(
                                        name: Notification.Name("MerlinToast"),
                                        object: "「\(module.name)」已停用，去点播源里开启")
                                } label: {
                                    MediaGridCell(title: module.name + " · 已停用") {
                                        ModuleIconView(module: module, size: 48)
                                            .grayscale(1).opacity(0.45)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    // 单个 JS 模块大图标
                    ForEach(standaloneModules.filter {
                        searchText.trimmingCharacters(in: .whitespaces).isEmpty
                            && matches($0.name)
                    }) { module in
                        NavigationLink {
                            ModuleHomeView(module: module)
                        } label: {
                            MediaGridCell(title: module.name) {
                                ModuleIconView(module: module, size: 48)
                            }
                        }
                        .buttonStyle(.plain)
                        .onDrag { draggingId = module.id
                            return NSItemProvider(object: module.id as NSString) }
                        .onDrop(of: [.text], isTargeted: nil) { _ in
                            if let d = draggingId { moveModule(d, onto: module.id) }
                            draggingId = nil
                            return true
                        }
                        .contextMenu {
                            // 移回只列合格目标（有凭据只回原属订阅，0.3.113）
                            let targets = store.attachTargets(for: module)
                            if !targets.isEmpty {
                                Menu("移回文件夹") {
                                    ForEach(targets) { sub in
                                        Button(sub.name) {
                                            store.attachModule(module.id,
                                                               toSubscription: sub.id)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(16)
                }
                if enabledSubs.isEmpty && standaloneModules.isEmpty && embyStore.servers.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "square.grid.2x2").font(.system(size: 40))
                            .foregroundStyle(Theme.accent)
                        Text("媒体库是空的").font(.title3.bold())
                        Text("先去点播源导入订阅或模块").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(.top, 60)
                }
            }
            .navigationTitle("媒体库")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showFolderSettings = true } label: {
                        Image(systemName: "eye.circle")
                    }
                    .accessibilityLabel("订阅显隐")
                }
            }
            .fullScreenCover(isPresented: $showAddEmby) { AddEmbyView().fullScreenBack(floating: false) }
            .fullScreenCover(isPresented: $showFolderSettings) {
                NavigationStack {
                    Form {
                        Section("订阅显隐") {
                            ForEach(store.subscriptions.sorted { $0.sortOrder < $1.sortOrder }) { sub in
                                Toggle(sub.name, isOn: Binding(
                                    get: { sub.enabled },
                                    set: { store.setSubscriptionEnabled(sub.id, $0) }))
                            }
                            if store.subscriptions.isEmpty {
                                Text("还没有订阅，去点播源导入").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        Text("关掉的订阅不进媒体库网格，也不进全局搜索；订阅的更新/删除在点播源页管。")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .navigationTitle("订阅显隐")
                    .toolbar { ToolbarItem(placement: .topBarLeading) {
                        Button { showFolderSettings = false } label: { Image(systemName: "chevron.left") }
                    } }
                    .navigationBarTitleDisplayMode(.inline)
                }
            }
        }
    }
}


// MARK: - 订阅文件夹内页（模块图标网格，点模块进模块首页；管理在点播源页）

struct SubscriptionModulesGridView: View {
    @EnvironmentObject var store: ModuleStore
    let subscription: SubscriptionRecord
    @State private var searchText = ""

    private var modules: [JSModule] {
        store.modules(in: subscription).filter { store.isModuleEnabled($0) }
            .filter { searchText.isEmpty || $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索模块", text: $searchText)
                        .autocorrectionDisabled()
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 16).padding(.top, 8)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 4),
                          spacing: 18) {
                    ForEach(modules) { module in
                        NavigationLink {
                            ModuleHomeView(module: module)
                        } label: {
                            MediaGridCell(title: module.name) {
                                ModuleIconView(module: module, size: 48)
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("移到媒体库外层", systemImage: "arrow.up.left.square") {
                                store.detachModule(module.id)
                            }
                        }
                    }
                }
                .padding(16)
                if modules.isEmpty {
                    Text(searchText.isEmpty ? "这个订阅里没有启用的模块" : "没有匹配的模块")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .padding(.top, 40)
                }
            }
        }
        .navigationTitle(subscription.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    SubscriptionDetailView(recordId: subscription.id)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .accessibilityLabel("订阅管理")
            }
        }
    }
}
