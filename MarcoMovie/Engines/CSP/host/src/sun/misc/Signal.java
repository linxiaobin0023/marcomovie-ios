package sun.misc;

import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.util.concurrent.ConcurrentHashMap;

/**
 * sun.misc.Signal 精简 shim：反射委托 jdk.internal.misc.Signal，
 * 内部不可用时降级为记录名/号的空实现（插件极少真用信号）。
 * 替代构建 JDK 17 jmod 提取类（与 iOS JDK 27 快照版本错位，
 * 见 Unsafe.java）。
 */
public final class Signal {
    private final String name;
    private final int number;
    private final Object internal;

    private static final ConcurrentHashMap<String, SignalHandler> HANDLERS =
            new ConcurrentHashMap<String, SignalHandler>();

    public Signal(String name) {
        if (name == null) throw new NullPointerException("name");
        this.name = name;
        Object created = null;
        int num = -1;
        try {
            Class<?> cls = Class.forName("jdk.internal.misc.Signal");
            created = cls.getConstructor(String.class).newInstance(name);
            Method getNumber = cls.getMethod("getNumber");
            getNumber.setAccessible(true);
            num = ((Integer) getNumber.invoke(created)).intValue();
        } catch (Throwable t) {
            created = null;
        }
        this.internal = created;
        this.number = num;
    }

    public int getNumber() { return number; }
    public String getName() { return name; }

    public boolean equals(Object other) {
        return other instanceof Signal
                && name.equals(((Signal) other).name);
    }

    public int hashCode() { return name.hashCode(); }

    public String toString() {
        return "SIG" + name + " (" + number + ")";
    }

    public static synchronized SignalHandler handle(
            final Signal sig, final SignalHandler handler)
            throws IllegalArgumentException {
        if (sig == null || handler == null) {
            throw new NullPointerException();
        }
        SignalHandler previous = HANDLERS.put(sig.name, handler);
        if (sig.internal != null) {
            try {
                Class<?> signalCls = sig.internal.getClass();
                Class<?> handlerCls = Class.forName(
                        "jdk.internal.misc.SignalHandler");
                Object proxy = Proxy.newProxyInstance(
                        Signal.class.getClassLoader(),
                        new Class<?>[] {handlerCls},
                        (proxyObj, method, args) -> {
                            if ("handle".equals(method.getName())) {
                                handler.handle(sig);
                            }
                            return null;
                        });
                Method handle = signalCls.getMethod(
                        "handle", signalCls, handlerCls);
                handle.setAccessible(true);
                handle.invoke(null, sig.internal, proxy);
            } catch (Throwable ignored) {
                // 内部委托失败：保留本地注册表语义
            }
        }
        return previous != null ? previous : SignalHandler.SIG_DFL;
    }

    public static void raise(Signal sig)
            throws IllegalArgumentException {
        if (sig == null) throw new NullPointerException();
        SignalHandler handler = HANDLERS.get(sig.name);
        if (handler != null
                && handler != SignalHandler.SIG_DFL
                && handler != SignalHandler.SIG_IGN) {
            handler.handle(sig);
            return;
        }
        if (sig.internal != null) {
            try {
                Method raise = sig.internal.getClass()
                        .getMethod("raise", sig.internal.getClass());
                raise.setAccessible(true);
                raise.invoke(null, sig.internal);
            } catch (Throwable ignored) { }
        }
    }
}
