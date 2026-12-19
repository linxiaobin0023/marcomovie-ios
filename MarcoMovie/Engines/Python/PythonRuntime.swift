#if MM_PYTHON_ENGINE
import Darwin
import Foundation

/// 运行时 dlopen 懒加载 Python.framework：
/// 避免冷启动 dyld/LiveContainer 提前映射 4.4MB Python 动态库，仅在首次调用 Python 源时加载。
private enum DynamicPythonBridge {
    typealias PyInitializeFn = @convention(c) () -> Void
    typealias PyIsInitializedFn = @convention(c) () -> Int32
    typealias PyRunSimpleStringFn = @convention(c) (UnsafePointer<CChar>) -> Int32

    private static var loaded = false
    private static var handle: UnsafeMutableRawPointer?
    private static var fnInitialize: PyInitializeFn?
    private static var fnIsInitialized: PyIsInitializedFn?
    private static var fnRunSimpleString: PyRunSimpleStringFn?

    static func ensureLoaded() throws {
        if loaded { return }
        let candidates: [String] = [
            Bundle.main.privateFrameworksPath.map { $0 + "/Python.framework/Python" },
            "@rpath/Python.framework/Python"
        ].compactMap { $0 }

        var opened: UnsafeMutableRawPointer?
        var lastErr = "unknown"
        for path in candidates {
            // RTLD_GLOBAL 必须开启，以便 _ssl/_json 等 Python C 扩展模块解析 Py* 符号。
            if let h = dlopen(path, RTLD_NOW | RTLD_GLOBAL) {
                opened = h
                break
            }
            if let errPtr = dlerror() {
                lastErr = String(cString: errPtr)
            }
        }
        guard let h = opened else {
            throw EngineError.notImplemented(
                kind: .python,
                integrationPath: "dlopen Python.framework 失败：\(lastErr)")
        }
        guard let pInit = dlsym(h, "Py_Initialize"),
              let pIsInit = dlsym(h, "Py_IsInitialized"),
              let pRun = dlsym(h, "PyRun_SimpleString") else {
            throw EngineError.notImplemented(
                kind: .python,
                integrationPath: "Python.framework 缺少核心 C API 符号")
        }
        handle = h
        fnInitialize = unsafeBitCast(pInit, to: PyInitializeFn.self)
        fnIsInitialized = unsafeBitCast(pIsInit, to: PyIsInitializedFn.self)
        fnRunSimpleString = unsafeBitCast(pRun, to: PyRunSimpleStringFn.self)
        loaded = true
    }

    static func initialize() { fnInitialize?() }
    static func isInitialized() -> Int32 { fnIsInitialized?() ?? 0 }
    static func runSimpleString(_ code: String) -> Int32 {
        code.withCString { fnRunSimpleString?($0) ?? -1 }
    }
}

/// CPython 运行时（BeeWare Python-Apple-support 3.11-b15，Python 3.11.18）。
///
/// 设计要点：
/// - 全局单解释器 + 串行队列：CPython 嵌入式初始化后不可安全反复销毁重建，
///   且 GIL 下多源并发无收益；与 JSEngine 的串行模型一致。
/// - Swift↔Python 只走 JSON：入参 base64 编码后拼进一小段驱动代码，
///   结果由 bootstrap 写临时文件回读。C API 表面只用 Py_Initialize /
///   PyRun_SimpleString，避免在 Swift 里手工管理 PyObject 引用计数。
///   后续可升级为 PyRun_String + PyObject 返回，接口不变。
/// - bootstrap 内置 `base.spider` 垫片：TVBox .py 源普遍
///   `from base.spider import Spider`，垫片提供 fetch/post/html/log 等宿主工具。
/// - 超时（默认 30s）只放弃等待，底层 Python 仍会跑完并占用串行队列，
///   与 JSC 无中断 API 的已知边界一致；源脚本卡死会拖住后续 Python 源，
///   靠 requests 超时与脚本自身约束兜底。
final class PythonRuntime {
    static let shared = PythonRuntime()

    private let queue = DispatchQueue(label: "app.marcomovie.python-runtime")
    private var initialized = false
    private var initError: String?

