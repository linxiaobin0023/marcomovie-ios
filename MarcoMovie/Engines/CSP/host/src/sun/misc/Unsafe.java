package sun.misc;

import java.lang.reflect.Field;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.util.concurrent.ConcurrentHashMap;

/**
 * sun.misc.Unsafe 精简 shim（反射委托 jdk.internal.misc.Unsafe）。
 *
 * iOS 镜像只有 java.base；此前从构建 JDK 17 的 jdk.unsupported
 * jmod 提取 sun.misc 类合并进 host.jar，但 iOS 快照是 JDK 27
 * （class major 71），内部字段已变更（ARRAY_BOOLEAN_BASE_OFFSET
 * 等被移除），homeContent 抛 NoSuchFieldError（2026-12-19
 * 模拟器实测）。本 shim 只依赖反射：方法名双时代回退
 * （getObject/getReference 等），版本无关。
 * 需 JvmBridge 的 --add-exports/--add-opens
 * java.base/jdk.internal.misc=ALL-UNNAMED。
 */
public final class Unsafe {
    public static final int INVALID_FIELD_OFFSET = -1;
    // 数组基址/步长：由内部 Unsafe 实测填充，缺失时给 arm64 常见值
    public static final int ARRAY_BOOLEAN_BASE_OFFSET = arrayBase(boolean[].class, 16);
    public static final int ARRAY_BYTE_BASE_OFFSET = arrayBase(byte[].class, 16);
    public static final int ARRAY_SHORT_BASE_OFFSET = arrayBase(short[].class, 16);
    public static final int ARRAY_CHAR_BASE_OFFSET = arrayBase(char[].class, 16);
    public static final int ARRAY_INT_BASE_OFFSET = arrayBase(int[].class, 16);
    public static final int ARRAY_LONG_BASE_OFFSET = arrayBase(long[].class, 16);
    public static final int ARRAY_FLOAT_BASE_OFFSET = arrayBase(float[].class, 16);
    public static final int ARRAY_DOUBLE_BASE_OFFSET = arrayBase(double[].class, 16);
    public static final int ARRAY_OBJECT_BASE_OFFSET = arrayBase(Object[].class, 16);
    public static final int ARRAY_BOOLEAN_INDEX_SCALE = arrayScale(boolean[].class, 1);
    public static final int ARRAY_BYTE_INDEX_SCALE = arrayScale(byte[].class, 1);
    public static final int ARRAY_SHORT_INDEX_SCALE = arrayScale(short[].class, 2);
    public static final int ARRAY_CHAR_INDEX_SCALE = arrayScale(char[].class, 2);
    public static final int ARRAY_INT_INDEX_SCALE = arrayScale(int[].class, 4);
    public static final int ARRAY_LONG_INDEX_SCALE = arrayScale(long[].class, 8);
    public static final int ARRAY_FLOAT_INDEX_SCALE = arrayScale(float[].class, 4);
    public static final int ARRAY_DOUBLE_INDEX_SCALE = arrayScale(double[].class, 8);
    public static final int ARRAY_OBJECT_INDEX_SCALE = arrayScale(Object[].class, 8);
    public static final int ADDRESS_SIZE = addressSizeInternal();

    private static final Unsafe theUnsafe = new Unsafe();

    private Unsafe() { }

    public static Unsafe getUnsafe() { return theUnsafe; }

    // ---- 内部委托 ----

    private static final Object INTERNAL = loadInternal();
    private static final Class<?> INTERNAL_CLASS =
            INTERNAL != null ? INTERNAL.getClass() : null;
    private static final ConcurrentHashMap<String, Method> METHODS =
            new ConcurrentHashMap<String, Method>();

    private static Object loadInternal() {
        try {
            Class<?> cls = Class.forName("jdk.internal.misc.Unsafe");
            Field field = cls.getDeclaredField("theUnsafe");
            field.setAccessible(true);
            return field.get(null);
        } catch (Throwable t) {
            return null;
        }
    }

