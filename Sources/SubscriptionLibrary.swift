import SwiftUI
import UIKit

// MARK: - 资料库筛选

/// 资料库顶部分类筛选：全部 / 订阅 / 猫源 / Emby / 已关闭。
enum LibraryFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case subscriptions = "订阅"
    case cat = "猫源"
    case emby = "Emby"
    case disabled = "已关闭"

    var id: String { rawValue }
}

/// 横向胶囊筛选条：选中 accent 填充，未选白底描边。
struct LibraryFilterChips: View {
    @Binding var selection: LibraryFilter

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.s) {
                ForEach(LibraryFilter.allCases) { filter in
                    chip(for: filter)
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.xs)
        }
    }

    private func chip(for filter: LibraryFilter) -> some View {
        let selected = selection == filter
        return Button {
            withAnimation(Theme.Motion.base) { selection = filter }
        } label: {
            Text(filter.rawValue)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .padding(.horizontal, Theme.Space.l)
                .padding(.vertical, Theme.Space.s)
                .background(selected ? Theme.accent : Theme.card, in: Capsule())
                .overlay(
                    Capsule().stroke(selected ? Color.clear : Theme.chipBorder, lineWidth: 1)
                )
                .contentShape(Capsule())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(filter.rawValue)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

// MARK: - 订阅卡片

/// 一条订阅一张横卡：图标、名字、地址、模块数、更新时间，右侧开关。
/// 关闭时整卡变灰（开关本身保持可点）；长按出更新 / 复制地址 / 删除菜单。
struct SubscriptionCardView: View {
    let record: SubscriptionRecord
    let moduleCount: Int
    let onTap: () -> Void
    let onToggle: (Bool) -> Void
    let onUpdate: () -> Void
    let onDelete: () -> Void
    var compact: Bool = false

    private var hostText: String {
        guard let url = record.url, !url.isEmpty else { return "无地址" }
        return URL(string: url)?.host ?? url
    }

    private var updatedText: String {
        guard let updatedAt = record.updatedAt else { return "未更新过" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .full
        return "更新于 \(formatter.localizedString(for: updatedAt, relativeTo: Date()))"
    }

    /// 上次更新成败：失败显尝试时间+失败，成功显更新时间（旧数据无尝试时间回落更新时间）
    private var attemptText: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .full
        if record.lastError?.isEmpty == false {
            if let at = record.lastAttemptAt {
                return "上次更新失败（\(formatter.localizedString(for: at, relativeTo: Date()))）"
            }
            return "上次更新失败"
        }
        return updatedText
    }

    var body: some View {
        if compact { compactBody } else { fullBody }
    }

    // 横排小卡照映匣：渐变底、标题左下、绿点+N 个来源·更新于
    private var compactBody: some View {
        ZStack(alignment: .topTrailing) {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 4) {
                Spacer(minLength: 0)
                Text(record.name.isEmpty ? "未命名订阅" : record.name)
                    .font(.headline).foregroundStyle(.white)
                    .lineLimit(2).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 5) {
                    Circle().fill(record.health == .ok ? Color.green
                                  : record.health == .bad ? Theme.live
                                  : Color.white.opacity(0.6))
                        .frame(width: 7, height: 7)
                    Text("\(moduleCount) 个来源 · \(attemptText)")
                        .font(.caption).foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1).truncationMode(.tail)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(Theme.gradient,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
            .opacity(record.enabled ? 1 : 0.5)
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.xl))
        }
        .buttonStyle(PressableButtonStyle())
        Toggle("", isOn: Binding(get: { record.enabled },
                                  set: { onToggle($0) }))
            .labelsHidden().tint(.white).scaleEffect(0.75)
            .padding(6)
            .accessibilityLabel("\(record.name) 订阅开关")
        }
        .contextMenu {
            Button { onUpdate() } label: {
                Label("更新订阅", systemImage: "arrow.clockwise")
            }
            Button(role: .destructive) { onDelete() } label: {
                Label("删除订阅", systemImage: "trash")
            }
        }
    }

    private var fullBody: some View {
        HStack(spacing: Theme.Space.m) {
            Button(action: onTap) {
                HStack(spacing: 14) {
                    icon
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        Text(record.name.isEmpty ? "未命名订阅" : record.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(hostText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        HStack(spacing: 6) {
                            Image(systemName: "square.grid.2x2")
                                .font(.caption2)
                            Text("\(moduleCount) 个来源")
                                .font(.caption)
                            if let delta = record.moduleCountDelta, delta != 0 {
                                Text(delta > 0 ? "+\(delta)" : "\(delta)")
                                    .font(.caption.bold())
                                    .foregroundStyle(delta > 0 ? Color.green : Theme.live)
                            }
                            // 健康徽标三态：只认真探活（实拉地址验200+可解析），
                            // 没探过显「未验」灰，不拿更新成功冒充正常
                            switch record.health {
                            case .ok:
                                Text("正常").font(.caption2.bold()).foregroundStyle(.white)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Color.green, in: Capsule())
                            case .bad:
                                Text("异常").font(.caption2.bold()).foregroundStyle(.white)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Theme.live, in: Capsule())
                            case .unverified:
                                Text("未验").font(.caption2.bold()).foregroundStyle(.secondary)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Theme.surfaceMuted, in: Capsule())
                            }
                        }
                        .foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            Circle().fill(record.health == .ok ? Color.green
                                          : record.health == .bad ? Theme.live
                                          : Color.secondary.opacity(0.5))
                                .frame(width: 7, height: 7)
                            Text(attemptText)
                                .font(.caption)
                        }
                        .foregroundStyle((record.lastError?.isEmpty == false)
                                         ? Theme.live : Color.secondary)
                        // 单次失败保留绿也外显错误（橙色警告），不藏
                        if let lastError = record.probeError ?? record.lastError,
                           !lastError.isEmpty {
                            Text(lastError)
                                .font(.caption)
                                .foregroundStyle(record.health == .bad
                                                 ? Theme.live : .orange)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    Spacer(minLength: Theme.Space.s)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .opacity(record.enabled ? 1 : 0.45)
            .grayscale(record.enabled ? 0 : 0.9)

            Toggle(
                "",
                isOn: Binding(
                    get: { record.enabled },
                    set: { onToggle($0) }
                )
            )
            .labelsHidden()
            .tint(Theme.accent)
            .accessibilityLabel("\(record.name) 订阅开关")
            .accessibilityValue(record.enabled ? "已开启" : "已关闭")
        }
        .padding(Theme.Space.l)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.xl)
                .stroke(Theme.separator, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.xl))
        .contextMenu {
            Button {
                onUpdate()
            } label: {
                Label("更新订阅", systemImage: "arrow.clockwise")
            }
            Button {
                if let url = record.url, !url.isEmpty {
                    UIPasteboard.general.string = url
                }
            } label: {
                Label("复制地址", systemImage: "doc.on.doc")
            }
            .disabled(record.url?.isEmpty ?? true)
            Divider()
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("删除订阅", systemImage: "trash")
            }
        }
    }

    private var icon: some View {
        ZStack {
            if record.enabled {
                RoundedRectangle(cornerRadius: Theme.Radius.l)
                    .fill(Theme.gradient)
            } else {
                RoundedRectangle(cornerRadius: Theme.Radius.l)
                    .fill(Theme.surfaceMuted)
            }
            Image(systemName: "square.stack.3d.up.fill")
                .font(.title2)
                .foregroundStyle(record.enabled ? Color.white : Color.secondary)
        }
        .frame(width: 56, height: 56)
    }
}

