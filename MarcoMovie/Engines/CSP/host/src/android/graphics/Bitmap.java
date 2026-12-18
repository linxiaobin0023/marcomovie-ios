package android.graphics;
import java.io.OutputStream;
/** android shim 桩：位图占位（不持有真实像素）。 */
public class Bitmap {
    public enum Config { ALPHA_8, RGB_565, ARGB_4444, ARGB_8888, RGBA_F16, HARDWARE }
    public enum CompressFormat { JPEG, PNG, WEBP }
    private final int width, height;
    public Bitmap(int w, int h) { width=w; height=h; }
    public static Bitmap createBitmap(int w, int h, Config c) { return new Bitmap(w, h); }
    public static Bitmap createBitmap(Bitmap src, int x, int y, int w, int h) { return new Bitmap(w, h); }
    public static Bitmap createScaledBitmap(Bitmap src, int w, int h, boolean filter) { return new Bitmap(w, h); }
    public int getWidth() { return width; }
    public int getHeight() { return height; }
    public Config getConfig() { return Config.ARGB_8888; }
    public boolean compress(CompressFormat f, int q, OutputStream out) { return false; }
    public void recycle() { }
    public boolean isRecycled() { return false; }
}
