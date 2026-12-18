#if MM_PYTHON_ENGINE
import Foundation
import Python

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

        return try await withCheckedThrowingContinuation { continuation in
            let pending = PendingCall(continuation)
            queue.async { [weak self] in
                guard let self else { return }
                do {
                    try self.ensureInitialized()
                    let driver = Self.bootstrap
                        + "\n_mm_run('\(payloadB64)', '\(outPath)')\n"
                    let rc = driver.withCString { PyRun_SimpleString($0) }
                    guard rc == 0, let data = FileManager.default.contents(atPath: outPath),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        throw EngineError.parse("Python 运行时无返回 method=\(method) rc=\(rc)")
                    }
                    try? FileManager.default.removeItem(atPath: outPath)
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
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                pending.resume(throwing: EngineError.network(
                    "Python 源 \(method) 调用超时（\(Int(timeout))s）"))
            }
        }
    }

    /// 必须在 queue 上调用。PYTHONHOME 指向 bundle 内 postbuild 脚本
    /// 安装的标准库目录（<App>.app/python，见 scripts/python-xcode-postbuild.sh）。
    private func ensureInitialized() throws {
        if initialized { return }
        if let initError { throw EngineError.notImplemented(kind: .python, integrationPath: initError) }
        let resourcePath = Bundle.main.resourcePath ?? ""
        let pythonHome = resourcePath + "/python"
        guard FileManager.default.fileExists(atPath: pythonHome + "/lib/python3.11") else {
            initError = "bundle 内缺 Python 标准库（postbuild 未执行）"
            throw EngineError.notImplemented(kind: .python, integrationPath: initError!)
        }
        setenv("PYTHONHOME", pythonHome, 1)
        setenv("PYTHONPATH", pythonHome + "/lib/python3.11/site-packages", 1)
        setenv("PYTHONDONTWRITEBYTECODE", "1", 1)  // bundle 只读，禁止写 .pyc
        Py_Initialize()
        guard Py_IsInitialized() != 0 else {
            initError = "Py_Initialize 失败"
            throw EngineError.notImplemented(kind: .python, integrationPath: initError!)
        }
        initialized = true
        AppLogger.shared.log("PY", "CPython 解释器已初始化 home=\(pythonHome)")
    }

    /// 一次性 resume 守卫（超时与完成竞态）。
    private final class PendingCall {
        private var continuation: CheckedContinuation<String, Error>?
        private let lock = NSLock()
        init(_ continuation: CheckedContinuation<String, Error>) { self.continuation = continuation }
        func resume(returning value: String) { take()?.resume(returning: value) }
        func resume(throwing error: Error) { take()?.resume(throwing: error) }
        private func take() -> CheckedContinuation<String, Error>? {
            lock.lock(); defer { lock.unlock() }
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
    def log(self, msg): print("[pyspider]", msg, flush=True)
    def getProxyUrl(self): return ""
    def fetch(self, url, params=None, headers=None, timeout=15, **kw):
        import requests
        return requests.get(url, params=params, headers=headers, timeout=timeout, **kw)
    def post(self, url, data=None, headers=None, timeout=15, **kw):
        import requests
        return requests.post(url, data=data, headers=headers, timeout=timeout, **kw)
    def html(self, url, headers=None, timeout=15):
        return self.fetch(url, headers=headers, timeout=timeout).text

if "base.spider" not in sys.modules:
    _base = types.ModuleType("base"); _base.__path__ = []
    _sp = types.ModuleType("base.spider"); _sp.Spider = _BaseSpider
    _base.spider = _sp
    sys.modules["base"] = _base; sys.modules["base.spider"] = _sp

_mm_registry = {}

def _mm_load(key, path, ext):
    if key in _mm_registry: return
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
