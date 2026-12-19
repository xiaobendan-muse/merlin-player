import Foundation

// 卡顿档位记忆（映匣 1.7.7(95) Smooth Motion 同思路，用户令并进 1.1.20）：
// 某条线路在本机某内核上卡死/自动降档过，记住坏内核，下次进同一线路
// 直接跳过该内核走替代路，不再重复试卡顿档位。手动在内核菜单切回
// 该内核即清除记忆（可选回），再卡再记。30 天过期，上限 200 条防膨胀。
enum StallMemory {
    private static let key = "stallMemory.v1"
    private static let timeKey = "stallMemory.v1.time"
    private static let maxAge: TimeInterval = 30 * 24 * 3600
    private static let cap = 200

    // 线路身份：调用方拼 模块/站源/线路 + 画质桶（尺寸维度），同线路同档才命中，
    // 换线路/换档位不误伤。集名不进 key，下一集同线路同样跳过。
    static func lineKey(_ parts: String...) -> String {
        parts.joined(separator: "|")
    }

    /// 坏内核集合（逗号分隔存，旧单值兼容）：一条线路多个内核都卡过全记
    static func badKernels(line: String) -> [String] {
        let d = UserDefaults.standard
        guard let bad = (d.dictionary(forKey: key) as? [String: String])?[line] else { return [] }
        let t = (d.dictionary(forKey: timeKey) as? [String: Double])?[line] ?? 0
        if Date().timeIntervalSince1970 - t > maxAge {
            clear(line: line)
            return []
        }
        return bad.split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    static func badKernel(line: String) -> String? { badKernels(line: line).first }

    // 记住坏内核后下次的起始内核；无记忆回 nil（走原默认/模块钉/预探）
    static func preferredKernel(line: String) -> String? {
        let bad = Set(badKernels(line: line))
        guard !bad.isEmpty else { return nil }
        // 替代顺序：FS（怪封装强）→ Aether → 原生 → 重封装，跳过全部坏内核
        for candidate in ["fsplayer", "aether", "avplayer", "remux"]
        where !bad.contains(candidate) {
            return candidate
        }
        return nil
    }

    static func record(line: String, badKernel kernel: String) {
        guard ["aether", "remux", "avplayer", "fsplayer"].contains(kernel), !line.isEmpty else { return }
        let d = UserDefaults.standard
        var dict = d.dictionary(forKey: key) as? [String: String] ?? [:]
        var times = d.dictionary(forKey: timeKey) as? [String: Double] ?? [:]
        var bad = (dict[line] ?? "").split(separator: ",").map(String.init)
        if !bad.contains(kernel) { bad.append(kernel) }
        dict[line] = bad.joined(separator: ",")
        times[line] = Date().timeIntervalSince1970
        if dict.count > cap {
            // 按时间淘汰最旧，防无限膨胀
            let sorted = times.sorted { $0.value < $1.value }
            for (old, _) in sorted.prefix(dict.count - cap) {
                dict.removeValue(forKey: old)
                times.removeValue(forKey: old)
            }
        }
        d.set(dict, forKey: key)
        d.set(times, forKey: timeKey)
    }

    // 手动切回某内核：只清该内核的坏记忆（切到别的内核不清，防误清）
    static func clear(line: String, ifBadKernel kernel: String) {
        let bad = badKernels(line: line).filter { $0 != kernel }
        guard bad.count != badKernels(line: line).count else { return }
        if bad.isEmpty { clear(line: line); return }
        let d = UserDefaults.standard
        var dict = d.dictionary(forKey: key) as? [String: String] ?? [:]
        dict[line] = bad.joined(separator: ",")
        d.set(dict, forKey: key)
    }

    static func clear(line: String) {
        let d = UserDefaults.standard
        var dict = d.dictionary(forKey: key) as? [String: String] ?? [:]
        var times = d.dictionary(forKey: timeKey) as? [String: Double] ?? [:]
        dict.removeValue(forKey: line)
        times.removeValue(forKey: line)
        d.set(dict, forKey: key)
        d.set(times, forKey: timeKey)
    }
}
