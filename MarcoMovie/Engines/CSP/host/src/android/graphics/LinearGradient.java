package android.graphics;
/** android shim 桩：线性渐变占位（王二小插件类加载暴露）。 */
public class LinearGradient extends Shader {
    public LinearGradient(float x0, float y0, float x1, float y1,
                          int color0, int color1, TileMode tile) { }
    public LinearGradient(float x0, float y0, float x1, float y1,
                          int[] colors, float[] positions, TileMode tile) { }
    public LinearGradient(float x0, float y0, float x1, float y1,
                          long color0, long color1, TileMode tile) { }
}
