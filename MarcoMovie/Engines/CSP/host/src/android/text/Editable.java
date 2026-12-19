package android.text;
public interface Editable extends CharSequence, Appendable {
    Editable replace(int st, int en, CharSequence source);
    Editable insert(int where, CharSequence text);
    Editable delete(int st, int en);
    void clear();
}
