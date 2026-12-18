package android.view;
/** android shim 桩。 */
public interface WindowManager {
    class LayoutParams extends ViewGroup.MarginLayoutParams {
        public static final int TYPE_APPLICATION = 2;
        public static final int TYPE_APPLICATION_OVERLAY = 2038;
        public static final int FLAG_NOT_FOCUSABLE = 8;
        public static final int FLAG_NOT_TOUCHABLE = 16;
        public static final int FLAG_KEEP_SCREEN_ON = 128;
        public int type, flags, format, gravity, x, y;
        public float alpha = 1.0f;
        public LayoutParams() { super(WRAP_CONTENT, WRAP_CONTENT); }
        public LayoutParams(int w, int h, int type, int flags, int format) {
            super(w, h); this.type=type; this.flags=flags; this.format=format;
        }
    }
    void addView(View view, ViewGroup.LayoutParams params);
    void removeView(View view);
    void updateViewLayout(View view, ViewGroup.LayoutParams params);
    Display getDefaultDisplay();
}
