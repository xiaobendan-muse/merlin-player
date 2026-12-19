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

    static func badKernel(line: String) -> String? {
        let d = UserDefaults.standard
        guard let bad = (d.dictionary(forKey: key) as? [String: String])?[line] else { return nil }
        let t = (d.dictionary(forKey: timeKey) as? [String: Double])?[line] ?? 0
        if Date().timeIntervalSince1970 - t > maxAge {
            clear(line: line)
            return nil
        }
        return bad
    }

    // 记住坏内核后下次的起始内核；无记忆回 nil（走原默认/模块钉/预探）
    static func preferredKernel(line: String) -> String? {
        switch badKernel(line: line) {
        case "aether", "auto": return "fsplayer" // Aether 卡/黑屏过：直达 FS，跳过预探等待
        case "remux": return "fsplayer"          // 重封装卡过：直达 FS（怪封装强于 Aether）
        case "fsplayer": return "aether"         // FS 卡过：直达 Aether
        case "avplayer": return "aether"         // AV 直连失败过：直达 Aether
        default: return nil
        }
    }

    static func record(line: String, badKernel kernel: String) {
        guard ["aether", "remux", "avplayer", "fsplayer"].contains(kernel), !line.isEmpty else { return }
        let d = UserDefaults.standard
        var dict = d.dictionary(forKey: key) as? [String: String] ?? [:]
        var times = d.dictionary(forKey: timeKey) as? [String: Double] ?? [:]
        dict[line] = kernel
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
        guard badKernel(line: line) == kernel else { return }
        clear(line: line)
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
