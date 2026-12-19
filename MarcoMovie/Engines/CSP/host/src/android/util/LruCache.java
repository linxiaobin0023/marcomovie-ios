package android.util;
import java.util.LinkedHashMap;
import java.util.Map;
public class LruCache<K, V> {
    private final LinkedHashMap<K, V> map;
    private final int maxSize;
    public LruCache(int maxSize) {
        this.maxSize = Math.max(1, maxSize);
        this.map = new LinkedHashMap<K, V>(16, 0.75f, true);
    }
    public final synchronized V get(K key) { return map.get(key); }
    public final synchronized V put(K key, V value) {
        V prev = map.put(key, value);
        trimToSize(maxSize);
        return prev;
    }
    public final synchronized V remove(K key) { return map.remove(key); }
    public final synchronized void evictAll() { map.clear(); }
    public final synchronized int size() { return map.size(); }
    protected int sizeOf(K key, V value) { return 1; }
    public void trimToSize(int max) {
        while (map.size() > max) {
            Map.Entry<K, V> eldest = map.entrySet().iterator().next();
            map.remove(eldest.getKey());
        }
    }
}
