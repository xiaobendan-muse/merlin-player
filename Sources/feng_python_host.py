# Fengplayer Python 蜘蛛宿主（CPython 内嵌，照 Marco 思路只借形态不抄代码）。
# 兼容 Hawk/TVBox py 接口：class Spider(base.spider.Spider) +
# init/homeContent/homeVideoContent/categoryContent/detailContent/
# searchContent/playerContent/localProxy。结果翻译成 Hamo 形态给 Swift UI。
import base64
import hashlib
import html as _html
import inspect
import json
import os
import re
import sys
import traceback
import types
import urllib.error
import urllib.parse
import urllib.request

_MODULES = {}  # moduleId -> {hash, spider, cache, ext}
_LAST_FETCH_ERROR = None  # 最近一次 fetch 失败原因，空列表时显形不吞


class _Response(str):
    """fetch 返回值：既是文本（旧源 html=self.fetch(url)），又带响应属性。"""
    def __new__(cls, text, status=200, headers=None, url="", content=None):
        obj = super().__new__(cls, text)
        obj.text = text
        obj.content = content if content is not None else text.encode("utf-8", "ignore")
        obj.status_code = status
        obj.headers = headers or {}
        obj.url = url
        return obj

    def json(self):
        return json.loads(self.text)

    def raise_for_status(self):
        if self.status_code >= 400:
            raise RuntimeError("HTTP %s" % self.status_code)


