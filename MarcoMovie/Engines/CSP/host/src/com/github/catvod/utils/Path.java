package com.github.catvod.utils;

import android.os.Environment;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;

/**
 * CatVod 契约层：目录映射沙盒 csp 目录
 * （marcomovie.csp.workdir 系统属性，SpiderHost.configure 注入）。
 */
public class Path {

    public static File root() {
        return Environment.getDataDirectory();
    }

    public static File files() {
        File dir = new File(root(), "files");
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    public static File cache() {
        File dir = new File(root(), "cache");
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    public static File file(String name) {
        return new File(files(), name);
    }

    public static File cache(String name) {
        return new File(cache(), name);
    }

    public static boolean exist(File file) {
        return file != null && file.exists();
    }

    public static boolean exist(String path) {
        return path != null && new File(path).exists();
    }

    public static String read(File file) {
        byte[] bytes = readBytes(file);
        return bytes == null ? "" : new String(bytes, StandardCharsets.UTF_8);
    }

    public static byte[] readBytes(File file) {
        if (file == null || !file.isFile()) return null;
        try {
            InputStream in = new FileInputStream(file);
            try {
                ByteArrayOutputStream out = new ByteArrayOutputStream();
                byte[] buffer = new byte[8192];
                int len;
                while ((len = in.read(buffer)) != -1) out.write(buffer, 0, len);
                return out.toByteArray();
            } finally {
                in.close();
            }
        } catch (IOException e) {
            return null;
        }
    }

    public static void write(File file, String text) {
        write(file, text == null ? new byte[0]
                : text.getBytes(StandardCharsets.UTF_8));
    }

    public static void write(File file, byte[] bytes) {
        try {
            File parent = file.getParentFile();
            if (parent != null && !parent.exists()) parent.mkdirs();
            FileOutputStream out = new FileOutputStream(file);
            try {
                out.write(bytes);
            } finally {
                out.close();
            }
        } catch (IOException e) {
            // 契约层静默失败（安卓端同语义），日志由调用方感知文件缺失
            System.err.println("W/Path: write failed " + file + ": " + e);
        }
    }

    public static void clear(File file) {
        if (file == null || !file.exists()) return;
        if (file.isDirectory()) {
            File[] children = file.listFiles();
            if (children != null) {
                for (File child : children) clear(child);
            }
        }
        file.delete();
    }
}
