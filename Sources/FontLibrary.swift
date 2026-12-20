import SwiftUI
import UIKit
import CoreText

// 字体库（朋友原版 Extras.swift 移植）：系统字体 + 导入 ttf/otf，弹幕共用

struct ImportedFont: Codable, Identifiable, Hashable {
    var fileName: String
    var postScriptName: String
    var displayName: String
    var id: String { postScriptName }
}

@MainActor
final class FontLibraryStore: ObservableObject {
    static let shared = FontLibraryStore()
    @Published private(set) var imported: [ImportedFont] = []
    @Published var lastError: String?

    private var fontsDir: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Fonts", isDirectory: true)
    }
    private let storeKey = "fontLibrary.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: storeKey),
           let decoded = try? JSONDecoder().decode([ImportedFont].self, from: data) {
            imported = decoded
        }
        registerAll()
    }

    /// 注册单个字体文件：成功/已注册(105)返回 nil，其余失败返回
    /// 错误文案（补-16：旧版传 nil error 吞掉失败，库里躺不可用
    /// 字体、弹幕/字幕选了也不生效且无任何提示）。
    private func registerFont(at url: URL) -> String? {
        var unmanagedError: Unmanaged<CFError>?
        if CTFontManagerRegisterFontsForURL(url as CFURL, .process, &unmanagedError) {
            return nil
        }
        guard let error = unmanagedError?.takeRetainedValue() else {
            return "字体注册失败（无错误详情）：\(url.lastPathComponent)"
        }
        // kCTFontManagerErrorAlreadyRegistered=105：重复注册属正常
        if CFErrorGetCode(error) == 105 { return nil }
        return "字体注册失败：\((CFErrorCopyDescription(error) as String))"
    }

    /// 启动/进播放前注册全部导入字体；真失败回显 lastError 不吞。
    func registerAll() {
        for font in imported {
            let url = fontsDir.appendingPathComponent(font.fileName)
            guard FileManager.default.fileExists(atPath: url.path) else {
                lastError = "导入字体文件丢失：\(font.displayName)"
                continue
            }
            if let message = registerFont(at: url) {
                lastError = message
                NSLog("[FontLibrary] %@", message)
            }
        }
    }

    /// 弹幕面板/字体库共用候选：系统预置 + 导入字体（去重保首条）。
    var allChoices: [(String, String)] {
        var seen = Set<String>()
        var out: [(String, String)] = []
        for choice in DanmakuController.fontChoices + imported.map({ ($0.postScriptName, $0.displayName) }) {
            if seen.insert(choice.0).inserted { out.append(choice) }
        }
        return out
    }

    func importFont(from picked: URL) {
        lastError = nil
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        do {
            try FileManager.default.createDirectory(at: fontsDir, withIntermediateDirectories: true)
            let ext = picked.pathExtension.lowercased()
            guard ["ttf", "otf", "ttc"].contains(ext) else {
                lastError = "只支持 ttf / otf / ttc 字体文件"
                return
            }
            // 先解析 PostScript 名，解析不出不落盘，避免库里躺不可用文件
            guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(picked as CFURL) as? [CTFontDescriptor],
                  let first = descriptors.first,
                  let psName = CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute) as? String,
                  !psName.isEmpty else {
                lastError = "无法解析该字体文件，未导入"
                return
            }
            let display = (CTFontDescriptorCopyAttribute(first, kCTFontDisplayNameAttribute) as? String)
                ?? picked.deletingPathExtension().lastPathComponent
            let destName = psName.replacingOccurrences(of: "/", with: "_") + "." + ext
            let dest = fontsDir.appendingPathComponent(destName)
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: picked, to: dest)
            // 注册失败不入库不选中（补-16）：旧版吞 error 照样入库
            // 并选中 danmakuFontName，弹幕/字幕静默回落系统字体。
            if let message = registerFont(at: dest) {
                try? FileManager.default.removeItem(at: dest)
                lastError = message
                NSLog("[FontLibrary] %@", message)
                return
            }
            imported.removeAll { $0.postScriptName == psName }
            imported.insert(ImportedFont(fileName: destName, postScriptName: psName,
                                         displayName: display), at: 0)
            persist()
            // 导入即选中（与 Rex 字体库行为一致），弹幕面板同步生效
            UserDefaults.standard.set(psName, forKey: "danmakuFontName")
        } catch {
            lastError = "导入失败：\(error.localizedDescription)"
        }
    }

    func delete(_ font: ImportedFont) {
        let url = fontsDir.appendingPathComponent(font.fileName)
        CTFontManagerUnregisterFontsForURL(url as CFURL, .process, nil)
        try? FileManager.default.removeItem(at: url)
        imported.removeAll { $0.postScriptName == font.postScriptName }
        persist()
        // 删的是当前选中字体则回系统，避免弹幕引用已删字体
        if UserDefaults.standard.string(forKey: "danmakuFontName") == font.postScriptName {
            UserDefaults.standard.set("", forKey: "danmakuFontName")
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(imported) {
            UserDefaults.standard.set(data, forKey: storeKey)
        }
    }
}

