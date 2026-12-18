package android.os;

/** android shim。 */
public final class Message {
    public int what;
    public int arg1;
    public int arg2;
    public Object obj;
    Runnable callback;
    Handler target;

    public Message() { }

    public static Message obtain() { return new Message(); }

    public static Message obtain(Handler h) {
        Message m = new Message();
        m.target = h;
        return m;
    }

    public static Message obtain(Handler h, int what) {
        Message m = obtain(h);
        m.what = what;
        return m;
    }

    public static Message obtain(Handler h, int what, Object obj) {
        Message m = obtain(h, what);
        m.obj = obj;
        return m;
    }

    public static Message obtain(Handler h, int what, int arg1, int arg2) {
        Message m = obtain(h, what);
        m.arg1 = arg1;
        m.arg2 = arg2;
        return m;
    }

    public static Message obtain(Handler h, Runnable callback) {
        Message m = obtain(h);
        m.callback = callback;
        return m;
    }

    public Bundle getData() {
        if (data == null) data = new Bundle();
        return data;
    }

    public void setData(Bundle data) { this.data = data; }

    private Bundle data;

    public Handler getTarget() { return target; }

    public void sendToTarget() {
        if (target != null) target.sendMessage(this);
    }

    public void recycle() { }
}
