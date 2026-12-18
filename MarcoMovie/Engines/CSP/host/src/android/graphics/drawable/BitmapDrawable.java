package android.graphics.drawable;
import android.content.res.Resources;
import android.graphics.Bitmap;
/** android shim 桩。 */
public class BitmapDrawable extends Drawable {
    private final Bitmap bitmap;
    public BitmapDrawable() { bitmap = null; }
    public BitmapDrawable(Bitmap bitmap) { this.bitmap = bitmap; }
    public BitmapDrawable(Resources res, Bitmap bitmap) { this.bitmap = bitmap; }
    public Bitmap getBitmap() { return bitmap; }
}
