package android.widget;

import android.content.Context;

/** SP360 播放分支在链接时引用此控件，实际需要输入框的插件明确降级。 */
public class EditText extends TextView {
    public EditText(Context context) {
        super(context);
        throw new UnsupportedOperationException("CSP 不支持 Android EditText 交互");
    }
}
