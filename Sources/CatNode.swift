import Foundation
import Network
import CommonCrypto

/// 内嵌 Node 猫源：下载 index.js（MD5 校验）后在 App 内跑，
/// 壳子契约经沙箱实测：注入 catDartServerPort/catServerFactory、
/// DEV_HTTP_PORT=9988、NODE_PATH=数据目录、require 后显式 start(profile)。
/// 脚本更新/切换须重启 App（Node 一生一次）。
@MainActor
final class CatNode: ObservableObject {
    static let shared = CatNode()
    @Published var status = "未启动"
    @Published var running = false
    @Published var importing = false
    private var started = false
    private var nodeThreadFinished = true
    // 代次守卫：每次 startNode 递增。旧代的 pollCheck 超时/线程结束回调
    // 迟到时一律丢弃，防止把新一代 started 复位后双开 node_start。
    private var generation = 0
    private var removed = false
    private var restartAttempts = 0
    private var watchdogTask: Task<Void, Never>?
    private var listener: NWListener?

    static let md5URL = "https://raw.githubusercontent.com/fiihxrt/cat/refs/heads/main/index.js.md5"
    static let jsURL = "https://raw.githubusercontent.com/fiihxrt/cat/refs/heads/main/index.js"
    // F-07：端口动态选空闲口（9988 被占不再假死），base 随实际端口走
    nonisolated static var port: Int {
        let v = UserDefaults.standard.integer(forKey: "cat.port")
        return v > 0 ? v : 9988
    }
    nonisolated static var base: String { "http://127.0.0.1:\(port)" }
    nonisolated static var msgPort: Int {
        let v = UserDefaults.standard.integer(forKey: "cat.msgPort")
        return v > 0 ? v : 9989
    }
    private static func freePort() -> Int {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let l = try? NWListener(using: params) else { return 9988 }
        let sem = DispatchSemaphore(value: 0)
        var got = 9988
        l.stateUpdateHandler = { st in
            if case .ready = st { got = Int(l.port?.rawValue ?? 9988); sem.signal() }
            if case .failed = st { sem.signal() }
        }
        l.start(queue: .global())
        _ = sem.wait(timeout: .now() + 2)
        l.cancel()
        return got
    }
    // F-02：每启动轮换随机令牌，核心路由（非 GET、/config、/website、/spider）
    // 须带 X-Cat-Token 头或 _ct 查询参数；服务只绑 127.0.0.1 并校验 Host。
    nonisolated static var token: String {
        UserDefaults.standard.string(forKey: "cat.token") ?? ""
    }
    nonisolated static func authorize(_ req: inout URLRequest) {
        if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "X-Cat-Token") }
    }

    private var dataDir: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CatNode")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func importAndStart(md5Address: String) async {
        guard !importing else { return }
        importing = true
        defer { importing = false }
        status = "下载脚本中…"
        do {
            let md5Addr = md5Address.isEmpty ? Self.md5URL : md5Address
            // 验真最小档：只许 https、地址须 .md5 结尾（js 同路推导）、MD5 须 32 位 hex
            guard md5Addr.lowercased().hasPrefix("https://") else {
                status = "脚本地址须为 https，不启动"; return
            }
            guard md5Addr.hasSuffix(".md5") else {
                status = "脚本地址须以 .md5 结尾，不启动"; return
            }
            // 默认源下载失败走镜像（jsdelivr 同仓同文件）；用户自定义地址不镜像
            let usingDefault = md5Address.isEmpty
            func fetchWithMirror(_ addr: String) async throws -> Data {
                do { return try await fetchData(addr) } catch {
                    guard usingDefault,
                          addr.hasPrefix("https://raw.githubusercontent.com/fiihxrt/cat/refs/heads/main/")
                    else { throw error }
                    let file = String(addr.dropFirst(
                        "https://raw.githubusercontent.com/fiihxrt/cat/refs/heads/main/".count))
                    return try await fetchData(
                        "https://cdn.jsdelivr.net/gh/fiihxrt/cat@main/" + file)
                }
            }
            let md5Text = String(data: try await fetchWithMirror(md5Addr),
                                 encoding: .utf8) ?? ""
            // F-03：默认源双源互验——jsdelivr 镜像 md5 与主源不一致就不启动
            //（jsdelivr 对 >20MB 的 index.js 本身 403，只验小 md5 文件）
            if usingDefault,
               let mirror = try? await fetchData(
                   "https://cdn.jsdelivr.net/gh/fiihxrt/cat@main/index.js.md5"),
               let mirrorText = String(data: mirror, encoding: .utf8),
               mirrorText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                   != md5Text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                status = "双源校验不一致，不启动（防单源被篡改）"; return
            }
            let expected = md5Text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard expected.count == 32, expected.allSatisfy({ $0.isHexDigit }) else {
                status = "MD5 格式不对，不启动"; return
            }
            let jsAddr = String(md5Addr.dropLast(4))
            let js = try await fetchWithMirror(jsAddr)
            guard Self.md5(js) == expected else {
                status = "MD5 校验失败，不启动"
                return
            }
            // F-03：更新前留上一版，新版起不来可回滚（startIfDownloaded 校验失败时）
            let cur = dataDir.appendingPathComponent("index.js")
            if FileManager.default.fileExists(atPath: cur.path) {
                let prev = dataDir.appendingPathComponent("index.js.prev")
                try? FileManager.default.removeItem(at: prev)
                try? FileManager.default.copyItem(at: cur, to: prev)
                if let old = UserDefaults.standard.string(forKey: "cat.md5") {
                    UserDefaults.standard.set(old, forKey: "cat.md5.prev")
                }
            }
            try js.write(to: cur, options: .atomic)
            UserDefaults.standard.set(expected, forKey: "cat.md5")
            UserDefaults.standard.set(true, forKey: "cat.installed")
            removed = false
            if running {
                status = "脚本已更新，重启 App 后生效（当前服务运行中）"
                return
            }
            guard !started else {
                status = "服务启动中，保活监测中…"
                ensureWatchdog()
                return
            }
            status = "脚本已下载，启动中…（更新脚本后须重启 App 生效）"
            restartAttempts = 0
            startNode()
        } catch {
            status = "下载失败：\(error.localizedDescription)"
        }
    }

    func startIfDownloaded() {
        if running { ensureWatchdog(); return }
        // 只认已安装标记（删除后重启不复活）；旧用户无标记但有 cat.md5 视为已安装补标记
        let d = UserDefaults.standard
        if !d.bool(forKey: "cat.installed") {
            guard d.string(forKey: "cat.md5") != nil else { return }
            d.set(true, forKey: "cat.installed")
        }
        // 启动前复验落盘哈希，被换脚本不启动
        let script = dataDir.appendingPathComponent("index.js")
        if let expected = d.string(forKey: "cat.md5"),
           let data = try? Data(contentsOf: script), Self.md5(data) != expected.lowercased() {
            // F-03 回滚：上一版还在且校验过就退回上一版
            let prev = dataDir.appendingPathComponent("index.js.prev")
            if let prevMd5 = d.string(forKey: "cat.md5.prev"),
               let prevData = try? Data(contentsOf: prev),
               Self.md5(prevData) == prevMd5.lowercased(),
               (try? prevData.write(to: script, options: .atomic)) != nil {
                d.set(prevMd5, forKey: "cat.md5")
                status = "新版脚本校验失败，已回滚上一版"
            } else {
                status = "脚本校验失败，不启动（请重新导入）"
                return
            }
        }
        guard !started, FileManager.default.fileExists(atPath: script.path)
        else { if started { ensureWatchdog() }; return }
        status = "启动中…"
        restartAttempts = 0
        startNode()
    }

    // 删除猫源：墓碑停自愈/看门狗/9989、删脚本目录、清配置与标记。
    // 进程内 Node 无安全停机，运行中服务重启 App 后彻底停（不假承诺立即停）
    func remove() {
        removed = true
        generation += 1
        watchdogTask?.cancel(); watchdogTask = nil
        listener?.cancel(); listener = nil
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CatNode")
        try? FileManager.default.removeItem(at: dir)
        let d = UserDefaults.standard
        d.removeObject(forKey: "cat.md5")
        d.removeObject(forKey: "cat.profile")
        d.removeObject(forKey: "cat.installed")
        d.set("", forKey: "catBase")
        running = false
        status = "已删除（运行中服务重启 App 后彻底停）"
    }

    private func startNode() {
        guard !removed, !started else { return }
        // 同进程双开 node_start 不安全：旧线程没退出前只提示、不重建；
        // 线程退出后由 nodeThreadDidFinish 接手自动重启
        guard nodeThreadFinished else {
            status = "Node 旧线程仍在运行，等待退出后自动重启"
            ensureWatchdog()
            return
        }
        started = true
        let cp = Self.freePort()
        var mp = Self.freePort()
        if mp == cp { mp = Self.freePort() }
        UserDefaults.standard.set(cp, forKey: "cat.port")
        UserDefaults.standard.set(mp == cp ? cp + 1 : mp, forKey: "cat.msgPort")
        UserDefaults.standard.set(Self.base, forKey: "catBase")
        UserDefaults.standard.set(UUID().uuidString + UUID().uuidString,
                                  forKey: "cat.token")
        generation += 1
        let gen = generation
        startMsgServer()
        let dir = dataDir.path
        let profile = UserDefaults.standard.string(forKey: "cat.profile") ?? "undefined"
        let boot = """
        process.env.DEV_HTTP_PORT = '\(Self.port)';
        process.env.NODE_PATH = \(jsString(dir));
        try { process.chdir(\(jsString(dir))); } catch (e) {}
        globalThis.catDartServerPort = function(){ return \(Self.msgPort); };
        var catTries = 0;
        var catBooting = false;
        var catBootAt = 0;
        var catRestartTimer = null;
        var catGiveUpUntil = 0;
        var catToken = \(jsString(UserDefaults.standard.string(forKey: "cat.token") ?? ""));
        globalThis.catServerFactory = function(handler){
          var srv = require('http').createServer(function(req, res){
            var host = String(req.headers.host || '');
            if (host !== '127.0.0.1:\(Self.port)' && host !== 'localhost:\(Self.port)') {
              res.writeHead(403); res.end('forbidden host'); return;
            }
            var path = String(req.url || '').split('?')[0];
            var needToken = req.method !== 'GET' || path === '/config'
              || path.indexOf('/website') === 0 || path.indexOf('/spider') === 0;
            if (needToken && catToken) {
              var given = req.headers['x-cat-token'] || '';
              if (!given) {
                var m = String(req.url || '').match(/[?&]_ct=([^&]+)/);
                if (m) given = decodeURIComponent(m[1]);
              }
              if (given !== catToken) {
                res.writeHead(403); res.end('forbidden'); return;
              }
            }
            handler(req, res);
          });
          var origListen = srv.listen.bind(srv);
          srv.listen = function() {
            var args = Array.prototype.slice.call(arguments);
            // 强制只绑回环：listen(port[,host][,cb]) 一律改 127.0.0.1
            if (typeof args[0] === 'number') {
              var cb = typeof args[args.length - 1] === 'function'
                ? args[args.length - 1] : undefined;
              return cb ? origListen(args[0], '127.0.0.1', cb)
                        : origListen(args[0], '127.0.0.1');
            }
            return origListen.apply(null, args);
          };
          srv.on('error', function(e){ console.log('cat server error', e); scheduleCatRestart(); });
          srv.on('close', function(){ console.log('cat server close'); scheduleCatRestart(); });
          return srv;
        };
        process.on('uncaughtException', function(e) { console.log('cat uncaught', e); scheduleCatRestart(); });
        process.on('unhandledRejection', function(e) { console.log('cat rejection', e); scheduleCatRestart(); });
        var m = require(\(jsString(dir + "/index.js")));
        var profile;
        try { profile = \(profile); } catch (e) { profile = undefined; }
        // 用户定版：原画代理默认开（不然播不了）。配置页已设的值不覆盖，只补缺省。
        try {
          if (!profile || typeof profile !== 'object') profile = {};
          var defs = { proxy: true, playProxy: true, originalProxy: true,
                       proxyOriginal: true, useProxy: true, isProxy: true };
          for (var k in defs) { if (profile[k] === undefined) profile[k] = defs[k]; }
          if (profile.config && typeof profile.config === 'object') {
            for (var k2 in defs) { if (profile.config[k2] === undefined) profile.config[k2] = defs[k2]; }
          }
        } catch (e) {}
        function bootCat() {
          // 去重：start 进行中不双开；超过 30 秒未 settle 视为挂死，允许重试
          if (catBooting && Date.now() - catBootAt < 30000) return;
          catBooting = true;
          catBootAt = Date.now();
          Promise.resolve().then(function(){ return m.start(profile); }).then(
            function(){ catBooting = false; catTries = 0; },
            function(e){ catBooting = false; console.log('cat start error', e); scheduleCatRestart(); });
        }
        function scheduleCatRestart() {
          // 去重：已有待执行的重启定时器时，异常风暴只排一次
          if (catRestartTimer !== null) return;
          if (catTries >= 10) {
            // 不永久放弃：冷却 60s 后重开计数
            if (catGiveUpUntil === 0) catGiveUpUntil = Date.now() + 60000;
            if (Date.now() < catGiveUpUntil) { console.log('cat restart cooling'); return; }
            catGiveUpUntil = 0; catTries = 0;
          }
          catTries++;
          catRestartTimer = setTimeout(function() {
            catRestartTimer = null;
            // 服务还活着就不重复 start（防 EADDRINUSE 双开），死了才自愈重启
            var probeDone = false;
            function probeResult(alive) {
              if (probeDone) return;
              probeDone = true;
              if (alive) { catTries = 0; catGiveUpUntil = 0; } else bootCat();
            }
            var req = require('http').get({host:'127.0.0.1',port:\(Self.port),path:'/check',headers:{'X-Cat-Token':catToken}}, function(res) {
              var body = '';
              res.on('data', function(c) { body += c; });
              res.on('end', function() { probeResult(body.indexOf('true') >= 0); });
            });
            req.on('error', function() { probeResult(false); });
            req.setTimeout(3000, function() { req.destroy(); probeResult(false); });
          }, 3000);
        }
        // 周期保活心跳：服务静默死掉也能发现；连续失败先进程内重启，再退出交 Swift 重建
        var catHbFails = 0;
        setInterval(function () {
          if (catBooting && Date.now() - catBootAt < 30000) return;
          if (catBooting) { catBooting = false; scheduleCatRestart(); return; }
          var done = false;
          function hb(ok) {
            if (done) return;
            done = true;
            if (ok) { catHbFails = 0; return; }
            catHbFails++;
            console.log('cat heartbeat fail', catHbFails);
            if (catHbFails >= 3) { catTries = 0; scheduleCatRestart(); }
            if (catHbFails >= 6) {
              console.log('cat heartbeat dead, exit for native restart');
              process.exit(1);
            }
          }
          var r = require('http').get({host:'127.0.0.1',port:\(Self.port),path:'/check',headers:{'X-Cat-Token':catToken}}, function (res) {
            var b = '';
            res.on('data', function (c) { b += c; });
            res.on('end', function () { hb(b.indexOf('true') >= 0); });
          });
          r.on('error', function () { hb(false); });
          r.setTimeout(4000, function () { r.destroy(); hb(false); });
        }, 10000);
        bootCat();
        """
        let bootURL = dataDir.appendingPathComponent("boot.js")
        try? boot.write(to: bootURL, atomically: true, encoding: .utf8)
        nodeThreadFinished = false
        let thread = Thread {
            var args: [UnsafeMutablePointer<CChar>?] = [
                strdup("node"), strdup(bootURL.path), nil
            ]
            let rc = node_start(2, &args)
            NSLog("[CatNode] node_start returned rc=%d", rc)
            Task { @MainActor in CatNode.shared.nodeThreadDidFinish(gen: gen) }
        }
        thread.stackSize = 2 * 1024 * 1024
        thread.start()
        Task { await pollCheck(gen: gen) }
    }

    private func checkAlive() async -> Bool {
        guard let url = URL(string: Self.base + "/check") else { return false }
        var req = URLRequest(url: url)
        Self.authorize(&req)
        req.timeoutInterval = 5
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return false }
        return String(data: data, encoding: .utf8)?.contains("true") == true
    }

    private func pollCheck(gen: Int) async {
        for _ in 0..<60 {
            guard gen == generation else { return }
            if await checkAlive() {
                guard gen == generation else { return }
                running = true
                restartAttempts = 0
                status = "运行中"
                ensureWatchdog()
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        // 旧代 poll 超时迟到：新一代已在跑，不许复位它的 started/running
        guard gen == generation else { return }
        running = false
        // 无论 Node 线程是否退出都复位 started，不锁死 UI/重试入口；
        // 线程仍活着时靠 startNode 的 nodeThreadFinished 守卫防双开
        started = false
        if nodeThreadFinished {
            status = "启动超时（Node 已退出），可重新导入重试"
        } else {
            status = "启动超时（Node 线程仍在但未监听），保活监测中…持久无响应请重启 App"
            ensureWatchdog()
        }
    }

    private func nodeThreadDidFinish(gen: Int) {
        // 旧代线程结束回调迟到（或与看门狗重复触发）：新一代已启动时丢弃，防双开
        guard !removed, gen == generation else { return }
        nodeThreadFinished = true
        running = false
        started = false
        guard restartAttempts < 5 else {
            status = "服务反复退出，自动重启已停止，请点「重新导入」或重启 App"
            return
        }
        restartAttempts += 1
        status = "服务已退出，自动重启中（第 \(restartAttempts) 次）…"
        let delay = UInt64(restartAttempts) * 1_000_000_000
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            guard gen == self.generation, self.nodeThreadFinished, !self.started else { return }
            self.startNode()
        }
    }

    // 保活看门狗：每 15 秒探活；线程死了自动重启，线程活着但无响应靠 JS 层自愈，
    // 这里只报状态不重复拉起 Node（同进程双开 node_start 不安全）
    private func ensureWatchdog() {
        guard watchdogTask == nil else { return }
        watchdogTask = Task { @MainActor [weak self] in
            var failStreak = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, self.started || !self.nodeThreadFinished else { continue }
                let gen = self.generation
                let alive = await self.checkAlive()
                // 探活期间已重启换代：本轮结论作废，下一轮按新代探
                guard gen == self.generation,
                      self.started || !self.nodeThreadFinished else { continue }
                if alive {
                    failStreak = 0
                    self.running = true
                    self.restartAttempts = 0
                    if self.status != "运行中" { self.status = "运行中" }
                } else {
                    failStreak += 1
                    self.running = false
                    if self.nodeThreadFinished {
                        self.nodeThreadDidFinish(gen: gen)
                    } else {
                        // 线程还活着不能再 node_start；由 JS 心跳连续失败后
                        // process.exit(1)，线程返回后 nodeThreadDidFinish 自然重启
                        self.status = "服务无响应（连续 \(failStreak) 次探活失败），等待 Node 自愈重启…"
                    }
                }
            }
        }
    }

    // msg 服务：收 saveProfile 持久化，其余 action 暂存日志
    private func startMsgServer() {
        guard listener == nil,
              let port = NWEndpoint.Port(rawValue: UInt16(Self.msgPort)) else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        let l = try? NWListener(using: params)
        listener = l
        l?.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global())
            func recv(_ acc: Data) {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { data, _, isComplete, _ in
                    var buf = acc
                    if let data { buf.append(data) }
                    let text = String(data: buf, encoding: .utf8) ?? ""
                    var need = -1
                    if let r = text.range(of: "Content-Length:"),
                       let end = text[r.upperBound...].firstIndex(of: "\r") {
                        need = Int(text[r.upperBound..<end].trimmingCharacters(in: .whitespaces)) ?? -1
                    }
                    let bodyStart = text.range(of: "\r\n\r\n")?.upperBound
                    let bodyLen = bodyStart.map { text[$0...].utf8.count } ?? 0
                    if !isComplete && (need < 0 || bodyLen < need) && buf.count < 4_194_304 {
                        recv(buf); return
                    }
                    if let brace = text.firstIndex(of: "{") {
                        let json = String(text[brace...])
                        Task { @MainActor in self?.handleMsg(json) }
                    }
                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}"
                    conn.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                }
            }
            recv(Data())
        }
        l?.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { @MainActor [weak self] in
                    guard let self, self.listener != nil else { return }
                    self.listener?.cancel()
                    self.listener = nil
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    self.startMsgServer()
                }
            }
        }
        l?.start(queue: .global())
    }

    private func handleMsg(_ json: String) {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        else { return }
        let action = obj["action"] as? String ?? ""
        if action == "saveProfile", let opt = obj["opt"] {
            // opt 可能是对象，也可能是 JSON 字符串；两种都持久化，
            // 否则网盘（UC/夸克等）配置重启就丢、资源加载不出
            if let s = opt as? String {
                UserDefaults.standard.set(s, forKey: "cat.profile")
            } else if let data = try? JSONSerialization.data(withJSONObject: opt),
                      let s = String(data: data, encoding: .utf8) {
                UserDefaults.standard.set(s, forKey: "cat.profile")
            }
        }
    }

    private func jsString(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data()
        let arr = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(arr.dropFirst().dropLast())
    }
    private func fetchText(_ u: String) async throws -> String {
        String(data: try await fetchData(u), encoding: .utf8) ?? ""
    }
    private func fetchData(_ u: String) async throws -> Data {
        guard let url = URL(string: u) else { throw JSError.message("地址无效") }
        let (data, resp) = try await URLSession.shared.data(from: url)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw JSError.message("HTTP \(http.statusCode)")
        }
        return data
    }
    static func md5(_ data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_MD5($0.baseAddress, CC_LONG(data.count), &digest) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
