package android.graphics;

/** android shim 桩：Shader 占位（PanConfig 类加载依赖）。 */
public class Shader {
    public enum TileMode { CLAMP, REPEAT, MIRROR, DECAL }
    public void setLocalMatrix(Matrix localM) { }
    public boolean getLocalMatrix(Matrix localM) { return false; }
}
