package android.os;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ThreadFactory;

/**
 * android shim：单线程 executor 降级。主 Looper 为全局单例；
 * prepare() 给当前线程绑一个 Looper（不真跑消息循环，Handler 直接投递 executor）。
 */
public final class Looper {
    private static final Looper MAIN = new Looper("main");
    private static final ThreadLocal<Looper> THREAD_LOCAL = new ThreadLocal<Looper>();

    final ScheduledExecutorService executor;
    private final Thread thread;

    private Looper(String name) {
        this.thread = Thread.currentThread();
        this.executor = Executors.newSingleThreadScheduledExecutor(new ThreadFactory() {
            @Override public Thread newThread(Runnable r) {
                Thread t = new Thread(r, "marcomovie-csp-looper-" + name);
                t.setDaemon(true);
                return t;
            }
        });
    }

    public static Looper getMainLooper() { return MAIN; }

    public static Looper myLooper() { return THREAD_LOCAL.get(); }

    public static void prepare() {
        if (THREAD_LOCAL.get() != null) {
            throw new RuntimeException("Only one Looper may be created per thread");
        }
        THREAD_LOCAL.set(new Looper(Thread.currentThread().getName()));
    }

    public static void prepareMainLooper() {
        THREAD_LOCAL.set(MAIN);
    }

    /** 降级：不阻塞跑循环（host 串行队列语义下消息已由 executor 执行）。 */
    public static void loop() {
        // no-op
    }

    public Thread getThread() { return thread; }

    public boolean isCurrentThread() {
        return Thread.currentThread() == thread;
    }

    public void quit() { }
    public void quitSafely() { }
}
