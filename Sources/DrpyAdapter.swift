import Foundation

// MARK: - 映匣 drpy JS 适配（0.3.1）
// 映匣订阅（yingxia.json sites 列表）与 drpy 模块（export default
// {init,home,homeVod,category,detail,search,play}，同步 req prelude）
// 与 Hamo 宿主协议不同。导入时包一层翻译：入口形态互转、req/local/ENV
// 由宿主 shim 提供（同步 req 走原生阻塞桥）。pdfa/pdfh 选择器未实现，
// 用到它们的模块运行时会明报错，不假装支持。

enum DrpyAdapter {
    static func isDrpy(_ code: String) -> Bool {
        code.contains("export default") &&
            (code.contains("homeVod") || code.contains("vod_play_url"))
    }

    static func isYingxiaSubscription(_ data: Data) -> Bool {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sites = obj["sites"] as? [[String: Any]], !sites.isEmpty
        else { return false }
        return sites.contains { ($0["api"] as? String)?.isEmpty == false }
    }

    /// 把 drpy 代码包成 Hamo 模块代码。id/name 由订阅条目给。
    static func wrap(code: String, id: String, name: String, ext: String = "") -> String {
        let body = code.replacingOccurrences(
            of: "export default", with: "const __drpyExports =", options: [], range: nil)
        let idJSON = jsonString(id)
        let nameJSON = jsonString(name)
        let extJSON = jsonString(ext)
        return """
        // Fengplayer drpy 适配层生成：原模块逻辑未改，只翻译入口与返回形态
        \(body)
        ;(function(){
          var D = __drpyExports || {};
          var inited = false;
          async function ensureInit(){
            if (inited) return;
            inited = true;
            if (typeof D.init === 'function') {
              try { await D.init({ext: \(extJSON)}); } catch (e) {}
            }
          }
          function parseRet(r){
            if (typeof r === 'string') {
              try { return JSON.parse(r); } catch (e) { return {}; }
            }
            return r || {};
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
            meta: { id: \(idJSON), name: \(nameJSON), version: '1.0.0' },
            env: ['cookies.quark','cookies.pan115','cookies.baidu','cookies.uc',
                  'custom.quark_cookie','custom.pan115_cookie','custom.baidu_cookie','custom.uc_cookie'],
            capabilities: ['home','category','search','detail','resolve'],
            home: async function(params){
              await ensureInit();
              var categories = [];
              if (typeof D.home === 'function') {
                var h = parseRet(await D.home(true));
                var allFilters = h.filters || {};
                categories = (h.class || []).map(function(c){
                  var cat = { id: String(c.type_id), name: String(c.type_name || c.type_id) };
                  var fs = toFilters(allFilters[String(c.type_id)] || allFilters[c.type_id]);
                  if (fs.length) cat.filters = fs;
                  return cat;
                });
              }
              var items = [];
              if (typeof D.homeVod === 'function') {
                items = toItems(parseRet(await D.homeVod()).list);
              }
              return { items: items, page: 1, categories: categories };
            },
            category: async function(params){
              await ensureInit();
              var r = parseRet(await D.category(
                String(params.categoryId || ''), params.page || 1, true,
                params.filters || {}));
              var out = { items: toItems(r.list), page: params.page || 1 };
              var rf = Array.isArray(r.filters) ? toFilters(r.filters)
                     : toFilters((r.filters || {})[String(params.categoryId || '')]);
              if (rf.length) out.filters = rf;
              return out;
            },
            search: async function(params){
              await ensureInit();
              var r = parseRet(await D.search(
                String(params.keyword || ''), false, params.page || 1));
              return { items: toItems(r.list), page: params.page || 1 };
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
                  var i = part.indexOf('$');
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
                summary: vod.vod_content || null,
                year: vod.vod_year ? String(vod.vod_year) : null,
                status: vod.vod_remarks || null,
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
              var url = r.url || r.playUrl || '';
              if (!url) throw new Error('取链失败：空地址');
              return { url: String(url), headers: r.header || r.headers || {}, parse: r.parse,
                       format: /\\.m3u8(\\?|$)/i.test(String(url)) ? 'hls' : 'auto' };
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
          globalThis.hawk = {
            apiVersion: 3,
            type: 'source',
            meta: { id: \(idJSON), name: \(nameJSON), version: '1.0.0' },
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
                  var i = part.indexOf('$');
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
                summary: vod.vod_content || null,
                year: vod.vod_year ? String(vod.vod_year) : null,
                status: vod.vod_remarks || null,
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

