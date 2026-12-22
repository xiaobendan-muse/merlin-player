import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - FEAT-08 模块文件夹网格（1.1.20）
// 用户拍板：Hamo 模块 / 猫源 / Emby 入口全部改方块网格（覆盖规格里
// 「猫源 Emby 保持大行卡」一条），三类条目统一进同一网格、都可入文件夹。
// 布局（顺序 + 文件夹 id/名/成员）存 Documents/library-layout.json，
// 条目删除（含订阅同步删除）经 reconcile 自动移除，文件夹剩 1 个自动解散。

// MARK: 条目模型

struct LibraryEntry: Identifiable, Hashable {
    enum Payload: Hashable {
        case module(JSModule)
        case cat(String)
        case emby(EmbyServer)
    }
    var payload: Payload

    var id: String {
        switch payload {
        case .module(let m): return "hamo:" + m.id
        case .cat: return "cat:main"
        case .emby(let s): return "emby:" + s.id
        }
    }
    var title: String {
        switch payload {
        case .module(let m): return m.name
        case .cat: return "猫源"
        case .emby(let s): return s.name
        }
    }
    var subtitle: String {
        switch payload {
        case .module(let m):
            if let sub = m.subscriptionName { return "v\(m.version) · \(sub)" }
            return "Hamo 模块 · v\(m.version)"
        case .cat(let base): return base
        case .emby(let s): return "Emby · \(s.username)"
        }
    }
    var deleteLabel: String {
        switch payload {
        case .module: return "删除模块"
        case .cat: return "删除猫源"
        case .emby: return "删除服务器"
        }
    }
    var module: JSModule? {
        if case .module(let m) = payload { return m }
        return nil
    }
}

struct LibraryFolder: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var memberIds: [String]
}

private struct LibraryLayoutData: Codable {
    var order: [String] = []
    var folders: [LibraryFolder] = []
}

// MARK: 布局存储

@MainActor
final class LibraryLayoutStore: ObservableObject {
    /// 顶层顺序：条目 id 或 "folder:<uuid>" 令牌
    @Published private(set) var order: [String] = []
    @Published private(set) var folders: [LibraryFolder] = []

    private var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("library-layout.json")
    }

    init() { load() }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(LibraryLayoutData.self, from: data)
        else { return }
        order = decoded.order
        folders = decoded.folders
    }

    private func save() {
        let data = LibraryLayoutData(order: order, folders: folders)
        if let encoded = try? JSONEncoder().encode(data) {
            try? encoded.write(to: fileURL, options: .atomic)
        }
    }

    static func folderToken(_ folderId: String) -> String { return "folder:" + folderId }

    static func folderId(fromToken token: String) -> String? {
        guard token.hasPrefix("folder:") else { return nil }
        return String(token.dropFirst("folder:".count))
    }

    static func isFolderToken(_ token: String) -> Bool {
        return token.hasPrefix("folder:")
    }

    func folder(id: String) -> LibraryFolder? {
        return folders.first(where: { $0.id == id })
    }

    func folder(containing entryId: String) -> LibraryFolder? {
        return folders.first(where: { $0.memberIds.contains(entryId) })
    }

    var topLevelEntryIds: [String] {
        return order.filter { !Self.isFolderToken($0) }
    }

    /// 与现行条目对账：删掉不存在的成员/令牌，剩 1 个的文件夹自动解散
    /// （成员回到文件夹原位置），新条目（导入/订阅新增）追加主网格末尾。
    func reconcile(validIds: [String]) {
        let oldOrder = order
        let oldFolders = folders
        let valid = Set(validIds)

        // 成员去重（跨文件夹只留第一处）+ 剔除已删条目
        var seenMembers = Set<String>()
        for i in folders.indices {
            var kept: [String] = []
            for memberId in folders[i].memberIds
            where valid.contains(memberId) && !seenMembers.contains(memberId) {
                seenMembers.insert(memberId)
                kept.append(memberId)
            }
            folders[i].memberIds = kept
        }

        var newOrder: [String] = []
        for token in order {
            if let folderId = Self.folderId(fromToken: token) {
                guard let f = folder(id: folderId) else { continue }
                if f.memberIds.count >= 2 {
                    if !newOrder.contains(token) { newOrder.append(token) }
                } else {
                    // 剩 1 个自动解散回主网格原位置；空文件夹直接消失
                    for memberId in f.memberIds where !newOrder.contains(memberId) {
                        newOrder.append(memberId)
                    }
                }
            } else if valid.contains(token) {
                // 已在存续文件夹里的条目不应再占顶层位置（防数据损坏双显）
                let inSurvivingFolder = folders.contains(where: {
                    $0.memberIds.count >= 2 && $0.memberIds.contains(token)
                })
                if !inSurvivingFolder && !newOrder.contains(token) {
                    newOrder.append(token)
                }
            }
        }
        folders.removeAll { $0.memberIds.count < 2 }
        // 令牌丢失的文件夹补回末尾，不丢归属
        for f in folders where !newOrder.contains(Self.folderToken(f.id)) {
            newOrder.append(Self.folderToken(f.id))
        }
        // 新条目进主网格末尾
        var placed = Set(newOrder)
        for f in folders { placed.formUnion(f.memberIds) }
        for entryId in validIds where !placed.contains(entryId) {
            newOrder.append(entryId)
            placed.insert(entryId)
        }

        if newOrder != order { order = newOrder }
        if order != oldOrder || folders != oldFolders { save() }
    }

    /// 剩 1 个（或空）的文件夹解散，成员回到文件夹原位置。
    private func dissolveSmallFolders() {
        var newOrder: [String] = []
        for token in order {
            if let folderId = Self.folderId(fromToken: token),
               let f = folder(id: folderId), f.memberIds.count < 2 {
                for memberId in f.memberIds where !newOrder.contains(memberId) {
                    newOrder.append(memberId)
                }
            } else if !newOrder.contains(token) {
                newOrder.append(token)
            }
        }
        order = newOrder
        folders.removeAll { $0.memberIds.count < 2 }
    }

    /// 主网格拖动排序：把 dragged 令牌移到 target 前/后。
    func moveToken(_ dragged: String, target: String, after: Bool) {
        guard dragged != target, let from = order.firstIndex(of: dragged) else { return }
        order.remove(at: from)
        guard let targetIndex = order.firstIndex(of: target) else {
            order.insert(dragged, at: min(from, order.count))
            save()
            return
        }
        order.insert(dragged, at: after ? targetIndex + 1 : targetIndex)
        save()
    }

    /// 拖条目到另一条目上合并建夹，文件夹占目标条目原位置。
    func merge(draggedEntryId: String, targetEntryId: String) -> LibraryFolder? {
        guard draggedEntryId != targetEntryId,
              folder(containing: draggedEntryId) == nil,
              folder(containing: targetEntryId) == nil,
              order.contains(draggedEntryId),
              order.contains(targetEntryId)
        else { return nil }
        let newFolder = LibraryFolder(id: UUID().uuidString, name: "文件夹",
                                      memberIds: [targetEntryId, draggedEntryId])
        order.removeAll { $0 == draggedEntryId }
        guard let targetIndex = order.firstIndex(of: targetEntryId) else { return nil }
        order[targetIndex] = Self.folderToken(newFolder.id)
        folders.append(newFolder)
        save()
        return newFolder
    }

    /// 选择式新建文件夹（编辑态「新建文件夹」按钮），成员须为顶层条目。
    func createFolder(name: String, memberIds: [String]) -> LibraryFolder? {
        let members = memberIds.filter { order.contains($0) }
        guard members.count >= 2 else { return nil }
        let firstIndex = members.compactMap { order.firstIndex(of: $0) }.min() ?? order.count
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let newFolder = LibraryFolder(id: UUID().uuidString,
                                      name: trimmed.isEmpty ? "文件夹" : trimmed,
                                      memberIds: members)
        order.removeAll { members.contains($0) }
        order.insert(Self.folderToken(newFolder.id), at: min(firstIndex, order.count))
        folders.append(newFolder)
        save()
        return newFolder
    }

    /// 条目移入文件夹（顶层或另一文件夹均可）；来源文件夹剩 1 个自动解散。
    func addToFolder(entryId: String, folderId: String) {
        guard let targetIndex = folders.firstIndex(where: { $0.id == folderId }),
              !folders[targetIndex].memberIds.contains(entryId)
        else { return }
        for i in folders.indices where folders[i].id != folderId {
            folders[i].memberIds.removeAll { $0 == entryId }
        }
        order.removeAll { $0 == entryId }
        folders[targetIndex].memberIds.append(entryId)
        dissolveSmallFolders()
        save()
    }

    /// 条目移出文件夹，落到文件夹令牌之后；剩 1 个自动解散。
    func removeFromFolder(entryId: String) {
        guard let source = folder(containing: entryId) else { return }
        if let i = folders.firstIndex(where: { $0.id == source.id }) {
            folders[i].memberIds.removeAll { $0 == entryId }
        }
        if let tokenIndex = order.firstIndex(of: Self.folderToken(source.id)) {
            order.insert(entryId, at: tokenIndex + 1)
        } else {
            order.append(entryId)
        }
        dissolveSmallFolders()
        save()
    }

    /// 文件夹内拖动排序。
    func moveMember(folderId: String, dragged: String, target: String, after: Bool) {
        guard dragged != target,
              let folderIndex = folders.firstIndex(where: { $0.id == folderId }),
              let from = folders[folderIndex].memberIds.firstIndex(of: dragged)
        else { return }
        folders[folderIndex].memberIds.remove(at: from)
        guard let targetIndex = folders[folderIndex].memberIds.firstIndex(of: target) else {
            folders[folderIndex].memberIds.insert(
                dragged, at: min(from, folders[folderIndex].memberIds.count))
            save()
            return
        }
        folders[folderIndex].memberIds.insert(dragged, at: after ? targetIndex + 1 : targetIndex)
        save()
    }

    func rename(folderId: String, name: String) {
        guard let i = folders.firstIndex(where: { $0.id == folderId }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        folders[i].name = trimmed.isEmpty ? "文件夹" : trimmed
        save()
    }

    /// 解散文件夹，成员保留并回到文件夹原位置。
    func dissolve(folderId: String) {
        guard let f = folder(id: folderId) else { return }
        if let tokenIndex = order.firstIndex(of: Self.folderToken(folderId)) {
            order.remove(at: tokenIndex)
            order.insert(contentsOf: f.memberIds, at: tokenIndex)
        } else {
            order.append(contentsOf: f.memberIds)
        }
        folders.removeAll { $0.id == folderId }
        save()
    }

    /// 只删文件夹记录（连内容一起删时，内容由调用方逐个删源）。
    func deleteFolderRecord(folderId: String) {
        order.removeAll { $0 == Self.folderToken(folderId) }
        folders.removeAll { $0.id == folderId }
        save()
    }

    /// 条目被删时从布局移除；所在文件夹剩 1 个自动解散。
    func removeEntry(_ entryId: String) {
        order.removeAll { $0 == entryId }
        for i in folders.indices {
            folders[i].memberIds.removeAll { $0 == entryId }
        }
        dissolveSmallFolders()
        save()
    }
}

