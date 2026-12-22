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
        // 开关 tint 不许白色（0.3.121）：渐变底上白 tint 开/关都是一颗
        // 白色空胶囊，用户问「这是什么」。accent 填充+深底衬，开绿关灰
        // 一眼可辨；accessibilityValue 补开/关态
        Toggle("", isOn: Binding(get: { record.enabled },
                                  set: { onToggle($0) }))
            .labelsHidden().tint(Theme.accent).scaleEffect(0.75)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.black.opacity(0.25), in: Capsule())
            .padding(6)
            .accessibilityLabel("\(record.name) 订阅开关")
            .accessibilityValue(record.enabled ? "已开启" : "已关闭")
        }
        .contextMenu {
            Button { onUpdate() } label: {
                Label("更新订阅", systemImage: "arrow.clockwise")
            }
            // 复制链接恢复（0.3.121）：大卡菜单一直有，横排小卡漏了，
            // 用户长按只有更新/删除。两处同菜单同文案+复制后 toast
            Button {
                if let url = record.url, !url.isEmpty {
                    UIPasteboard.general.string = url
                    NotificationCenter.default.post(
                        name: Notification.Name("MerlinToast"),
                        object: "订阅链接已复制")
                }
            } label: {
                Label("复制链接", systemImage: "doc.on.doc")
            }
            .disabled(record.url?.isEmpty ?? true)
            Divider()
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
                    NotificationCenter.default.post(
                        name: Notification.Name("MerlinToast"),
                        object: "订阅链接已复制")
                }
            } label: {
                Label("复制链接", systemImage: "doc.on.doc")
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


// MARK: - 逐源健康检测（订阅详情与订阅浏览内页共用一份）

/// 逐源真检测：不在表里=未检测（灰），checking 转圈，
/// ok 分正常（绿）/较慢（橙，照映匣健康条三档），bad 红+原因。
enum ModuleHealthProbe: Equatable {
    case checking
    case ok(slow: Bool)
    case bad(String)
}

enum ModuleHealthStore {
    /// 较慢阈值：home（+首分类）总耗时超过此秒数算较慢。
    /// 映匣阈值未知，这是我方口径，真机看合不合适再调。
    static let slowThreshold: TimeInterval = 5

    private struct Entry: Codable {
        var ok: Bool
        var reason: String?
        var at: Double
        var slow: Bool?   // 旧数据无此字段=nil，按正常回显，重检后更新
    }

    private static func key(_ recordId: String) -> String {
        "moduleHealth.v1.\(recordId)"
    }

    /// 读落盘结果：重进回显上次检测，不清零。
    static func load(recordId: String) -> (health: [String: ModuleHealthProbe],
                                            checkedAt: Date?) {
        guard let data = UserDefaults.standard.data(forKey: key(recordId)),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return ([:], nil) }
        var health: [String: ModuleHealthProbe] = [:]
        for (id, e) in entries {
            health[id] = e.ok ? .ok(slow: e.slow ?? false)
                              : .bad(e.reason ?? "异常")
        }
        let checkedAt = entries.values.map(\.at).max()
            .map { Date(timeIntervalSince1970: $0) }
        return (health, checkedAt)
    }

    /// 写落盘：与旧条目合并（已删模块的旧结果不主动清，计数只数现存模块）。
    @discardableResult
    static func save(recordId: String,
                     health: [String: ModuleHealthProbe]) -> Date {
        var entries: [String: Entry] = [:]
        if let data = UserDefaults.standard.data(forKey: key(recordId)),
           let old = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = old
        }
        let now = Date().timeIntervalSince1970
        for (id, probe) in health {
            switch probe {
            case .ok(let slow):
                entries[id] = Entry(ok: true, reason: nil, at: now, slow: slow)
            case .bad(let r):
                entries[id] = Entry(ok: false, reason: r, at: now, slow: nil)
            case .checking:
                break
            }
        }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key(recordId))
        }
        return Date()
    }

    /// 逐源实拉 home，条目为空再拉首分类；有数据 ok（按耗时分正常/较慢），
    /// 报错/无数据/超时 bad 并写明原因。
    static func probe(_ module: JSModule) async -> ModuleHealthProbe {
        let started = Date()
        let host = ModuleHost(module: module)
        do {
            let home: HomeResult = try await withTimeout(seconds: 15) {
                try await host.call("home", params: ["extra": [:]])
            }
            if !home.items.isEmpty {
                return .ok(slow: Date().timeIntervalSince(started) > slowThreshold)
            }
            if let first = Category.landing(in: home.categories).map({ $0.1 ?? $0.0 }) {
                let list: ListResult = try await withTimeout(seconds: 15) {
                    try await host.call("category", params: [
                        "categoryId": first.id, "page": 1, "filters": [:], "extra": [:]])
                }
                if !list.items.isEmpty {
                    return .ok(slow: Date().timeIntervalSince(started) > slowThreshold)
                }
            }
            return .bad("首页/分类无数据")
        } catch {
            if error is ProbeTimeout { return .bad("检测超时（15 秒）") }
            return .bad(String(error.localizedDescription.prefix(40)))
        }
    }

    struct ProbeTimeout: Error {}
    static func withTimeout<T: Sendable>(
        seconds: Double,
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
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
    // 逐源真检测与订阅浏览内页共用 ModuleHealthStore（同一份落盘，
    // 两处计数一致）：不在表里=未检测，ok 分正常/较慢，bad 红+原因
    @State private var moduleHealth: [String: ModuleHealthProbe] = [:]
    @State private var detecting = false
    @State private var detectTask: Task<Void, Never>?
    @State private var healthCheckedAt: Date?
    @State private var healthLoaded = false

    private func loadHealth() {
        guard !healthLoaded else { return }
        healthLoaded = true
        let loaded = ModuleHealthStore.load(recordId: recordId)
        moduleHealth = loaded.health
        healthCheckedAt = loaded.checkedAt
    }
    private func saveHealth() {
        healthCheckedAt = ModuleHealthStore.save(recordId: recordId,
                                                 health: moduleHealth)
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
                            Label("复制链接", systemImage: "doc.on.doc")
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
        let ok = modules.filter { moduleHealth[$0.id] == .ok(slow: false) }.count
        let slow = modules.filter { moduleHealth[$0.id] == .ok(slow: true) }.count
        let bad = modules.filter { if case .bad = moduleHealth[$0.id] { return true }; return false }.count
        let checked = ok + slow + bad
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
                        if slow > 0 {
                            Capsule().fill(Color.orange)
                                .frame(width: geo.size.width * CGFloat(slow) / CGFloat(modules.count))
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
                Text("● 较慢 \(slow)").foregroundStyle(Color.orange)
                if bad > 0 {
                    Text("● 异常 \(bad)").foregroundStyle(Theme.live)
                }
                Text("● 未检测 \(unverified)").foregroundStyle(.secondary)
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
            await withTaskGroup(of: (String, ModuleHealthProbe).self) { group in
                var iterator = modules.makeIterator()
                var running = 0
                func addNext() {
                    guard let m = iterator.next() else { return }
                    running += 1
                    group.addTask { (m.id, await ModuleHealthStore.probe(m)) }
                }
                for _ in 0..<min(4, modules.count) { addNext() }
                var pending: [(String, ModuleHealthProbe)] = []
                while running > 0 {
                    guard let (id, result) = await group.next() else { break }
                    running -= 1
                    if Task.isCancelled { group.cancelAll(); break }
                    // 批量刷 UI+落盘（0.3.120 卡死修）：147 源逐个结果
                    // 改 @State 全表重渲染+UserDefaults 全量编码写，
                    // 主线程被刷爆。攒 8 个或跑完才刷一次。
                    pending.append((id, result))
                    if pending.count >= 8 || running == 0 {
                        for (pid, presult) in pending { moduleHealth[pid] = presult }
                        pending = []
                        saveHealth()
                    }
                    addNext()
                }
                if !pending.isEmpty {
                    for (pid, presult) in pending { moduleHealth[pid] = presult }
                    saveHealth()
                }
            }
            detecting = false
        }
    }

    // MARK: 模块行

    @ViewBuilder
    private func statusDot(_ module: JSModule) -> some View {
        switch moduleHealth[module.id] {
        case .ok(slow: false):
            Circle().fill(Color.green).frame(width: 8, height: 8)
                .accessibilityLabel("检测正常")
        case .ok(slow: true):
            Circle().fill(Color.orange).frame(width: 8, height: 8)
                .accessibilityLabel("检测较慢")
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

// MARK: - 订阅浏览内页（照映匣）

/// 点「浏览 / 全部 / 资料库·订阅」进来的内页，照映匣形态：
/// 顶部一条订阅一个分类胶囊（名 + 源数，选中黑底白字），
/// 下面选中订阅的健康条（N 点播源 + 正常/较慢/异常/未检测比例条 + 全部检测），
/// 再下面该订阅的源列表（首字色块 + 名 + 健康点 + 箭头，点行进源）。
/// 订阅级管理（更新/详情/复制地址/开关/删除）收健康卡右上菜单，
/// 源级配置/停用/删除走长按菜单，不占行面。
struct SubscriptionBrowseView: View {
    let records: [SubscriptionRecord]
    /// 混合胶囊「网盘与服务器」成员（Emby/猫源，0.3.120 补 0.3.119
    /// 没做满）：与订阅胶囊同排，点行进各自原页；服务器不做逐源
    /// 健康检测，不假装有健康条计数。
    var serverEntries: [LibraryEntry] = []
    let onOpenDetail: (SubscriptionRecord) -> Void
    let onUpdate: (SubscriptionRecord) -> Void
    let onDelete: (SubscriptionRecord) -> Void

    @EnvironmentObject private var store: ModuleStore

    @State private var selectedId: String?
    @State private var healthByRecord: [String: [String: ModuleHealthProbe]] = [:]
    @State private var checkedAtByRecord: [String: Date] = [:]
    @State private var loadedRecordIds: Set<String> = []
    @State private var detectingIds: Set<String> = []
    @State private var detectTasks: [String: Task<Void, Never>] = [:]
    @State private var configModule: JSModule?
    @State private var pendingDeleteModule: JSModule?
    // 选择/编辑（0.3.120 补映匣内页右上两钮）：多选当前胶囊的源，
    // 批量启用/停用/删除；编辑菜单含全选/反选。不做源排序——
    // 模块顺序归订阅更新，本地排了下次更新就冲掉，不假装能排。
    @State private var selecting = false
    @State private var selectedModuleIds: Set<String> = []
    @State private var showBatchDelete = false

    private static let serversId = "__servers__"
    private static let allId = "__all__"
    private var showingServers: Bool {
        selectedId == Self.serversId && !serverEntries.isEmpty
    }
    // 内页左上「全部」（0.3.121 用户令）：全部订阅的源合一列表，
    // 右上选择/编辑照旧；胶囊点任一订阅切回单订阅
    private var showingAll: Bool { selectedId == Self.allId }
    private var allPairs: [(SubscriptionRecord, JSModule)] {
        records.flatMap { record in
            store.modules(in: record).map { (record, $0) }
        }
    }

    private var selected: SubscriptionRecord? {
        records.first { $0.id == selectedId } ?? records.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            browseHeader
            capsuleRow
            if showingAll {
                let pairs = allPairs
                allCard(pairs: pairs)
                if selecting { batchBar(modules: pairs.map { $0.1 }) }
                allSourceList(pairs: pairs)
            } else if showingServers {
                serverCard
                serverList
            } else if let record = selected {
                let modules = store.modules(in: record)
                healthCard(record, modules: modules)
                if selecting { batchBar(modules: modules) }
                sourceList(record, modules: modules)
            }
        }
        .onAppear { loadHealthIfNeeded() }
        .onChange(of: selectedId) { _ in loadHealthIfNeeded() }
        .onDisappear {
            // 离页取消检测，清掉 checking 残留，免得重进假转圈
            for (recordId, task) in detectTasks {
                task.cancel()
                healthByRecord[recordId] = (healthByRecord[recordId] ?? [:])
                    .filter { $0.value != .checking }
            }
            detectTasks = [:]
            detectingIds = []
        }
        .fullScreenCover(item: $configModule) { module in
            ModuleConfigView(module: module)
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
        .confirmationDialog(
            "删除选中的 \(selectedModuleIds.count) 个模块？",
            isPresented: $showBatchDelete,
            titleVisibility: .visible
        ) {
            Button("删除模块及其配置/缓存", role: .destructive) {
                for module in store.modules where selectedModuleIds.contains(module.id) {
                    store.remove(module)
                }
                selectedModuleIds = []
                selecting = false
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作不可撤销，重新导入订阅可恢复模块")
        }
    }

    // MARK: 选择/编辑头（照映匣内页右上）

    private var browseHeader: some View {
        HStack(spacing: 16) {
            Button {
                selecting = false
                selectedModuleIds = []
                withAnimation(Theme.Motion.base) { selectedId = Self.allId }
            } label: {
                HStack(spacing: 6) {
                    Text("全部")
                    Text("\(allPairs.count)")
                        .foregroundStyle(showingAll
                                         ? Theme.selectedFg.opacity(0.65)
                                         : Color.secondary)
                }
                .font(.subheadline.weight(showingAll ? .semibold : .regular))
                .foregroundStyle(showingAll ? Theme.selectedFg : Color.primary)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(showingAll ? Theme.selectedBg : Theme.card,
                            in: Capsule())
                .overlay(Capsule().stroke(
                    showingAll ? Color.clear : Theme.chipBorder, lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("全部，\(allPairs.count) 个源")
            .accessibilityAddTraits(showingAll ? [.isSelected] : [])
            Spacer()
            if selecting {
                Button("完成") {
                    selecting = false
                    selectedModuleIds = []
                }
                .font(.subheadline.bold())
            } else {
                Button("选择") { selecting = true }
                    .font(.subheadline)
                    .disabled(showingServers)
                Menu {
                    Button {
                        selecting = true
                        if showingAll {
                            selectedModuleIds = Set(allPairs.map { $0.1.id })
                        } else if let record = selected {
                            selectedModuleIds = Set(store.modules(in: record).map { $0.id })
                        }
                    } label: { Label(showingAll ? "全选全部源" : "全选当前订阅源", systemImage: "checkmark.circle") }
                    Button {
                        selecting = true
                        if showingAll {
                            let all = Set(allPairs.map { $0.1.id })
                            selectedModuleIds = all.subtracting(selectedModuleIds)
                        } else if let record = selected {
                            let all = Set(store.modules(in: record).map { $0.id })
                            selectedModuleIds = all.subtracting(selectedModuleIds)
                        }
                    } label: { Label("反选", systemImage: "arrow.left.arrow.right.circle") }
                } label: {
                    Text("编辑").font(.subheadline)
                }
                .disabled(showingServers)
            }
        }
    }

    private func batchBar(modules: [JSModule]) -> some View {
        HStack(spacing: 16) {
            Text("已选 \(selectedModuleIds.count) 个")
                .font(.footnote).foregroundStyle(.secondary)
            Spacer()
            Button("启用") {
                selectedModuleIds.forEach { store.setModuleEnabled($0, true) }
            }.disabled(selectedModuleIds.isEmpty)
            Button("停用") {
                selectedModuleIds.forEach { store.setModuleEnabled($0, false) }
            }.disabled(selectedModuleIds.isEmpty)
            Button("删除", role: .destructive) {
                showBatchDelete = true
            }.disabled(selectedModuleIds.isEmpty)
        }
        .font(.subheadline)
    }

    // MARK: 全部（左上入口）

    private func allCard(pairs: [(SubscriptionRecord, JSModule)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(pairs.count)").font(.system(size: 40, weight: .bold))
                Text("点播源").foregroundStyle(.secondary)
            }
            Text("\(records.count) 个订阅的源合一列表，健康检测在各订阅胶囊里跑。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
    }

    @ViewBuilder
    private func allSourceList(pairs: [(SubscriptionRecord, JSModule)]) -> some View {
        if pairs.isEmpty {
            Text("还没有源，更新订阅后回来。")
                .font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(.top, 24)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(Array(pairs.enumerated()), id: \.element.1.id) { pair in
                    sourceRow(pair.element.0, module: pair.element.1)
                    if pair.offset < pairs.count - 1 {
                        Divider().padding(.leading, 68)
                    }
                }
            }
            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
        }
    }

    // MARK: 网盘与服务器混合胶囊内容

    private var serverCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(serverEntries.count)").font(.system(size: 40, weight: .bold))
                Text("服务器").foregroundStyle(.secondary)
            }
            Text("Emby 与猫源不做逐源健康检测，点行进原页看连通。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
    }

    private var serverList: some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(serverEntries.enumerated()), id: \.element.id) { pair in
                NavigationLink {
                    libraryEntryDestination(pair.element)
                } label: {
                    HStack(spacing: 14) {
                        LibraryEntryIcon(entry: pair.element, size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pair.element.title)
                                .font(.body).foregroundStyle(.primary).lineLimit(1)
                            Text(pair.element.subtitle)
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
                if pair.offset < serverEntries.count - 1 {
                    Divider().padding(.leading, 68)
                }
            }
        }
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
    }

    // MARK: 分类胶囊（一条订阅一个，名 + 源数）

    private var capsuleRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                if !serverEntries.isEmpty {
                    let isSelected = showingServers
                    Button {
                        selecting = false
                        selectedModuleIds = []
                        withAnimation(Theme.Motion.base) {
                            selectedId = Self.serversId
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text("网盘与服务器").lineLimit(1)
                            Text("\(serverEntries.count)")
                                .foregroundStyle(isSelected
                                                 ? Theme.selectedFg.opacity(0.65)
                                                 : Color.secondary)
                        }
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Theme.selectedFg : Color.primary)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(isSelected ? Theme.selectedBg : Theme.card,
                                    in: Capsule())
                        .overlay(Capsule().stroke(
                            isSelected ? Color.clear : Theme.chipBorder, lineWidth: 1))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("网盘与服务器，\(serverEntries.count) 个")
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                }
                ForEach(records) { record in
                    let isSelected = !showingServers && !showingAll && record.id == selected?.id
                    Button {
                        selecting = false
                        selectedModuleIds = []
                        withAnimation(Theme.Motion.base) { selectedId = record.id }
                    } label: {
                        HStack(spacing: 6) {
                            Text(record.name.isEmpty ? "未命名订阅" : record.name)
                                .lineLimit(1)
                            Text("\(store.modules(in: record).count)")
                                .foregroundStyle(isSelected
                                                 ? Theme.selectedFg.opacity(0.65)
                                                 : Color.secondary)
                        }
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Theme.selectedFg : Color.primary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(isSelected ? Theme.selectedBg : Theme.card,
                                    in: Capsule())
                        .overlay(Capsule().stroke(
                            isSelected ? Color.clear : Theme.chipBorder, lineWidth: 1))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("\(record.name)，\(store.modules(in: record).count) 个源")
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: 健康条

    private func healthCard(_ record: SubscriptionRecord,
                            modules: [JSModule]) -> some View {
        let health = healthByRecord[record.id] ?? [:]
        let ok = modules.filter { health[$0.id] == .ok(slow: false) }.count
        let slow = modules.filter { health[$0.id] == .ok(slow: true) }.count
        let bad = modules.filter {
            if case .bad = health[$0.id] { return true }; return false
        }.count
        let checked = ok + slow + bad
        let unchecked = modules.count - checked
        let detecting = detectingIds.contains(record.id)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(modules.count)").font(.system(size: 40, weight: .bold))
                Text("点播源").foregroundStyle(.secondary)
                Spacer()
                subscriptionMenu(record)
            }
            GeometryReader { geo in
                HStack(spacing: 0) {
                    if modules.isEmpty {
                        Capsule().fill(Theme.surfaceMuted)
                    } else {
                        segment(Color.green, ok, total: modules.count, width: geo.size.width)
                        segment(Color.orange, slow, total: modules.count, width: geo.size.width)
                        segment(Theme.live, bad, total: modules.count, width: geo.size.width)
                        segment(Theme.surfaceMuted, unchecked,
                                total: modules.count, width: geo.size.width)
                    }
                }
            }
            .frame(height: 8)
            HStack(spacing: 14) {
                Text("● 正常 \(ok)").foregroundStyle(Color.green)
                Text("● 较慢 \(slow)").foregroundStyle(Color.orange)
                if bad > 0 {
                    Text("● 异常 \(bad)").foregroundStyle(Theme.live)
                }
                Text("● 未检测 \(unchecked)").foregroundStyle(.secondary)
            }
            .font(.subheadline)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            HStack(spacing: 8) {
                if let at = checkedAtByRecord[record.id], !detecting {
                    Text("上次检测 \(at.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    detectAll(record, modules: modules)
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
                .font(.subheadline.bold())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(Theme.surfaceMuted, in: Capsule())
                .disabled(detecting || modules.isEmpty)
            }
        }
        .padding(18)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
    }

    @ViewBuilder
    private func segment(_ color: Color, _ count: Int,
                         total: Int, width: CGFloat) -> some View {
        if count > 0 {
            Capsule().fill(color)
                .frame(width: width * CGFloat(count) / CGFloat(total))
        }
    }

    private func subscriptionMenu(_ record: SubscriptionRecord) -> some View {
        Menu {
            Button { onUpdate(record) } label: {
                Label("更新订阅", systemImage: "arrow.clockwise")
            }
            Button { onOpenDetail(record) } label: {
                Label("订阅详情", systemImage: "list.bullet")
            }
            Toggle(isOn: Binding(
                get: { record.enabled },
                set: { store.setSubscriptionEnabled(record.id, $0) }
            )) {
                Label("启用订阅", systemImage: "power")
            }
            if let url = record.url, !url.isEmpty {
                Button { UIPasteboard.general.string = url } label: {
                    Label("复制链接", systemImage: "doc.on.doc")
                }
            }
            Divider()
            Button(role: .destructive) { onDelete(record) } label: {
                Label("删除订阅", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("\(record.name) 订阅菜单")
    }

    // MARK: 源列表

    @ViewBuilder
    private func sourceList(_ record: SubscriptionRecord,
                            modules: [JSModule]) -> some View {
        if modules.isEmpty {
            Text("这个订阅还没有源，点健康卡右上菜单「更新订阅」拉一次。")
                .font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(.top, 24)
        } else {
            // LazyVStack（0.3.120 卡死修）：147 源 VStack 全量建行
            // （NavigationLink+contextMenu 每行一份）打开即卡，
            // 懒加载只建可见行。
            LazyVStack(spacing: 0) {
                ForEach(Array(modules.enumerated()), id: \.element.id) { pair in
                    sourceRow(record, module: pair.element)
                    if pair.offset < modules.count - 1 {
                        Divider().padding(.leading, 68)
                    }
                }
            }
            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
        }
    }

    @ViewBuilder
    private func sourceRow(_ record: SubscriptionRecord,
                           module: JSModule) -> some View {
        if selecting {
            Button {
                if selectedModuleIds.contains(module.id) {
                    selectedModuleIds.remove(module.id)
                } else {
                    selectedModuleIds.insert(module.id)
                }
            } label: { sourceRowLabel(record, module: module) }
            .buttonStyle(PressableButtonStyle())
        } else {
            NavigationLink {
                ModuleHomeView(module: module)
            } label: { sourceRowLabel(record, module: module) }
            .buttonStyle(PressableButtonStyle())
            .contextMenu { sourceContextMenu(module) }
        }
    }

    @ViewBuilder
    private func sourceContextMenu(_ module: JSModule) -> some View {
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

    private func sourceRowLabel(_ record: SubscriptionRecord,
                                module: JSModule) -> some View {
            HStack(spacing: 14) {
                if selecting {
                    Image(systemName: selectedModuleIds.contains(module.id)
                          ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selectedModuleIds.contains(module.id)
                                         ? Theme.accent : Color.secondary)
                }
                Text(String((module.name.isEmpty ? module.id : module.name).prefix(1)))
                    .font(.headline.bold()).foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(iconColor(module),
                                in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(module.name.isEmpty ? module.id : module.name)
                            .font(.body).foregroundStyle(.primary)
                            .lineLimit(1)
                        statusDot(record, module: module)
                    }
                    if case .bad(let reason) = healthByRecord[record.id]?[module.id] {
                        Text(reason).font(.caption2).foregroundStyle(Theme.live)
                            .lineLimit(1)
                    } else if !module.isEnabled {
                        Text("已停用").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .opacity(module.isEnabled ? 1 : 0.45)
            .grayscale(module.isEnabled ? 0 : 0.9)
    }

    /// 首字色块配色照映匣多彩方块：按模块 id 稳定取色，同源每次同色。
    private func iconColor(_ module: JSModule) -> Color {
        let palette: [Color] = [
            Color(red: 0.55, green: 0.78, blue: 0.45),
            Color(red: 0.35, green: 0.75, blue: 0.72),
            Color(red: 0.98, green: 0.75, blue: 0.35),
            Color(red: 0.45, green: 0.60, blue: 0.95),
            Color(red: 0.95, green: 0.55, blue: 0.60),
            Color(red: 0.65, green: 0.55, blue: 0.95),
        ]
        var hash = 0
        for byte in module.id.utf8 { hash = (hash &* 31 &+ Int(byte)) & 0x7fffffff }
        return palette[hash % palette.count]
    }

    @ViewBuilder
    private func statusDot(_ record: SubscriptionRecord,
                           module: JSModule) -> some View {
        switch healthByRecord[record.id]?[module.id] {
        case .ok(slow: false):
            Circle().fill(Color.green).frame(width: 8, height: 8)
                .accessibilityLabel("检测正常")
        case .ok(slow: true):
            Circle().fill(Color.orange).frame(width: 8, height: 8)
                .accessibilityLabel("检测较慢")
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

    // MARK: 检测（与订阅详情同一份落盘，切换胶囊不取消在跑的检测）

    private func loadHealthIfNeeded() {
        guard let record = selected,
              !loadedRecordIds.contains(record.id) else { return }
        loadedRecordIds.insert(record.id)
        let loaded = ModuleHealthStore.load(recordId: record.id)
        healthByRecord[record.id] = loaded.health
        checkedAtByRecord[record.id] = loaded.checkedAt
    }

    private func detectAll(_ record: SubscriptionRecord, modules: [JSModule]) {
        guard !detectingIds.contains(record.id) else { return }
        loadHealthIfNeeded()
        detectingIds.insert(record.id)
        var health = healthByRecord[record.id] ?? [:]
        for m in modules { health[m.id] = .checking }
        healthByRecord[record.id] = health
        detectTasks[record.id] = Task {
            await withTaskGroup(of: (String, ModuleHealthProbe).self) { group in
                var iterator = modules.makeIterator()
                var running = 0
                func addNext() {
                    guard let m = iterator.next() else { return }
                    running += 1
                    group.addTask { (m.id, await ModuleHealthStore.probe(m)) }
                }
                // 并发上限 4，111 个源也不一拥而上（与订阅详情同口径）
                for _ in 0..<min(4, modules.count) { addNext() }
                var pending: [(String, ModuleHealthProbe)] = []
                while running > 0 {
                    guard let (id, result) = await group.next() else { break }
                    running -= 1
                    if Task.isCancelled { group.cancelAll(); break }
                    pending.append((id, result))
                    if pending.count >= 8 || running == 0 {
                        for (pid, presult) in pending {
                            healthByRecord[record.id]?[pid] = presult
                        }
                        pending = []
                        checkedAtByRecord[record.id] = ModuleHealthStore.save(
                            recordId: record.id,
                            health: healthByRecord[record.id] ?? [:])
                    }
                    addNext()
                }
            }
            detectingIds.remove(record.id)
            detectTasks[record.id] = nil
        }
    }
}