def _http(method, url, headers=None, data=None, timeout=20, verify=True, **kw):
    if kw.get("params"):
        sep = "&" if "?" in url else "?"
        url = url + sep + urllib.parse.urlencode(kw["params"], doseq=True)
    body = None
    # 非字符串键/值先字符串化：urllib add_header 对 int 键 .capitalize()
    # 直接崩，凭据判定也统一按 str 走
    hd = {str(k): str(v) for k, v in dict(headers or {}).items()}
    if data is not None:
        if isinstance(data, dict):
            body = urllib.parse.urlencode(data, doseq=True).encode()
            hd.setdefault("Content-Type", "application/x-www-form-urlencoded")
        elif isinstance(data, str):
            body = data.encode()
        else:
            body = bytes(data)
    if kw.get("json") is not None:
        body = json.dumps(kw["json"]).encode()
        hd.setdefault("Content-Type", "application/json")
    hd.setdefault("User-Agent",
                  "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
                  "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1")
    req = urllib.request.Request(url, data=body, headers=hd, method=method)
    ctx = None
    if not verify:
        import ssl
        ctx = ssl._create_unverified_context()
    global _LAST_FETCH_ERROR
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=ctx) as resp:
            raw = resp.read()
            charset = resp.headers.get_content_charset() or "utf-8"
            return _Response(raw.decode(charset, "ignore"), resp.status,
                             dict(resp.headers), resp.geturl(), raw)
    except urllib.error.HTTPError as e:
        raw = e.read()
        return _Response(raw.decode("utf-8", "ignore"), e.code,
                         dict(e.headers or {}), url, raw)
    except Exception as first:
        # 子解释器/证书链差异下 https 可能整类失败（弟大勿勃真机 SSL 证书
        # 验证失败取页空、映匣同源正常）：先 certifi 证书包验证重试（治
        # 本机 CA 缺失/链不全，带凭据也安全），仍 SSL 败且无凭据才降级
        # 未验证重试一次。握手期 SSLError 被 urllib 包成
        # URLError(reason=SSLError)，必须解包判，裸判永远命中不了。
        import ssl as _ssl
        def _is_ssl(e, depth=0):
            if isinstance(e, _ssl.SSLError):
                return True
            reason = getattr(e, "reason", None)
            return depth < 3 and reason is not None and _is_ssl(reason, depth + 1)
        def _has_cred():
            # 凭据口径（任一命中就不许未验证降级）：自定义头/userinfo/
            # query+fragment token/路径内嵌 token/POST body 凭据字段。
            # 判定本身出错一律 fail-closed 当有凭据。
            marks = ("cookie", "authorization", "auth", "token", "api-key",
                     "apikey", "api_key", "secret", "session", "password",
                     "passwd", "pwd", "credential", "captcha", "otp",
                     "verifycode", "verify_code", "verification",
                     "smscode", "sms_code", "accesskey", "access_key",
                     "privatekey", "private_key", "signature")
            def _parts(name):
                # 键名拆段：_-. 与 camelCase 切分，整段匹配防子串误伤
                # author!=auth、barcode/encode!=code、monkey!=key、design!=sign
                name = re.sub(r"([a-z])([A-Z])", r"\1_\2", str(name))
                return [p for p in re.split(r"[^a-z0-9]+", name.lower()) if p]
            def _key_hit(name, extra=()):
                # 整段匹配但复合 mark 不拆段污染：api-key 只认 apikey/
                # api+key 组合，裸 api（/api/list）不判凭据；code/key/
                # sign/pass/verify 等泛词只认独立键或已知复合
                # （captcha_code/access_token），country_code 不拦。
                ps = _parts(name)
                if not ps:
                    return False
                strong = {"cookie", "authorization", "auth", "token",
                          "apikey", "secret", "session", "password",
                          "passwd", "pwd", "credential", "credentials",
                          "captcha", "otp", "verification", "signature",
                          "authentication", "oauth", "jwt", "passphrase"}
                joined = "".join(ps)
                compounds = {"apikey", "verifycode", "smscode",
                             "accesskey", "privatekey", "accesstoken",
                             "refreshtoken", "authtoken", "authkey",
                             "captchacode", "otpcode", "authcode",
                             "smsotp", "userpassword", "loginpassword",
                             "sessionid", "sessionkey", "signkey",
                             "secretkey", "accesssecret", "signvalue",
                             "usercode", "xapikey", "xauth", "myauth", "appsign",
                             "appkey", "encryptionkey", "activationcode",
                             "userpass", "jwttoken"}
                # 元数据键不误杀：token_type/password_hint 等只是说明
                # name 不豁免：token_name=<实际令牌> 是凭据面
                if ps[-1] in ("type", "hint", "policy", "timeout",
                              "count", "length", "format"):
                    return False
                # 数字后缀归一：token2/oauth2/apiKey2
                ps = [re.sub(r"\d+$", "", x) or x for x in ps]
                joined = "".join(ps)
                if joined in compounds or joined in strong:
                    return True
                # 复数形 tokens/secrets/passwords 归一单数再查
                if joined.endswith("s") and (joined[:-1] in strong
                                             or joined[:-1] in compounds):
                    return True
                ps = ["key" if x == "keys" else x for x in ps]
                if any(p in strong or (p.endswith("s")
                                       and p[:-1] in strong) for p in ps):
                    return True
                # 复合变体：x-api-key、sign_value、user_code 等相邻段组合
                pairs = {("api", "key"), ("access", "key"),
                         ("private", "key"), ("sign", "value"),
                         ("user", "code"), ("verify", "code"),
                         ("captcha", "code"), ("otp", "code"),
                         ("auth", "code"), ("sms", "code"),
                         ("session", "id"), ("session", "key"), ("app", "sign"),
                         ("app", "key"), ("encryption", "key"),
                         ("activation", "code")}
                if any((ps[i], ps[i + 1]) in pairs
                       for i in range(len(ps) - 1)):
                    return True
                # 泛词独立成键才算（key=/sign=/code=），extra 限定语境
                if len(ps) == 1 and ps[0] in extra:
                    return True
                return False
            safe_headers = {
                "user-agent", "accept", "accept-language", "accept-encoding",
                "content-type", "content-length", "host", "connection",
                "cache-control", "pragma", "range", "origin", "dnt",
                "upgrade-insecure-requests", "te", "trailer",
                "referer", "referrer", "accept-charset", "x-requested-with",
            }
            try:
                for k, v in hd.items():
                    lk = str(k).lower()
                    # 自定义头（白名单外）一律当凭据面：X-Auth/X-Sign/
                    # X-Api-Key 等命名无穷，逐名枚举必漏
                    if lk not in safe_headers and not lk.startswith(
                            ("sec-", "if-")):
                        return True
                    lv = str(v).lower()
                    if any(m in lv for m in ("bearer ", "token", "cookie",
                                             "password", "secret")):
                        return True
                    if lk in ("referer", "referrer"):
                        # Referer 带 query/userinfo/路径 token 可能夹凭据
                        rp = urllib.parse.urlsplit(str(v))
                        if rp.username or rp.password or rp.query \
                                or rp.fragment:
                            return True
                        rsegs = [x for x in urllib.parse.unquote(
                            rp.path or "").split("/") if x]
                        if any(_key_hit(x.split("=")[0],
                                        ("jwt", "sid", "sig", "csrf",
                                         "xsrf", "ak", "sk"))
                               or (len(x) >= 32
                                   and any(c.isdigit() for c in x)
                                   and any(c.isalpha() for c in x))
                               for x in rsegs):
                            return True
                parts = urllib.parse.urlsplit(url)
                if parts.username or parts.password:
                    return True
                for raw_q in (parts.query, parts.fragment):
                    q = urllib.parse.parse_qsl(raw_q, keep_blank_values=True)
                    if any(_key_hit(k, ("key", "sign", "code", "pass"))
                           or str(k).lower() in ("sid", "jwt", "skey",
                                                 "authkey", "sig",
                                                 "csrf", "xsrf", "ak", "sk",
                                                 "phpsessid", "jsessionid")
                           or (str(k).lower() in ("t", "st")
                               and len(str(_v)) >= 16
                               and str(_v).isalnum()
                               and any(c.isalpha() for c in str(_v))
                               and any(c.isdigit() for c in str(_v)))
                           for k, _v in q):
                        return True
                # 路径内嵌 token：/token/<值>、/auth=值、JWT 形态段、
                # 长 token 形段（hex/base64url ≥40 且含字母数字混合）
                path = urllib.parse.unquote(parts.path or "")
                segments = [s for s in path.split("/") if s]
                for idx, seg in enumerate(segments):
                    key = seg.split("=", 1)[0].split(":", 1)[0]
                    if _key_hit(key, ("key", "sign", "code", "pass",
                                      "jwt", "sid", "sig", "csrf", "xsrf",
                                      "ak", "sk", "phpsessid",
                                      "jsessionid")):
                        return True
                    if seg.count(".") == 2 and seg.lower().startswith("eyj"):
                        return True  # JWT
                    # 扩展名段剥扩展名再判：<token>.m3u8/.html 不漏
                    base = (seg.rsplit(".", 1)[0] if "." in seg
                            and len(seg.rsplit(".", 1)[1]) <= 5
                            else seg).lower()
                    if len(base) >= 32 and re.fullmatch(
                            r"[a-z0-9_+\-/=]+", base) and any(
                            c.isdigit() for c in base) and any(
                            c.isalpha() for c in base):
                        return True
                    if idx > 0 and _key_hit(segments[idx - 1],
                                            ("key", "sign", "code", "pass")):
                        return True
            except Exception:
                return True
            if body:
                # unquote 后再查：表单里验证码等中文键是百分号编码，
                # 原文子串查永远漏；auth/pwd/验证码类字段名同查
                raw_text = urllib.parse.unquote(
                    body.decode("utf-8", "ignore"))
                text = raw_text.lower()
                body_marks = marks + ("验证码", "校验码", "动态码",
                                      "verify", "code", "pass", "key",
                                      "sign")
                # 只认键位（mark 后跟 =/:），值里出现 token/code 等词
                # 不误判；author=/tokenize= 词边界挡住
                if any(re.search(r"(?<![a-z0-9_])" + re.escape(m) +
                                 r"(?![a-z0-9_])[\"']?\s*[=:]", text)
                       if m.isascii() else m in text
                       for m in body_marks):
                    return True
                # JSON/form 键名形态 "auth": / auth=（词边界正则已覆盖
                # 大多，此处兜带连字符/点号的键）
                if re.search(r"(?<![a-z0-9_])(auth|pwd|captcha|token|secret|"
                             r"password|passwd|otp|credential)"
                             r"(?:entication|s)?[\w.\-]*\s*[=:]", text):
                    return True
                # 复合键：access_token/user_password/captchaCode/otp_code
                # 词边界被 _ 挡、camelCase 无边界，逐键抽名归一后查包含
                for k in re.findall(
                        r'["\']?([A-Za-z][A-Za-z0-9_.\-]*)["\']?\s*[:=]',
                        raw_text):
                    if _key_hit(k, ("code", "pass", "key", "sign", "verify")):
                        return True
            return False
        if verify and url.lower().startswith("https:") and _is_ssl(first):
            contexts = []
            try:
                import certifi
                contexts.append(_ssl.create_default_context(
                    cafile=certifi.where()))
            except Exception:
                pass
            if not _has_cred():
                contexts.append(_ssl._create_unverified_context())
            for ctx2 in contexts:
                try:
                    req2 = urllib.request.Request(
                        url, data=body, headers=hd, method=method)
                    with urllib.request.urlopen(
                            req2, timeout=timeout, context=ctx2) as resp:
                        raw = resp.read()
                        charset = resp.headers.get_content_charset() or "utf-8"
                        return _Response(raw.decode(charset, "ignore"),
                                         resp.status, dict(resp.headers),
                                         resp.geturl(), raw)
                except urllib.error.HTTPError as e:
                    # certifi 重试已到达服务端并拿到 HTTP 响应：直接回
                    # 该响应，不许再走未验证重试——POST 会重复提交
                    # （下单/发帖/验证码消费类不可重放）
                    raw = e.read()
                    return _Response(raw.decode("utf-8", "ignore"), e.code,
                                     dict(e.headers or {}), url, raw)
                except Exception:
                    continue
        reason = getattr(first, "reason", None)
        _LAST_FETCH_ERROR = "%s %s%s" % (
            type(first).__name__, first,
            (" reason=%s %s" % (type(reason).__name__, reason)) if reason else "")
        raise


