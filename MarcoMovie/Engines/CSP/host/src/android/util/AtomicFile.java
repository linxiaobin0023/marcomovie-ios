package android.util;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileNotFoundException;
import java.io.FileOutputStream;
import java.io.IOException;

public class AtomicFile {
    private final File mBaseName;
    private final File mNewName;
    private final File mLegacyBackupName;

    public AtomicFile(File baseName) {
        mBaseName = baseName;
        mNewName = new File(baseName.getPath() + ".new");
        mLegacyBackupName = new File(baseName.getPath() + ".bak");
    }

    public File getBaseFile() {
        return mBaseName;
    }

    public void delete() {
        mBaseName.delete();
        mNewName.delete();
        mLegacyBackupName.delete();
    }

    public FileOutputStream startWrite() throws IOException {
        if (mLegacyBackupName.exists()) {
            rename(mLegacyBackupName, mBaseName);
        }
        File parent = mNewName.getParentFile();
        if (parent != null && !parent.exists()) {
            parent.mkdirs();
        }
        return new FileOutputStream(mNewName);
    }

    public void finishWrite(FileOutputStream str) {
        if (str == null) return;
        try {
            str.getFD().sync();
        } catch (IOException ignored) { }
        try {
            str.close();
        } catch (IOException ignored) { }
        rename(mNewName, mBaseName);
    }

    public void failWrite(FileOutputStream str) {
        if (str == null) return;
        try {
            str.close();
        } catch (IOException ignored) { }
        mNewName.delete();
    }

    public FileInputStream openRead() throws FileNotFoundException {
        if (mLegacyBackupName.exists()) {
            rename(mLegacyBackupName, mBaseName);
        }
        return new FileInputStream(mBaseName);
    }

    public byte[] readFully() throws IOException {
        FileInputStream stream = openRead();
        try {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[4096];
            int n;
            while ((n = stream.read(buf)) >= 0) {
                if (n > 0) out.write(buf, 0, n);
            }
            return out.toByteArray();
        } finally {
            stream.close();
        }
    }

    private static void rename(File source, File target) {
        if (target.exists()) target.delete();
        source.renameTo(target);
    }
}
