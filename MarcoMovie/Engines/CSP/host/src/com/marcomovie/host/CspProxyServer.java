package com.marcomovie.host;

import java.io.BufferedInputStream;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.LinkedBlockingQueue;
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

    private static final Object LOCK = new Object();
    private static volatile ServerSocket serverSocket;
    private static volatile int boundPort = -1;
    private static volatile ExecutorService workers;
    private static final AtomicInteger WORKER_SEQ = new AtomicInteger(0);

    private CspProxyServer() { }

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
                    new ThreadPoolExecutor.CallerRunsPolicy());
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
                pool.execute(new Runnable() {
                    @Override public void run() {
                        handleClient(client);
                    }
                });
            } catch (IOException e) {
                if (!ss.isClosed()) {
                    System.err.println("W/CspProxyServer: accept error: " + e);
                }
            }
        }
    }

    private static void handleClient(Socket socket) {
        try {
            socket.setSoTimeout(30000);
            socket.setTcpNoDelay(true);
            InputStream rawIn = new BufferedInputStream(socket.getInputStream(), 8192);
            OutputStream out = socket.getOutputStream();

            String requestLine = readLine(rawIn);
            if (requestLine == null || requestLine.isEmpty()) {
                return;
            }
            String[] parts = requestLine.split(" ");
            if (parts.length < 2) {
                writeSimple(out, 400, "text/plain; charset=utf-8", "bad request");
                return;
            }
            String method = parts[0].toUpperCase(Locale.ROOT);
            String target = parts[1];

            LinkedHashMap<String, String> reqHeaders = new LinkedHashMap<String, String>();
            int headerBytes = requestLine.length();
            while (true) {
                String line = readLine(rawIn);
                if (line == null || line.isEmpty()) break;
                headerBytes += line.length() + 2;
                if (headerBytes > MAX_HEADER_BYTES) {
                    writeSimple(out, 431, "text/plain; charset=utf-8", "headers too large");
                    return;
                }
                int colon = line.indexOf(':');
                if (colon > 0) {
                    String name = line.substring(0, colon).trim().toLowerCase(Locale.ROOT);
                    String val = line.substring(colon + 1).trim();
                    reqHeaders.put(name, val);
                }
            }

            if ("OPTIONS".equals(method)) {
                writeOptions(out);
                return;
            }

            // 解析 path 与 query
            String path = target;
            String query = "";
            int qIdx = target.indexOf('?');
            if (qIdx >= 0) {
                path = target.substring(0, qIdx);
                query = target.substring(qIdx + 1);
            }

            // 心跳快速通道：零反射/零锁，直接返回 "ok"
            LinkedHashMap<String, String> params = new LinkedHashMap<String, String>();
            // 先塞 HTTP 请求头（小写键，对齐 CatVod / FongMi 代理契约）
            for (Map.Entry<String, String> h : reqHeaders.entrySet()) {
                params.put(h.getKey(), h.getValue());
            }
            // 再覆盖 query 参数（query 优先于请求头同名字段）
            parseQuery(query, params);
            if ("ck".equals(params.get("do"))) {
                writeSimple(out, 200, "text/plain; charset=utf-8", "ok");
                return;
            }

            // 读取可选 POST 小请求体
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

            // 兼容 /proxy/<subpath> 形态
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
                writeSimple(out, 404, "text/plain; charset=utf-8", "not found");
                return;
            }

            Object[] result;
            try {
                result = SpiderHost.invokeProxy(params);
            } catch (Throwable t) {
                System.err.println("W/CspProxyServer: proxy error do="
                        + params.get("do") + ": " + t);
                writeSimple(out, 500, "text/plain; charset=utf-8",
                        "proxy error: " + t.getMessage());
                return;
            }

            if (result == null || result.length == 0) {
                writeSimple(out, 404, "text/plain; charset=utf-8", "proxy not handled");
                return;
            }

            writeProxyResult(out, "HEAD".equals(method), result);
        } catch (SocketTimeoutException ignored) {
            // 客户端超时关闭，安静退出
        } catch (IOException ignored) {
            // 客户端提前断开（播放器拖动/切集很常见），安静退出
        } catch (Throwable t) {
            System.err.println("W/CspProxyServer: unexpected error: " + t);
        } finally {
            closeQuietly(socket);
        }
    }

    private static void writeProxyResult(OutputStream out, boolean headOnly, Object[] result)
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
                mime = "text/plain; charset=utf-8";
            } else if (fixedBytes != null && fixedBytes.length > 0 && fixedBytes.length < 4096) {
                String maybeUrl = new String(fixedBytes, StandardCharsets.UTF_8).trim();
                if (maybeUrl.startsWith("http://") || maybeUrl.startsWith("https://")) {
                    headers.put("Location", maybeUrl);
                }
            }
        }

        if (!hasContentType && !mime.isEmpty()) {
            headers.put("Content-Type", mime);
        }
        if (!hasContentLength) {
            if (fixedBytes != null) {
                headers.put("Content-Length", String.valueOf(fixedBytes.length));
            } else if (stream == null) {
                headers.put("Content-Length", "0");
            }
        }

        StringBuilder sb = new StringBuilder(256);
        sb.append("HTTP/1.1 ").append(status).append(' ').append(reasonPhrase(status)).append("\r\n");
        sb.append("Connection: close\r\n");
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
                    byte[] buf = new byte[16384];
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
    }

    private static void writeOptions(OutputStream out) throws IOException {
        String resp = "HTTP/1.1 204 No Content\r\n"
                + "Access-Control-Allow-Origin: *\r\n"
                + "Access-Control-Allow-Methods: GET, POST, HEAD, OPTIONS\r\n"
                + "Access-Control-Allow-Headers: *\r\n"
                + "Content-Length: 0\r\n"
                + "Connection: close\r\n\r\n";
        out.write(resp.getBytes(StandardCharsets.ISO_8859_1));
        out.flush();
    }

    private static void writeSimple(OutputStream out, int status, String contentType, String body)
            throws IOException {
        byte[] bytes = body == null ? new byte[0] : body.getBytes(StandardCharsets.UTF_8);
        String header = "HTTP/1.1 " + status + " " + reasonPhrase(status) + "\r\n"
                + "Content-Type: " + contentType + "\r\n"
                + "Content-Length: " + bytes.length + "\r\n"
                + "Access-Control-Allow-Origin: *\r\n"
                + "Connection: close\r\n\r\n";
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
            default: return "OK";
        }
    }

    private static void closeQuietly(java.io.Closeable c) {
        if (c == null) return;
        try { c.close(); } catch (Exception ignored) { }
    }
}