    private static int arrayBase(Class<?> arrayClass, int fallback) {
        try {
            Object internal = loadInternal();
            Method m = internal.getClass()
                    .getMethod("arrayBaseOffset", Class.class);
            m.setAccessible(true);
            return ((Integer) m.invoke(internal, arrayClass)).intValue();
        } catch (Throwable t) {
            return fallback;
        }
    }

    private static int arrayScale(Class<?> arrayClass, int fallback) {
        try {
            Object internal = loadInternal();
            Method m = internal.getClass()
                    .getMethod("arrayIndexScale", Class.class);
            m.setAccessible(true);
            return ((Integer) m.invoke(internal, arrayClass)).intValue();
        } catch (Throwable t) {
            return fallback;
        }
    }

    private static int addressSizeInternal() {
        try {
            Object internal = loadInternal();
            Method m = internal.getClass().getMethod("addressSize");
            m.setAccessible(true);
            return ((Integer) m.invoke(internal)).intValue();
        } catch (Throwable t) {
            return 8;
        }
    }

    private static Object call(String name, String fallback,
                               Class<?>[] types, Object[] args) {
        if (INTERNAL == null) {
            throw new UnsupportedOperationException(
                    "jdk.internal.misc.Unsafe 不可用: " + name);
        }
        String key = name + "/" + types.length;
        Method method = METHODS.get(key);
        if (method == null) {
            method = findMethod(name, types);
            if (method == null && fallback != null) {
                method = findMethod(fallback, types);
            }
            if (method == null) {
                throw new UnsupportedOperationException(
                        "内部 Unsafe 无方法: " + name
                        + (fallback != null ? "/" + fallback : ""));
            }
            method.setAccessible(true);
            METHODS.put(key, method);
        }
        try {
            return method.invoke(INTERNAL, args);
        } catch (InvocationTargetException e) {
            Throwable cause = e.getCause();
            if (cause instanceof RuntimeException) {
                throw (RuntimeException) cause;
            }
            if (cause instanceof Error) throw (Error) cause;
            throw new RuntimeException(cause);
        } catch (IllegalAccessException e) {
            throw new RuntimeException(e);
        }
    }

    private static Method findMethod(String name, Class<?>[] types) {
        try {
            return INTERNAL_CLASS.getMethod(name, types);
        } catch (NoSuchMethodException e) {
            try {
                return INTERNAL_CLASS.getDeclaredMethod(name, types);
            } catch (NoSuchMethodException e2) {
                return null;
            }
        }
    }


