package android.content.pm;

/** android shim：签名占位（Init.c 签名校验读 toByteArray，空签名走正常分支）。 */
public class Signature {
    private final byte[] bytes;

    public Signature(byte[] bytes) {
        this.bytes = bytes == null ? new byte[0] : bytes.clone();
    }

    public Signature(String text) {
        this.bytes = text == null ? new byte[0] : text.getBytes();
    }

    public byte[] toByteArray() {
        return bytes.clone();
    }

    @Override public String toString() {
        return new String(bytes);
    }
}
