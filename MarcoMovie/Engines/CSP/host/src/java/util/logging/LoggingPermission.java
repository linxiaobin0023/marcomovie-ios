package java.util.logging;

import java.security.BasicPermission;

public final class LoggingPermission extends BasicPermission {
    private static final long serialVersionUID = 1L;

    public LoggingPermission(String name, String actions)
            throws IllegalArgumentException {
        super(name, actions);
        if (!"control".equals(name)) {
            throw new IllegalArgumentException(
                    "unknown permission: " + name);
        }
    }
}
