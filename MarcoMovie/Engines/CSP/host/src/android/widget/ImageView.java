package android.widget;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.drawable.Drawable;
import android.util.AttributeSet;
import android.view.View;
/** android shim 桩。 */
public class ImageView extends View {
    public enum ScaleType { MATRIX, FIT_XY, FIT_START, FIT_CENTER, FIT_END, CENTER, CENTER_CROP, CENTER_INSIDE }
    public ImageView(Context context) { super(context); }
    public ImageView(Context context, AttributeSet attrs) { super(context, attrs); }
    public void setImageBitmap(Bitmap bm) { }
    public void setImageDrawable(Drawable drawable) { }
    public void setImageResource(int resId) { }
    public void setScaleType(ScaleType scaleType) { }
}
