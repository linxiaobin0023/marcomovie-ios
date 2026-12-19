package com.marcomovie.host;

import java.io.BufferedInputStream;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.net.URL;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * 纯 Java (java.base) 本地 CSP HTTP 代理服务（默认 127.0.0.1:9978，冲突时顺延 9979..9998）。
 *
 * 为什么放在 JVM 宿主内而不是 Swift NWListener -> JNI：
 * 1. 防死锁：插件 Proxy.a() / ProxyOrigin.a() 会在 CspWorker 串行 JNI 线程内同步请求
 *    http://127.0.0.1:9978/proxy?do=ck，本服务在独立 daemon 线程直接响应 "ok"，永不阻塞 CspWorker；
 * 2. 流式零缓冲：插件 proxy(Map) 常返回 GB 级网盘/m3u8 InputStream，直接 16KB 分块写回 socket，
 *    不经 JNI 字符串编组，天然支持 206 Partial Content / 302 重定向与并发分片；
 * 3. Zero 栈安全：工作线程显式指定 4MB 栈，规避 iOS pthread 默认 512KB 栈导致 OpenJDK Zero 溢出。
 */
public final class CspProxyServer {

    private static final int PORT_MIN = 9978;
    private static final int PORT_MAX = 9998;
    private static final long WORKER_STACK_BYTES = 4L * 1024L * 1024L;
    private static final int MAX_HEADER_BYTES = 64 * 1024;
    private static final int MAX_BODY_BYTES = 1024 * 1024;
    /** 流式写回块大小（128KB，较 16KB 减少 8x Zero 解释器循环与 syscall）。 */
    private static final int STREAM_COPY_BUFFER_BYTES = 128 * 1024;
    private static final int KEEP_ALIVE_IDLE_MS = 15_000;
    private static final int MAX_KEEP_ALIVE_REQUESTS = 64;

    private static final ThreadLocal<Boolean> IN_PROXY_THREAD = new ThreadLocal<Boolean>();

    private static final Object LOCK = new Object();
    private static volatile ServerSocket serverSocket;
    private static volatile int boundPort = -1;
    private static volatile ExecutorService workers;
    private static final AtomicInteger WORKER_SEQ = new AtomicInteger(0);
    private static volatile int nativeProxyPort = -1;
    private static volatile String nativeProxySecret = "";

    private CspProxyServer() { }

    /** 当前线程是否为 CspProxyServer 流式媒体工作线程（供 OkHttpGuard 豁免长视频 callTimeout）。 */
    static boolean isProxyThread() {
        return Boolean.TRUE.equals(IN_PROXY_THREAD.get());
    }

    /** 注册 Swift NativeMediaProxyServer 端口与鉴权密钥（用于将带自定义头的上游直链交棒给原生硬件 TLS）。 */
    static void configureNativeProxy(int port, String secret) {
        nativeProxyPort = (port > 0 && port <= 65535) ? port : -1;
        nativeProxySecret = secret == null ? "" : secret;
    }

    /** 启动本地代理（幂等），返回绑定端口（失败返回 -1）。 */
    public static int ensureStarted() {
        int existing = boundPort;
        if (existing > 0 && serverSocket != null && !serverSocket.isClosed()) {
            return existing;
        }
        synchronized (LOCK) {
            if (boundPort > 0 && serverSocket != null && !serverSocket.isClosed()) {
                return boundPort;
            }
            ServerSocket ss = bindLocalSocket();
            if (ss == null) {
                return -1;
            }
            serverSocket = ss;
            boundPort = ss.getLocalPort();
            ThreadPoolExecutor pool = new ThreadPoolExecutor(
                    2, 16, 30L, TimeUnit.SECONDS,
                    new LinkedBlockingQueue<Runnable>(64),
                    new ThreadFactory() {
                        @Override public Thread newThread(Runnable r) {
                            Thread t = new Thread(null, r,
                                    "mm-csp-proxy-w-" + WORKER_SEQ.incrementAndGet(),
                                    WORKER_STACK_BYTES);
                            t.setDaemon(true);
                            return t;
                        }
                    },
                    new ThreadPoolExecutor.AbortPolicy());
            pool.allowCoreThreadTimeOut(true);
            workers = pool;

            Thread acceptThread = new Thread(null, new Runnable() {
                @Override public void run() {
                    acceptLoop(ss);
                }
            }, "mm-csp-proxy-accept", 1024L * 1024L);
            acceptThread.setDaemon(true);
            acceptThread.start();
            System.err.println("I/CspProxyServer: listening on 127.0.0.1:" + boundPort);
            return boundPort;
        }
    }

