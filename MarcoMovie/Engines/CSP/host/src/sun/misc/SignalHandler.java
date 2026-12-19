package sun.misc;

/** sun.misc.SignalHandler 精简 shim（见 Signal.java 说明）。 */
public interface SignalHandler {
    SignalHandler SIG_DFL = new SignalHandler() {
        public void handle(Signal sig) { }
    };
    SignalHandler SIG_IGN = new SignalHandler() {
        public void handle(Signal sig) { }
    };

    void handle(Signal sig);
}
