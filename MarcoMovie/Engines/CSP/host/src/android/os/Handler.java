package android.os;

import java.util.concurrent.TimeUnit;

/**
 * android shim：post/postDelayed/sendMessage 转 Looper 的单线程 executor。
 * handleMessage 为可重写回调（插件子类化 Handler 的常见用法）。
 */
public class Handler {
    public interface Callback {
        boolean handleMessage(Message msg);
    }

    private final Looper looper;
    private final Callback callback;

    public Handler() {
        Looper l = Looper.myLooper();
        this.looper = l != null ? l : Looper.getMainLooper();
        this.callback = null;
    }

    public Handler(Callback callback) {
        Looper l = Looper.myLooper();
        this.looper = l != null ? l : Looper.getMainLooper();
        this.callback = callback;
    }

    public Handler(Looper looper) {
        this.looper = looper != null ? looper : Looper.getMainLooper();
        this.callback = null;
    }

    public Handler(Looper looper, Callback callback) {
        this.looper = looper != null ? looper : Looper.getMainLooper();
        this.callback = callback;
    }

    public Looper getLooper() { return looper; }

    public void handleMessage(Message msg) { }

    public final Message obtainMessage() {
        return Message.obtain(this);
    }

    public final Message obtainMessage(int what) {
        return Message.obtain(this, what);
    }

    public final Message obtainMessage(int what, Object obj) {
        return Message.obtain(this, what, obj);
    }

    public final Message obtainMessage(int what, int arg1, int arg2) {
        return Message.obtain(this, what, arg1, arg2);
    }

    public final boolean post(Runnable r) {
        looper.executor.execute(wrap(r));
        return true;
    }

    public final boolean postDelayed(Runnable r, long delayMillis) {
        looper.executor.schedule(wrap(r), Math.max(0, delayMillis),
                TimeUnit.MILLISECONDS);
        return true;
    }

    public final boolean postAtTime(Runnable r, long uptimeMillis) {
        long delay = uptimeMillis - SystemClock.uptimeMillis();
        return postDelayed(r, delay);
    }

    public boolean sendMessage(Message msg) {
        return sendMessageDelayed(msg, 0);
    }

    public boolean sendEmptyMessage(int what) {
        return sendMessage(obtainMessage(what));
    }

    public boolean sendEmptyMessageDelayed(int what, long delayMillis) {
        return sendMessageDelayed(obtainMessage(what), delayMillis);
    }

    public boolean sendMessageDelayed(Message msg, long delayMillis) {
        msg.target = this;
        final Message m = msg;
        looper.executor.schedule(wrap(new Runnable() {
            @Override public void run() { dispatchMessage(m); }
        }), Math.max(0, delayMillis), TimeUnit.MILLISECONDS);
        return true;
    }

    public void dispatchMessage(Message msg) {
        if (msg.callback != null) {
            msg.callback.run();
        } else if (callback != null && callback.handleMessage(msg)) {
            // consumed
        } else {
            handleMessage(msg);
        }
    }

    public final void removeCallbacks(Runnable r) { }
    public final void removeCallbacksAndMessages(Object token) { }
    public final void removeMessages(int what) { }
    public final boolean hasMessages(int what) { return false; }

    private static Runnable wrap(final Runnable r) {
        return new Runnable() {
            @Override public void run() {
                try {
                    r.run();
                } catch (Throwable t) {
                    System.err.println("E/Handler: uncaught in posted runnable: " + t);
                }
            }
        };
    }
}