    public static int getPort() {
        int p = boundPort;
        return p > 0 ? p : ensureStarted();
    }

    private static ServerSocket bindLocalSocket() {
        InetAddress loopback;
        try {
            loopback = InetAddress.getByName("127.0.0.1");
        } catch (Exception e) {
            loopback = InetAddress.getLoopbackAddress();
        }
        for (int port = PORT_MIN; port <= PORT_MAX; port++) {
            try {
                ServerSocket ss = new ServerSocket(port, 64, loopback);
                ss.setReuseAddress(true);
                return ss;
            } catch (IOException ignored) {
                // 端口已被占用，顺延试下一个
            }
        }
        try {
            ServerSocket ss = new ServerSocket(0, 64, loopback);
            ss.setReuseAddress(true);
            return ss;
        } catch (IOException e) {
            System.err.println("W/CspProxyServer: bind failed: " + e);
            return null;
        }
    }

    private static void acceptLoop(ServerSocket ss) {
        while (!ss.isClosed()) {
            try {
                final Socket client = ss.accept();
                ExecutorService pool = workers;
                if (pool == null || pool.isShutdown()) {
                    closeQuietly(client);
                    continue;
                }
                try {
                    pool.execute(new Runnable() {
                        @Override public void run() {
                            handleClient(client);
                        }
                    });
                } catch (RejectedExecutionException overloaded) {
                    // 绝不在 acceptThread 同步跑业务（CallerRunsPolicy 会卡死所有新连接/心跳）
                    try {
                        writeSimple(client.getOutputStream(), 503,
                                "text/plain; charset=utf-8", "proxy busy", false);
                    } catch (Exception ignored) { }
                    closeQuietly(client);
                }
            } catch (IOException e) {
                if (!ss.isClosed()) {
                    System.err.println("W/CspProxyServer: accept error: " + e);
                }
            }
        }
    }

