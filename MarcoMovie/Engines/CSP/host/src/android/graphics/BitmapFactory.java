package android.graphics;
import java.io.InputStream;
/** android shim 桩：解码返回占位位图。 */
public class BitmapFactory {
    public static class Options {
        public boolean inJustDecodeBounds;
        public int outWidth, outHeight;
        public String outMimeType;
        public int inSampleSize = 1;
    }
    public static Bitmap decodeByteArray(byte[] data, int offset, int length) { return new Bitmap(1, 1); }
    public static Bitmap decodeStream(InputStream is) { return new Bitmap(1, 1); }
    public static Bitmap decodeFile(String path) { return new Bitmap(1, 1); }
    public static Bitmap decodeResource(android.content.res.Resources res, int id) { return new Bitmap(1, 1); }
}
