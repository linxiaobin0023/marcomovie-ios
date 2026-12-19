package android.graphics.drawable;

/** android shim 桩：StateListDrawable 占位（王二小 PanConfig 类加载依赖）。 */
public class StateListDrawable extends Drawable {
    public void addState(int[] stateSet, Drawable drawable) { }
    public boolean setState(int[] stateSet) { return false; }
    public int[] getState() { return new int[0]; }
    public Drawable getCurrent() { return this; }
}