    public int getInt(Object o, long offset) {
        Object r = call("getInt", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Integer) r).intValue();
    }

    public void putInt(Object o, long offset, int x) {
        call("putInt", null, new Class<?>[] {Object.class, long.class, int.class}, new Object[] {o, offset, x});
    }

    public Object getObject(Object o, long offset) {
        Object r = call("getObject", "getReference", new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return r;
    }

    public void putObject(Object o, long offset, Object x) {
        call("putObject", "putReference", new Class<?>[] {Object.class, long.class, Object.class}, new Object[] {o, offset, x});
    }

    public boolean getBoolean(Object o, long offset) {
        Object r = call("getBoolean", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Boolean) r).booleanValue();
    }

    public void putBoolean(Object o, long offset, boolean x) {
        call("putBoolean", null, new Class<?>[] {Object.class, long.class, boolean.class}, new Object[] {o, offset, x});
    }

    public byte getByte(Object o, long offset) {
        Object r = call("getByte", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Byte) r).byteValue();
    }

    public void putByte(Object o, long offset, byte x) {
        call("putByte", null, new Class<?>[] {Object.class, long.class, byte.class}, new Object[] {o, offset, x});
    }

    public short getShort(Object o, long offset) {
        Object r = call("getShort", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Short) r).shortValue();
    }

    public void putShort(Object o, long offset, short x) {
        call("putShort", null, new Class<?>[] {Object.class, long.class, short.class}, new Object[] {o, offset, x});
    }

    public char getChar(Object o, long offset) {
        Object r = call("getChar", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Character) r).charValue();
    }

    public void putChar(Object o, long offset, char x) {
        call("putChar", null, new Class<?>[] {Object.class, long.class, char.class}, new Object[] {o, offset, x});
    }

    public long getLong(Object o, long offset) {
        Object r = call("getLong", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Long) r).longValue();
    }

    public void putLong(Object o, long offset, long x) {
        call("putLong", null, new Class<?>[] {Object.class, long.class, long.class}, new Object[] {o, offset, x});
    }

    public float getFloat(Object o, long offset) {
        Object r = call("getFloat", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Float) r).floatValue();
    }

    public void putFloat(Object o, long offset, float x) {
        call("putFloat", null, new Class<?>[] {Object.class, long.class, float.class}, new Object[] {o, offset, x});
    }

    public double getDouble(Object o, long offset) {
        Object r = call("getDouble", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Double) r).doubleValue();
    }

    public void putDouble(Object o, long offset, double x) {
        call("putDouble", null, new Class<?>[] {Object.class, long.class, double.class}, new Object[] {o, offset, x});
    }

    public byte getByte(long address) {
        Object r = call("getByte", null, new Class<?>[] {long.class}, new Object[] {address});
        return ((Byte) r).byteValue();
    }

    public void putByte(long address, byte x) {
        call("putByte", null, new Class<?>[] {long.class, byte.class}, new Object[] {address, x});
    }

    public short getShort(long address) {
        Object r = call("getShort", null, new Class<?>[] {long.class}, new Object[] {address});
        return ((Short) r).shortValue();
    }

    public void putShort(long address, short x) {
        call("putShort", null, new Class<?>[] {long.class, short.class}, new Object[] {address, x});
    }

    public char getChar(long address) {
        Object r = call("getChar", null, new Class<?>[] {long.class}, new Object[] {address});
        return ((Character) r).charValue();
    }

    public void putChar(long address, char x) {
        call("putChar", null, new Class<?>[] {long.class, char.class}, new Object[] {address, x});
    }

    public int getInt(long address) {
        Object r = call("getInt", null, new Class<?>[] {long.class}, new Object[] {address});
        return ((Integer) r).intValue();
    }

    public void putInt(long address, int x) {
        call("putInt", null, new Class<?>[] {long.class, int.class}, new Object[] {address, x});
    }

    public long getLong(long address) {
        Object r = call("getLong", null, new Class<?>[] {long.class}, new Object[] {address});
        return ((Long) r).longValue();
    }

    public void putLong(long address, long x) {
        call("putLong", null, new Class<?>[] {long.class, long.class}, new Object[] {address, x});
    }

    public float getFloat(long address) {
        Object r = call("getFloat", null, new Class<?>[] {long.class}, new Object[] {address});
        return ((Float) r).floatValue();
    }

    public void putFloat(long address, float x) {
        call("putFloat", null, new Class<?>[] {long.class, float.class}, new Object[] {address, x});
    }

    public double getDouble(long address) {
        Object r = call("getDouble", null, new Class<?>[] {long.class}, new Object[] {address});
        return ((Double) r).doubleValue();
    }

    public void putDouble(long address, double x) {
        call("putDouble", null, new Class<?>[] {long.class, double.class}, new Object[] {address, x});
    }

    public long getAddress(long address) {
        Object r = call("getAddress", null, new Class<?>[] {long.class}, new Object[] {address});
        return ((Long) r).longValue();
    }

    public void putAddress(long address, long x) {
        call("putAddress", null, new Class<?>[] {long.class, long.class}, new Object[] {address, x});
    }

    public long allocateMemory(long bytes) {
        Object r = call("allocateMemory", null, new Class<?>[] {long.class}, new Object[] {bytes});
        return ((Long) r).longValue();
    }

    public long reallocateMemory(long address, long bytes) {
        Object r = call("reallocateMemory", null, new Class<?>[] {long.class, long.class}, new Object[] {address, bytes});
        return ((Long) r).longValue();
    }

    public void setMemory(Object o, long offset, long bytes, byte value) {
        call("setMemory", null, new Class<?>[] {Object.class, long.class, long.class, byte.class}, new Object[] {o, offset, bytes, value});
    }

    public void setMemory(long address, long bytes, byte value) {
        call("setMemory", null, new Class<?>[] {long.class, long.class, byte.class}, new Object[] {address, bytes, value});
    }

    public void copyMemory(Object srcBase, long srcOffset, Object destBase, long destOffset, long bytes) {
        call("copyMemory", null, new Class<?>[] {Object.class, long.class, Object.class, long.class, long.class}, new Object[] {srcBase, srcOffset, destBase, destOffset, bytes});
    }

    public void copyMemory(long srcAddress, long destAddress, long bytes) {
        call("copyMemory", null, new Class<?>[] {long.class, long.class, long.class}, new Object[] {srcAddress, destAddress, bytes});
    }

    public void freeMemory(long address) {
        call("freeMemory", null, new Class<?>[] {long.class}, new Object[] {address});
    }

    public long objectFieldOffset(java.lang.reflect.Field f) {
        Object r = call("objectFieldOffset", null, new Class<?>[] {java.lang.reflect.Field.class}, new Object[] {f});
        return ((Long) r).longValue();
    }

    public long staticFieldOffset(java.lang.reflect.Field f) {
        Object r = call("staticFieldOffset", null, new Class<?>[] {java.lang.reflect.Field.class}, new Object[] {f});
        return ((Long) r).longValue();
    }

    public Object staticFieldBase(java.lang.reflect.Field f) {
        Object r = call("staticFieldBase", null, new Class<?>[] {java.lang.reflect.Field.class}, new Object[] {f});
        return r;
    }

    public boolean shouldBeInitialized(Class<?> c) {
        Object r = call("shouldBeInitialized", null, new Class<?>[] {Class.class}, new Object[] {c});
        return ((Boolean) r).booleanValue();
    }

    public void ensureClassInitialized(Class<?> c) {
        call("ensureClassInitialized", null, new Class<?>[] {Class.class}, new Object[] {c});
    }

    public int arrayBaseOffset(Class<?> arrayClass) {
        Object r = call("arrayBaseOffset", null, new Class<?>[] {Class.class}, new Object[] {arrayClass});
        return ((Integer) r).intValue();
    }

    public int arrayIndexScale(Class<?> arrayClass) {
        Object r = call("arrayIndexScale", null, new Class<?>[] {Class.class}, new Object[] {arrayClass});
        return ((Integer) r).intValue();
    }

    public int addressSize() {
        Object r = call("addressSize", null, new Class<?>[] {}, new Object[] {});
        return ((Integer) r).intValue();
    }

    public int pageSize() {
        Object r = call("pageSize", null, new Class<?>[] {}, new Object[] {});
        return ((Integer) r).intValue();
    }

    public Object allocateInstance(Class<?> cls) throws InstantiationException {
        Object r = call("allocateInstance", null, new Class<?>[] {Class.class}, new Object[] {cls});
        return r;
    }

    public void throwException(Throwable ee) {
        call("throwException", null, new Class<?>[] {Throwable.class}, new Object[] {ee});
    }

    public Object getObjectVolatile(Object o, long offset) {
        Object r = call("getObjectVolatile", "getReferenceVolatile", new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return r;
    }

    public void putObjectVolatile(Object o, long offset, Object x) {
        call("putObjectVolatile", "putReferenceVolatile", new Class<?>[] {Object.class, long.class, Object.class}, new Object[] {o, offset, x});
    }

    public int getIntVolatile(Object o, long offset) {
        Object r = call("getIntVolatile", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Integer) r).intValue();
    }

    public void putIntVolatile(Object o, long offset, int x) {
        call("putIntVolatile", null, new Class<?>[] {Object.class, long.class, int.class}, new Object[] {o, offset, x});
    }

    public boolean getBooleanVolatile(Object o, long offset) {
        Object r = call("getBooleanVolatile", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Boolean) r).booleanValue();
    }

    public void putBooleanVolatile(Object o, long offset, boolean x) {
        call("putBooleanVolatile", null, new Class<?>[] {Object.class, long.class, boolean.class}, new Object[] {o, offset, x});
    }

    public byte getByteVolatile(Object o, long offset) {
        Object r = call("getByteVolatile", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Byte) r).byteValue();
    }

    public void putByteVolatile(Object o, long offset, byte x) {
        call("putByteVolatile", null, new Class<?>[] {Object.class, long.class, byte.class}, new Object[] {o, offset, x});
    }

    public short getShortVolatile(Object o, long offset) {
        Object r = call("getShortVolatile", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Short) r).shortValue();
    }

    public void putShortVolatile(Object o, long offset, short x) {
        call("putShortVolatile", null, new Class<?>[] {Object.class, long.class, short.class}, new Object[] {o, offset, x});
    }

    public char getCharVolatile(Object o, long offset) {
        Object r = call("getCharVolatile", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Character) r).charValue();
    }

    public void putCharVolatile(Object o, long offset, char x) {
        call("putCharVolatile", null, new Class<?>[] {Object.class, long.class, char.class}, new Object[] {o, offset, x});
    }

    public long getLongVolatile(Object o, long offset) {
        Object r = call("getLongVolatile", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Long) r).longValue();
    }

    public void putLongVolatile(Object o, long offset, long x) {
        call("putLongVolatile", null, new Class<?>[] {Object.class, long.class, long.class}, new Object[] {o, offset, x});
    }

    public float getFloatVolatile(Object o, long offset) {
        Object r = call("getFloatVolatile", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Float) r).floatValue();
    }

    public void putFloatVolatile(Object o, long offset, float x) {
        call("putFloatVolatile", null, new Class<?>[] {Object.class, long.class, float.class}, new Object[] {o, offset, x});
    }

    public double getDoubleVolatile(Object o, long offset) {
        Object r = call("getDoubleVolatile", null, new Class<?>[] {Object.class, long.class}, new Object[] {o, offset});
        return ((Double) r).doubleValue();
    }

    public void putDoubleVolatile(Object o, long offset, double x) {
        call("putDoubleVolatile", null, new Class<?>[] {Object.class, long.class, double.class}, new Object[] {o, offset, x});
    }

    public void putOrderedObject(Object o, long offset, Object x) {
        call("putOrderedObject", "putReferenceRelease", new Class<?>[] {Object.class, long.class, Object.class}, new Object[] {o, offset, x});
    }

    public void putOrderedInt(Object o, long offset, int x) {
        call("putOrderedInt", "putIntRelease", new Class<?>[] {Object.class, long.class, int.class}, new Object[] {o, offset, x});
    }

    public void putOrderedLong(Object o, long offset, long x) {
        call("putOrderedLong", "putLongRelease", new Class<?>[] {Object.class, long.class, long.class}, new Object[] {o, offset, x});
    }

    public void unpark(Object thread) {
        call("unpark", null, new Class<?>[] {Object.class}, new Object[] {thread});
    }

    public void park(boolean isAbsolute, long time) {
        call("park", null, new Class<?>[] {boolean.class, long.class}, new Object[] {isAbsolute, time});
    }

    public int getLoadAverage(double[] loadavg, int nelems) {
        Object r = call("getLoadAverage", null, new Class<?>[] {double[].class, int.class}, new Object[] {loadavg, nelems});
        return ((Integer) r).intValue();
    }

    public void loadFence() {
        call("loadFence", null, new Class<?>[] {}, new Object[] {});
    }

    public void storeFence() {
        call("storeFence", null, new Class<?>[] {}, new Object[] {});
    }

    public void fullFence() {
        call("fullFence", null, new Class<?>[] {}, new Object[] {});
    }

    public void invokeCleaner(java.nio.ByteBuffer directBuffer) {
        call("invokeCleaner", null, new Class<?>[] {java.nio.ByteBuffer.class}, new Object[] {directBuffer});
    }

    // CAS/getAndAdd/getAndSet：内部新版可能只有 compareAndExchange*
    public final boolean compareAndSwapObject(Object o, long offset,
                                              Object expected,
                                              Object x) {
        try {
            Object r = call("compareAndSwapObject", null,
                    new Class<?>[] {Object.class, long.class,
                            Object.class, Object.class},
                    new Object[] {o, offset, expected, x});
            return ((Boolean) r).booleanValue();
        } catch (UnsupportedOperationException e) {
            Object witness = call("compareAndExchangeReference", null,
                    new Class<?>[] {Object.class, long.class,
                            Object.class, Object.class},
                    new Object[] {o, offset, expected, x});
            return witness == expected;
        }
    }

    public final boolean compareAndSwapInt(Object o, long offset,
                                           int expected, int x) {
        try {
            Object r = call("compareAndSwapInt", null,
                    new Class<?>[] {Object.class, long.class,
                            int.class, int.class},
                    new Object[] {o, offset, expected, x});
            return ((Boolean) r).booleanValue();
        } catch (UnsupportedOperationException e) {
            Object witness = call("compareAndExchangeInt", null,
                    new Class<?>[] {Object.class, long.class,
                            int.class, int.class},
                    new Object[] {o, offset, expected, x});
            return ((Integer) witness).intValue() == expected;
        }
    }

    public final boolean compareAndSwapLong(Object o, long offset,
                                            long expected, long x) {
        try {
            Object r = call("compareAndSwapLong", null,
                    new Class<?>[] {Object.class, long.class,
                            long.class, long.class},
                    new Object[] {o, offset, expected, x});
            return ((Boolean) r).booleanValue();
        } catch (UnsupportedOperationException e) {
            Object witness = call("compareAndExchangeLong", null,
                    new Class<?>[] {Object.class, long.class,
                            long.class, long.class},
                    new Object[] {o, offset, expected, x});
            return ((Long) witness).longValue() == expected;
        }
    }

    public final int getAndAddInt(Object o, long offset, int delta) {
        Object r = call("getAndAddInt", null,
                new Class<?>[] {Object.class, long.class, int.class},
                new Object[] {o, offset, delta});
        return ((Integer) r).intValue();
    }

    public final long getAndAddLong(Object o, long offset, long delta) {
        Object r = call("getAndAddLong", null,
                new Class<?>[] {Object.class, long.class, long.class},
                new Object[] {o, offset, delta});
        return ((Long) r).longValue();
    }

    public final int getAndSetInt(Object o, long offset, int newValue) {
        Object r = call("getAndSetInt", null,
                new Class<?>[] {Object.class, long.class, int.class},
                new Object[] {o, offset, newValue});
        return ((Integer) r).intValue();
    }

    public final long getAndSetLong(Object o, long offset, long newValue) {
        Object r = call("getAndSetLong", null,
                new Class<?>[] {Object.class, long.class, long.class},
                new Object[] {o, offset, newValue});
        return ((Long) r).longValue();
    }

    public final Object getAndSetObject(Object o, long offset,
                                        Object newValue) {
        return call("getAndSetObject", "getAndSetReference",
                new Class<?>[] {Object.class, long.class, Object.class},
                new Object[] {o, offset, newValue});
    }
}
