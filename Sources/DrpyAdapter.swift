import Foundation

// MARK: - 映匣 drpy JS 适配（0.3.1）
// 映匣订阅（yingxia.json sites 列表）与 drpy 模块（export default
// {init,home,homeVod,category,detail,search,play}，同步 req prelude）
// 与 Hamo 宿主协议不同。导入时包一层翻译：入口形态互转、req/local/ENV
// 由宿主 shim 提供（同步 req 走原生阻塞桥，pdfa/pdfh/pd 基于 $html）。

enum DrpyAdapter {
    static func isDrpy(_ code: String) -> Bool {
        // Hamo 模块自带 globalThis.hawk，不误判；drpy 特征须够强
        if code.contains("globalThis.hawk") { return false }
        return code.contains("export default") &&
            (code.contains("homeVod") || code.contains("vod_play_url") ||
             (code.contains("vod_id") && code.contains("type_id")))
    }

    static func isYingxiaSubscription(_ data: Data) -> Bool {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sites = obj["sites"] as? [[String: Any]], !sites.isEmpty
        else { return false }
        return sites.contains { ($0["api"] as? String)?.isEmpty == false }
    }

    /// 把 drpy 代码包成 Hamo 模块代码。id/name 由订阅条目给。
    static func wrap(code: String, id: String, name: String, ext: String = "") -> String {
        // 只替换真正的 export default：文件头注释里常写「export default」字样，
        // 替换首个会换掉注释、真导出残留致 SyntaxError（多多/虎斑等 9 个更新失败根因）。
        // 取行首（去空白后）以 export default 开头的最后一个，兜底取最后一个出现处。
        var body = code
        var target: Range<String.Index>?
        var searchFrom = body.startIndex
        while let r = body.range(of: "export default", range: searchFrom..<body.endIndex) {
            let lineStart = body[..<r.lowerBound].lastIndex(of: "\n")
                .map { body.index(after: $0) } ?? body.startIndex
            if body[lineStart..<r.lowerBound].trimmingCharacters(in: .whitespaces).isEmpty {
                target = r
            }
            searchFrom = r.upperBound
        }
        if target == nil {
            target = body.range(of: "export default", options: .backwards)
        }
        if let range = target {
            body.replaceSubrange(range, with: "const __drpyExports =")
        }
        // 版本用代码哈希：订阅更新后能看出变化（旧版写死 1.0.0 永远同版）
        var hash: UInt64 = 1469598103934665603
        for byte in code.utf8 { hash ^= UInt64(byte); hash = hash &* 1099511628211 }
        let versionJSON = jsonString("drpy-" + String(hash, radix: 16).prefix(8))
        let idJSON = jsonString(id)
        let nameJSON = jsonString(name)
        let extJSON = jsonString(ext)
        // env 声明按代码实际引用扫（旧版全模块声明八家网盘，环境变量页
        // 每个变量来源列全部 20 源）：已知键字面量 + cfg("x")/ENV.get("x") 形态
        var envKeys: [String] = []
        let known = ["quark_cookie", "pan115_cookie", "baidu_cookie", "uc_cookie",
                     "woniu_cookie", "netease_cookie", "qishui_cookie",
                     "youku_cookie", "tencent_cookie", "iqiyi_cookie",
                     "bilibili_cookie", "javdb_user", "javdb_pass", "cf_clearance"]
        for k in known where code.contains(k) { envKeys.append("custom." + k) }
        if let re = try? NSRegularExpression(
            pattern: #"(?:cfg|ENV\.get)\(\s*["']([a-z][a-z0-9_]{1,40})["']"#) {
            for m in re.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
                if let r = Range(m.range(at: 1), in: code) {
                    let k = String(code[r])
                    if !envKeys.contains("custom." + k) { envKeys.append("custom." + k) }
                }
            }
        }
        // 网盘 Cookie 声明：只认代码里字面引用（$env.cookies.x / cookies.x /
        // ENV.get("x") / cfg("x")），宿主只按声明注入，不再全量给八家。
        for pan in ["uc", "xunlei", "quark", "baidu", "aliyun", "ali",
                    "pan115", "pan123", "123", "tianyi", "189", "woniu", "pikpak",
                    "googledrive", "qishui", "netease", "youku", "tencent",
                    "iqiyi", "bilibili"] {
            let pats = ["cookies." + pan, "cookies[\"" + pan + "\"]",
                        "cookies['" + pan + "']",
                        "\"" + pan + "_cookie\"", "'" + pan + "_cookie'",
                        "\"" + pan + "\"", "'" + pan + "'"]
            // 裸名引号形态太宽（普通字符串误报），只取前五种明确引用
            if pats.prefix(5).contains(where: { code.contains($0) }),
               !envKeys.contains("cookies." + pan) {
                envKeys.append("cookies." + pan)
            }
        }
        let envJSON = "[" + envKeys.map { jsonString($0) }.joined(separator: ",") + "]"
        return """
        // Fengplayer drpy 适配层生成：原模块逻辑未改，只翻译入口与返回形态
        \(body)
        ;(function(){
          var D = __drpyExports || {};
          var inited = false;
          async function ensureInit(){
            if (inited) return;
            if (typeof D.init === 'function') {
              try { await D.init({ext: \(extJSON)}); }
              catch (e) {
                throw new Error('drpy init 失败：' + (e && e.message || e));
              }
            }
            inited = true;
          }
          function parseRet(r){
            if (typeof r === 'string') {
              try { return JSON.parse(r); }
              catch (e) { throw new Error('drpy 返回不是 JSON：' + r.slice(0, 80)); }
            }
            return r || {};
          }
          function stripTags(s){
            return String(s || '').replace(/<[^>]+>/g, '').trim().slice(0, 2000);
          }
          function splitList(s){
            return String(s || '').split(/[,，/、|]/).map(function(x){ return x.trim(); })
              .filter(Boolean);
          }
          // drpy filters: {tid:[{key,name,value:[{n,v}]}]} -> Hamo [{key,name,options:[{value,name}]}]
          // 旧版 home 只取 class 把 filters 整段丢了，CN影院分类/地区/年份筛选不显示
          function toFilters(list){
            return (Array.isArray(list) ? list : []).map(function(f){
              return { key: String(f.key || ''), name: String(f.name || f.key || ''),
                options: (Array.isArray(f.value) ? f.value : (f.options || [])).map(function(o){
                  return { value: String(o.v !== undefined ? o.v : (o.value || '')),
                           name: String(o.n || o.name || o.v || o.value || '') };
                }) };
            }).filter(function(f){ return f.key && f.options.length; });
          }
          function toItems(list){
            return (Array.isArray(list) ? list : []).map(function(v){
              return {
                id: String(v.vod_id !== undefined ? v.vod_id : (v.id || '')),
                title: String(v.vod_name || v.name || ''),
                poster: v.vod_pic || v.pic || null,
                status: v.vod_remarks || v.remarks || null,
                summary: v.vod_content || null
              };
            }).filter(function(i){ return i.id && i.title; });
          }
          globalThis.hawk = {
            apiVersion: 3,
            type: 'source',
            meta: { id: \(idJSON), name: \(nameJSON), version: \(versionJSON) },
            env: \(envJSON),
            capabilities: (function(){
              var caps = [];
              if (typeof D.home === 'function' || typeof D.homeVod === 'function') caps.push('home');
              if (typeof D.category === 'function') caps.push('category');
              if (typeof D.search === 'function') caps.push('search');
              if (typeof D.detail === 'function') caps.push('detail');
              if (typeof D.play === 'function') caps.push('resolve');
              return caps;
            })(),
            home: async function(params){
              await ensureInit();
              var categories = [], items = [], firstError = null;
              if (typeof D.home === 'function') {
                try {
                  var h = parseRet(await D.home(true));
                  var allFilters = h.filters || {};
                  categories = (h.class || []).map(function(c){
                    var cat = { id: String(c.type_id), name: String(c.type_name || c.type_id) };
                    var fs = toFilters(allFilters[String(c.type_id)] || allFilters[c.type_id]);
                    if (fs.length) cat.filters = fs;
                    return cat;
                  });
                } catch (e) { firstError = e; }
              }
              if (typeof D.homeVod === 'function') {
                try { items = toItems(parseRet(await D.homeVod()).list); }
                catch (e) { if (!firstError) firstError = e; }
              }
              if (!categories.length && !items.length && firstError) throw firstError;
              return { items: items, page: 1, categories: categories };
            },
            category: async function(params){
              await ensureInit();
              var r = parseRet(await D.category(
                String(params.categoryId || ''), params.page || 1, true,
                params.filters || {}));
              var out = { items: toItems(r.list), page: params.page || 1,
                          pageCount: r.pagecount || r.pageCount || null,
                          total: r.total || null };
              var rf = Array.isArray(r.filters) ? toFilters(r.filters)
                     : toFilters((r.filters || {})[String(params.categoryId || '')]);
              if (rf.length) out.filters = rf;
              return out;
            },
            search: async function(params){
              await ensureInit();
              var r = parseRet(await D.search(
                String(params.keyword || ''), false, params.page || 1));
              return { items: toItems(r.list), page: params.page || 1,
                       pageCount: r.pagecount || r.pageCount || null,
                       total: r.total || null };
            },
            detail: async function(params){
              await ensureInit();
              var r = parseRet(await D.detail(String(params.itemId || '')));
              var vod = (r.list || [])[0];
              if (!vod) throw new Error('详情为空（站方未返回）');
              var froms = String(vod.vod_play_from || '').split('$$$');
              var urls = String(vod.vod_play_url || '').split('$$$');
              var sources = urls.map(function(group, gi){
                var flag = froms[gi] || ('线路' + (gi + 1));
                var episodes = group.split('#').filter(Boolean).map(function(part, ei){
                  // 集名可能含 $：找第一个其后无空格的 $ 作分隔
                  var i = -1, from = 0;
                  while (true) {
                    var j = part.indexOf('$', from);
                    if (j < 0) break;
                    if (!/\\s/.test(part.slice(j + 1))) { i = j; break; }
                    from = j + 1;
                  }
                  var epName = i >= 0 ? part.slice(0, i) : ('第' + (ei + 1) + '集');
                  var epId = i >= 0 ? part.slice(i + 1) : part;
                  return { id: flag + '\\u0001' + epId, name: epName };
                });
                return { id: 'src' + gi, name: flag, episodes: episodes };
              }).filter(function(s){ return s.episodes.length > 0; });
              return {
                id: String(vod.vod_id || params.itemId || ''),
                title: String(vod.vod_name || ''),
                poster: vod.vod_pic || null,
                backdrop: vod.vod_pic_slide || vod.vod_pic_thumb || null,
                summary: stripTags(vod.vod_content || vod.vod_blurb || '') || null,
                year: vod.vod_year ? String(vod.vod_year) : null,
                status: vod.vod_remarks || null,
                genres: splitList(vod.vod_class || vod.type_name || ''),
                actors: splitList(vod.vod_actor || ''),
                rating: parseFloat(vod.vod_score) || null,
                sources: sources
              };
            },
            resolve: async function(params){
              await ensureInit();
              var raw = String(params.episodeId || '');
              var i = raw.indexOf('\\u0001');
              var flag = i >= 0 ? raw.slice(0, i) : '';
              var epId = i >= 0 ? raw.slice(i + 1) : raw;
              var r = parseRet(await D.play(flag, epId, []));
              var rawUrl = r.url || r.playUrl || '';
              var variants = null;
              if (Array.isArray(rawUrl)) {
                // drpy 数组形态：[清晰度, 地址, 清晰度, 地址...] 或纯地址数组
                variants = [];
                if (rawUrl.length >= 2 && !/^https?:/i.test(String(rawUrl[0])) &&
                    /^https?:/i.test(String(rawUrl[1]))) {
                  for (var vi = 0; vi + 1 < rawUrl.length; vi += 2) {
                    variants.push({ id: 'v' + vi, label: String(rawUrl[vi]),
                                    url: String(rawUrl[vi + 1]) });
                  }
                } else {
                  rawUrl.forEach(function(u, ui){
                    variants.push({ id: 'v' + ui, label: '线路' + (ui + 1), url: String(u) });
                  });
                }
                rawUrl = variants.length ? variants[0].url : '';
                if (variants.length < 2) variants = null;
              }
              var url = String(rawUrl || '');
              if (!url) throw new Error('取链失败：空地址');
              var headers = r.header || r.headers || {};
              if (typeof headers === 'string') {
                try { headers = JSON.parse(headers); } catch (e) { headers = {}; }
              }
              return { url: url, headers: headers, parse: r.parse, variants: variants,
                       decryptKey: r.decryptKey || null,
                       backupUrls: Array.isArray(r.backupUrls) ? r.backupUrls : null,
                       duration: r.duration || null,
                       format: /\\.m3u8(\\?|$)/i.test(url) ? 'hls' : 'auto' };
            }
          };
        })();
        """
    }

    private static func jsonString(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: s, options: [.fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8) else { return "\"\"" }
        return text
    }

    /// TVBox type 0/1 MacCMS 采集站：api 是接口地址不是 JS，生成通用模块。
    /// 旧版把接口当脚本下载，XML/JSON 进 probe 全灭（tvbox-sub 很多打不开根因）。
    static func wrapMaccms(api: String, id: String, name: String) -> String {
        let apiJSON = jsonString(api)
        let idJSON = jsonString(id)
        let nameJSON = jsonString(name)
        return """
        ;(function(){
          var API = \(apiJSON);
          async function get(params){
            var sep = API.indexOf('?') >= 0 ? '&' : '?';
            var qs = Object.keys(params).map(function(k){
              return k + '=' + encodeURIComponent(params[k]);
            }).join('&');
            var r = await $http({url: API + sep + qs, timeout: 20000});
            var d = r && r.data;
            if (typeof d === 'string') {
              try { return JSON.parse(d); } catch (e) { return parseXML(d); }
            }
            return d || {};
          }
          function parseXML(xml){
            function tag(block, name){
              var m = block.match(new RegExp('<' + name + '>(?:<!\\\\[CDATA\\\\[)?([\\\\s\\\\S]*?)(?:\\\\]\\\\]>)?</' + name + '>'));
              return m ? m[1].trim() : '';
            }
            var classes = [];
            var cm = xml.match(/<ty id="(\\d+)"[^>]*>([^<]+)<\\/ty>/g) || [];
            cm.forEach(function(c){
              var m = c.match(/<ty id="(\\d+)"[^>]*>([^<]+)<\\/ty>/);
              if (m) classes.push({type_id: m[1], type_name: m[2]});
            });
            var list = [];
            var vm = xml.match(/<video>[\\s\\S]*?<\\/video>/g) || [];
            vm.forEach(function(v){
              var froms = [], urls = [];
              var dm = v.match(/<dd flag="([^"]*)">([\\s\\S]*?)<\\/dd>/g) || [];
              dm.forEach(function(dd){
                var m = dd.match(/<dd flag="([^"]*)">([\\s\\S]*?)<\\/dd>/);
                if (m) { froms.push(m[1]); urls.push(m[2].replace(/<!\\[CDATA\\[|\\]\\]>/g, '')); }
              });
              list.push({
                vod_id: tag(v, 'id'), vod_name: tag(v, 'name'),
                vod_pic: tag(v, 'pic'), vod_remarks: tag(v, 'note'),
                vod_content: tag(v, 'des'), vod_year: tag(v, 'year'),
                vod_play_from: froms.join('$$$'), vod_play_url: urls.join('$$$')
              });
            });
            return {class: classes, list: list};
          }
          function toItems(list){
            return (Array.isArray(list) ? list : []).map(function(v){
              return {
                id: String(v.vod_id !== undefined ? v.vod_id : (v.id || '')),
                title: String(v.vod_name || v.name || ''),
                poster: v.vod_pic || v.pic || null,
                status: v.vod_remarks || v.remarks || null,
                summary: v.vod_content || null
              };
            }).filter(function(i){ return i.id && i.title; });
          }
          function stripTags(s){
            return String(s || '').replace(/<[^>]+>/g, '').trim().slice(0, 2000);
          }
          function splitList(s){
            return String(s || '').split(/[,，/、|]/).map(function(x){ return x.trim(); })
              .filter(Boolean);
          }
          globalThis.hawk = {
            apiVersion: 3,
            type: 'source',
            meta: { id: \(idJSON), name: \(nameJSON), version: 'maccms-1' },
            capabilities: ['home','category','search','detail','resolve'],
            home: async function(params){
              var r = await get({ac: 'list'});
              var categories = (r.class || []).map(function(c){
                return { id: String(c.type_id), name: String(c.type_name || c.type_id) };
              });
              var items = toItems(r.list);
              if (!items.length) {
                var r2 = await get({ac: 'videolist', pg: 1});
                items = toItems(r2.list);
              }
              return { items: items, page: 1, categories: categories };
            },
            category: async function(params){
              var r = await get({ac: 'videolist', t: params.categoryId || '', pg: params.page || 1});
              return { items: toItems(r.list), page: params.page || 1 };
            },
            search: async function(params){
              var r = await get({ac: 'videolist', wd: params.keyword || '', pg: params.page || 1});
              return { items: toItems(r.list), page: params.page || 1 };
            },
            detail: async function(params){
              var r = await get({ac: 'detail', ids: params.itemId || ''});
              var vod = (r.list || [])[0];
              if (!vod) throw new Error('详情为空（站方未返回）');
              var froms = String(vod.vod_play_from || '').split('$$$');
              var urls = String(vod.vod_play_url || '').split('$$$');
              var sources = urls.map(function(group, gi){
                var flag = froms[gi] || ('线路' + (gi + 1));
                var episodes = group.split('#').filter(Boolean).map(function(part, ei){
                  // 集名可能含 $：找第一个其后无空格的 $ 作分隔
                  var i = -1, from = 0;
                  while (true) {
                    var j = part.indexOf('$', from);
                    if (j < 0) break;
                    if (!/\\s/.test(part.slice(j + 1))) { i = j; break; }
                    from = j + 1;
                  }
                  var epName = i >= 0 ? part.slice(0, i) : ('第' + (ei + 1) + '集');
                  var epId = i >= 0 ? part.slice(i + 1) : part;
                  return { id: flag + '\\u0001' + epId, name: epName };
                });
                return { id: 'src' + gi, name: flag, episodes: episodes };
              }).filter(function(s){ return s.episodes.length > 0; });
              return {
                id: String(vod.vod_id || params.itemId || ''),
                title: String(vod.vod_name || ''),
                poster: vod.vod_pic || null,
                backdrop: vod.vod_pic_slide || vod.vod_pic_thumb || null,
                summary: stripTags(vod.vod_content || vod.vod_blurb || '') || null,
                year: vod.vod_year ? String(vod.vod_year) : null,
                status: vod.vod_remarks || null,
                genres: splitList(vod.vod_class || vod.type_name || ''),
                actors: splitList(vod.vod_actor || ''),
                rating: parseFloat(vod.vod_score) || null,
                sources: sources
              };
            },
            resolve: async function(params){
              var raw = String(params.episodeId || '');
              var i = raw.indexOf('\\u0001');
              var url = i >= 0 ? raw.slice(i + 1) : raw;
              if (!url) throw new Error('取链失败：空地址');
              return { url: url, headers: {},
                       format: /\\.m3u8(\\?|$)/i.test(url) ? 'hls' : 'auto' };
            }
          };
        })();
        """
    }
}

