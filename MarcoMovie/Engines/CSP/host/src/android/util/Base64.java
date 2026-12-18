package android.util;

import java.nio.charset.StandardCharsets;

/** android shim：转 java.util.Base64，注意 NO_WRAP/URL_SAFE/NO_PADDING 标志。 */
public final class Base64 {
    public static final int DEFAULT = 0;
    public static final int NO_PADDING = 1;
    public static final int NO_WRAP = 2;
    public static final int CRLF = 4;
    public static final int URL_SAFE = 8;
    public static final int NO_CLOSE = 16;

    private Base64() { }

    private static java.util.Base64.Encoder encoder(int flags) {
        java.util.Base64.Encoder enc = (flags & URL_SAFE) != 0
                ? java.util.Base64.getUrlEncoder()
                : ((flags & NO_WRAP) != 0
                        ? java.util.Base64.getEncoder()
                        : java.util.Base64.getMimeEncoder());
        if ((flags & NO_PADDING) != 0) enc = enc.withoutPadding();
        return enc;
    }

    private static java.util.Base64.Decoder decoder(int flags) {
        return (flags & URL_SAFE) != 0
                ? java.util.Base64.getUrlDecoder()
                : java.util.Base64.getMimeDecoder();
    }

    public static byte[] encode(byte[] input, int flags) {
        return encoder(flags).encode(input);
    }

    public static byte[] encode(byte[] input, int offset, int len, int flags) {
        byte[] slice = new byte[len];
        System.arraycopy(input, offset, slice, 0, len);
        return encode(slice, flags);
    }

    public static String encodeToString(byte[] input, int flags) {
        return encoder(flags).encodeToString(input);
    }

    public static String encodeToString(byte[] input, int offset, int len, int flags) {
        byte[] slice = new byte[len];
        System.arraycopy(input, offset, slice, 0, len);
        return encodeToString(slice, flags);
    }

    public static byte[] decode(String str, int flags) {
        return decoder(flags).decode(str.getBytes(StandardCharsets.US_ASCII));
    }

    public static byte[] decode(byte[] input, int flags) {
        return decoder(flags).decode(input);
    }

    public static byte[] decode(byte[] input, int offset, int len, int flags) {
        byte[] slice = new byte[len];
        System.arraycopy(input, offset, slice, 0, len);
        return decode(slice, flags);
    }
}
