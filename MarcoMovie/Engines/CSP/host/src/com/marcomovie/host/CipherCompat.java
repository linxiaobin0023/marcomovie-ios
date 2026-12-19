package com.marcomovie.host;

import java.security.NoSuchAlgorithmException;
import javax.crypto.Cipher;
import javax.crypto.NoSuchPaddingException;

/** Android 插件的 JCE 兼容入口（移植 Codex 269c299）。密钥、IV、填充校验全部由原 Cipher 执行。 */
public final class CipherCompat {
    private CipherCompat() { }

    public static Cipher getInstance(String transformation)
            throws NoSuchAlgorithmException, NoSuchPaddingException {
        try {
            return Cipher.getInstance(transformation);
        } catch (NoSuchAlgorithmException | NoSuchPaddingException unsupported) {
            // AES 的块长固定为 16 字节，SunJCE 的 PKCS5Padding 对 AES 使用同一填充规则。
            if ("AES/CBC/PKCS7Padding".equalsIgnoreCase(transformation)) {
                return Cipher.getInstance("AES/CBC/PKCS5Padding");
            }
            if ("AES/ECB/PKCS7Padding".equalsIgnoreCase(transformation)) {
                return Cipher.getInstance("AES/ECB/PKCS5Padding");
            }
            throw unsupported;
        }
    }
}