    private static void handleClient(Socket socket) {
        IN_PROXY_THREAD.set(Boolean.TRUE);
        try {
            socket.setTcpNoDelay(true);
            InputStream rawIn = new BufferedInputStream(socket.getInputStream(), 16384);
            OutputStream out = socket.getOutputStream();

            for (int reqCount = 0; reqCount < MAX_KEEP_ALIVE_REQUESTS; reqCount++) {
                socket.setSoTimeout(reqCount == 0 ? 30000 : KEEP_ALIVE_IDLE_MS);
                String requestLine = readLine(rawIn);
                if (requestLine == null || requestLine.isEmpty()) {
                    return;
                }
                String[] parts = requestLine.split(" ");
                if (parts.length < 2) {
                    writeSimple(out, 400, "text/plain; charset=utf-8", "bad request", false);
                    return;
                }
                String method = parts[0].toUpperCase(Locale.ROOT);
                String target = parts[1];
                String httpVersion = parts.length >= 3 ? parts[2] : "HTTP/1.1";

                LinkedHashMap<String, String> reqHeaders = new LinkedHashMap<String, String>();
                int headerBytes = requestLine.length();
                while (true) {
                    String line = readLine(rawIn);
                    if (line == null || line.isEmpty()) break;
                    headerBytes += line.length() + 2;
                    if (headerBytes > MAX_HEADER_BYTES) {
                        writeSimple(out, 431, "text/plain; charset=utf-8", "headers too large", false);
                        return;
                    }
                    int colon = line.indexOf(':');
                    if (colon > 0) {
                        String name = line.substring(0, colon).trim().toLowerCase(Locale.ROOT);
                        String val = line.substring(colon + 1).trim();
                        reqHeaders.put(name, val);
                    }
                }

                String connHeader = reqHeaders.get("connection");
                boolean wantsKeepAlive = "HTTP/1.1".equalsIgnoreCase(httpVersion)
                        ? (connHeader == null || !connHeader.toLowerCase(Locale.ROOT).contains("close"))
                        : (connHeader != null && connHeader.toLowerCase(Locale.ROOT).contains("keep-alive"));

                if ("OPTIONS".equals(method)) {
                    writeOptions(out, wantsKeepAlive);
                    if (!wantsKeepAlive) return;
                    continue;
                }

                String path = target;
                String query = "";
                int qIdx = target.indexOf('?');
                if (qIdx >= 0) {
                    path = target.substring(0, qIdx);
                    query = target.substring(qIdx + 1);
                }

                LinkedHashMap<String, String> params = new LinkedHashMap<String, String>();
                for (Map.Entry<String, String> h : reqHeaders.entrySet()) {
                    params.put(h.getKey(), h.getValue());
                }
                parseQuery(query, params);
                if ("ck".equals(params.get("do"))) {
                    writeSimple(out, 200, "text/plain; charset=utf-8", "ok", wantsKeepAlive);
                    if (!wantsKeepAlive) return;
                    continue;
                }

                if ("POST".equals(method) || "PUT".equals(method)) {
                    int contentLen = parseIntSafe(reqHeaders.get("content-length"), 0);
                    if (contentLen > 0 && contentLen <= MAX_BODY_BYTES) {
                        byte[] body = readExact(rawIn, contentLen);
                        String contentType = reqHeaders.get("content-type");
                        if (contentType != null && contentType.toLowerCase(Locale.ROOT)
                                .contains("application/x-www-form-urlencoded")) {
                            parseQuery(new String(body, StandardCharsets.UTF_8), params);
                        } else if (!params.containsKey("body")) {
                            params.put("body", new String(body, StandardCharsets.UTF_8));
                        }
                    }
                }

                if (path.startsWith("/proxy/") && path.length() > 7) {
                    String sub = path.substring(7);
                    if (!params.containsKey("subpath")) {
                        params.put("subpath", sub);
                    }
                    if (!params.containsKey("do") && !sub.isEmpty()) {
                        int slash = sub.indexOf('/');
                        params.put("do", slash > 0 ? sub.substring(0, slash) : sub);
                    }
                }

                if (!path.startsWith("/proxy") && !"/".equals(path)) {
                    writeSimple(out, 404, "text/plain; charset=utf-8", "not found", wantsKeepAlive);
                    if (!wantsKeepAlive) return;
                    continue;
                }

                Object[] result;
                try {
                    result = SpiderHost.invokeProxy(params);
                } catch (Throwable t) {
                    System.err.println("W/CspProxyServer: proxy error do="
                            + params.get("do") + ": " + t);
                    writeSimple(out, 500, "text/plain; charset=utf-8",
                            "proxy error: " + t.getMessage(), false);
                    return;
                }

                if (result == null || result.length == 0) {
                    writeSimple(out, 404, "text/plain; charset=utf-8", "proxy not handled", wantsKeepAlive);
                    if (!wantsKeepAlive) return;
                    continue;
                }

                boolean keepOpen = writeProxyResult(out, "HEAD".equals(method), result, wantsKeepAlive);
                if (!keepOpen) return;
            }
        } catch (SocketTimeoutException ignored) {
            // 客户端超时关闭，安静退出
        } catch (IOException ignored) {
            // 客户端提前断开（播放器拖动/切集很常见），安静退出
        } catch (Throwable t) {
            System.err.println("W/CspProxyServer: unexpected error: " + t);
        } finally {
            IN_PROXY_THREAD.remove();
            closeQuietly(socket);
        }
    }

