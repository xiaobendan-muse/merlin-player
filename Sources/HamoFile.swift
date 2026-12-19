import Foundation
import CommonCrypto

/// Hamo $file / $http.download 本地文件缓存（协议 §11.1.1 句柄制 + 旧 key/ext 形态兼容）。
/// 播放缓存按模块+版本隔离目录，扩展名白名单，LRU 上限 2GB；
/// 句柄暂存文件只在单次入口调用内有效，调用结束由注册表清理未保存的暂存。
/// 旧形态单次 base64 ≤4MiB（maxBytes）；协议形态 download 流式落盘无此上限，
/// file.read/write 单次 ≤4MiB（chunkMaxBytes）。
enum HamoFile {
    static let allowedExt: Set<String> = ["m4a", "aac", "mp3", "flac", "wav", "mp4", "m4v", "mov"]
    static let maxBytes = 4 * 1024 * 1024
    static let chunkMaxBytes = 4 * 1024 * 1024
    static let lruLimit: Int64 = 2 * 1024 * 1024 * 1024

    /// 协议 extension：无点后缀、白名单内；容忍误带前导点与大小写，非法回 nil
    static func normalizedExt(_ ext: String) -> String? {
        var e = ext.lowercased()
        if e.hasPrefix(".") { e.removeFirst() }
        return allowedExt.contains(e) ? e : nil
    }

    /// 协议 key：非空、UTF-8 ≤512 字节
    static func isValidKey(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.count <= 512
    }

    static func sha256(_ s: String) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        _ = s.withCString { CC_SHA256($0, CC_LONG(strlen($0)), &digest) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func dir(moduleId: String, version: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HamoFileCache")
            .appendingPathComponent(sha256("\(moduleId)|\(version)"))
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static func fileURL(moduleId: String, version: String, key: String, ext: String) -> URL? {
        let e = ext.lowercased()
        guard allowedExt.contains(e) else { return nil }
        return dir(moduleId: moduleId, version: version)
            .appendingPathComponent(sha256(key) + "." + e)
    }

    static func cachedURL(moduleId: String, version: String, key: String, ext: String) -> String? {
        guard let u = fileURL(moduleId: moduleId, version: version, key: key, ext: ext),
              FileManager.default.fileExists(atPath: u.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: u.path)
        return u.absoluteString
    }

    // key→扩展名映射：sidecar 文件 <sha256(key)>.meta 存扩展名，
    // 供协议形态 cachedURL(key)（不带 ext）查回播放缓存文件。
    static func metaURL(moduleId: String, version: String, key: String) -> URL {
        dir(moduleId: moduleId, version: version)
            .appendingPathComponent(sha256(key) + ".meta")
    }

    static func recordMapping(moduleId: String, version: String, key: String, ext: String) {
        guard let e = normalizedExt(ext) else { return }
        try? Data(e.utf8).write(to: metaURL(moduleId: moduleId, version: version, key: key),
                                 options: .atomic)
    }

    /// 协议形态 $file.cachedURL(key)：先查映射，无映射时逐个白名单扩展名探
    /// （兼容映射机制上线前旧形态存下的缓存）；文件缺失/为空回 nil。
    static func cachedURLByKey(moduleId: String, version: String, key: String) -> String? {
        guard isValidKey(key) else { return nil }
        if let raw = try? String(contentsOf: metaURL(moduleId: moduleId, version: version, key: key),
                                  encoding: .utf8),
           let e = normalizedExt(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           let hit = cachedURL(moduleId: moduleId, version: version, key: key, ext: e),
           fileSize(atPath: URL(string: hit)?.path ?? "") > 0 {
            return hit
        }
        for e in allowedExt.sorted() {
            if let hit = cachedURL(moduleId: moduleId, version: version, key: key, ext: e),
               fileSize(atPath: URL(string: hit)?.path ?? "") > 0 {
                recordMapping(moduleId: moduleId, version: version, key: key, ext: e)
                return hit
            }
        }
        return nil
    }

    static func fileSize(atPath path: String) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func save(moduleId: String, version: String, key: String, ext: String, data: Data) -> String? {
        guard data.count <= maxBytes,
              let u = fileURL(moduleId: moduleId, version: version, key: key, ext: ext) else { return nil }
        let tmp = u.appendingPathExtension("tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: u.path) {
                try FileManager.default.removeItem(at: u)
            }
            try FileManager.default.moveItem(at: tmp, to: u)
        } catch { return nil }
        recordMapping(moduleId: moduleId, version: version, key: key, ext: ext)
        pruneLRU()
        return u.absoluteString
    }

    /// 协议形态 $file.save(file, {key, extension})：暂存文件原子移动进播放缓存。
    /// 先移到缓存目录内临时名再 replace，避免半成品出现在目标路径；
    /// 失败时尽量把文件移回暂存路径，句柄仍可重试。
    static func saveHandleFile(staging: URL, moduleId: String, version: String,
                               key: String, ext: String) throws -> String {
        guard isValidKey(key) else {
            throw JSError.message("$file.save key 须为非空字符串且 UTF-8 ≤512 字节")
        }
        guard let e = normalizedExt(ext),
              let dest = fileURL(moduleId: moduleId, version: version, key: key, ext: e) else {
            throw JSError.message("$file.save extension 不在白名单（m4a/aac/mp3/flac/wav/mp4/m4v/mov）")
        }
        guard fileSize(atPath: staging.path) > 0 else {
            throw JSError.message("$file.save 文件为空")
        }
        let fm = FileManager.default
        let tmp = dest.deletingLastPathComponent()
            .appendingPathComponent(".save-\(UUID().uuidString).tmp")
        do {
            do {
                try fm.moveItem(at: staging, to: tmp)
            } catch {
                // 跨卷移动失败时退化为拷贝（暂存与缓存同卷时走不到）
                try fm.copyItem(at: staging, to: tmp)
                try? fm.removeItem(at: staging)
            }
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: dest)
            }
        } catch {
            // 回滚：临时文件移回暂存路径，句柄不失效
            if fm.fileExists(atPath: tmp.path), !fm.fileExists(atPath: staging.path) {
                try? fm.moveItem(at: tmp, to: staging)
            }
            throw JSError.message("$file.save 失败: \(error.localizedDescription)")
        }
        recordMapping(moduleId: moduleId, version: version, key: key, ext: e)
        pruneLRU()
        return dest.absoluteString
    }