// MARK: - 订阅详情

/// 订阅详情：顶部订阅信息与更新 / 删除，下方该订阅的模块列表。
/// 记录被删后（或 id 不存在）显示已删除提示，不崩、不留空页。
struct SubscriptionDetailView: View {
    let recordId: String
    // 全屏 cover 呈现时才要根页返回（无系统返回/下滑关闭）；
    // 从媒体库推入时系统返回已在，不叠第二份防双箭头。
    // 返回进根页工具栏左位（见 body toolbar），推入源页后工具栏
    // 整份换成源页系统返回，结构上不穿透（夜社源页双箭头根因：
    // 旧 overlay 悬浮钮穿透推入页与系统返回同屏）。
    var showsFloatingBack = false

    @EnvironmentObject private var store: ModuleStore
    @Environment(\.dismiss) private var dismiss

    @State private var configModule: JSModule?
    @State private var showDeleteConfirm = false
    @State private var pendingDeleteModule: JSModule?
    @State private var updating = false
    @State private var updateMessage: String?
    // 逐源真检测三态：不在表里=未验（灰），检测中转圈，ok 绿，bad 红+原因
    enum ModuleProbe { case checking, ok, bad(String) }
    @State private var moduleHealth: [String: ModuleProbe] = [:]
    @State private var detecting = false
    @State private var detectTask: Task<Void, Never>?
    @State private var healthCheckedAt: Date?
    @State private var healthLoaded = false