class _BaseSpider:
    """base.spider.Spider 宿主实现：缓存/取页/文本助手/proxyUrl。"""
    _feng_cache = None
    _feng_module_id = ""

    def getCache(self, key):
        if self._feng_cache is None:
            return None
        return self._feng_cache.get(str(key))

    def setCache(self, key, value):
        if self._feng_cache is not None:
            self._feng_cache[str(key)] = value
        return "success"

    def delCache(self, key):
        if self._feng_cache is not None:
            self._feng_cache.pop(str(key), None)
        return "success"

    def fetch(self, url, headers=None, timeout=20, verify=True, **kw):
        return _http("GET", url, headers=headers, timeout=timeout, verify=verify, **kw)

    def get(self, url, headers=None, timeout=20, verify=True, **kw):
        return _http("GET", url, headers=headers, timeout=timeout, verify=verify, **kw)

    def post(self, url, data=None, headers=None, timeout=20, verify=True, **kw):
        return _http("POST", url, headers=headers, data=data,
                     timeout=timeout, verify=verify, **kw)

    def log(self, *args):
        print("[py-spider]", *args)

    def regStr(self, reg, src, group=1):
        m = re.search(reg, src or "", re.S)
        return m.group(group) if m else ""

    def removeHtmlTags(self, src):
        return re.sub(r"<[^>]+>", "", src or "")

    def cleanText(self, src):
        return _html.unescape(self.removeHtmlTags(src or "")).strip()

    def str2json(self, src):
        return json.loads(src) if isinstance(src, str) else src

    def json2str(self, obj):
        return json.dumps(obj, ensure_ascii=False)

    def page(self, items, page=1, pagecount=1, total=None):
        return {"page": page, "pagecount": pagecount,
                "total": total if total is not None else len(items), "list": items}

    def proxyUrl(self, params):
        if isinstance(params, dict):
            q = urllib.parse.urlencode(params, doseq=True)
        else:
            q = str(params)
        return "proxy://do=py&" + q

    getProxyUrl = proxyUrl

    @property
    def html(self):
        raise RuntimeError("本机 Python 宿主未带 lxml，self.html/XPath 暂不支持")


def _install_base_module():
    if "base.spider" in sys.modules:
        return
    base = types.ModuleType("base")
    base.__path__ = []
    spider_mod = types.ModuleType("base.spider")
    spider_mod.Spider = _BaseSpider
    base.spider = spider_mod
    sys.modules["base"] = base
    sys.modules["base.spider"] = spider_mod


# ---------- Crypto 纯 Python 垫片（AES/ARC4/Padding/Counter，常用面） ----------
def _gf_mul(a, b):
    p = 0
    for _ in range(8):
        if b & 1:
            p ^= a
        hi = a & 0x80
        a = (a << 1) & 0xFF
        if hi:
            a ^= 0x1B
        b >>= 1
    return p


def _gf_pow(a, e):
    r = 1
    while e:
        if e & 1:
            r = _gf_mul(r, a)
        a = _gf_mul(a, a)
        e >>= 1
    return r


_SBOX = []
for _i in range(256):
    _inv = 0 if _i == 0 else _gf_pow(_i, 254)
    _s = _inv
    for _r in (1, 2, 3, 4):
        _s ^= ((_inv << _r) | (_inv >> (8 - _r))) & 0xFF
    _SBOX.append((_s ^ 0x63) & 0xFF)
_INV_SBOX = [0] * 256
for _i, _v in enumerate(_SBOX):
    _INV_SBOX[_v] = _i
