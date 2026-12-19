package android.graphics.drawable;

/** android shim 桩：LayerDrawable 占位（PanConfig 类加载依赖）。 */
public class LayerDrawable extends Drawable {
    private final Drawable[] layers;

    public LayerDrawable(Drawable[] layers) {
        this.layers = layers == null ? new Drawable[0] : layers;
    }

    public int getNumberOfLayers() { return layers.length; }

    public Drawable getDrawable(int index) {
        return index >= 0 && index < layers.length ? layers[index] : null;
    }

    public void setLayerInset(int index, int l, int t, int r, int b) { }
}
