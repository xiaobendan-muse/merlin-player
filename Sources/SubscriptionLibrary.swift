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
                            // 健康徽标：失效标红（报错/0模块/30天未更新），正常绿，未更新灰
                            if record.isStale(moduleCount: moduleCount) {
                                Text("失效").font(.caption2.bold()).foregroundStyle(.white)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Theme.live, in: Capsule())
                            } else if record.updatedAt != nil {
                                Text("正常").font(.caption2.bold()).foregroundStyle(.white)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Color.green, in: Capsule())
                            }
                        }
                        .foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            // 更新失败红点：lastError 非空亮红，正常绿
                            Circle().fill((record.lastError?.isEmpty == false)
                                          ? Theme.live : Color.green)
                                .frame(width: 7, height: 7)
                            Text(attemptText)
                                .font(.caption)
                        }
                        .foregroundStyle((record.lastError?.isEmpty == false)
                                         ? Theme.live : Color.secondary)
                        if let lastError = record.lastError, !lastError.isEmpty {
                            Text(lastError)
                                .font(.caption)
                                .foregroundStyle(Theme.live)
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

    @EnvironmentObject private var store: ModuleStore
    @Environment(\.dismiss) private var dismiss

    @State private var configModule: JSModule?
    @State private var showDeleteConfirm = false
    @State private var pendingDeleteModule: JSModule?
    @State private var updating = false
    @State private var updateMessage: String?

    private var record: SubscriptionRecord? {
        store.subscriptions.first { $0.id == recordId }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let record {
                    detailList(record)
                } else {
                    deletedPlaceholder
                }
            }
            .background(Theme.bg)
            .navigationTitle(record?.name ?? "订阅")
            .navigationBarTitleDisplayMode(.inline)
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

    private func detailList(_ record: SubscriptionRecord) -> some View {
        let modules = store.modules(in: record)
        return List {
            Section {
                infoRows(record, moduleCount: modules.count)
            }

            Section {
                Button {
                    runUpdate(record)
                } label: {
                    HStack(spacing: Theme.Space.m) {
                        if updating {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .foregroundStyle(Theme.accent)
                        }
                        Text(updating ? "正在更新…" : "更新订阅")
                            .foregroundStyle(.primary)
                        Spacer()
                        if let progress = store.importProgress, !progress.isEmpty {
                            Text(progress)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .disabled(updating)

                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Label("删除订阅", systemImage: "trash")
                }
            }

            Section("模块（\(modules.count)）") {
                if modules.isEmpty {
                    Text("这个订阅还没有模块，点上面「更新订阅」拉一次。")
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
        .fullScreenCover(item: $configModule) { module in
            ModuleConfigView(module: module).fullScreenBack()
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

    @ViewBuilder
    private func infoRows(_ record: SubscriptionRecord, moduleCount: Int) -> some View {
        LabeledContent("名称", value: record.name.isEmpty ? "未命名订阅" : record.name)

        if let url = record.url, !url.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text("地址")
                    .foregroundStyle(.secondary)
                Text(url)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .truncationMode(.middle)
            }
        }

        LabeledContent("模块", value: moduleCountText(record, moduleCount: moduleCount))
        LabeledContent("健康", value: record.isStale(moduleCount: moduleCount)
                       ? "失效（报错 / 无模块 / 超30天未更新）"
                       : (record.updatedAt == nil ? "未更新过" : "正常"))
        LabeledContent("更新", value: updatedText(record))
        if let at = record.lastAttemptAt {
            LabeledContent("上次尝试", value: attemptText(record, at: at))
        }

        if let lastError = record.lastError, !lastError.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.live)
                Text(lastError)
                    .font(.footnote)
                    .foregroundStyle(Theme.live)
                    .lineLimit(3)
            }
        }

        Toggle(
            "启用订阅",
            isOn: Binding(
                get: { record.enabled },
                set: { store.setSubscriptionEnabled(record.id, $0) }
            )
        )
        .tint(Theme.accent)
    }

    private func moduleCountText(_ record: SubscriptionRecord, moduleCount: Int) -> String {
        if let delta = record.moduleCountDelta, delta != 0 {
            return "\(moduleCount) 个（上次更新 \(delta > 0 ? "+" : "")\(delta)）"
        }
        return "\(moduleCount) 个"
    }

    private func attemptText(_ record: SubscriptionRecord, at: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .full
        let when = formatter.localizedString(for: at, relativeTo: Date())
        return record.lastError?.isEmpty == false ? "\(when) · 失败" : "\(when) · 成功"
    }

    private func updatedText(_ record: SubscriptionRecord) -> String {
        guard let updatedAt = record.updatedAt else { return "未更新过" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .full
        return formatter.localizedString(for: updatedAt, relativeTo: Date())
    }

    // MARK: 模块行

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
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(module.name.isEmpty ? module.id : module.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(module.version.isEmpty ? "版本未知" : "v\(module.version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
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
