import SwiftUI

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

    private var enabledSubs: [SubscriptionRecord] {
        store.subscriptions.filter { $0.enabled }
            .sorted { $0.sortOrder < $1.sortOrder }
    }
    private var standaloneModules: [JSModule] {
        store.modules.filter { m in
            guard m.isEnabled else { return false }
            guard let sid = m.subscriptionId else { return true }
            return !store.subscriptions.contains { $0.id == sid }
        }
    }
    private func matches(_ name: String) -> Bool {
        searchText.isEmpty || name.localizedCaseInsensitiveContains(searchText)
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
                                let mods = Array(store.modules(in: sub).filter { $0.isEnabled }.prefix(9))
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
                    }
                    // 单个 JS 模块大图标
                    ForEach(standaloneModules.filter { matches($0.name) }) { module in
                        NavigationLink {
                            ModuleHomeView(module: module)
                        } label: {
                            MediaGridCell(title: module.name) {
                                ModuleIconView(module: module, size: 48)
                            }
                        }
                        .buttonStyle(.plain)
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
                        Image(systemName: "folder.badge.gearshape")
                    }
                    .accessibilityLabel("文件夹设置")
                }
            }
            .fullScreenCover(isPresented: $showAddEmby) { AddEmbyView().fullScreenBack() }
            .fullScreenCover(isPresented: $showFolderSettings) {
                NavigationStack {
                    Form {
                        Section("订阅文件夹显隐") {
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
                    .navigationTitle("文件夹设置")
                    .toolbar { ToolbarItem(placement: .topBarLeading) {
                        Button { showFolderSettings = false } label: { Image(systemName: "chevron.left") }
                    } }
                    .navigationBarTitleDisplayMode(.inline)
                }
                .presentationDetents([.medium, .large])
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
        store.modules(in: subscription).filter { $0.isEnabled }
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

// MARK: - 更多（卡片式，借映匣形态重写；底板没有的入口不硬造）

struct MoreView: View {
    private var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                                    GridItem(.flexible(), spacing: 14)],
                          spacing: 14) {
                    moreCard(title: "待看", subtitle: "收藏与想看的都在这",
                             icon: "bookmark.fill", color: .orange) {
                        WatchlistView()
                    }
                    moreCard(title: "播放历史", subtitle: "最近看过的内容",
                             icon: "clock.arrow.circlepath", color: .blue) {
                        HistoryView()
                            .navigationTitle("播放历史")
                    }
                    moreCard(title: "全局搜索", subtitle: "跨订阅与 Emby 找片",
                             icon: "magnifyingglass", color: .purple) {
                        GlobalSearchView()
                    }
                    moreCard(title: "环境变量", subtitle: "模块声明的变量在这填",
                             icon: "slider.horizontal.3", color: .teal) {
                        EnvVarsView()
                    }
                    moreCard(title: "备份与导入", subtitle: "导出/恢复",
                             icon: "arrow.up.arrow.down.circle.fill", color: .indigo) {
                        BackupView()
                    }
                }
                .padding(16)
                NavigationLink {
                    SettingsView()
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                            .background(Color.gray, in: RoundedRectangle(cornerRadius: 14))
                        VStack(alignment: .leading, spacing: 3) {
                            Text("设置").font(.headline)
                            Text("Fengplayer \(version)")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .padding(16)
                    .background(Color.secondary.opacity(0.1),
                                in: RoundedRectangle(cornerRadius: 18))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
            }
            .navigationTitle("更多")
        }
    }

    private func moreCard<Dest: View>(title: String, subtitle: String,
                                      icon: String, color: Color,
                                      @ViewBuilder destination: @escaping () -> Dest) -> some View {
        NavigationLink {
            destination()
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 24))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(color, in: RoundedRectangle(cornerRadius: 13))
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color.secondary.opacity(0.1),
                        in: RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
    }
}
