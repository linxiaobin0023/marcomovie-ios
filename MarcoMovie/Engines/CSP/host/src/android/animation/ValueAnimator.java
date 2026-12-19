package android.animation;
public class ValueAnimator {
    public interface AnimatorUpdateListener { void onAnimationUpdate(ValueAnimator animation); }
    private Object animatedValue = Float.valueOf(0f);
    public static ValueAnimator ofFloat(float... values) { return new ValueAnimator(); }
    public static ValueAnimator ofInt(int... values) { return new ValueAnimator(); }
    public ValueAnimator setDuration(long d) { return this; }
    public void setInterpolator(TimeInterpolator i) { }
    public void addUpdateListener(AnimatorUpdateListener l) { }
    public Object getAnimatedValue() { return animatedValue; }
    public void start() { }
    public void cancel() { }
}