// MARK: 图标与格子

struct LibraryEntryIcon: View {
    let entry: LibraryEntry
    let size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.22)
                .fill(iconGradient)
            if let icon = entry.module?.icon, let url = URL(string: icon) {
                AsyncImage(url: url, transaction: Transaction(animation: Theme.Motion.fast)) { phase in
                    if let img = phase.image {
                        img.resizable().scaledToFill().transition(.opacity)
                    } else {
                        Image(systemName: symbolName)
                            .font(.system(size: size * 0.42))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
            } else {
                Image(systemName: symbolName)
                    .font(.system(size: size * 0.42))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
    }

    private var symbolName: String {
        switch entry.payload {
        case .module: return "film.fill"
        case .cat: return "cat.fill"
        case .emby: return "server.rack"
        }
    }

    private var iconGradient: LinearGradient {
        if case .emby = entry.payload { return Theme.embyGradient }
        return Theme.gradient
    }
}

/// 文件夹格图标：2x2 迷你图标预览 + 计数角标。
struct LibraryFolderIcon: View {
    let folder: LibraryFolder
    let entriesById: [String: LibraryEntry]
    let size: CGFloat

    var body: some View {
        let mini = size * 0.36
        let gap = size * 0.07
        ZStack(alignment: .topTrailing) {
            RoundedRectangle(cornerRadius: size * 0.22)
                .fill(Color.black.opacity(0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.22)
                        .stroke(Theme.separator, lineWidth: 1))
                .frame(width: size, height: size)
                .overlay {
                    VStack(spacing: gap) {
                        HStack(spacing: gap) {
                            miniIcon(at: 0, mini: mini)
                            miniIcon(at: 1, mini: mini)
                        }
                        HStack(spacing: gap) {
                            miniIcon(at: 2, mini: mini)
                            miniIcon(at: 3, mini: mini)
                        }
                    }
                }
            Text("\(folder.memberIds.count)")
                .font(.caption2.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Theme.accent, in: Capsule())
                .offset(x: 6, y: -6)
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder
    private func miniIcon(at index: Int, mini: CGFloat) -> some View {
        if index < folder.memberIds.count,
           let entry = entriesById[folder.memberIds[index]] {
            LibraryEntryIcon(entry: entry, size: mini)
        } else {
            RoundedRectangle(cornerRadius: mini * 0.22)
                .fill(Color.black.opacity(0.05))
                .frame(width: mini, height: mini)
        }
    }
}

/// 方块格子：图标（约格宽 60%）+ 名称 2 行 + 版本/副标题小字。
struct LibraryCell<Icon: View>: View {
    let title: String
    let subtitle: String
    var badge: String? = nil
    let iconSize: CGFloat
    var editing: Bool = false
    var jiggleAngle: Double = 0
    var highlighted: Bool = false
    @ViewBuilder var icon: Icon

    var body: some View {
        VStack(spacing: 6) {
            icon.frame(width: iconSize, height: iconSize)
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(height: 40, alignment: .top)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let badge {
                Text(badge)
                    .font(.caption2.bold())
                    .foregroundStyle(Theme.accent)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Theme.accentSoft, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .padding(.horizontal, 4)
        .background(highlighted ? Theme.accentSoft : Color.clear,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.l))
        .overlay {
            if highlighted {
                RoundedRectangle(cornerRadius: Theme.Radius.l)
                    .stroke(Theme.accent, lineWidth: 2)
            }
        }
        .scaleEffect(highlighted ? 1.04 : 1)
        .animation(Theme.Motion.base, value: highlighted)
        .rotationEffect(.degrees(editing ? jiggleAngle : 0))
        .contentShape(Rectangle())
    }
}

// MARK: 拖放

enum LibraryDropZone: Hashable {
    case before
    case center
    case after
}

/// 格子分三区落点：左右边缘 = 排序插入，中心 = 合并建夹 / 移入文件夹。
struct LibraryDropDelegate: DropDelegate {
    let token: String
    let zone: LibraryDropZone
    @Binding var draggingToken: String?
    @Binding var hoverToken: String?
    @Binding var hoverZone: LibraryDropZone?
    var onDrop: (String, String, LibraryDropZone) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        guard let dragging = draggingToken else { return false }
        return dragging != token
    }

    func dropEntered(info: DropInfo) {
        guard let dragging = draggingToken, dragging != token else { return }
        hoverToken = token
        hoverZone = zone
    }

    func dropExited(info: DropInfo) {
        if hoverToken == token && hoverZone == zone {
            hoverToken = nil
            hoverZone = nil
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let dragging = draggingToken, dragging != token else { return false }
        onDrop(dragging, token, zone)
        draggingToken = nil
        hoverToken = nil
        hoverZone = nil
        return true
    }
}

@ViewBuilder
func libraryEntryDestination(_ entry: LibraryEntry) -> some View {
    switch entry.payload {
    case .module(let m):
        ModuleHomeView(module: m)
    case .cat(let base):
        CatHomeView(base: base)
    case .emby(let server):
        EmbyHomeView(server: server)
    }
}

// MARK: 媒体库（方块网格 + 文件夹）

struct LibraryView: View {
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var layout = LibraryLayoutStore()
    @AppStorage("catBase") private var catBase = ""

    @State private var showImport = false
    @State private var showAddEmby = false
    @State private var showAddCat = false
    @State private var showGlobalSearch = false
    @State private var configModule: JSModule?
    @State private var alertMessage: String?

    @State private var searchText = ""
    @State private var filter: LibraryFilter = .all
    @State private var openSubscriptionId: String?
    @State private var pendingDeleteSubscription: SubscriptionRecord?
    @State private var updatingAll = false
    @State private var selectingSubs = false
    @State private var showBatchDeleteConfirm = false
    @State private var showEnvVars = false
    @State private var showManage = false
    @AppStorage("subscriptions.autoUpdate") private var autoUpdate = false
    @State private var selectedSubIds: Set<String> = []
    @State private var editing = false
    @State private var draggingToken: String?
    @State private var hoverToken: String?
    @State private var hoverZone: LibraryDropZone?
    @State private var navEntry: LibraryEntry?
    @State private var openFolderId: String?
    @State private var renameFolderId: String?
    @State private var renameText = ""
    @State private var pendingDeleteEntry: LibraryEntry?
    @State private var pendingDeleteFolder: LibraryFolder?
    @State private var showCreateFolder = false
    @State private var createName = ""
    @State private var selectedForCreate: Set<String> = []

    // 文件夹浮层内独立导航/配置/命名，避免与主层 sheet/alert 冲突
    @State private var folderNavEntry: LibraryEntry?
    @State private var folderConfigModule: JSModule?
    @State private var folderAlertMessage: String?
    @State private var showFolderRename = false
    @State private var folderRenameText = ""

    private enum CellContext: Equatable {
        case main
        case folder(String)
        case search
    }

    private var entries: [LibraryEntry] {
        var list = store.modules.map { LibraryEntry(payload: .module($0)) }
        if !catBase.isEmpty { list.append(LibraryEntry(payload: .cat(catBase))) }
        list.append(contentsOf: embyStore.servers.map { LibraryEntry(payload: .emby($0)) })
        return list
    }

    private var entriesById: [String: LibraryEntry] {
        return Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private var validIds: [String] { return entries.map { $0.id } }

    // 豆瓣发现并入资料库瓷砖，不在「模块」网格平铺（2026-12-22 定）：
    // 首页胶囊仍是主入口，点播源里只留资料库瓷砖一份，不藏功能。
    private var doubanEntry: LibraryEntry? {
        entries.first { $0.module?.id == "lab.douban-discover" }
    }
    private var visibleLooseCount: Int {
        store.looseModules.filter { $0.id != "lab.douban-discover" }.count
    }

    private var searchQuery: String {
        return searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack { libraryContent }
    }
    private var libraryContent: AnyView { libraryStage4 }
    private var libraryStage1: AnyView { AnyView(
            ZStack {
                Theme.bg.ignoresSafeArea()
                if entries.isEmpty {
                    emptyState
                } else {
                    GeometryReader { geo in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                if let warning = store.dataWarning {
                                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                                        .font(.footnote)
                                        .foregroundStyle(Theme.live)
                                }
                                if editing { editBar }
                                if searchQuery.isEmpty {
                                    // 照映匣：无顶部筛选 chips，分类入口只在资料库瓷砖；
                                    // 子筛选页给返回全部，不与瓷砖重复
                                    if filter != .all {
                                        Button { filter = .all } label: {
                                            Label("全部", systemImage: "chevron.left")
                                                .font(.subheadline.bold())
                                        }
                                    }
                                    filterContent(width: geo.size.width - 32)
                                } else {
                                    searchGrid(width: geo.size.width - 32)
                                }
                            }
                            .padding(16)
                            .padding(.bottom, 96)
                        }
                    }
                }
            }
            .navigationTitle("点播源")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "查找订阅中的站点")
            .toolbar {
                // 左上角「全部」与点播源标题平齐（0.3.121 用户令）：
                // 原在订阅分区头右侧，移到顶栏左侧，点进订阅浏览内页
                ToolbarItem(placement: .topBarLeading) {
                    Button { filter = .subscriptions } label: {
                        Text("全部").font(.subheadline.bold())
                    }
                    .accessibilityLabel("全部订阅，\(store.subscriptions.count) 条")
                }
                // 右上角：滑杆图标=环境变量（照 Hamo），与加号并排；整理桌面在订阅分区头「选择」菜单
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showEnvVars = true } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.title3)
                            .foregroundStyle(Theme.accent)
                    }
                    .accessibilityLabel("环境变量")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            updatingAll = true
                            Task {
                                alertMessage = await store.updateAllSubscriptions()
                                updatingAll = false
                            }
                        } label: { Label(updatingAll ? "更新中…" : "全部更新订阅", systemImage: "arrow.triangle.2.circlepath") }
                            .disabled(updatingAll || store.subscriptions.isEmpty)
                        Button { showImport = true } label: { Label("添加订阅", systemImage: "puzzlepiece.extension") }
                        Button { showAddEmby = true } label: { Label("添加 Emby", systemImage: "server.rack") }
                        Button { showAddCat = true } label: { Label("添加猫源", systemImage: "cat") }
                        Button { showGlobalSearch = true } label: { Label("全局搜索", systemImage: "magnifyingglass") }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Theme.accent)
                    }
                }
            }
    ) }
    private var libraryStage2: AnyView { AnyView(libraryStage1
            .navigationDestination(item: $navEntry) { entry in
                libraryEntryDestination(entry)
            }
            .fullScreenCover(isPresented: $showImport) { ImportView() }  // 只留页内取消/完成，不叠悬浮返回
            .fullScreenCover(isPresented: $showManage) { manageSheet }
            .fullScreenCover(isPresented: $showEnvVars) { EnvVarsView() }
            .fullScreenCover(isPresented: $showAddEmby) { AddEmbyView() }
            .fullScreenCover(isPresented: $showAddCat) { AddCatView() }
            .fullScreenCover(isPresented: $showGlobalSearch) { GlobalSearchView() }
            .fullScreenCover(item: $configModule) { m in ModuleConfigView(module: m) }
            .fullScreenCover(isPresented: Binding(get: { openFolderId != nil },
                                         set: { if !$0 { openFolderId = nil } })) {
                if let folderId = openFolderId {
                    folderSheet(folderId: folderId)
                        .presentationDetents([.medium, .large])
                }
            }
            .fullScreenCover(isPresented: $showCreateFolder) { createFolderSheet }
            .fullScreenCover(isPresented: Binding(get: { openSubscriptionId != nil },
                                         set: { if !$0 { openSubscriptionId = nil } })) {
                if let subId = openSubscriptionId {
                    SubscriptionDetailView(recordId: subId, showsFloatingBack: true)
                }
            }
    ) }
    private var libraryStage3: AnyView { AnyView(libraryStage2
            .alert("订阅更新", isPresented: Binding(get: { alertMessage != nil },
                                                    set: { if !$0 { alertMessage = nil } })) {
                Button("好", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
            .alert("文件夹名称", isPresented: Binding(get: { renameFolderId != nil },
                                                      set: { if !$0 { renameFolderId = nil } })) {
                TextField("名称", text: $renameText)
                Button("保存") {
                    if let folderId = renameFolderId {
                        layout.rename(folderId: folderId, name: renameText)
                    }
                    renameFolderId = nil
                }
                Button("取消", role: .cancel) { renameFolderId = nil }
            } message: {
                Text("空名称将恢复为「文件夹」")
            }
    ) }
    private var libraryStage4: AnyView { AnyView(libraryStage3
            .confirmationDialog(pendingDeleteEntry.map { "删除「\($0.title)」？" } ?? "删除？",
                                isPresented: Binding(get: { pendingDeleteEntry != nil && openFolderId == nil },
                                                     set: { if !$0 { pendingDeleteEntry = nil } }),
                                titleVisibility: .visible) {
                if let entry = pendingDeleteEntry {
                    Button(entry.deleteLabel, role: .destructive) {
                        pendingDeleteEntry = nil
                        deleteEntry(entry)
                    }
                }
                Button("取消", role: .cancel) { pendingDeleteEntry = nil }
            }
            .confirmationDialog(pendingDeleteFolder.map { "文件夹「\($0.name)」" } ?? "文件夹",
                                isPresented: Binding(get: { pendingDeleteFolder != nil },
                                                     set: { if !$0 { pendingDeleteFolder = nil } }),
                                titleVisibility: .visible) {
                if let folder = pendingDeleteFolder {
                    Button("解散文件夹（保留内容）") {
                        pendingDeleteFolder = nil
                        layout.dissolve(folderId: folder.id)
                    }
                    Button("删除文件夹及全部内容", role: .destructive) {
                        pendingDeleteFolder = nil
                        deleteFolderAll(folder)
                    }
                }
                Button("取消", role: .cancel) { pendingDeleteFolder = nil }
            } message: {
                Text("共 \(pendingDeleteFolder?.memberIds.count ?? 0) 个条目")
            }
            .confirmationDialog(pendingDeleteSubscription.map { "删除订阅「\($0.name)」？" } ?? "删除订阅？",
                                isPresented: Binding(get: { pendingDeleteSubscription != nil && !showManage },
                                                     set: { if !$0 { pendingDeleteSubscription = nil } }),
                                titleVisibility: .visible) {
                if let sub = pendingDeleteSubscription {
                    Button("删除订阅及 \(store.modules(in: sub).count) 个模块", role: .destructive) {
                        pendingDeleteSubscription = nil
                        store.deleteSubscription(sub.id)
                    }
                }
                Button("取消", role: .cancel) { pendingDeleteSubscription = nil }
            } message: {
                Text("模块将一并删除，此操作不可恢复")
            }
            .confirmationDialog("删除选中的 \(selectedSubIds.count) 条订阅？",
                                isPresented: $showBatchDeleteConfirm,
                                titleVisibility: .visible) {
                Button("删除订阅及其中全部模块", role: .destructive) {
                    selectedSubIds.forEach { store.deleteSubscription($0) }
                    selectedSubIds = []
                    selectingSubs = false
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("模块将一并删除，此操作不可恢复")
            }
            .onAppear {
                layout.reconcile(validIds: validIds)
                Task { await store.probeAllSubscriptions() }
            }
            .onChange(of: validIds) { ids in layout.reconcile(validIds: ids) }
            .onChange(of: layout.folders) { _ in
                if let folderId = openFolderId, layout.folder(id: folderId) == nil {
                    openFolderId = nil
                }
            }
    ) }

    private var editBar: some View {
        HStack(spacing: 12) {
            Text("拖动排序 · 拖到条目上合并成文件夹 · 拖到文件夹上移入")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button {
                createName = ""
                selectedForCreate = []
                showCreateFolder = true
            } label: {
                Label("新建文件夹", systemImage: "folder.badge.plus")
                    .font(.footnote.bold())
            }
            .buttonStyle(PressableButtonStyle())
        }
    }

    private func toggleEditing() {
        if !editing { searchText = "" }
        withAnimation(Theme.Motion.base) { editing.toggle() }
        if editing {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        } else {
            draggingToken = nil
            hoverToken = nil
            hoverZone = nil
        }
    }

    // MARK: 网格几何（竖屏 3 列，横屏自适应更多列）

    private func columnCount(width: CGFloat) -> Int {
        if width < 520 { return 3 }  // 主网格/搜索三列；资料库瓷砖自有两列，不波及
        return max(4, Int((width + 12) / 124))
    }

    private func gridColumns(width: CGFloat) -> [GridItem] {
        return Array(repeating: GridItem(.flexible(), spacing: 12),
                     count: columnCount(width: width))
    }

    private func iconSize(width: CGFloat) -> CGFloat {
        let cols = CGFloat(columnCount(width: width))
        let cellWidth = (width - (cols - 1) * 12) / cols
        return cellWidth * 0.42
    }

    private func jiggleAngle(index: Int, phase: Double) -> Double {
        if !editing || reduceMotion { return 0 }
        return sin(phase + Double(index) * 1.7) * 1.1
    }

    // MARK: 订阅式源管理（一条订阅一张卡）

    @ViewBuilder
    private func filterContent(width: CGFloat) -> some View {
        switch filter {
        case .all:
            summaryBigCard
            if !store.subscriptions.filter({ $0.enabled }).isEmpty {
                subscriptionCards(store.subscriptions.filter { $0.enabled })
            }
            libraryTiles
            Button { showManage = true } label: {
                HStack {
                    Label("管理", systemImage: "slider.horizontal.3")
                        .font(.headline).foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(14)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
            }
            if store.importProgress != nil {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(store.importProgress ?? "").font(.footnote).foregroundStyle(.secondary)
                }
            }
            // 全部页分开分区：订阅是订阅、Emby 是 Emby、猫源是猫源、散模块归模块区
            let embyEntries = entries.filter { if case .emby = $0.payload { return true }; return false }
            if !embyEntries.isEmpty {
                sectionHeader("Emby", count: embyEntries.count)
                entryList(embyEntries, emptyText: "")
            }
            let catEntries = entries.filter { if case .cat = $0.payload { return true }; return false }
            if !catEntries.isEmpty {
                sectionHeader("猫源", count: catEntries.count)
                entryList(catEntries, emptyText: "")
            }
            // 模块区为 0 整区不显示（豆瓣发现已并资料库瓷砖，订阅模块收进
            // 订阅卡，散模块为 0 时只剩「模块 0」空标题，2026-12-22 真机图）；
            // 有文件夹/整理态仍显示，文件夹入口不丢
            if visibleLooseCount > 0 || !layout.folders.isEmpty || editing {
                sectionHeader("模块", count: visibleLooseCount)
                if entries.isEmpty {
                    Text("暂无点播源，点右上角 + 添加订阅")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.top, 24)
                } else {
                    mainGrid(width: width)
                }
            }
        case .subscriptions:
            if store.subscriptions.filter({ $0.enabled }).isEmpty {
                Text("暂无已启用的订阅，点右上角 + 添加订阅导入")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.top, 40)
            } else {
                // 浏览内页照映匣：分类胶囊 + 健康条 + 全部检测 + 源列表，
                // 不再是订阅大卡竖排（0.3.118 真机反证，4 号复核指出内页没代码）
                SubscriptionBrowseView(
                    records: store.subscriptions.filter { $0.enabled },
                    serverEntries: entries.filter {
                        if case .module = $0.payload { return false }
                        return true
                    },
                    onOpenDetail: { openSubscriptionId = $0.id },
                    onUpdate: { record in
                        Task {
                            do { alertMessage = try await store.updateSubscription(record) }
                            catch { alertMessage = error.localizedDescription }
                        }
                    },
                    onDelete: { pendingDeleteSubscription = $0 })
            }
        case .cat:
            entryList(entries.filter { if case .cat = $0.payload { return true }; return false },
                      emptyText: "暂无猫源，点右上角 + 添加猫源")
        case .emby:
            entryList(entries.filter { if case .emby = $0.payload { return true }; return false },
                      emptyText: "暂无 Emby 服务器，点右上角 + 添加 Emby")
        case .disabled:
            let offSubs = store.subscriptions.filter { !$0.enabled }
            let offModules = store.looseModules.filter {
                !$0.isEnabled && $0.id != "lab.douban-discover"
            }
            if offSubs.isEmpty && offModules.isEmpty {
                Text("没有已关闭的订阅或模块")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.top, 40)
            } else {
                subscriptionCards(offSubs, browse: true)
                entryList(offModules.map { LibraryEntry(payload: .module($0)) }, emptyText: "")
            }
        }
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 14) {
            Text(title).font(.title3.bold())
            Text("\(count)").font(.title3).foregroundStyle(.secondary)
            Spacer()
        }
    }

    // 映匣式订阅分区：分区头「订阅 N」+ 右侧全部更新/添加/选择，逐条成卡。
    // 全部更新跳过已关闭（ModuleStore.updateAllSubscriptions 已按 enabled 过滤）。
    // browse=true 只剩已关闭页用（逐条竖排全卡带开关）；
    // 浏览内页已改 SubscriptionBrowseView。全部页货架横排小卡。
    private func subscriptionCards(_ records: [SubscriptionRecord],
                                   browse: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Text("订阅")
                    .font(.title3.bold())
                Spacer()
                if !selectingSubs && !editing {
                    let off = store.subscriptions.filter { !$0.enabled }.count
                    if off > 0 {
                        Button { filter = .disabled } label: {
                            Text("已关闭 \(off)").font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if selectingSubs || editing {
                    Button {
                        selectingSubs = false
                        selectedSubIds = []
                        if editing { toggleEditing() }
                    } label: {
                        Text("完成").font(.subheadline.bold())
                    }
                } else {
                    Menu {
                        Button {
                            selectingSubs = true
                        } label: {
                            Label("选择订阅（批量启用/停用/删除）", systemImage: "checkmark.circle")
                        }
                        Button {
                            toggleEditing()
                        } label: {
                            Label("整理桌面（拖动排序/建文件夹）", systemImage: "arrow.up.arrow.down")
                        }
                    } label: {
                        Text("选择").font(.subheadline)
                    }
                }
            }
            if selectingSubs {
                HStack(spacing: 16) {
                    Text("已选 \(selectedSubIds.count) 条")
                        .font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Button("启用") {
                        selectedSubIds.forEach { store.setSubscriptionEnabled($0, true) }
                    }.disabled(selectedSubIds.isEmpty)
                    Button("停用") {
                        selectedSubIds.forEach { store.setSubscriptionEnabled($0, false) }
                    }.disabled(selectedSubIds.isEmpty)
                    Button("删除", role: .destructive) {
                        showBatchDeleteConfirm = true
                    }.disabled(selectedSubIds.isEmpty)
                }
                .font(.subheadline)
            }
            if selectingSubs || browse {
            ForEach(records) { record in
                HStack(spacing: 10) {
                    if selectingSubs {
                        Button {
                            if selectedSubIds.contains(record.id) {
                                selectedSubIds.remove(record.id)
                            } else {
                                selectedSubIds.insert(record.id)
                            }
                        } label: {
                            Image(systemName: selectedSubIds.contains(record.id)
                                  ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(selectedSubIds.contains(record.id)
                                                 ? Theme.accent : Color.secondary)
                        }
                        .buttonStyle(PressableButtonStyle())
                    }
                    SubscriptionCardView(
                        record: record,
                        moduleCount: store.modules(in: record).count,
                        onTap: {
                            if selectingSubs {
                                if selectedSubIds.contains(record.id) {
                                    selectedSubIds.remove(record.id)
                                } else {
                                    selectedSubIds.insert(record.id)
                                }
                            } else {
                                openSubscriptionId = record.id
                            }
                        },
                        onToggle: { on in store.setSubscriptionEnabled(record.id, on) },
                        onUpdate: {
                            Task {
                                do { alertMessage = try await store.updateSubscription(record) }
                                catch { alertMessage = error.localizedDescription }
                            }
                        },
                        onDelete: { pendingDeleteSubscription = record })
                }
            }
            } else {
                // 订阅横排货架（照映匣）：横向滚动封面卡
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(records) { record in
                            SubscriptionCardView(
                                record: record,
                                moduleCount: store.modules(in: record).count,
                                onTap: { openSubscriptionId = record.id },
                                onToggle: { on in store.setSubscriptionEnabled(record.id, on) },
                                onUpdate: {
                                    Task {
                                        do { alertMessage = try await store.updateSubscription(record) }
                                        catch { alertMessage = error.localizedDescription }
                                    }
                                },
                                onDelete: { pendingDeleteSubscription = record },
                                compact: true)
                            .frame(width: 216, height: 124)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    // 大卡汇总（照映匣）：总源数 + 订阅/模块/Emby/猫源 + 健康三态
    // 计数口径统一：只数已启用（模块含订阅启用态），已关闭另计
    private var enabledEntryCount: Int {
        store.modules.filter { store.isModuleEnabled($0) }.count
            + embyStore.servers.count + (catBase.isEmpty ? 0 : 1)
    }
    private var summaryBigCard: some View {
        let enabledSubs = store.subscriptions.filter { $0.enabled }
        let ok = enabledSubs.filter { $0.health == .ok }.count
        let bad = enabledSubs.filter { $0.health == .bad }.count
        let un = enabledSubs.count - ok - bad
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(enabledEntryCount)").font(.system(size: 44, weight: .bold))
                    Text("个来源 · \(enabledSubs.count) 个订阅")
                        .font(.subheadline).opacity(0.9)
                }
                Spacer()
                Text(bad > 0 ? "● 异常 \(bad)" : un > 0 ? "● 未验 \(un)" : "● 全部有响应")
                    .font(.caption.bold())
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.white.opacity(0.22), in: Capsule())
            }
            HStack(spacing: 10) {
                Button { filter = .subscriptions } label: {
                    Label("浏览", systemImage: "square.grid.2x2")
                        .font(.subheadline.bold())
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(.white.opacity(0.22), in: Capsule())
                }
                Button {
                    updatingAll = true
                    Task {
                        alertMessage = await store.updateAllSubscriptions()
                        updatingAll = false
                    }
                } label: {
                    Label(updatingAll ? "更新中…" : "全部更新",
                          systemImage: "arrow.triangle.2.circlepath")
                        .font(.subheadline.bold())
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(.white.opacity(0.22), in: Capsule())
                }
                .disabled(updatingAll || enabledSubs.isEmpty)
                Spacer()
                if embyStore.servers.count > 0 {
                    Text("Emby \(embyStore.servers.count)").font(.caption)
                }
                if !catBase.isEmpty { Text("猫源 1").font(.caption) }
            }
            .foregroundStyle(.white)
        }
        .foregroundStyle(.white)
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.gradient, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
    }

    // 资料库两列瓷砖（照映匣）：点进对应筛选
    private var libraryTiles: some View {
        let tiles: [(String, String, LibraryFilter, Int)] = [
            ("square.grid.2x2.fill", "全部源", .all, entries.count), // 全部=含已关闭，与本页列表同口径；大卡另数已启用
            ("square.stack.3d.up.fill", "订阅", .subscriptions,
             store.subscriptions.filter { $0.enabled }.count),
            ("server.rack", "Emby", .emby, embyStore.servers.count),
            ("cat.fill", "猫源", .cat, catBase.isEmpty ? 0 : 1),
            ("pause.circle.fill", "已关闭", .disabled,
             store.subscriptions.filter { !$0.enabled }.count
                + store.looseModules.filter { !$0.isEnabled }.count),
        ]
        return VStack(alignment: .leading, spacing: 12) {
            Text("资料库").font(.title3.bold())
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(tiles, id: \.1) { tile in
                    Button { filter = tile.2 } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Image(systemName: tile.0).font(.title2)
                                .foregroundStyle(Theme.accent)
                            Text(tile.1).font(.headline).foregroundStyle(.primary)
                            Text("\(tile.3)").font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(PressableButtonStyle())
                }
                if let doubanEntry {
                    Button { navEntry = doubanEntry } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Image(systemName: "star.fill").font(.title2)
                                .foregroundStyle(Theme.accent)
                            Text("豆瓣发现").font(.headline).foregroundStyle(.primary)
                            Text(doubanEntry.module.map { "v\($0.version)" } ?? "")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }
        }
    }

    @ViewBuilder
    private func entryList(_ list: [LibraryEntry], emptyText: String) -> some View {
        if list.isEmpty {
            if !emptyText.isEmpty {
                Text(emptyText)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.top, 40)
            }
        } else {
            VStack(spacing: 12) {
                ForEach(list) { entry in
                    Button { manageTap(entry, context: .main) } label: {
                        HStack(spacing: 12) {
                            LibraryEntryIcon(entry: entry, size: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.title).font(.headline).foregroundStyle(.primary)
                                Text(entry.subtitle).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(12)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }
        }
    }

    @ViewBuilder
    private func mainGrid(width: CGFloat) -> some View {
        if editing && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                gridContent(width: width,
                            phase: timeline.date.timeIntervalSinceReferenceDate * 14)
            }
        } else {
            gridContent(width: width, phase: 0)
        }
    }

    private var visibleTokens: [String] {
        return layout.order.filter { token in
            // 豆瓣发现并资料库瓷砖，模块网格（含整理态）不平铺
            if token == "hamo:lab.douban-discover" { return false }
            if editing { return true }
            guard let entry = entriesById[token] else { return true }
            // Emby/猫源在全部页有各自分区，不再混进模块网格
            if case .emby = entry.payload { return false }
            if case .cat = entry.payload { return false }
            guard let m = entry.module else { return true }
            // 订阅模块收进订阅卡不在网格平铺；散装模块与关掉的模块照显
            return store.subscription(for: m) == nil
        }
    }

    private func gridContent(width: CGFloat, phase: Double) -> some View {
        LazyVGrid(columns: gridColumns(width: width), spacing: 16) {
            ForEach(Array(visibleTokens.enumerated()), id: \.element) { pair in
                tokenCell(token: pair.element, index: pair.offset,
                          width: width, phase: phase)
            }
        }
    }

    @ViewBuilder
    private func tokenCell(token: String, index: Int, width: CGFloat, phase: Double) -> some View {
        if let folderId = LibraryLayoutStore.folderId(fromToken: token),
           let folder = layout.folder(id: folderId) {
            folderCell(folder, index: index, width: width, phase: phase, context: .main)
        } else if let entry = entriesById[token] {
            entryCell(entry, index: index, width: width, phase: phase, context: .main)
        } else {
            Color.clear.frame(height: 1)
        }
    }

    @ViewBuilder
    private func searchGrid(width: CGFloat) -> some View {
        let query = searchQuery
        let matchedFolders = layout.folders.filter {
            $0.name.localizedCaseInsensitiveContains(query)
        }
        let matchedEntries = entries.filter {
            $0.module?.id != "lab.douban-discover" &&
            ($0.title.localizedCaseInsensitiveContains(query) ||
                $0.subtitle.localizedCaseInsensitiveContains(query))
        }
        if matchedFolders.isEmpty && matchedEntries.isEmpty {
            Text("没有找到「\(query)」")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
        } else {
            LazyVGrid(columns: gridColumns(width: width), spacing: 16) {
                ForEach(Array(matchedFolders.enumerated()), id: \.element.id) { pair in
                    folderCell(pair.element, index: pair.offset,
                               width: width, phase: 0, context: .search)
                }
                ForEach(Array(matchedEntries.enumerated()), id: \.element.id) { pair in
                    entryCell(pair.element, index: pair.offset,
                              width: width, phase: 0, context: .search)
                }
            }
        }
    }

    private func searchBadge(_ entry: LibraryEntry, context: CellContext) -> String? {
        guard context == .search,
              let folder = layout.folder(containing: entry.id)
        else { return nil }
        return "在「\(folder.name)」文件夹"
    }

    // MARK: 格子

    @ViewBuilder
    private func entryCell(_ entry: LibraryEntry, index: Int, width: CGFloat,
                           phase: Double, context: CellContext) -> some View {
        let highlighted = editing && hoverToken == entry.id &&
            hoverZone == .center && draggingToken != entry.id
        let cell = LibraryCell(title: entry.title, subtitle: entry.subtitle,
                               badge: searchBadge(entry, context: context),
                               iconSize: iconSize(width: width),
                               editing: editing,
                               jiggleAngle: jiggleAngle(index: index, phase: phase),
                               highlighted: highlighted) {
            LibraryEntryIcon(entry: entry, size: iconSize(width: width))
        }
        let content = ZStack(alignment: .topLeading) {
            Button {
                if !editing { manageTap(entry, context: context) }
            } label: {
                cell
            }
            .buttonStyle(PressableButtonStyle())
            if editing && context != .search {
                dropZones(token: entry.id, onTap: nil) { dragged, target, zone in
                    handleDrop(dragged: dragged, target: target, zone: zone, context: context)
                }
            }
            if editing {
                deleteBadge(label: entry.deleteLabel) { pendingDeleteEntry = entry }
            }
        }
        Group {
            if context == .search {
                content
            } else {
                content
                    .onDrag {
                        beginDrag(token: entry.id)
                        return NSItemProvider(object: entry.id as NSString)
                    } preview: {
                        cell
                            .frame(width: width / CGFloat(columnCount(width: width)))
                            .scaleEffect(1.05)
                            .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
                    }
            }
        }
        .contextMenu { entryMenu(entry, context: context) }
        .accessibilityLabel("\(entry.title)，\(entry.subtitle)")
    }

    @ViewBuilder
    private func folderCell(_ folder: LibraryFolder, index: Int, width: CGFloat,
                            phase: Double, context: CellContext) -> some View {
        let token = LibraryLayoutStore.folderToken(folder.id)
        let highlighted = editing && hoverToken == token &&
            hoverZone == .center && draggingToken != token &&
            !(draggingToken.map { LibraryLayoutStore.isFolderToken($0) } ?? false)
        let cell = LibraryCell(title: folder.name,
                               subtitle: "\(folder.memberIds.count) 个条目",
                               iconSize: iconSize(width: width),
                               editing: editing,
                               jiggleAngle: jiggleAngle(index: index, phase: phase),
                               highlighted: highlighted) {
            LibraryFolderIcon(folder: folder, entriesById: entriesById,
                              size: iconSize(width: width))
        }
        let content = ZStack(alignment: .topLeading) {
            Button {
                openFolderId = folder.id
            } label: {
                cell
            }
            .buttonStyle(PressableButtonStyle())
            if editing && context != .search {
                dropZones(token: token, onTap: { openFolderId = folder.id }) { dragged, target, zone in
                    handleDrop(dragged: dragged, target: target, zone: zone, context: context)
                }
            }
            if editing {
                deleteBadge(label: "删除文件夹") { pendingDeleteFolder = folder }
            }
        }
        Group {
            if context == .search {
                content
            } else {
                content
                    .onDrag {
                        beginDrag(token: token)
                        return NSItemProvider(object: token as NSString)
                    } preview: {
                        cell
                            .frame(width: width / CGFloat(columnCount(width: width)))
                            .scaleEffect(1.05)
                            .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
                    }
            }
        }
        .contextMenu { folderMenu(folder) }
        .accessibilityLabel("文件夹 \(folder.name)，\(folder.memberIds.count) 个条目")
    }

    private func deleteBadge(label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(Color.white).frame(width: 22, height: 22)
                Image(systemName: "minus.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(Theme.live)
            }
            .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
        }
        .buttonStyle(PressableButtonStyle())
        .offset(x: 2, y: 2)
        .accessibilityLabel(label)
    }

    /// 编辑态落点三区：左右 25% 排序、中心 50% 合并/移入。
    private func dropZones(token: String, onTap: (() -> Void)?,
                           onDrop: @escaping (String, String, LibraryDropZone) -> Void) -> some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                dropZone(token: token, zone: .before, onTap: onTap, onDrop: onDrop)
                    .frame(width: geo.size.width * 0.25)
                dropZone(token: token, zone: .center, onTap: onTap, onDrop: onDrop)
                    .frame(width: geo.size.width * 0.5)
                dropZone(token: token, zone: .after, onTap: onTap, onDrop: onDrop)
                    .frame(width: geo.size.width * 0.25)
            }
        }
    }

    private func dropZone(token: String, zone: LibraryDropZone, onTap: (() -> Void)?,
                          onDrop: @escaping (String, String, LibraryDropZone) -> Void) -> some View {
        Color.clear
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { onTap?() }
            .onDrop(of: [UTType.text],
                    delegate: LibraryDropDelegate(token: token, zone: zone,
                                                  draggingToken: $draggingToken,
                                                  hoverToken: $hoverToken,
                                                  hoverZone: $hoverZone,
                                                  onDrop: onDrop))
    }

    private func beginDrag(token: String) {
        draggingToken = token
        if !editing {
            searchText = ""
            withAnimation(Theme.Motion.base) { editing = true }
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func handleDrop(dragged: String, target: String,
                            zone: LibraryDropZone, context: CellContext) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        switch context {
        case .folder(let folderId):
            layout.moveMember(folderId: folderId, dragged: dragged,
                              target: target, after: zone != .before)
        case .search:
            break
        case .main:
            if zone == .center {
                if let folderId = LibraryLayoutStore.folderId(fromToken: target) {
                    if LibraryLayoutStore.isFolderToken(dragged) {
                        layout.moveToken(dragged, target: target, after: true)
                    } else {
                        layout.addToFolder(entryId: dragged, folderId: folderId)
                    }
                } else if LibraryLayoutStore.isFolderToken(dragged) {
                    layout.moveToken(dragged, target: target, after: true)
                } else if let folder = layout.merge(draggedEntryId: dragged,
                                                    targetEntryId: target) {
                    renameText = folder.name
                    renameFolderId = folder.id
                }
            } else {
                layout.moveToken(dragged, target: target, after: zone == .after)
            }
        }
    }

    /// 收边界：点播源点按只进管理（模块配置），启动去媒体库；长按菜单「打开」保留。
    private func manageTap(_ entry: LibraryEntry, context: CellContext) {
        if let m = entry.module, m.configSchemaJSON != nil || m.actionsJSON != nil {
            if case .folder = context { folderConfigModule = m } else { configModule = m }
        } else {
            let msg = "「\(entry.title)」在媒体库打开；这里管订阅与配置，长按也可打开。"
            if case .folder = context { folderAlertMessage = msg } else { alertMessage = msg }
        }
    }

    // MARK: 长按菜单（非编辑态保留，编辑态同样可用作无障碍等价操作）

    @ViewBuilder
    private func entryMenu(_ entry: LibraryEntry, context: CellContext) -> some View {
        // 双开关闸：禁用订阅/禁用模块管理面可见，消费动作「打开」禁用
        let openDisabled = entry.module.map { !store.isModuleEnabled($0) } ?? false
        Button {
            if case .folder = context { folderNavEntry = entry } else { navEntry = entry }
        } label: {
            Label(openDisabled ? "已停用（订阅或模块已关）" : "打开",
                  systemImage: "play.circle")
        }
        .disabled(openDisabled)
        if let m = entry.module, m.configSchemaJSON != nil {
            Button {
                if case .folder = context {
                    folderConfigModule = m
                } else {
                    configModule = m
                }
            } label: {
                Label("模块配置", systemImage: "slider.horizontal.3")
            }
        }
        if let m = entry.module, let subURL = m.subscriptionURL {
            Button {
                Task {
                    do {
                        let summary = try await store.importURL(subURL).summary
                        if case .folder = context {
                            folderAlertMessage = summary
                        } else {
                            alertMessage = summary
                        }
                    } catch {
                        if case .folder = context {
                            folderAlertMessage = error.localizedDescription
                        } else {
                            alertMessage = error.localizedDescription
                        }
                    }
                }
            } label: {
                Label("更新订阅", systemImage: "arrow.triangle.2.circlepath")
            }
        }
        Menu {
            if layout.folders.isEmpty {
                Text("暂无文件夹，拖到另一条目上创建")
            } else {
                ForEach(layout.folders) { folder in
                    Button {
                        layout.addToFolder(entryId: entry.id, folderId: folder.id)
                    } label: {
                        let isCurrent = layout.folder(containing: entry.id)?.id == folder.id
                        Label(folder.name, systemImage: isCurrent ? "checkmark" : "folder")
                    }
                }
            }
        } label: {
            Label("移入文件夹", systemImage: "folder")
        }
        if let folder = layout.folder(containing: entry.id) {
            Button {
                layout.removeFromFolder(entryId: entry.id)
            } label: {
                Label("移出「\(folder.name)」", systemImage: "tray.and.arrow.up")
            }
        }
        Button {
            toggleEditing()
        } label: {
            Label(editing ? "完成整理" : "整理桌面",
                  systemImage: editing ? "checkmark.circle" : "square.grid.3x3")
        }
        Divider()
        Button(role: .destructive) {
            deleteEntry(entry)
        } label: {
            Label(entry.deleteLabel, systemImage: "trash")
        }
    }

    @ViewBuilder
    private func folderMenu(_ folder: LibraryFolder) -> some View {
        Button {
            openFolderId = folder.id
        } label: {
            Label("打开文件夹", systemImage: "folder")
        }
        Button {
            renameText = folder.name
            renameFolderId = folder.id
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Button {
            toggleEditing()
        } label: {
            Label(editing ? "完成整理" : "整理桌面",
                  systemImage: editing ? "checkmark.circle" : "square.grid.3x3")
        }
        Divider()
        Button {
            layout.dissolve(folderId: folder.id)
        } label: {
            Label("解散文件夹（保留内容）", systemImage: "folder.badge.minus")
        }
        Button(role: .destructive) {
            pendingDeleteFolder = folder
        } label: {
            Label("删除文件夹…", systemImage: "trash")
        }
    }

    // MARK: 删除

    private func deleteEntry(_ entry: LibraryEntry) {
        layout.removeEntry(entry.id)
        switch entry.payload {
        case .module(let m):
            store.remove(m)
        case .cat:
            // 真删除：停看门狗/删脚本与配置，不只清 catBase（旧版重启复活照跑）
            CatNode.shared.remove()
            catBase = ""
        case .emby(let server):
            embyStore.remove(server)
        }
    }

    private func deleteFolderAll(_ folder: LibraryFolder) {
        let members = folder.memberIds.compactMap { entriesById[$0] }
        layout.deleteFolderRecord(folderId: folder.id)
        if openFolderId == folder.id { openFolderId = nil }
        for entry in members {
            deleteEntry(entry)
        }
    }

    // MARK: 文件夹浮层

    @ViewBuilder
    private func folderSheet(folderId: String) -> some View {
        if let folder = layout.folder(id: folderId) {
            NavigationStack {
                ZStack {
                    Theme.bg.ignoresSafeArea()
                    GeometryReader { geo in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                folderHeader(folder)
                                if editing {
                                    Text("拖动排序 · 拖到下方区域移出文件夹")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                folderGrid(folder, width: geo.size.width - 32)
                                if editing {
                                    moveOutZone
                                }
                            }
                            .padding(16)
                        }
                    }
                }
                .navigationTitle(folder.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { toggleEditing() } label: {
                            Text(editing ? "完成" : "整理")
                                .fontWeight(editing ? .bold : .regular)
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("关闭") { openFolderId = nil }
                    }
                }
                .navigationDestination(item: $folderNavEntry) { entry in
                    libraryEntryDestination(entry)
                }
            }
            .fullScreenCover(item: $folderConfigModule) { m in ModuleConfigView(module: m) }
            .alert("文件夹名称", isPresented: $showFolderRename) {
                TextField("名称", text: $folderRenameText)
                Button("保存") {
                    layout.rename(folderId: folder.id, name: folderRenameText)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("空名称将恢复为「文件夹」")
            }
            .alert("订阅更新", isPresented: Binding(get: { folderAlertMessage != nil },
                                                    set: { if !$0 { folderAlertMessage = nil } })) {
                Button("好", role: .cancel) { folderAlertMessage = nil }
            } message: {
                Text(folderAlertMessage ?? "")
            }
            // 浮层内删除角标的确认框须挂在浮层层级，主层那份会被 sheet 挡住
            .confirmationDialog(pendingDeleteEntry.map { "删除「\($0.title)」？" } ?? "删除？",
                                isPresented: Binding(get: { pendingDeleteEntry != nil },
                                                     set: { if !$0 { pendingDeleteEntry = nil } }),
                                titleVisibility: .visible) {
                if let entry = pendingDeleteEntry {
                    Button(entry.deleteLabel, role: .destructive) {
                        pendingDeleteEntry = nil
                        deleteEntry(entry)
                    }
                }
                Button("取消", role: .cancel) { pendingDeleteEntry = nil }
            }
        } else {
            Text("文件夹已解散")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(24)
        }
    }

    private func folderHeader(_ folder: LibraryFolder) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    folderRenameText = folder.name
                    showFolderRename = true
                } label: {
                    HStack(spacing: 6) {
                        Text(folder.name).font(.title2.bold())
                        Image(systemName: "pencil")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.primary)
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("重命名文件夹 \(folder.name)")
                Text("\(folder.memberIds.count) 个条目")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
        }
    }

    @ViewBuilder
    private func folderGrid(_ folder: LibraryFolder, width: CGFloat) -> some View {
        if editing && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                folderGridContent(folder, width: width,
                                  phase: timeline.date.timeIntervalSinceReferenceDate * 14)
            }
        } else {
            folderGridContent(folder, width: width, phase: 0)
        }
    }

    private func folderGridContent(_ folder: LibraryFolder, width: CGFloat,
                                   phase: Double) -> some View {
        LazyVGrid(columns: gridColumns(width: width), spacing: 16) {
            ForEach(Array(folder.memberIds.filter {
                $0 != "hamo:lab.douban-discover"
            }.enumerated()), id: \.element) { pair in
                if let entry = entriesById[pair.element] {
                    entryCell(entry, index: pair.offset, width: width,
                              phase: phase, context: .folder(folder.id))
                }
            }
        }
    }

    private var moveOutZone: some View {
        let highlighted = hoverToken == "__moveout__"
        return ZStack {
            RoundedRectangle(cornerRadius: Theme.Radius.l)
                .fill(highlighted ? Theme.accent.opacity(0.18) : Theme.accentSoft)
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.l)
                        .stroke(Theme.accent,
                                style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
            Label("拖到这里移出文件夹", systemImage: "tray.and.arrow.up")
                .font(.subheadline.bold())
                .foregroundStyle(Theme.accent)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 56)
        .contentShape(Rectangle())
        .onDrop(of: [UTType.text],
                delegate: LibraryDropDelegate(token: "__moveout__", zone: .center,
                                              draggingToken: $draggingToken,
                                              hoverToken: $hoverToken,
                                              hoverZone: $hoverZone) { dragged, _, _ in
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    layout.removeFromFolder(entryId: dragged)
                })
        .accessibilityLabel("移出文件夹区域")
    }

    // MARK: 新建文件夹（选择式）

    private var topLevelEntries: [LibraryEntry] {
        return layout.topLevelEntryIds.compactMap { entriesById[$0] }
    }

    private var createNameDuplicated: Bool {
        let trimmed = createName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        return layout.folders.contains { $0.name == trimmed }
    }


    // 管理页照映匣：新建分组/检测/顺序/变量/自动更新/批量开关/移除/
    // 搜索顺序，全部接真能力
    private var manageSheet: some View {
        NavigationStack {
            List {
                Section {
                    Button { showManage = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showCreateFolder = true } } label: {
                        Label("新建分组", systemImage: "folder.badge.plus")
                    }
                    Button { showManage = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { selectingSubs = true } } label: {
                        Label("批量开关 / 移除订阅", systemImage: "checkmark.circle")
                    }
                    Button { showManage = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { toggleEditing() } } label: {
                        Label("整理桌面顺序", systemImage: "arrow.up.arrow.down")
                    }
                }
                Section("检测与更新") {
                    Button {
                        Task { await store.probeAllSubscriptions(force: true) }
                    } label: { Label("检测全部订阅", systemImage: "stethoscope") }
                    Button {
                        updatingAll = true
                        Task {
                            alertMessage = await store.updateAllSubscriptions()
                            updatingAll = false
                        }
                    } label: {
                        Label(updatingAll ? "更新中…" : "全部更新",
                              systemImage: "arrow.triangle.2.circlepath")
                    }.disabled(updatingAll)
                    Toggle("自动更新订阅", isOn: $autoUpdate)
                }
                Section("搜索与解析") {
                    NavigationLink { SearchOrderView() } label: {
                        Label("搜索顺序", systemImage: "arrow.up.arrow.down")
                    }
                }
                Section("插件变量") {
                    Button { showManage = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showEnvVars = true } } label: {
                        Label("环境变量", systemImage: "slider.horizontal.3")
                    }
                }
                Section("订阅顺序与显示") {
                    ForEach(store.subscriptions) { sub in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sub.name).lineLimit(1)
                                Text(sub.enabled ? "显示中" : "已隐藏")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { sub.enabled },
                                set: { store.setSubscriptionEnabled(sub.id, $0) }))
                                .labelsHidden()
                        }
                    }
                    .onMove { store.moveSubscription(from: $0, to: $1) }
                    .onDelete { idx in
                        idx.map { store.subscriptions[$0] }
                            .forEach { pendingDeleteSubscription = $0 }
                    }
                }
            }
            .confirmationDialog(pendingDeleteSubscription.map { "删除订阅「\($0.name)」？" } ?? "删除订阅？",
                                isPresented: Binding(get: { pendingDeleteSubscription != nil },
                                                     set: { if !$0 { pendingDeleteSubscription = nil } }),
                                titleVisibility: .visible) {
                if let sub = pendingDeleteSubscription {
                    Button("删除订阅及 \(store.modules(in: sub).count) 个模块", role: .destructive) {
                        pendingDeleteSubscription = nil
                        store.deleteSubscription(sub.id)
                    }
                }
                Button("取消", role: .cancel) { pendingDeleteSubscription = nil }
            } message: {
                Text("模块将一并删除，此操作不可恢复")
            }
            .navigationTitle("管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showManage = false }
                }
            }
        }
    }

    private var createFolderSheet: some View {
        NavigationStack {
            Form {
                Section("名称") {
                    TextField("文件夹", text: $createName)
                    if createNameDuplicated {
                        Text("已有同名文件夹")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                Section("选择条目（至少 2 个）") {
                    ForEach(topLevelEntries) { entry in
                        Button {
                            if selectedForCreate.contains(entry.id) {
                                selectedForCreate.remove(entry.id)
                            } else {
                                selectedForCreate.insert(entry.id)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                LibraryEntryIcon(entry: entry, size: 36)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(entry.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                if selectedForCreate.contains(entry.id) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Theme.accent)
                                }
                            }
                        }
                    }
                }
                if !layout.folders.isEmpty {
                    Section {
                        Text("仅显示主网格条目；文件夹内的条目先移出，再加入新文件夹。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("新建文件夹")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showCreateFolder = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("创建") {
                        let members = topLevelEntries
                            .map { $0.id }
                            .filter { selectedForCreate.contains($0) }
                        if layout.createFolder(name: createName, memberIds: members) != nil {
                            showCreateFolder = false
                        }
                    }
                    .disabled(selectedForCreate.count < 2)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "play.rectangle.on.rectangle.fill")
                .font(.system(size: 56))
                .foregroundStyle(Theme.accent)
            Text("点播源是空的").font(.title3.bold())
            Text("添加 Hamo 协议 JS 模块、猫源或 Emby 服务器，\n用 Aether / FSPlayer / 原生内核播放")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button { showImport = true } label: {
                Text("导入模块")
                    .font(.headline)
                    .padding(.horizontal, 28).padding(.vertical, 12)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                    .foregroundStyle(.white)
            }
            .buttonStyle(PressableButtonStyle())
        }
        .padding()
    }
}