    /** 写回插件代理响应，返回本次连接是否可以复用 Keep-Alive。 */
    private static boolean writeProxyResult(OutputStream out, boolean headOnly,
                                            Object[] result, boolean allowKeepAlive)
            throws IOException {
        int status = 200;
        if (result[0] instanceof Number) {
            status = ((Number) result[0]).intValue();
        } else if (result[0] instanceof String) {
            status = parseIntSafe((String) result[0], 200);
        }
        String mime = result.length > 1 && result[1] != null ? String.valueOf(result[1]) : "";
        Object bodyObj = result.length > 2 ? result[2] : null;

        LinkedHashMap<String, String> headers = new LinkedHashMap<String, String>();
        boolean hasContentType = false;
        boolean hasContentLength = false;
        boolean hasLocation = false;
        if (result.length > 3 && result[3] instanceof Map) {
            Map<?, ?> rawMap = (Map<?, ?>) result[3];
            for (Map.Entry<?, ?> entry : rawMap.entrySet()) {
                if (entry.getKey() == null || entry.getValue() == null) continue;
                String k = String.valueOf(entry.getKey()).trim();
                String v = String.valueOf(entry.getValue()).trim();
                if (k.isEmpty()) continue;
                String lower = k.toLowerCase(Locale.ROOT);
                if ("transfer-encoding".equals(lower) || "connection".equals(lower)) {
                    continue;
                }
                if ("content-type".equals(lower)) hasContentType = true;
                if ("content-length".equals(lower)) hasContentLength = true;
                if ("location".equals(lower)) hasLocation = true;
                headers.put(k, v);
            }
        }

        byte[] fixedBytes = null;
        InputStream stream = null;
        if (bodyObj instanceof byte[]) {
            fixedBytes = (byte[]) bodyObj;
        } else if (bodyObj instanceof String) {
            fixedBytes = ((String) bodyObj).getBytes(StandardCharsets.UTF_8);
        } else if (bodyObj instanceof ByteArrayInputStream) {
            ByteArrayInputStream bais = (ByteArrayInputStream) bodyObj;
            fixedBytes = readAll(bais);
        } else if (bodyObj instanceof InputStream) {
            stream = (InputStream) bodyObj;
        }

        // 3xx 重定向兜底：某些插件把跳转 URL 放在 result[1] 或 body 里而未放 headers.Location
        if (status >= 300 && status < 400 && !hasLocation) {
            if (mime.startsWith("http://") || mime.startsWith("https://")) {
                headers.put("Location", mime);
                hasLocation = true;
                mime = "text/plain; charset=utf-8";
            } else if (fixedBytes != null && fixedBytes.length > 0 && fixedBytes.length < 4096) {
                String maybeUrl = new String(fixedBytes, StandardCharsets.UTF_8).trim();
                if (maybeUrl.startsWith("http://") || maybeUrl.startsWith("https://")) {
                    headers.put("Location", maybeUrl);
                    hasLocation = true;
                }
            }
        }

        // 若插件返回 3xx 重定向且附带自定义上游请求头（User-Agent/Referer/Cookie/Origin），
        // 自动交棒给 Swift NativeMediaProxyServer（硬件 BoringSSL + HTTP/2，避免播放器直连丢头）。
        if (status >= 300 && status < 400 && hasLocation && nativeProxyPort > 0) {
            String loc = null;
            LinkedHashMap<String, String> upstreamHeaders = new LinkedHashMap<String, String>();
            for (Map.Entry<String, String> h : headers.entrySet()) {
                String lower = h.getKey().toLowerCase(Locale.ROOT);
                if ("location".equals(lower)) {
                    loc = h.getValue();
                } else if ("user-agent".equals(lower) || "referer".equals(lower)
                        || "cookie".equals(lower) || "origin".equals(lower)
                        || "authorization".equals(lower)) {
                    upstreamHeaders.put(h.getKey(), h.getValue());
                }
            }
            if (loc != null && !upstreamHeaders.isEmpty()
                    && (loc.startsWith("http://") || loc.startsWith("https://"))) {
                String handedOff = registerWithNativeProxy(loc, upstreamHeaders);
                if (handedOff != null) {
                    headers.put("Location", handedOff);
                }
            }
        }

        if (!hasContentType && !mime.isEmpty()) {
            headers.put("Content-Type", mime);
        }
        if (!hasContentLength) {
            if (fixedBytes != null) {
                headers.put("Content-Length", String.valueOf(fixedBytes.length));
                hasContentLength = true;
            } else if (stream == null) {
                headers.put("Content-Length", "0");
                hasContentLength = true;
            }
        }

        // 仅在明确知道响应体长度（含定长流与空响应）时启用 HTTP/1.1 Keep-Alive；未知长度流保持 close。
        boolean keepAlive = allowKeepAlive && (hasContentLength || headOnly);

        StringBuilder sb = new StringBuilder(256);
        sb.append("HTTP/1.1 ").append(status).append(' ').append(reasonPhrase(status)).append("\r\n");
        sb.append(keepAlive ? "Connection: keep-alive\r\n" : "Connection: close\r\n");
        sb.append("Access-Control-Allow-Origin: *\r\n");
        for (Map.Entry<String, String> h : headers.entrySet()) {
            String v = h.getValue().replace("\r", "").replace("\n", "");
            sb.append(h.getKey()).append(": ").append(v).append("\r\n");
        }
        sb.append("\r\n");

        try {
            out.write(sb.toString().getBytes(StandardCharsets.ISO_8859_1));
            if (!headOnly) {
                if (fixedBytes != null && fixedBytes.length > 0) {
                    out.write(fixedBytes);
                } else if (stream != null) {
                    byte[] buf = new byte[STREAM_COPY_BUFFER_BYTES];
                    int n;
                    while ((n = stream.read(buf)) != -1) {
                        out.write(buf, 0, n);
                    }
                }
            }
            out.flush();
        } finally {
            closeQuietly(stream);
        }
        return keepAlive;
    }

