package org.hujk.indium;

import static java.nio.charset.StandardCharsets.UTF_8;

import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

/** In place of the screens: keeps what each would show. Desktop/Core calls it as it calls Core.kt. */
public final class Core {
    static final Map<String, String> shown = new ConcurrentHashMap<>();

    private static native void receive(byte[] name, byte[] json);
    private static native byte[] text(byte[] key);
    private static native long view(byte[] page);
    private static native void viewLeft(byte[] page);
    private static native void viewCover(byte[] page, boolean whole, float[] holes);
    private static native void viewKeys(byte[] page, boolean on);
    private static native byte[] viewStill(byte[] page);

    static void send(String name, String json) { receive(name.getBytes(UTF_8), json.getBytes(UTF_8)); }
    static String text(String key) { return new String(text(key.getBytes(UTF_8)), UTF_8); }

    static byte[] call(byte[] name, byte[] json) {
        shown.put(new String(name, UTF_8), new String(json, UTF_8).replace("\\/", "/"));
        return null;
    }
}