    /// 句柄偏移读：offset ≤ 文件大小（=大小即 EOF 回空），length ≤4MiB
    static func readRange(url: URL, offset: Int64, length: Int64) throws -> Data {
        let size = fileSize(atPath: url.path)
        guard offset >= 0, length >= 0 else {
            throw JSError.message("file.read offset/length 须为非负整数")
        }
        guard length <= Int64(chunkMaxBytes) else {
            throw JSError.message("file.read 单次最多 4MiB")
        }
        guard offset <= size else {
            throw JSError.message("file.read offset \(offset) 超过文件大小 \(size)")
        }
        if length == 0 || offset == size { return Data() }
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(offset))
        return try fh.read(upToCount: Int(length)) ?? Data()
    }

    /// 句柄偏移写（仅 create() 句柄，桥侧校验）：offset ≤ 文件大小，
    /// 覆盖写不截断尾部，从 EOF 写即追加；单次 ≤4MiB
    static func writeRange(url: URL, offset: Int64, data: Data) throws {
        let size = fileSize(atPath: url.path)
        guard offset >= 0 else {
            throw JSError.message("file.write offset 须为非负整数")
        }
        guard data.count <= chunkMaxBytes else {
            throw JSError.message("file.write 单次最多 4MiB")
        }
        guard offset <= size else {
            throw JSError.message("file.write offset \(offset) 超过文件大小 \(size)")
        }
        if data.isEmpty { return }
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(offset))
        try fh.write(contentsOf: data)
    }

    static func read(moduleId: String, version: String, key: String, ext: String) -> Data? {
        guard let u = fileURL(moduleId: moduleId, version: version, key: key, ext: ext) else { return nil }
        return try? Data(contentsOf: u)
    }

    static func remove(moduleId: String, version: String, key: String, ext: String) {
        guard let u = fileURL(moduleId: moduleId, version: version, key: key, ext: ext) else { return }
        try? FileManager.default.removeItem(at: u)
        // 映射指向被删扩展名时一并清掉，避免 cachedURL(key) 查到旧映射
        let meta = metaURL(moduleId: moduleId, version: version, key: key)
        if let raw = try? String(contentsOf: meta, encoding: .utf8),
           normalizedExt(raw.trimmingCharacters(in: .whitespacesAndNewlines)) == normalizedExt(ext) {
            try? FileManager.default.removeItem(at: meta)
        }
    }

    static func pruneLRU() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HamoFileCache")
        guard let en = FileManager.default.enumerator(at: base,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]) else { return }
        var files: [(URL, Int64, Date)] = []
        var total: Int64 = 0
        for case let u as URL in en {
            let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
            // key→扩展名映射 sidecar 不计入 LRU、不被淘汰（媒体被淘汰后映射残留无害，查时验存在）
            guard v?.isRegularFile == true, u.pathExtension != "meta" else { continue }
            let size = Int64(v?.fileSize ?? 0)
            total += size
            files.append((u, size, v?.contentModificationDate ?? .distantPast))
        }
        guard total > lruLimit else { return }
        for f in files.sorted(by: { $0.2 < $1.2 }) {
            if total <= lruLimit { break }
            try? FileManager.default.removeItem(at: f.0)
            total -= f.1
        }
    }
}

/// 协议句柄注册表：一次入口调用一份。句柄 id 只在本次调用内有效；
/// 调用返回/失败/超时时 close() 删除全部未保存暂存文件，之后注册一律拒绝
/// （迟到的 download 完成回调据此删文件报错，不泄漏、不回死上下文）。
final class HamoHandleRegistry: @unchecked Sendable {
    struct Entry {
        var url: URL
        var writable: Bool   // true=create() 可读写；false=download 只读
    }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var closed = false
    let stagingDir: URL

    init() {
        stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HamoStaging")
            .appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
    }

    func newStagingURL() -> URL {
        stagingDir.appendingPathComponent(UUID().uuidString + ".bin")
    }

    /// 注册暂存文件回句柄 id；注册表已关闭（调用已结束）回 nil，调用方须删文件
    func register(url: URL, writable: Bool) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if closed { return nil }
        let id = UUID().uuidString
        entries[id] = Entry(url: url, writable: writable)
        return id
    }

    func entry(_ id: String) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        return entries[id]
    }

    @discardableResult
    func unregister(_ id: String) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        return entries.removeValue(forKey: id)
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    func close() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        let urls = entries.values.map(\.url)
        entries.removeAll()
        lock.unlock()
        for u in urls { try? FileManager.default.removeItem(at: u) }
        try? FileManager.default.removeItem(at: stagingDir)
    }
}