    private static String registerWithNativeProxy(String upstreamUrl, Map<String, String> headers) {
        int port = nativeProxyPort;
        if (port <= 0) return null;
        HttpURLConnection conn = null;
        try {
            org.json.JSONObject body = new org.json.JSONObject();
            body.put("url", upstreamUrl);
            org.json.JSONObject hObj = new org.json.JSONObject();
            for (Map.Entry<String, String> e : headers.entrySet()) {
                hObj.put(e.getKey(), e.getValue());
            }
            body.put("headers", hObj);
            byte[] payload = body.toString().getBytes(StandardCharsets.UTF_8);

            URL regUrl = new URL("http://127.0.0.1:" + port + "/register");
            conn = (HttpURLConnection) regUrl.openConnection();
            conn.setRequestMethod("POST");
            conn.setConnectTimeout(1500);
            conn.setReadTimeout(1500);
            conn.setDoOutput(true);
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8");
            if (!nativeProxySecret.isEmpty()) {
                conn.setRequestProperty("X-Proxy-Secret", nativeProxySecret);
            }
            OutputStream os = conn.getOutputStream();
            os.write(payload);
            os.close();
            if (conn.getResponseCode() == 200) {
                String proxied = new String(readAll(conn.getInputStream()), StandardCharsets.UTF_8).trim();
                if (proxied.startsWith("http://127.0.0.1:")) {
                    return proxied;
                }
            }
        } catch (Throwable ignored) {
        } finally {
            if (conn != null) conn.disconnect();
        }
        return null;
    }

    private static void writeOptions(OutputStream out, boolean keepAlive) throws IOException {
        String resp = "HTTP/1.1 204 No Content\r\n"
                + "Access-Control-Allow-Origin: *\r\n"
                + "Access-Control-Allow-Methods: GET, POST, HEAD, OPTIONS\r\n"
                + "Access-Control-Allow-Headers: *\r\n"
                + "Content-Length: 0\r\n"
                + (keepAlive ? "Connection: keep-alive\r\n\r\n" : "Connection: close\r\n\r\n");
        out.write(resp.getBytes(StandardCharsets.ISO_8859_1));
        out.flush();
    }

