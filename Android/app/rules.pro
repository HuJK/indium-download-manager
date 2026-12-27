# libIndium.so finds these by name.
-keep class org.hujk.indium.Core { native <methods>; public static byte[] call(byte[], byte[]); }
-keep class org.hujk.indium.Content { native <methods>; public static byte[] ask(int, byte[], byte[], byte[], byte[], int[]); }
# Android finds these by name.
-keepclassmembers class * { @android.webkit.JavascriptInterface <methods>; }
-keep class org.hujk.indium.web.OwnCertificates$Factory { *; }
-keep class org.hujk.indium.web.OwnCertificates$Manager { *; }
