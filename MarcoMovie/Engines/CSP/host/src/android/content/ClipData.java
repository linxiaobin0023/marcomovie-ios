package android.content;
public class ClipData {
    private final CharSequence text;
    public ClipData(CharSequence text) { this.text = text; }
    public static ClipData newPlainText(CharSequence label, CharSequence text) { return new ClipData(text); }
    public CharSequence getText() { return text; }
}
