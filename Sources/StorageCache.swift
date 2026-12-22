import SwiftUI

// MARK: - 本地缓存 / 存储空间（借映匣形态，只列底板实际有的分类）
// 分类：网络缓存（URLCache，封面等）、模块下载文件（HamoFileCache）、
// 临时文件（tmp，含旧预加载/重封装暂存）。清理只清这三类+内存图片缓存，
// 历史/订阅/设置（Documents + UserDefaults）保留不动。

struct CacheStats {
    var networkBytes: Int64 = 0
    var downloadBytes: Int64 = 0
    var downloadCount: Int = 0
    var tempBytes: Int64 = 0
    var tempCount: Int = 0
    var otherBytes: Int64 = 0
    var kvBytes: Int64 = 0
    var cacheTotal: Int64 { networkBytes + downloadBytes + tempBytes + kvBytes }
    var grandTotal: Int64 { cacheTotal + otherBytes }
}

enum StorageService {
    static func dirSize(_ url: URL) -> (bytes: Int64, count: Int) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        else { return (0, 0) }
        var bytes: Int64 = 0
        var count = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true {
                bytes += Int64(values?.fileSize ?? 0)
                count += 1
            }
        }
        return (bytes, count)
    }

    static func stats() -> CacheStats {
        var s = CacheStats()
        s.networkBytes = Int64(URLCache.shared.currentDiskUsage)
            + PosterImage.diskBytes // 磁盘封面计入网络缓存（旧版漏计）
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let downloads = dirSize(support.appendingPathComponent("HamoFileCache"))
        s.downloadBytes = downloads.bytes
        s.downloadCount = downloads.count
        let temp = dirSize(FileManager.default.temporaryDirectory)
        s.tempBytes = temp.bytes
        s.tempCount = temp.count
        // 其他 = Documents（订阅/模块/布局数据）+ ApplicationSupport 其余
        let docs = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        s.otherBytes = dirSize(docs).bytes
            + max(0, dirSize(support).bytes - downloads.bytes)
        s.kvBytes = KVStore().cacheBytes()
        return s
    }

    /// 清理本地缓存：网络/下载文件/临时/内存图片。历史订阅设置保留。
    static func clearCache() {
        _ = KVStore().clearAllCacheEntries()
        URLCache.shared.removeAllCachedResponses()
        PosterImage.clearCaches()
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? fm.removeItem(at: support.appendingPathComponent("HamoFileCache"))
        if let items = try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory, includingPropertiesForKeys: nil) {
            for item in items { try? fm.removeItem(at: item) }
        }
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

struct LocalCacheView: View {
    @State private var stats = CacheStats()
    @State private var loading = true
    @State private var showClearConfirm = false
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("本地缓存总量").font(.headline)
                    Spacer()
                    Text(loading ? "计算中…" : StorageService.format(stats.cacheTotal))
                        .font(.headline).foregroundStyle(.secondary)
                }
            }
            Section("分类") {
                cacheRow("封面与网络缓存", detail: "图片与接口响应缓存",
                         bytes: stats.networkBytes, count: nil)
                cacheRow("模块下载文件", detail: "短剧/音乐等落盘文件",
                         bytes: stats.downloadBytes, count: stats.downloadCount)
                cacheRow("临时文件", detail: "播放暂存与旧预加载残留",
                         bytes: stats.tempBytes, count: stats.tempCount)
                cacheRow("模块缓存数据", detail: "$cache/$storage 键值（清理只清 $cache）",
                         bytes: stats.kvBytes, count: nil)
            }
            Section {
                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Label("清理本地缓存", systemImage: "trash")
                }
                Text("只清上面三类缓存与内存图片；播放历史、订阅、环境变量与设置保留不动。")
                    .font(.caption2).foregroundStyle(.secondary)
                if let message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("本地缓存")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .confirmationDialog("清理本地缓存？", isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("清理 \(StorageService.format(stats.cacheTotal))", role: .destructive) {
                Task {
                    let before = stats.cacheTotal
                    StorageService.clearCache()
                    await refresh()
                    let freed = max(0, before - stats.cacheTotal)
                    message = "已清理，释放 \(StorageService.format(freed))，剩余缓存 \(StorageService.format(stats.cacheTotal))；历史/订阅/设置未动"
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("模块下载文件清掉后，短剧连播/音乐落盘需重新下载")
        }
    }

    private func cacheRow(_ title: String, detail: String,
                          bytes: Int64, count: Int?) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(StorageService.format(bytes)).foregroundStyle(.secondary)
                if let count {
                    Text("\(count) 个文件").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func refresh() async {
        loading = true
        stats = await Task.detached(priority: .utility) {
            StorageService.stats()
        }.value
        loading = false
    }
}

// 设置页存储空间条：下载/缓存/其他占比
struct StorageBarView: View {
    @State private var stats = CacheStats()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    segment(width: geo.size.width, bytes: stats.downloadBytes, color: .orange)
                    segment(width: geo.size.width, bytes: stats.networkBytes + stats.tempBytes,
                            color: .blue)
                    segment(width: geo.size.width, bytes: stats.otherBytes, color: .gray)
                }
            }
            .frame(height: 10)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            HStack(spacing: 14) {
                legend("下载", stats.downloadBytes, .orange)
                legend("缓存", stats.networkBytes + stats.tempBytes, .blue)
                legend("其他", stats.otherBytes, .gray)
                Spacer()
                Text(StorageService.format(stats.grandTotal))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task {
            stats = await Task.detached(priority: .utility) {
                StorageService.stats()
            }.value
        }
    }

    private func segment(width: CGFloat, bytes: Int64, color: Color) -> some View {
        let total = max(1, stats.grandTotal)
        let w = max(bytes > 0 ? 3 : 0, width * CGFloat(bytes) / CGFloat(total))
        return color.frame(width: w)
    }

    private func legend(_ title: String, _ bytes: Int64, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text("\(title) \(StorageService.format(bytes))")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
