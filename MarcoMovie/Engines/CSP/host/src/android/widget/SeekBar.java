package android.widget;
import android.content.Context;
import android.util.AttributeSet;
public class SeekBar extends ProgressBar {
    public interface OnSeekBarChangeListener {
        void onProgressChanged(SeekBar seekBar, int progress, boolean fromUser);
        void onStartTrackingTouch(SeekBar seekBar);
        void onStopTrackingTouch(SeekBar seekBar);
    }
    public SeekBar(Context c) { super(c); }
    public SeekBar(Context c, AttributeSet a) { super(c, a); }
    public void setOnSeekBarChangeListener(OnSeekBarChangeListener l) { }
}