    private static void writeSimple(OutputStream out, int status, String contentType,
                                    String body, boolean keepAlive)
            throws IOException {
        byte[] bytes = body == null ? new byte[0] : body.getBytes(StandardCharsets.UTF_8);
        String header = "HTTP/1.1 " + status + " " + reasonPhrase(status) + "\r\n"
                + "Content-Type: " + contentType + "\r\n"
                + "Content-Length: " + bytes.length + "\r\n"
                + "Access-Control-Allow-Origin: *\r\n"
                + (keepAlive ? "Connection: keep-alive\r\n\r\n" : "Connection: close\r\n\r\n");
        out.write(header.getBytes(StandardCharsets.ISO_8859_1));
        if (bytes.length > 0) {
            out.write(bytes);
        }
        out.flush();
    }

    static void parseQuery(String query, Map<String, String> out) {
        if (query == null || query.isEmpty()) return;
        int start = 0;
        int len = query.length();
        while (start <= len) {
            int amp = query.indexOf('&', start);
            String pair = amp < 0 ? query.substring(start) : query.substring(start, amp);
            if (!pair.isEmpty()) {
                int eq = pair.indexOf('=');
                if (eq < 0) {
                    out.put(decodeQueryComponent(pair), "");
                } else {
                    String k = decodeQueryComponent(pair.substring(0, eq));
                    String v = decodeQueryComponent(pair.substring(eq + 1));
                    out.put(k, v);
                }
            }
            if (amp < 0) break;
            start = amp + 1;
        }
    }

    private static String decodeQueryComponent(String s) {
        if (s == null || s.isEmpty()) return "";
        try {
            // 仅解码 %XX，不盲目把裸 '+' 替换为空格（部分插件直接把 base64 放 query 参数）
            if (s.indexOf('%') < 0) return s;
            String protectedPlus = s.replace("+", "%2B");
            return URLDecoder.decode(protectedPlus, "UTF-8");
        } catch (Exception e) {
            return s;
        }
    }

    private static String readLine(InputStream in) throws IOException {
        ByteArrayOutputStream buf = new ByteArrayOutputStream(128);
        int b;
        boolean any = false;
        while ((b = in.read()) != -1) {
            any = true;
            if (b == '\n') break;
            if (b != '\r') buf.write(b);
            if (buf.size() > 16384) break;
        }
        if (!any && buf.size() == 0) return null;
        return new String(buf.toByteArray(), StandardCharsets.ISO_8859_1);
    }

    private static byte[] readExact(InputStream in, int length) throws IOException {
        byte[] buf = new byte[length];
        int offset = 0;
        while (offset < length) {
            int n = in.read(buf, offset, length - offset);
            if (n < 0) break;
            offset += n;
        }
        if (offset == length) return buf;
        byte[] trimmed = new byte[offset];
        System.arraycopy(buf, 0, trimmed, 0, offset);
        return trimmed;
    }

    private static byte[] readAll(InputStream in) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] buf = new byte[8192];
        int n;
        while ((n = in.read(buf)) != -1) {
            out.write(buf, 0, n);
        }
        return out.toByteArray();
    }

    private static int parseIntSafe(String text, int def) {
        if (text == null || text.isEmpty()) return def;
        try {
            return Integer.parseInt(text.trim());
        } catch (Exception e) {
            return def;
        }
    }

    private static String reasonPhrase(int status) {
        switch (status) {
            case 200: return "OK";
            case 204: return "No Content";
            case 206: return "Partial Content";
            case 301: return "Moved Permanently";
            case 302: return "Found";
            case 304: return "Not Modified";
            case 307: return "Temporary Redirect";
            case 308: return "Permanent Redirect";
            case 400: return "Bad Request";
            case 403: return "Forbidden";
            case 404: return "Not Found";
            case 416: return "Range Not Satisfiable";
            case 500: return "Internal Server Error";
            case 503: return "Service Unavailable";
            default: return "OK";
        }
    }

    private static void closeQuietly(java.io.Closeable c) {
        if (c == null) return;
        try { c.close(); } catch (Exception ignored) { }
    }
}