    private init() {}

    /// 调用某个源脚本的方法，返回结果 JSON 字符串（结构与 CatVod 返回一致，
    /// 可直接喂 CmsParser）。`scriptPath` 为沙盒内 .py 文件路径。
    func call(key: String, scriptPath: String, ext: String,
              method: String, args: [Any], timeout: TimeInterval = 30) async throws -> String {
        let payload: [String: Any] = ["key": key, "path": scriptPath,
                                      "ext": ext, "method": method, "args": args]
        guard let payloadData = try? JSONSerialization.data(withJSONObject: payload) else {
            throw EngineError.invalidConfig("Python 调用参数序列化失败 method=\(method)")
        }
        let payloadB64 = payloadData.base64EncodedString()
        let outPath = NSTemporaryDirectory() + "mm-py-\(UUID().uuidString).json"
        let pending = PendingCall()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending.attach(continuation)
                if Task.isCancelled {
                    pending.resume(throwing: CancellationError())
                    return
                }
                let timeoutWork = DispatchWorkItem {
                    pending.resume(throwing: EngineError.network(
                        "Python 源 \(method) 调用超时（\(Int(timeout))s）"))
                }
                pending.setTimeoutWork(timeoutWork)
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutWork)

                queue.async { [weak self] in
                    guard let self else {
                        pending.resume(throwing: EngineError.parse("Python 运行时已释放"))
                        return
                    }
                    // 已超时或调用方已取消：跳过排队中的 Python 执行，不占 GIL。
                    if pending.isResolved { return }
                    defer { try? FileManager.default.removeItem(atPath: outPath) }
                    do {
                        try self.ensureInitialized()
                        let driver = "_mm_run('\(payloadB64)', '\(outPath)')\n"
                        let rc = DynamicPythonBridge.runSimpleString(driver)
                        guard rc == 0, let data = FileManager.default.contents(atPath: outPath),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                            throw EngineError.parse("Python 运行时无返回 method=\(method) rc=\(rc)")
                        }
                        if obj["ok"] as? Bool == true {
                            let result = obj["result"] ?? [String: Any]()
                            if let string = result as? String {
                                pending.resume(returning: string)
                            } else {
                                let json = try JSONSerialization.data(withJSONObject: result)
                                pending.resume(returning: String(decoding: json, as: UTF8.self))
                            }
                        } else {
                            let tb = (obj["error"] as? String) ?? "未知 Python 错误"
                            AppLogger.shared.log("PY", "源脚本异常 method=\(method)\n\(tb)")
                            let lastLine = tb.split(separator: "\n").last.map(String.init) ?? tb
                            throw EngineError.parse("Python 源脚本异常：\(lastLine)")
                        }
                    } catch {
                        pending.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            pending.resume(throwing: CancellationError())
        }
    }

    /// 必须在 queue 上调用。PYTHONHOME 指向 bundle 内 postbuild 脚本
    /// 安装的标准库目录（<App>.app/python，见 scripts/python-xcode-postbuild.sh）。
    private func ensureInitialized() throws {
        if initialized { return }
        if let initError { throw EngineError.notImplemented(kind: .python, integrationPath: initError) }
        let resourcePath = Bundle.main.resourcePath ?? ""
        let pythonHome = resourcePath + "/python"
        guard FileManager.default.fileExists(atPath: pythonHome + "/lib/python3.11")
                || FileManager.default.fileExists(atPath: pythonHome + "/lib/python311.zip") else {
            initError = "bundle 内缺 Python 标准库（postbuild 未执行）"
            throw EngineError.notImplemented(kind: .python, integrationPath: initError!)
        }
        try DynamicPythonBridge.ensureLoaded()
        setenv("PYTHONHOME", pythonHome, 1)
        setenv("PYTHONPATH", pythonHome + "/lib/python3.11/site-packages", 1)
        // 把 .pyc 缓存写到可写的 Caches 目录，加速冷启动模块导入（bundle 保持只读）。
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let pycacheDir = caches.appendingPathComponent("BingTVPyCache", isDirectory: true)
            try? FileManager.default.createDirectory(at: pycacheDir, withIntermediateDirectories: true)
            unsetenv("PYTHONDONTWRITEBYTECODE")
            setenv("PYTHONPYCACHEPREFIX", pycacheDir.path, 1)
        } else {
            setenv("PYTHONDONTWRITEBYTECODE", "1", 1)
        }
        DynamicPythonBridge.initialize()
        guard DynamicPythonBridge.isInitialized() != 0 else {
            initError = "Py_Initialize 失败"
            throw EngineError.notImplemented(kind: .python, integrationPath: initError!)
        }
        // bootstrap 只在解释器初始化时执行一次，保证 _mm_registry 与连接池跨调用持久复用！
        let rc = DynamicPythonBridge.runSimpleString(Self.bootstrap)
        guard rc == 0 else {
            initError = "Python 宿主 bootstrap 初始化失败 rc=\(rc)"
            throw EngineError.parse(initError!)
        }
        initialized = true
        AppLogger.shared.log("PY", "CPython 解释器与宿主注册表已初始化 home=\(pythonHome)")
    }

    /// 一次性 resume 守卫（超时、取消与完成竞态，处理 onCancel 早于 attach 的边界）。
    private final class PendingCall {
        private var continuation: CheckedContinuation<String, Error>?
        private var timeoutWork: DispatchWorkItem?
        private var resolved = false
        private var earlyError: Error?
        private let lock = NSLock()

        var isResolved: Bool {
            lock.lock(); defer { lock.unlock() }
            return resolved
        }

        func attach(_ continuation: CheckedContinuation<String, Error>) {
            var immediate: Error?
            lock.lock()
            if resolved {
                immediate = earlyError ?? CancellationError()
            } else {
                self.continuation = continuation
            }
            lock.unlock()
            if let immediate {
                continuation.resume(throwing: immediate)
            }
        }

        func setTimeoutWork(_ work: DispatchWorkItem) {
            lock.lock(); defer { lock.unlock() }
            if resolved {
                work.cancel()
            } else {
                timeoutWork = work
            }
        }

        func resume(returning value: String) { take(error: nil)?.resume(returning: value) }
        func resume(throwing error: Error) { take(error: error)?.resume(throwing: error) }
        private func take(error: Error?) -> CheckedContinuation<String, Error>? {
            lock.lock(); defer { lock.unlock() }
            if !resolved {
                resolved = true
                earlyError = error
            }
            timeoutWork?.cancel()
            timeoutWork = nil
            let c = continuation; continuation = nil; return c
        }
    }

    /// 宿主 bootstrap：base.spider 垫片 + Spider 注册表 + 方法分发。
    /// 已在桌面 CPython 用假 spider 验证五方法与签名回退（2026-12-18）。
    private static let bootstrap = """
import sys, os, json, types, traceback, importlib.util

# ---- base.spider 垫片：TVBox .py 源普遍 `from base.spider import Spider` ----
class _BaseSpider:
    def init(self, extend=""): pass
    def getDependence(self): return ""
    def homeContent(self, filter=False): return {"class": [], "filters": {}}
    def homeVideoContent(self): return {"list": []}
    def categoryContent(self, tid, pg, filter=False, extend=None): return {"list": []}
    def detailContent(self, ids): return {"list": []}
    def searchContent(self, key, quick=False, pg="1"): return {"list": []}
    def playerContent(self, flag, id, vipFlags=None): return {"parse": 0, "url": id, "header": {}}
    def localProxy(self, params): return [404, "text/plain", ""]
    def isVideoFormat(self, url): return any(x in url for x in (".m3u8", ".mp4"))
    def manualVideoCheck(self): return False
    def action(self, action, value): return ""
    def destroy(self): pass
    # 宿主工具（drpy-node base/spider.py 常见面）
    _cache = {}
    def getCache(self, key): return self._cache.get(key)
    def setCache(self, key, value): self._cache[key] = value
    def delCache(self, key): self._cache.pop(key, None)
    def log(self, msg): print("[pyspider]", msg, flush=True)
    def getProxyUrl(self): return ""
    _session = None
    def _get_session(self):
        s = self._session
        if s is None:
            import requests
            from requests.adapters import HTTPAdapter
            s = requests.Session()
            adapter = HTTPAdapter(pool_connections=16, pool_maxsize=32)
            s.mount("http://", adapter)
            s.mount("https://", adapter)
            self._session = s
        return s
    def fetch(self, url, params=None, headers=None, timeout=15, **kw):
        return self._get_session().get(url, params=params, headers=headers, timeout=timeout, **kw)
    def post(self, url, data=None, headers=None, timeout=15, **kw):
        return self._get_session().post(url, data=data, headers=headers, timeout=timeout, **kw)
    def html(self, url, headers=None, timeout=15):
        return self.fetch(url, headers=headers, timeout=timeout).text

if "base.spider" not in sys.modules:
    _base = types.ModuleType("base"); _base.__path__ = []
    _sp = types.ModuleType("base.spider"); _sp.Spider = _BaseSpider
    _base.spider = _sp
    sys.modules["base"] = _base; sys.modules["base.spider"] = _sp


# ---- pyquery 垫片（原生 lxml 不可用，bs4 实现常用面）----
try:
    import pyquery  # noqa
except Exception:
    class _PyQuery:
        def __init__(self, html=None, _els=None):
            from bs4 import BeautifulSoup
            if _els is not None:
                self._els = list(_els)
            elif html is None:
                self._els = []
            elif hasattr(html, "select"):
                self._els = [html]
            else:
                soup = BeautifulSoup(str(html), "html.parser")
                self._els = [soup]
        def __call__(self, selector):
            out = []
            for el in self._els:
                try: out.extend(el.select(selector))
                except Exception: pass
            return _PyQuery(_els=out)
        def find(self, selector): return self(selector)
        def items(self):
            return [_PyQuery(_els=[e]) for e in self._els]
        def __iter__(self): return iter(self.items())
        def __len__(self): return len(self._els)
        def eq(self, i):
            return _PyQuery(_els=[self._els[i]]) if -len(self._els) <= i < len(self._els) else _PyQuery(_els=[])
        def text(self):
            return " ".join(e.get_text(" ", strip=True) for e in self._els if hasattr(e, "get_text")).strip()
        def html(self):
            if not self._els: return ""
            e = self._els[0]
            return e.decode_contents() if hasattr(e, "decode_contents") else str(e)
        def attr(self, name=None):
            if not self._els: return None
            e = self._els[0]
            if name is None: return getattr(e, "attrs", {})
            v = e.get(name) if hasattr(e, "get") else None
            return " ".join(v) if isinstance(v, list) else v
        def remove(self):
            for e in self._els:
                try: e.decompose()
                except Exception: pass
            return self
    _pq = types.ModuleType("pyquery"); _pq.PyQuery = _PyQuery; _pq.pq = _PyQuery
    sys.modules["pyquery"] = _pq

# ---- Crypto 垫片（pycryptodome 原生不可用，pyaes 纯 Python 实现 AES）----
try:
    import Crypto  # noqa
except Exception:
    import hashlib as _hl
    _crypto = types.ModuleType("Crypto"); _crypto.__path__ = []
    _cipher = types.ModuleType("Crypto.Cipher")
    class _AES:
        MODE_ECB = 1; MODE_CBC = 2; MODE_CFB = 3; MODE_OFB = 5; MODE_CTR = 6
        block_size = 16
        @staticmethod
        def new(key, mode=1, iv=None, **kw):
            import pyaes
            if mode == _AES.MODE_CBC:
                return pyaes.AESModeOfOperationCBC(key, iv=iv or bytes(16))
            if mode == _AES.MODE_CTR:
                counter = kw.get("counter")
                return pyaes.AESModeOfOperationCTR(key, counter=counter)
            return pyaes.AESModeOfOperationECB(key)
    _cipher.AES = _AES
    class _ARC4:
        def __init__(self, key, drop=0):
            if isinstance(key, str): key = key.encode("utf-8")
            S = list(range(256))
            j = 0
            klen = len(key)
            for i in range(256):
                j = (j + S[i] + key[i % klen]) & 255
                S[i], S[j] = S[j], S[i]
            self._S = S; self._i = 0; self._j = 0
            if drop and drop > 0:
                self.encrypt(bytes(drop))
        def encrypt(self, data):
            if isinstance(data, str): data = data.encode("utf-8")
            S = self._S; i = self._i; j = self._j
            out = bytearray(len(data))
            for idx, b in enumerate(data):
                i = (i + 1) & 255
                j = (j + S[i]) & 255
                S[i], S[j] = S[j], S[i]
                out[idx] = b ^ S[(S[i] + S[j]) & 255]
            self._i = i; self._j = j
            return bytes(out)
        decrypt = encrypt
    _arc4_mod = types.ModuleType("Crypto.Cipher.ARC4")
    _arc4_mod.new = lambda key, drop=0: _ARC4(key, drop=drop)
    _arc4_mod.key_size = range(1, 257)
    _cipher.ARC4 = _arc4_mod
    sys.modules["Crypto.Cipher.ARC4"] = _arc4_mod
    _util = types.ModuleType("Crypto.Util"); _util.__path__ = []
    _padding = types.ModuleType("Crypto.Util.Padding")
    def _pad(data, bs):
        n = bs - len(data) % bs
        return data + bytes([n]) * n
    def _unpad(data, bs):
        return data[:-data[-1]] if data else data
    _padding.pad = _pad; _padding.unpad = _unpad
    _hash = types.ModuleType("Crypto.Hash")
    for _n, _f in [("MD5", _hl.md5), ("SHA1", _hl.sha1), ("SHA256", _hl.sha256)]:
        _m = types.ModuleType("Crypto.Hash." + _n); _m.new = (lambda f: lambda data=b"": f(data))(_f)
        setattr(_hash, _n, _m); sys.modules["Crypto.Hash." + _n] = _m
    _crypto.Cipher = _cipher; _crypto.Util = _util; _crypto.Hash = _hash
    _util.Padding = _padding
    sys.modules["Crypto"] = _crypto; sys.modules["Crypto.Cipher"] = _cipher
    sys.modules["Crypto.Util"] = _util; sys.modules["Crypto.Util.Padding"] = _padding
    sys.modules["Crypto.Hash"] = _hash
    # Crypto.PublicKey.RSA + PKCS1_v1_5 纯 Python 最小实现（pow 模幂）
    _pk = types.ModuleType("Crypto.PublicKey"); _pk.__path__ = []
    def _der_ints(data):
        # 极简 ASN.1 TLV 遍历: 收集 INTEGER, 递归 SEQUENCE/OCTET STRING(PKCS8 内层)
        out = []
        def read_len(d, i):
            ln = d[i]; i += 1
            if ln & 0x80:
                n = ln & 0x7f
                ln = int.from_bytes(d[i:i+n], "big"); i += n
            return ln, i
        def walk(d):
            i = 0
            while i < len(d) - 1:
                tag = d[i]; i += 1
                try: ln, j = read_len(d, i)
                except Exception: return
                if j + ln > len(d): return
                body = d[j:j+ln]
                if tag == 0x02:
                    out.append(int.from_bytes(body, "big"))
                elif tag in (0x30, 0x04):
                    walk(body)
                elif tag == 0x03 and body[:1] == b"\\x00":
                    walk(body[1:])
                i = j + ln
        walk(data)
        return out
    class _RSAKey:
        def __init__(self, n, e, d=None):
            self.n = n; self.e = e; self.d = d
        def size_in_bytes(self): return (self.n.bit_length() + 7) // 8
        def has_private(self): return self.d is not None
        def publickey(self): return _RSAKey(self.n, self.e)
    class _RSA:
        @staticmethod
        def import_key(key, passphrase=None):
            if isinstance(key, str): key = key.encode()
            if b"BEGIN" in key:
                import base64 as _b64, re as _re
                body = _re.sub(rb"-----[^-]+-----", b"", key)
                der = _b64.b64decode(body)
            else:
                der = key
            ints = _der_ints(der)
            while ints and ints[0] == 0:
                ints = ints[1:]
            # PKCS1 私钥: [n, e, d, ...]; 公钥: [n, e] 或 SPKI 内嵌 [n, e]
            if len(ints) >= 3 and ints[1] < 2**33:
                return _RSAKey(ints[0], ints[1], ints[2])
            if len(ints) >= 2:
                return _RSAKey(max(ints), 65537 if 65537 in ints else ints[-1])
            raise ValueError("RSA key parse failed")
        importKey = import_key
    _pk.RSA = _RSA
    _pkcs = types.ModuleType("Crypto.Cipher.PKCS1_v1_5")
    class _PKCS1:
        def __init__(self, key): self.key = key
        def encrypt(self, msg):
            import os as _os
            k = self.key.size_in_bytes()
            ps_len = k - len(msg) - 3
            ps = bytes(b if b != 0 else 1 for b in _os.urandom(ps_len))
            em = b"\\x00\\x02" + ps + b"\\x00" + msg
            return pow(int.from_bytes(em, "big"), self.key.e, self.key.n).to_bytes(k, "big")
        def decrypt(self, ct, sentinel=None):
            k = self.key.size_in_bytes()
            if self.key.d is None: raise ValueError("private key required")
            em = pow(int.from_bytes(ct, "big"), self.key.d, self.key.n).to_bytes(k, "big")
            if em[:2] != b"\\x00\\x02":
                return sentinel
            idx = em.find(b"\\x00", 2)
            return em[idx+1:] if idx >= 0 else sentinel
    _pkcs.new = lambda key: _PKCS1(key)
    _cipher.PKCS1_v1_5 = _pkcs
    _crypto.PublicKey = _pk
    sys.modules["Crypto.PublicKey"] = _pk
    sys.modules["Crypto.Cipher.PKCS1_v1_5"] = _pkcs


if "_mm_registry" not in globals():
    _mm_registry = {}

def _mm_load(key, path, ext):
    if key in _mm_registry:
        # 刷新 LRU 位置，保持热源不被驱逐
        sp = _mm_registry.pop(key)
        _mm_registry[key] = sp
        return
    if len(_mm_registry) >= 24:
        old_key = next(iter(_mm_registry))
        old_sp = _mm_registry.pop(old_key, None)
        try:
            if old_sp is not None: old_sp.destroy()
        except Exception:
            pass
    name = "mm_spider_" + key
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    spider = mod.Spider()
    try: spider.init(ext)
    except TypeError: spider.init()
    _mm_registry[key] = spider

def _mm_try(fn, argsets):
    last = None
    for a in argsets:
        try: return fn(*a)
        except TypeError as e: last = e
    raise last

def _mm_call(key, method, args):
    sp = _mm_registry[key]
    if method == "home":
        r = _mm_try(sp.homeContent, [(True,), ()]) or {}
        if isinstance(r, dict) and not r.get("list"):
            try:
                v = sp.homeVideoContent() or {}
                if isinstance(v, dict) and v.get("list"): r["list"] = v["list"]
            except Exception: pass
        return r
    if method == "category":
        tid, pg = str(args[0]), str(args[1])
        return _mm_try(sp.categoryContent, [(tid, pg, False, {}), (tid, pg)])
    if method == "search":
        key_w, quick, pg = str(args[0]), bool(args[1]), str(args[2])
        return _mm_try(sp.searchContent, [(key_w, quick, pg), (key_w, quick), (key_w, pg)])
    if method == "detail":
        return sp.detailContent(list(args[0]))
    if method == "play":
        return _mm_try(sp.playerContent, [(args[0], args[1], list(args[2])), (args[0], args[1])])
    raise ValueError("unknown method " + method)

def _mm_run(payload_b64, out_path):
    import base64
    try:
        p = json.loads(base64.b64decode(payload_b64).decode("utf-8"))
        _mm_load(p["key"], p["path"], p.get("ext") or "")
        r = _mm_call(p["key"], p["method"], p.get("args") or [])
        if isinstance(r, str):
            try: r = json.loads(r)
            except Exception: pass
        out = {"ok": True, "result": r}
    except Exception:
        out = {"ok": False, "error": traceback.format_exc(limit=8)}
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(out, f, ensure_ascii=False, default=str)
"""
}
#endif