    // 检测结果持久化：状态+原因+时间落盘，重进回显上次结果不许清零
    private struct HealthEntry: Codable {
        var ok: Bool
        var reason: String?
        var at: Double
    }
    private var healthKey: String { "moduleHealth.v1.\(recordId)" }
    private func loadHealth() {
        guard !healthLoaded else { return }
        healthLoaded = true
        guard let data = UserDefaults.standard.data(forKey: healthKey),
              let entries = try? JSONDecoder().decode([String: HealthEntry].self,
                                                       from: data)
        else { return }
        for (id, e) in entries {
            moduleHealth[id] = e.ok ? .ok : .bad(e.reason ?? "异常")
        }
        if let latest = entries.values.map(\.at).max() {
            healthCheckedAt = Date(timeIntervalSince1970: latest)
        }
    }
    private func saveHealth() {
        var entries: [String: HealthEntry] = [:]
        if let data = UserDefaults.standard.data(forKey: healthKey),
           let old = try? JSONDecoder().decode([String: HealthEntry].self, from: data) {
            entries = old
        }
        let now = Date().timeIntervalSince1970
        for (id, probe) in moduleHealth {
            switch probe {
            case .ok: entries[id] = HealthEntry(ok: true, reason: nil, at: now)
            case .bad(let r): entries[id] = HealthEntry(ok: false, reason: r, at: now)
            case .checking: break
            }
        }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: healthKey)
        }
        healthCheckedAt = Date()
    }

    private var record: SubscriptionRecord? {
        store.subscriptions.first { $0.id == recordId }
    }

    var body: some View {
        // cover 呈现自带栈；媒体库推入用外层栈（套栈吞系统返回，
        // 推入源页后回不到订阅页），只在 cover 时包 NavigationStack
        if showsFloatingBack {
            NavigationStack { content }
        } else {
            content
        }
    }
    private var content: some View {
            Group {
                if let record {
                    detailList(record)
                } else {
                    deletedPlaceholder
                }
            }
            .background(Theme.bg)
            .onAppear { loadHealth() }
            .navigationTitle(record?.name ?? "订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if showsFloatingBack {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { dismiss() } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 20, weight: .bold))
                        }
                        .accessibilityLabel("返回")
                    }
                }
            }
    }

    // MARK: 已删除占位

    private var deletedPlaceholder: some View {
        VStack(spacing: Theme.Space.l) {
            ContentUnavailableView(
                "订阅已删除",
                systemImage: "trash.slash",
                description: Text("这条订阅已经不存在了，可能刚被删除。")
            )
            Button("关闭") { dismiss() }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
        }
        .padding(Theme.Space.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 详情列表

    // 照映匣简化：汇总卡 + 源列表；更新/删除/启用/复制地址收右上菜单，
    // 不再占首屏一张大表（名称/地址/模块/健康/更新全撤，信息进菜单与汇总卡）
    private func detailList(_ record: SubscriptionRecord) -> some View {
        let modules = store.modules(in: record)
        return List {
            Section {
                summaryCard(record, modules: modules)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            Section {
                if modules.isEmpty {
                    Text("这个订阅还没有模块，点右上菜单「更新订阅」拉一次。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(modules) { module in
                        moduleRow(module)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { runUpdate(record) } label: {
                        Label(updating ? "正在更新…" : "更新订阅",
                              systemImage: "arrow.clockwise")
                    }
                    .disabled(updating)
                    Toggle(isOn: Binding(
                        get: { record.enabled },
                        set: { store.setSubscriptionEnabled(record.id, $0) }
                    )) {
                        Label("启用订阅", systemImage: "power")
                    }
                    if let url = record.url, !url.isEmpty {
                        Button { UIPasteboard.general.string = url } label: {
                            Label("复制地址", systemImage: "doc.on.doc")
                        }
                    }
                    if let updatedAt = record.updatedAt {
                        Text("更新于 \(updatedAt.formatted(.relative(presentation: .named)))")
                    }
                    Divider()
                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        Label("删除订阅", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.primary)
                }
                .accessibilityLabel("订阅菜单")
            }
        }
        .task { await store.probeSubscription(record) }
        .onDisappear { detectTask?.cancel() }
        .fullScreenCover(item: $configModule) { module in
            ModuleConfigView(module: module)
        }
        .confirmationDialog(
            "删除订阅「\(record.name)」？",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("删除订阅和 \(modules.count) 个模块", role: .destructive) {
                store.deleteSubscription(record.id)
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将同时删除这个订阅下的 \(modules.count) 个模块，此操作不可撤销。")
        }
        .confirmationDialog(
            pendingDeleteModule.map { "删除模块「\($0.name)」？" } ?? "删除模块？",
            isPresented: Binding(get: { pendingDeleteModule != nil },
                                 set: { if !$0 { pendingDeleteModule = nil } }),
            titleVisibility: .visible
        ) {
            if let module = pendingDeleteModule {
                Button("删除模块及其配置/缓存", role: .destructive) {
                    store.remove(module)
                    pendingDeleteModule = nil
                }
            }
            Button("取消", role: .cancel) { pendingDeleteModule = nil }
        } message: {
            Text("此操作不可撤销，重新导入订阅可恢复模块")
        }
        .alert(
            "订阅更新",
            isPresented: Binding(
                get: { updateMessage != nil },
                set: { if !$0 { updateMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) { updateMessage = nil }
        } message: {
            Text(updateMessage ?? "")
        }
    }

    // 汇总卡（照映匣）：N 点播源 + 状态条按三态比例 + 正常/异常/未验计数 + 全部检测
    private func summaryCard(_ record: SubscriptionRecord, modules: [JSModule]) -> some View {
        let ok = modules.filter { if case .ok = moduleHealth[$0.id] { return true }; return false }.count
        let bad = modules.filter { if case .bad = moduleHealth[$0.id] { return true }; return false }.count
        let checked = ok + bad
        let unverified = modules.count - checked
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(modules.count)").font(.largeTitle.bold())
                Text("点播源").foregroundStyle(.secondary)
                Spacer()
                if let err = record.probeError ?? record.lastError, !err.isEmpty {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(record.health == .bad ? Theme.live : .orange)
                        .lineLimit(1)
                }
            }
            GeometryReader { geo in
                HStack(spacing: 0) {
                    if modules.isEmpty {
                        Capsule().fill(Theme.surfaceMuted)
                    } else {
                        if ok > 0 {
                            Capsule().fill(Color.green)
                                .frame(width: geo.size.width * CGFloat(ok) / CGFloat(modules.count))
                        }
                        if bad > 0 {
                            Capsule().fill(Theme.live)
                                .frame(width: geo.size.width * CGFloat(bad) / CGFloat(modules.count))
                        }
                        if unverified > 0 {
                            Capsule().fill(Theme.surfaceMuted)
                                .frame(width: geo.size.width * CGFloat(unverified) / CGFloat(modules.count))
                        }
                    }
                }
            }
            .frame(height: 8)
            HStack(spacing: 8) {
                // 三态计数与全部检测小胶囊同排一行（照映匣图），字号缩小保一行
                Text("● 正常 \(ok)").foregroundStyle(Color.green)
                Text("● 异常 \(bad)").foregroundStyle(Theme.live)
                Text("● 未验 \(unverified)").foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button {
                    detectAll(modules)
                } label: {
                    if detecting {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("检测中 \(checked)/\(modules.count)")
                        }
                    } else {
                        Label("全部检测", systemImage: "stethoscope")
                    }
                }
                .font(.caption.bold())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Theme.surfaceMuted, in: Capsule())
                .disabled(detecting || modules.isEmpty)
            }
            .font(.caption)
            .lineLimit(1)
            if let healthCheckedAt, !detecting {
                Text("上次检测 \(healthCheckedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
    }

    // 全部检测：逐源实拉 home，条目为空再拉首分类；有数据绿、报错/无数据红、
    // 超时红并写明。并发上限 4，111 个源也不一拥而上。
    private func detectAll(_ modules: [JSModule]) {
        guard !detecting else { return }
        detecting = true
        for m in modules { moduleHealth[m.id] = .checking }
        detectTask = Task {
            await withTaskGroup(of: (String, ModuleProbe).self) { group in
                var iterator = modules.makeIterator()
                var running = 0
                func addNext() {
                    guard let m = iterator.next() else { return }
                    running += 1
                    group.addTask { (m.id, await Self.probeModule(m)) }
                }
                for _ in 0..<min(4, modules.count) { addNext() }
                while running > 0 {
                    guard let (id, result) = await group.next() else { break }
                    running -= 1
                    if Task.isCancelled { group.cancelAll(); break }
                    moduleHealth[id] = result
                    saveHealth()
                    addNext()
                }
            }
            detecting = false
        }
    }

    private static func probeModule(_ module: JSModule) async -> ModuleProbe {
        let host = ModuleHost(module: module)
        do {
            let home: HomeResult = try await withTimeout(seconds: 15) {
                try await host.call("home", params: ["extra": [:]])
            }
            if !home.items.isEmpty { return .ok }
            if let first = Category.landing(in: home.categories).map({ $0.1 ?? $0.0 }) {
                let list: ListResult = try await withTimeout(seconds: 15) {
                    try await host.call("category", params: [
                        "categoryId": first.id, "page": 1, "filters": [:], "extra": [:]])
                }
                if !list.items.isEmpty { return .ok }
            }
            return .bad("首页/分类无数据")
        } catch {
            if error is ProbeTimeout { return .bad("检测超时（15 秒）") }
            return .bad(String(error.localizedDescription.prefix(40)))
        }
    }

    private struct ProbeTimeout: Error {}
    private static func withTimeout<T: Sendable>(seconds: Double,
                                                 _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw ProbeTimeout()
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw ProbeTimeout() }
            return result
        }
    }

    // MARK: 模块行

    @ViewBuilder
    private func statusDot(_ module: JSModule) -> some View {
        switch moduleHealth[module.id] {
        case .ok:
            Circle().fill(Color.green).frame(width: 8, height: 8)
                .accessibilityLabel("检测正常")
        case .bad:
            Circle().fill(Theme.live).frame(width: 8, height: 8)
                .accessibilityLabel("检测异常")
        case .checking:
            ProgressView().controlSize(.mini)
        case nil:
            Circle().fill(Color.secondary.opacity(0.4)).frame(width: 8, height: 8)
                .accessibilityLabel("未检测")
        }
    }

    private func moduleRow(_ module: JSModule) -> some View {
        ZStack {
            // 整行可点进模块首页；配置按钮与开关在上层，各自吃自己的点击。
            NavigationLink {
                ModuleHomeView(module: module)
            } label: {
                EmptyView()
            }
            .opacity(0)

            HStack(spacing: Theme.Space.m) {
                Text(String((module.name.isEmpty ? module.id : module.name).prefix(1)))
                    .font(.headline.bold()).foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Theme.gradient, in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    HStack(spacing: 6) {
                        Text(module.name.isEmpty ? module.id : module.name)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        statusDot(module)
                    }
                    Text(module.version.isEmpty ? "版本未知" : "v\(module.version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if case .bad(let reason) = moduleHealth[module.id] {
                        Text(reason).font(.caption2).foregroundStyle(Theme.live)
                            .lineLimit(1)
                    }
                }
                .opacity(module.isEnabled ? 1 : 0.45)
                .grayscale(module.isEnabled ? 0 : 0.9)

                Spacer(minLength: Theme.Space.s)

                if let schema = module.configSchemaJSON, !schema.isEmpty {
                    Button {
                        configModule = module
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .foregroundStyle(Theme.accent)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("配置 \(module.name)")
                }

                Toggle(
                    "",
                    isOn: Binding(
                        get: { module.isEnabled },
                        set: { store.setModuleEnabled(module.id, $0) }
                    )
                )
                .labelsHidden()
                .tint(Theme.accent)
                .accessibilityLabel("\(module.name) 模块开关")
                .accessibilityValue(module.isEnabled ? "已开启" : "已关闭")
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                pendingDeleteModule = module
            } label: {
                Label("删除模块", systemImage: "trash")
            }
        }
        .contextMenu {
            if let schema = module.configSchemaJSON, !schema.isEmpty {
                Button { configModule = module } label: {
                    Label("模块配置", systemImage: "slider.horizontal.3")
                }
            }
            Button {
                store.setModuleEnabled(module.id, !module.isEnabled)
            } label: {
                Label(module.isEnabled ? "停用模块" : "启用模块",
                      systemImage: module.isEnabled ? "pause.circle" : "play.circle")
            }
            Button { UIPasteboard.general.string = module.id } label: {
                Label("复制模块 ID", systemImage: "doc.on.doc")
            }
            Divider()
            Button(role: .destructive) { pendingDeleteModule = module } label: {
                Label("删除模块", systemImage: "trash")
            }
        }
    }

    // MARK: 更新

    private func runUpdate(_ record: SubscriptionRecord) {
        guard !updating else { return }
        updating = true
        Task {
            let message: String
            do {
                message = try await store.updateSubscription(record)
            } catch {
                message = "更新失败：\(error.localizedDescription)"
            }
            await MainActor.run {
                updating = false
                updateMessage = message
            }
        }
    }
}
