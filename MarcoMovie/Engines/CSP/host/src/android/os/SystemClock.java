package android.os;

/** android shim。 */
public final class SystemClock {
    private static final long START = System.currentTimeMillis();

    private SystemClock() { }

    public static long uptimeMillis() {
        return System.currentTimeMillis() - START;
    }

    public static long elapsedRealtime() {
        return uptimeMillis();
    }

    public static long currentThreadTimeMillis() {
        return uptimeMillis();
    }

    public static void sleep(long ms) {
        try { Thread.sleep(ms); } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }
}