_RCON = [1, 2, 4, 8, 16, 32, 64, 128, 27, 54, 108, 216, 171, 77]


class _AES:
    MODE_ECB, MODE_CBC, MODE_CFB, MODE_OFB, MODE_CTR = 1, 2, 3, 5, 6
    block_size = 16

    def __init__(self, key, mode, iv=None, nonce=None, counter=None, segment_size=8, initial_value=0, **kw):
        if len(key) not in (16, 24, 32):
            raise ValueError("AES key 须 16/24/32 字节")
        self.mode = mode
        self.iv = iv or ((nonce or b"") + initial_value.to_bytes(max(0, 16 - len(nonce or b"")), "big") if nonce is not None else b"\x00" * 16)
        self.nonce = nonce
        self._counter = counter
        self._segment = segment_size
        nk = len(key) // 4
        self._nr = nk + 6
        w = [list(key[i:i + 4]) for i in range(0, len(key), 4)]
        for i in range(nk, 4 * (self._nr + 1)):
            t = list(w[i - 1])
            if i % nk == 0:
                t = [_SBOX[t[1]] ^ _RCON[i // nk - 1], _SBOX[t[2]],
                     _SBOX[t[3]], _SBOX[t[0]]]
            elif nk > 6 and i % nk == 4:
                t = [_SBOX[x] for x in t]
            w.append([w[i - nk][j] ^ t[j] for j in range(4)])
        self._rk = w

    def _add_rk(self, s, rnd):
        for c in range(4):
            for r in range(4):
                s[c * 4 + r] ^= self._rk[rnd * 4 + c][r]

    def _encrypt_block(self, block):
        s = list(block)
        self._add_rk(s, 0)
        for rnd in range(1, self._nr + 1):
            s = [_SBOX[x] for x in s]
            s = [s[(c * 4 + ((r + c) % 4))] if False else s[((c + r) % 4) * 4 + r]
                 for c in range(4) for r in range(4)]
            # 上式按列主序重排：新列 c 行 r 取旧列 (c+r)%4 行 r（ShiftRows）
            if rnd < self._nr:
                out = [0] * 16
                for c in range(4):
                    a = s[c * 4:c * 4 + 4]
                    out[c * 4 + 0] = _gf_mul(a[0], 2) ^ _gf_mul(a[1], 3) ^ a[2] ^ a[3]
                    out[c * 4 + 1] = a[0] ^ _gf_mul(a[1], 2) ^ _gf_mul(a[2], 3) ^ a[3]
                    out[c * 4 + 2] = a[0] ^ a[1] ^ _gf_mul(a[2], 2) ^ _gf_mul(a[3], 3)
                    out[c * 4 + 3] = _gf_mul(a[0], 3) ^ a[1] ^ a[2] ^ _gf_mul(a[3], 2)
                s = out
            self._add_rk(s, rnd)
        return bytes(s)

    def _decrypt_block(self, block):
        s = list(block)
        self._add_rk(s, self._nr)
        for rnd in range(self._nr - 1, -1, -1):
            s = [s[((c - r) % 4) * 4 + r] for c in range(4) for r in range(4)]
            s = [_INV_SBOX[x] for x in s]
            self._add_rk(s, rnd)
            if rnd > 0:
                out = [0] * 16
                for c in range(4):
                    a = s[c * 4:c * 4 + 4]
                    out[c * 4 + 0] = (_gf_mul(a[0], 14) ^ _gf_mul(a[1], 11)
                                      ^ _gf_mul(a[2], 13) ^ _gf_mul(a[3], 9))
                    out[c * 4 + 1] = (_gf_mul(a[0], 9) ^ _gf_mul(a[1], 14)
                                      ^ _gf_mul(a[2], 11) ^ _gf_mul(a[3], 13))
                    out[c * 4 + 2] = (_gf_mul(a[0], 13) ^ _gf_mul(a[1], 9)
                                      ^ _gf_mul(a[2], 14) ^ _gf_mul(a[3], 11))
                    out[c * 4 + 3] = (_gf_mul(a[0], 11) ^ _gf_mul(a[1], 13)
                                      ^ _gf_mul(a[2], 9) ^ _gf_mul(a[3], 14))
                s = out
        return bytes(s)

    def _ctr_block(self, i):
        if self._counter is not None:
            return self._counter()
        base = self.iv
        n = int.from_bytes(base, "big") + i
        return n.to_bytes(16, "big")

    def encrypt(self, data):
        return self._crypt(bytes(data), True)

    def decrypt(self, data):
        return self._crypt(bytes(data), False)

    def _crypt(self, data, encrypting):
        out = bytearray()
        if self.mode == self.MODE_ECB:
            for i in range(0, len(data), 16):
                blk = data[i:i + 16]
                out += self._encrypt_block(blk) if encrypting else self._decrypt_block(blk)
        elif self.mode == self.MODE_CBC:
            prev = self.iv
            for i in range(0, len(data), 16):
                blk = data[i:i + 16]
                if encrypting:
                    x = bytes(a ^ b for a, b in zip(blk, prev))
                    prev = self._encrypt_block(x)
                    out += prev
                else:
                    dec = self._decrypt_block(blk)
                    out += bytes(a ^ b for a, b in zip(dec, prev))
                    prev = blk
        elif self.mode in (self.MODE_CTR, self.MODE_OFB):
            state = self.iv
            for i in range(0, len(data), 16):
                if self.mode == self.MODE_CTR:
                    ks = self._encrypt_block(self._ctr_block(i // 16))
                else:
                    state = self._encrypt_block(state)
                    ks = state
                blk = data[i:i + 16]
                out += bytes(a ^ b for a, b in zip(blk, ks))
        elif self.mode == self.MODE_CFB:
            seg = max(1, self._segment // 8)
            state = self.iv
            for i in range(0, len(data), seg):
                ks = self._encrypt_block(state)
                blk = data[i:i + seg]
                res = bytes(a ^ b for a, b in zip(blk, ks))
                out += res
                state = state[seg:] + (res if encrypting else blk)
        else:
            raise ValueError("AES mode %s 暂不支持" % self.mode)
        return bytes(out)


class _ARC4:
    def __init__(self, key, drop=0):
        s = list(range(256))
        j = 0
        for i in range(256):
            j = (j + s[i] + key[i % len(key)]) % 256
            s[i], s[j] = s[j], s[i]
        self._s, self._i, self._j = s, 0, 0
        if drop:
            self.encrypt(b"\x00" * drop)

    def encrypt(self, data):
        s, i, j = self._s, self._i, self._j
        out = bytearray()
        for b in bytes(data):
            i = (i + 1) % 256
            j = (j + s[i]) % 256
            s[i], s[j] = s[j], s[i]
            out.append(b ^ s[(s[i] + s[j]) % 256])
        self._i, self._j = i, j
        return bytes(out)

    decrypt = encrypt


def _install_crypto():
    if "Crypto.Cipher" in sys.modules:
        return
    def mod(name):
        m = types.ModuleType(name)
        sys.modules[name] = m
        return m
    for root_name in ("Crypto", "Cryptodome"):
        root = mod(root_name)
        root.__path__ = []
        cipher = mod(root_name + ".Cipher")
        cipher.__path__ = []
        aes_mod = mod(root_name + ".Cipher.AES")
        aes_mod.new = lambda key, mode, **kw: _AES(key, mode, **kw)
        for k, v in (("MODE_ECB", 1), ("MODE_CBC", 2), ("MODE_CFB", 3),
                     ("MODE_OFB", 5), ("MODE_CTR", 6), ("block_size", 16)):
            setattr(aes_mod, k, v)
        arc4_mod = mod(root_name + ".Cipher.ARC4")
        arc4_mod.new = lambda key, **kw: _ARC4(key, **kw)
        cipher.AES, cipher.ARC4 = aes_mod, arc4_mod
        util = mod(root_name + ".Util")
        util.__path__ = []
        padding = mod(root_name + ".Util.Padding")
        padding.pad = lambda data, bs, style="pkcs7": (
            bytes(data) + bytes([bs - len(data) % bs]) * (bs - len(data) % bs))
        def _unpad(data, bs, style="pkcs7"):
            if not data or data[-1] > bs or data[-1] == 0:
                raise ValueError("Padding is incorrect.")
            return bytes(data[:-data[-1]])
        padding.unpad = _unpad
        counter = mod(root_name + ".Util.Counter")
        def _counter_new(nbits, prefix=b"", suffix=b"", initial_value=0, **kw):
            state = {"v": initial_value}
            total = (nbits + 7) // 8
            def nxt():
                val = prefix + state["v"].to_bytes(total, "big") + suffix
                state["v"] += 1
                return val.rjust(16, b"\x00")[-16:]
            return nxt
        counter.new = _counter_new
        util.Padding, util.Counter = padding, counter
        root.Cipher, root.Util = cipher, util



# ---------- pyquery 垫片（bs4 选择器面，常用 API） ----------
def _translate_jquery_pseudo(selector):
    """剥 jQuery 位置伪类，返回 (css选择器, 后处理函数或None)。"""
    import re as _re
    post = None
    sel = selector.strip()
    m = _re.search(r":contains\(\s*['\"]([^'\"]*)['\"]\s*\)", sel)
    if m:
        needle = m.group(1)
        sel = (sel[:m.start()] + sel[m.end():]).strip() or "*"
        prev = post
        post = lambda els, n=needle, p=prev: [e for e in (p(els) if p else els)
                                              if n in e.get_text()]
    for name, fn in (
        (":visible", lambda els: [e for e in els
                                  if "display:none" not in (e.get("style") or "").replace(" ", "")
                                  and e.get("type") != "hidden"]),
        (":hidden", lambda els: [e for e in els
                                 if "display:none" in (e.get("style") or "").replace(" ", "")
                                 or e.get("type") == "hidden"]),
        (":first", lambda els: els[:1]),
        (":last", lambda els: els[-1:]),
        (":even", lambda els: els[::2]),
        (":odd", lambda els: els[1::2]),
    ):
        if sel.endswith(name):
            sel = sel[:-len(name)].strip() or "*"
            prev = post
            post = lambda els, f=fn, p=prev: f(p(els) if p else els)
            break
    m = _re.search(r":(eq|gt|lt)\((-?\d+)\)$", sel)
    if m:
        kind, idx = m.group(1), int(m.group(2))
        sel = sel[:m.start()].strip() or "*"
        def _pick(els, kind=kind, idx=idx):
            if kind == "eq":
                i = idx if idx >= 0 else len(els) + idx
                return els[i:i + 1] if 0 <= i < len(els) else []
            if kind == "gt":
                i = idx if idx >= 0 else len(els) + idx
                return els[i + 1:]
            return els[:idx] if idx >= 0 else els[:len(els) + idx]
        prev = post
        post = lambda els, f=_pick, p=prev: f(p(els) if p else els)
    return sel, post


class _PyQuery:
    def __init__(self, arg=None, _els=None):
        if _els is not None:
            self._els = list(_els)
        elif arg is None:
            self._els = []
        elif isinstance(arg, _PyQuery):
            self._els = list(arg._els)
        elif isinstance(arg, (list, tuple)):
            self._els = list(arg)
        elif hasattr(arg, "select"):
            self._els = [arg]
        else:
            from bs4 import BeautifulSoup
            self._els = [BeautifulSoup(str(arg), "html.parser")]
    def __call__(self, selector=None):
        if not selector:
            return _PyQuery(_els=self._els)
        # jQuery 伪类翻译：soupsieve 不认 :first/:last/:eq/:gt/:lt/:even/:odd/:contains，
        # 旧版选择器报错被吞成空集（吞错伪装空）。现在翻译后查，
        # 真不支持的选择器显形抛错，不回空冒充无结果。
        sel, post = _translate_jquery_pseudo(str(selector))
        # 非末尾位置伪类（如 div:first span）：左段选+后处理，再在结果内查右段
        import re as _re2
        m = _re2.search(r":(first|last|even|odd|eq\(-?\d+\)|gt\(-?\d+\)|lt\(-?\d+\))(?=\s*[ >+~])", sel)
        if m and post is None:
            left = sel[:m.start()].strip() or "*"
            pseudo = sel[m.start():m.end()]
            rest = sel[m.end():].strip()
            base = self(left + pseudo)
            if rest.startswith(">"):
                return base.children(rest[1:].strip() or None)
            return base(rest)
        out = []
        if not self._els:
            # 空集也要验选择器合法性，坏选择器不许静默空
            try:
                import soupsieve as _sv
                _sv.compile(sel)
            except Exception as exc:
                raise ValueError("pyquery 不支持的选择器 %r：%s" % (selector, exc))
            return _PyQuery(_els=[])
        for el in self._els:
            if not hasattr(el, "select"):
                continue
            try:
                out.extend(el.select(sel) if sel else [el])
            except Exception as exc:
                raise ValueError("pyquery 不支持的选择器 %r：%s" % (selector, exc))
        if post is not None:
            out = post(out)
        return _PyQuery(_els=out)
    def __len__(self):
        return len(self._els)
    def __iter__(self):
        return iter([_PyQuery(_els=[e]) for e in self._els])
    def __bool__(self):
        return bool(self._els)
    @property
    def length(self):
        return len(self._els)
    def items(self, selector=None):
        q = self(selector) if selector else self
        return iter([_PyQuery(_els=[e]) for e in q._els])
    def text(self):
        return " ".join(e.get_text(" ", strip=True) for e in self._els
                        if hasattr(e, "get_text")).strip()
    def html(self):
        if not self._els:
            return None
        e = self._els[0]
        return "".join(str(c) for c in e.contents) if hasattr(e, "contents") else str(e)
    def attr(self, name, value=None):
        if value is not None:
            for e in self._els:
                if hasattr(e, "__setitem__"):
                    e[name] = value
            return self
        if not self._els:
            return None
        v = self._els[0].get(name) if hasattr(self._els[0], "get") else None
        return " ".join(v) if isinstance(v, list) else v
    def find(self, selector):
        return self(selector)
    def children(self, selector=None):
        # children(sel) 是过滤直接子元素本身，不是查子元素的后代
        # （旧版 q(selector) 语义反了：.children("a") 查到孙辈 a）
        out = []
        for e in self._els:
            kids = [c for c in getattr(e, "children", []) if getattr(c, "name", None)]
            if selector:
                sel, post = _translate_jquery_pseudo(str(selector))
                try:
                    matched = set(map(id, e.select(sel))) if sel else set(map(id, kids))
                except Exception as exc:
                    raise ValueError("pyquery 不支持的选择器 %r：%s" % (selector, exc))
                kids = [c for c in kids if id(c) in matched]
                if post is not None:
                    kids = post(kids)
            out.extend(kids)
        return _PyQuery(_els=out)
    def parent(self):
        return _PyQuery(_els=[e.parent for e in self._els if getattr(e, "parent", None)])
    def eq(self, i):
        return _PyQuery(_els=self._els[i:i + 1] if i >= 0 else self._els[i:i + 1 or None])
    def first(self):
        return self.eq(0)
    def last(self):
        return _PyQuery(_els=self._els[-1:])
    def remove(self):
        for e in self._els:
            if hasattr(e, "decompose"):
                e.decompose()
        return self
    def each(self, fn):
        for i, q in enumerate(self.items()):
            fn(i, q)
        return self
    def __str__(self):
        return "".join(str(e) for e in self._els)


def _install_pyquery():
    try:
        import pyquery  # noqa
        return
    except Exception:
        pass
    m = types.ModuleType("pyquery")
    m.PyQuery = _PyQuery
    m.__all__ = ["PyQuery"]
    sys.modules["pyquery"] = m


_install_base_module()
_install_crypto()
_install_pyquery()


def _env_fingerprint(payload):
    env = payload.get("env") or {}
    if payload.get("entry") == "__meta" or not env:
        return "noenv"
    raw = "\n".join("%s=%s" % (k, env[k]) for k in sorted(env))
    return hashlib.sha256(raw.encode()).hexdigest()


def _load_spider(payload):
    module_id = payload["moduleId"]
    code = payload["code"]
    digest = hashlib.sha256(code.encode()).hexdigest()
    cached = _MODULES.get(module_id)
    # 顶层捕获 env 的源：meta probe 无 env 先缓存了顶层，常量已定格为空，
    # 后续真调用必须带 env 重载才活（env 变更/重登录同理）。
    # meta 本身不触发重载，避免探活把已带 env 的缓存冲掉。
    if cached and cached["hash"] == digest:
        if payload.get("entry") == "__meta":
            return cached
        if cached.get("env_fp") == _env_fingerprint(payload):
            return cached
    namespace = {"__name__": "feng_py_" + re.sub(r"\W", "_", module_id),
                 "__file__": module_id + ".py"}
    exec(compile(code, module_id + ".py", "exec"), namespace)
    spider_cls = namespace.get("Spider")
    if spider_cls is None:
        raise RuntimeError("py 源里没有 class Spider")
    spider = spider_cls()
    cache = {}
    try:
        spider._feng_cache = cache
        spider._feng_module_id = module_id
    except Exception:
        pass
    entry = {"hash": digest, "env_fp": _env_fingerprint(payload),
             "spider": spider, "cache": cache,
             "ext": payload.get("ext") or "", "inited": False,
             "namespace": namespace}
    _MODULES[module_id] = entry
    return entry


def _ensure_init(entry, payload):
    if entry["inited"]:
        return
    spider = entry["spider"]
    ext = payload.get("ext")
    if ext is None:
        ext = entry["ext"]
    # ext 可能是 JSON 串/对象：原样传字符串，对象序列化（Hawk 口径）
    if isinstance(ext, (dict, list)):
        ext = json.dumps(ext, ensure_ascii=False)
    if hasattr(spider, "init"):
        try:
            spider.init(ext or "")
        except TypeError:
            spider.init()
    entry["inited"] = True


def _call_adaptive(fn, *candidates):
    """按签名选参数个数，避免 TypeError 二次执行。candidates 为参数元组列表。"""
    try:
        sig = inspect.signature(fn)
        params = [p for p in sig.parameters.values()
                  if p.kind in (p.POSITIONAL_ONLY, p.POSITIONAL_OR_KEYWORD)]
        has_var = any(p.kind == p.VAR_POSITIONAL for p in sig.parameters.values())
        if not has_var:
            for cand in candidates:
                if len(cand) <= len(params):
                    return fn(*cand)
            return fn(*candidates[-1][:len(params)])
    except (ValueError, TypeError):
        pass
    return fn(*candidates[0])


def _s(v):
    return "" if v is None else str(v)


def _poster(v):
    p = _s(v).strip()
    if p.startswith("proxy://"):
        q = p.split("?", 1)[1] if "?" in p else p[len("proxy://"):]
        q = q.replace("do=py&", "").replace("do=py", "").strip("&")
        return "fengproxy://proxy?" + q
    return p or None


def _item(v):
    if not isinstance(v, dict):
        return None
    title = _s(v.get("vod_name") or v.get("name") or v.get("title"))
    vid = _s(v.get("vod_id") or v.get("id"))
    if not title and not vid:
        return None
    return {"id": vid or title, "title": title,
            "poster": _poster(v.get("vod_pic") or v.get("pic") or v.get("poster")),
            "summary": _s(v.get("vod_remarks") or v.get("remarks") or v.get("summary")) or None,
            "status": _s(v.get("vod_remarks")) or None,
            "ref": {"vodId": vid}}


def _items(result):
    if isinstance(result, str):
        try:
            result = json.loads(result)
        except Exception:
            return [], {}
    if isinstance(result, list):
        return [i for i in (_item(x) for x in result) if i], {}
    if isinstance(result, dict):
        lst = result.get("list") or result.get("items") or []
        return [i for i in (_item(x) for x in lst) if i], result
    return [], {}


def _filters(raw):
    out = []
    if isinstance(raw, list):
        for g in raw:
            if not isinstance(g, dict):
                continue
            opts = []
            for o in g.get("value") or g.get("options") or []:
                if isinstance(o, dict):
                    opts.append({"value": _s(o.get("v", o.get("value", ""))),
                                 "name": _s(o.get("n", o.get("name", "")))})
            out.append({"key": _s(g.get("key")), "name": _s(g.get("name")),
                        "options": opts})
    return out


def _home(spider, payload):
    result = {}
    if hasattr(spider, "homeContent"):
        result = _call_adaptive(spider.homeContent, (True,), (False,), ()) or {}
    if isinstance(result, str):
        result = json.loads(result) if result.strip() else {}
    filters_map = result.get("filters") or {}
    categories = []
    for c in result.get("class") or result.get("categories") or []:
        if not isinstance(c, dict):
            continue
        cid = _s(c.get("type_id", c.get("id", "")))
        categories.append({"id": cid,
                           "name": _s(c.get("type_name", c.get("name", cid))),
                           "filters": _filters(filters_map.get(cid)) or None})
    items, _ = _items(result)
    if not items and hasattr(spider, "homeVideoContent"):
        try:
            items, _ = _items(spider.homeVideoContent() or {})
        except Exception:
            items = []
    return {"categories": categories, "items": items}


def _list_result(result, page):
    items, raw = _items(result)
    if not items and _LAST_FETCH_ERROR:
        # 源把 fetch 异常吞成空列表时，宿主显形真因，不报「没有内容」
        raise RuntimeError("取页失败（源返回空列表）：%s" % _LAST_FETCH_ERROR)
    return {"items": items, "page": int(raw.get("page") or page),
            "pageCount": int(raw["pagecount"]) if raw.get("pagecount") else None,
            "total": int(raw["total"]) if raw.get("total") else None}


def _detail(spider, params):
    vid = _s(params.get("itemId"))
    result = spider.detailContent([vid])
    if isinstance(result, str):
        result = json.loads(result)
    lst = result.get("list") if isinstance(result, dict) else result
    if not lst:
        raise RuntimeError("详情无数据")
    v = lst[0]
    flags = _s(v.get("vod_play_from")).split("$$$")
    urls = _s(v.get("vod_play_url")).split("$$$")
    sources = []
    for idx, flag in enumerate(flags):
        flag = flag.strip() or ("线路%d" % (idx + 1))
        eps = []
        raw_eps = urls[idx] if idx < len(urls) else ""
        for part in raw_eps.split("#"):
            part = part.strip()
            if not part:
                continue
            if "$" in part:
                name, play_id = part.split("$", 1)
            else:
                name, play_id = part, part
            eps.append({"id": play_id, "name": name or play_id,
                        "ref": {"flag": flag, "playId": play_id}})
        if eps:
            sources.append({"id": flag, "name": flag, "episodes": eps})
    actors = [a for a in re.split(r"[,，/、]", _s(v.get("vod_actor"))) if a.strip()]
    return {"id": _s(v.get("vod_id") or vid), "title": _s(v.get("vod_name")),
            "poster": _poster(v.get("vod_pic")),
            "summary": re.sub(r"<[^>]+>", "", _s(v.get("vod_content"))) or None,
            "year": _s(v.get("vod_year")) or None,
            "status": _s(v.get("vod_remarks")) or None,
            "genres": [g for g in re.split(r"[,，/、]", _s(v.get("vod_class") or v.get("type_name"))) if g.strip()] or None,
            "actors": actors or None, "sources": sources}


def _resolve(spider, params):
    ref = params.get("ref") or {}
    flag = _s(ref.get("flag") or params.get("sourceId"))
    play_id = _s(ref.get("playId") or params.get("episodeId"))
    result = _call_adaptive(spider.playerContent,
                             (flag, play_id, []), (flag, play_id))
    if isinstance(result, str):
        try:
            result = json.loads(result)
        except Exception:
            result = {"url": result}
    if not isinstance(result, dict) or not result.get("url"):
        raise RuntimeError("playerContent 没给播放地址")
    url = result["url"]
    variants = None
    if isinstance(url, list):
        # TVBox 数组形态 [清晰度, 地址, 清晰度, 地址...] 或纯地址数组
        pairs = []
        if len(url) >= 2 and all(isinstance(x, str) and not x.startswith("http")
                                 for x in url[::2]):
            pairs = [(url[i], url[i + 1]) for i in range(0, len(url) - 1, 2)]
        else:
            pairs = [("线路%d" % (i + 1), u) for i, u in enumerate(url)]
        variants = [{"id": str(i), "label": _s(a), "url": _s(b)}
                    for i, (a, b) in enumerate(pairs)]
        url = pairs[0][1] if pairs else ""
    headers = result.get("header") or result.get("headers") or {}
    if isinstance(headers, str):
        try:
            headers = json.loads(headers)
        except Exception:
            headers = {}
    out = {"url": _s(url), "headers": {str(k): str(v) for k, v in headers.items()},
           "parse": _s(result.get("parse") or 0),
           "format": _s(result.get("format")) or None,
           "variants": variants}
    return out


def _proxy(spider, params):
    if not hasattr(spider, "localProxy"):
        raise RuntimeError("py 源没有 localProxy")
    result = spider.localProxy(params)
    if isinstance(result, (list, tuple)):
        status = int(result[0]) if result else 200
        mime = _s(result[1]) if len(result) > 1 else "application/octet-stream"
        body = result[2] if len(result) > 2 else b""
        headers = result[3] if len(result) > 3 and isinstance(result[3], dict) else {}
    elif isinstance(result, dict):
        status = int(result.get("status") or 200)
        mime = _s(result.get("mimeType") or result.get("mime") or "application/octet-stream")
        body = result.get("body") or result.get("data") or b""
        headers = result.get("headers") or {}
    else:
        raise RuntimeError("localProxy 返回形态不对")
    if isinstance(body, str):
        raw = body.encode()
    else:
        raw = bytes(body)
    return {"status": status, "mimeType": mime,
            "base64": base64.b64encode(raw).decode(),
            "headers": {str(k): str(v) for k, v in headers.items()}}


_injected_env_keys = []


def __feng_call(payload_json):
    try:
        payload = json.loads(payload_json)
        # env 先清后注、再 load：上一源 Cookie 不许被新源顶层代码读走；
        # __meta 不注入（只清旧）。本源 env 在 load 前注入，顶层可读自己那份。
        global _injected_env_keys
        for _k in _injected_env_keys:
            os.environ.pop(_k, None)
        _injected_env_keys = []
        if payload.get("entry") != "__meta":
            _env = payload.get("env") or {}
            for _k, _v in _env.items():
                os.environ[str(_k)] = str(_v)
            _injected_env_keys = [str(_k) for _k in _env]
        global _LAST_FETCH_ERROR
        _LAST_FETCH_ERROR = None
        entry = _load_spider(payload)
        spider = entry["spider"]
        op = payload["entry"]
        params = payload.get("params") or {}
        if op == "__meta":
            name = ""
            if hasattr(spider, "getName"):
                try:
                    name = _s(spider.getName())
                except Exception:
                    name = ""
            caps = []
            if hasattr(spider, "homeContent"):
                caps.append("home")
            if hasattr(spider, "categoryContent"):
                caps.append("category")
            if hasattr(spider, "searchContent"):
                caps.append("search")
            if hasattr(spider, "detailContent"):
                caps.append("detail")
            if hasattr(spider, "playerContent"):
                caps.append("resolve")
            result = {"name": name or payload.get("nameHint") or "Python 源",
                      "capabilities": caps}
            return json.dumps({"ok": True, "result": result}, ensure_ascii=False)
        _ensure_init(entry, payload)
        if op == "home":
            result = _home(spider, payload)
        elif op == "category":
            page = int(params.get("page") or 1)
            extend = params.get("filters") or {}
            result = _list_result(_call_adaptive(
                spider.categoryContent,
                (_s(params.get("categoryId")), page, True, extend),
                (_s(params.get("categoryId")), page, False, extend),
                (_s(params.get("categoryId")), page)), page)
        elif op == "search":
            page = int(params.get("page") or 1)
            result = _list_result(_call_adaptive(
                spider.searchContent,
                (_s(params.get("keyword")), False, str(page)),
                (_s(params.get("keyword")), False),
                (_s(params.get("keyword")),)), page)
        elif op == "detail":
            result = _detail(spider, params)
        elif op == "resolve":
            result = _resolve(spider, params)
        elif op == "__proxy":
            result = _proxy(spider, params)
        elif op == "lazyImage":
            result = _proxy(spider, {"url": _s(params.get("address"))})
        else:
            raise RuntimeError("py 宿主不支持入口 " + op)
        return json.dumps({"ok": True, "result": result}, ensure_ascii=False)
    except Exception:
        return json.dumps({"ok": False, "error": traceback.format_exc(limit=8)},
                          ensure_ascii=False)
    finally:
        # 调用结束即清注入 env，不留串源窗口（下次调用再按本源注入）
        for _k in _injected_env_keys:
            os.environ.pop(_k, None)
        _injected_env_keys = []
