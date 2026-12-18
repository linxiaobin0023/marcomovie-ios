package android.net;

import java.io.File;
import java.io.UnsupportedEncodingException;
import java.net.URLDecoder;
import java.net.URLEncoder;
import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;

/** android shim：URI 解析子集（手写宽容解析，不依赖 java.net.URI 的严格性）。 */
public class Uri implements Comparable<Uri> {
    private final String raw;
    private final String scheme;
    private final String authority;
    private final String host;
    private final int port;
    private final String path;
    private final String query;
    private final String fragment;

    private Uri(String raw) {
        this.raw = raw == null ? "" : raw;
        String rest = this.raw;
        String frag = null;
        int hash = rest.indexOf('#');
        if (hash >= 0) {
            frag = rest.substring(hash + 1);
            rest = rest.substring(0, hash);
        }
        String q = null;
        int qm = rest.indexOf('?');
        if (qm >= 0) {
            q = rest.substring(qm + 1);
            rest = rest.substring(0, qm);
        }
        String sch = null;
        int colon = rest.indexOf(':');
        if (colon > 0 && rest.substring(0, colon).matches("[a-zA-Z][a-zA-Z0-9+.-]*")) {
            sch = rest.substring(0, colon).toLowerCase();
            rest = rest.substring(colon + 1);
        }
        String auth = null, h = null, p = rest;
        int prt = -1;
        if (rest.startsWith("//")) {
            int slash = rest.indexOf('/', 2);
            auth = slash < 0 ? rest.substring(2) : rest.substring(2, slash);
            p = slash < 0 ? "" : rest.substring(slash);
            String hostPort = auth;
            int at = hostPort.lastIndexOf('@');
            if (at >= 0) hostPort = hostPort.substring(at + 1);
            if (hostPort.startsWith("[")) {
                int close = hostPort.indexOf(']');
                h = close < 0 ? hostPort : hostPort.substring(1, close);
                if (close >= 0 && close + 1 < hostPort.length()
                        && hostPort.charAt(close + 1) == ':') {
                    prt = parsePort(hostPort.substring(close + 2));
                }
            } else {
                int c = hostPort.lastIndexOf(':');
                if (c >= 0) {
                    h = hostPort.substring(0, c);
                    prt = parsePort(hostPort.substring(c + 1));
                } else {
                    h = hostPort;
                }
            }
        }
        this.scheme = sch;
        this.authority = auth;
        this.host = h;
        this.port = prt;
        this.path = p;
        this.query = q;
        this.fragment = frag;
    }

    private static int parsePort(String s) {
        try { return Integer.parseInt(s); } catch (Exception e) { return -1; }
    }

    public static Uri parse(String uriString) {
        if (uriString == null) throw new NullPointerException("uriString");
        return new Uri(uriString);
    }

    public static Uri fromFile(File file) {
        return new Uri("file://" + file.getAbsolutePath());
    }

    public String getScheme() { return scheme; }
    public String getAuthority() { return authority; }
    public String getHost() { return host; }
    public int getPort() { return port; }
    public String getPath() { return decode(path); }
    public String getEncodedPath() { return path; }
    public String getQuery() { return query == null ? null : decode(query); }
    public String getEncodedQuery() { return query; }
    public String getFragment() { return fragment == null ? null : decode(fragment); }
    public String getEncodedFragment() { return fragment; }

    public boolean isAbsolute() { return scheme != null; }
    public boolean isRelative() { return scheme == null; }
    public boolean isOpaque() {
        return scheme != null && authority == null && !path.startsWith("/");
    }
    public boolean isHierarchical() { return !isOpaque(); }

    public String getLastPathSegment() {
        List<String> segments = getPathSegments();
        return segments.isEmpty() ? null : segments.get(segments.size() - 1);
    }

    public List<String> getPathSegments() {
        List<String> out = new ArrayList<String>();
        if (path == null || path.isEmpty()) return out;
        for (String seg : path.split("/")) {
            if (!seg.isEmpty()) out.add(decode(seg));
        }
        return out;
    }

    public String getQueryParameter(String key) {
        if (query == null) return null;
        for (String pair : query.split("&")) {
            int eq = pair.indexOf('=');
            String k = eq < 0 ? pair : pair.substring(0, eq);
            if (decode(k).equals(key)) {
                return eq < 0 ? "" : decode(pair.substring(eq + 1));
            }
        }
        return null;
    }

    public Set<String> getQueryParameterNames() {
        Set<String> out = new LinkedHashSet<String>();
        if (query == null) return out;
        for (String pair : query.split("&")) {
            int eq = pair.indexOf('=');
            out.add(decode(eq < 0 ? pair : pair.substring(0, eq)));
        }
        return out;
    }

    public List<String> getQueryParameters(String key) {
        List<String> out = new ArrayList<String>();
        if (query == null) return out;
        for (String pair : query.split("&")) {
            int eq = pair.indexOf('=');
            if (decode(eq < 0 ? pair : pair.substring(0, eq)).equals(key)) {
                out.add(eq < 0 ? "" : decode(pair.substring(eq + 1)));
            }
        }
        return out;
    }

    public Builder buildUpon() {
        Builder b = new Builder();
        b.scheme = scheme;
        b.authority = authority;
        b.path = path;
        b.query = query;
        b.fragment = fragment;
        return b;
    }

    public static String encode(String s) { return encode(s, null); }

    public static String encode(String s, String allow) {
        try {
            String encoded = URLEncoder.encode(s, "UTF-8")
                    .replace("+", "%20").replace("*", "%2A").replace("%7E", "~");
            return encoded;
        } catch (UnsupportedEncodingException e) {
            throw new RuntimeException(e);
        }
    }

    public static String decode(String s) {
        if (s == null) return null;
        try {
            return URLDecoder.decode(s.replace("+", "%2B"), "UTF-8");
        } catch (Exception e) {
            return s;
        }
    }

    @Override public String toString() { return raw; }

    @Override public boolean equals(Object o) {
        return o instanceof Uri && raw.equals(((Uri) o).raw);
    }

    @Override public int hashCode() { return raw.hashCode(); }

    @Override public int compareTo(Uri other) { return raw.compareTo(other.raw); }

    public static final class Builder {
        private String scheme;
        private String authority;
        private String path = "";
        private String query;
        private String fragment;

        public Builder scheme(String scheme) { this.scheme = scheme; return this; }
        public Builder authority(String authority) { this.authority = authority; return this; }
        public Builder path(String path) { this.path = path == null ? "" : path; return this; }

        public Builder appendPath(String segment) {
            if (!path.endsWith("/")) path += "/";
            path += encode(segment);
            return this;
        }

        public Builder appendEncodedPath(String segment) {
            if (!path.endsWith("/")) path += "/";
            path += segment;
            return this;
        }

        public Builder query(String query) { this.query = query; return this; }

        public Builder appendQueryParameter(String key, String value) {
            String pair = encode(key) + "=" + encode(value);
            query = query == null || query.isEmpty() ? pair : query + "&" + pair;
            return this;
        }

        public Builder fragment(String fragment) { this.fragment = fragment; return this; }

        public Uri build() {
            StringBuilder sb = new StringBuilder();
            if (scheme != null) sb.append(scheme).append(':');
            if (authority != null) sb.append("//").append(authority);
            sb.append(path);
            if (query != null) sb.append('?').append(query);
            if (fragment != null) sb.append('#').append(fragment);
            return new Uri(sb.toString());
        }
    }
}
