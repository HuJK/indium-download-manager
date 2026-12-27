package org.hujk.indium

import com.sun.net.httpserver.HttpServer
import java.net.InetSocketAddress
import java.util.concurrent.Executors

/** Files to download, on port 8791: /slow.bin (4 MB, 1 MB/s), /file.bin (300 KB) and /big.bin (300 MB, as fast as it goes). All can be resumed. */
fun main() {
    val server = HttpServer.create(InetSocketAddress("127.0.0.1", 8791), 0)
    server.executor = Executors.newCachedThreadPool { Thread(it).apply { isDaemon = true } }
    // The same again and again. Made byte by byte, 300 MB took half a minute, in which nobody was answered.
    val some = ByteArray(251 * 256) { (it * 31 + it / 251).toByte() }
    for ((path, size, rate) in listOf(Triple("/slow.bin", 4_000_000, 1_000_000), Triple("/file.bin", 300_000, 100_000_000), Triple("/big.bin", 300_000_000, 100_000_000))) {
        val body = ByteArray(size)
        for (start in 0 until size step some.size) some.copyInto(body, start, 0, minOf(some.size, size - start))
        server.createContext(path) { exchange ->
            val from = exchange.requestHeaders.getFirst("Range")?.removePrefix("bytes=")?.substringBefore('-')?.toIntOrNull() ?: 0
            println("served $path from $from")
            exchange.responseHeaders.apply {
                set("Accept-Ranges", "bytes")
                set("ETag", "\"1\"")
                if (from > 0) set("Content-Range", "bytes $from-${size - 1}/$size")
            }
            runCatching {
                exchange.sendResponseHeaders(if (from > 0) 206 else 200, (size - from).toLong())
                for (start in from until size step 20_000) {
                    exchange.responseBody.write(body, start, minOf(20_000, size - start))
                    if (rate < 10_000_000) Thread.sleep(20)
                }
            }
            exchange.close()
        }
    }
    // Eight seconds of film (AppTests/Site).
    System.getenv("INDIUM_FILM")?.let { java.io.File(it) }?.takeIf { it.exists() }?.let { film ->
        server.createContext("/film.mp4") { exchange ->
            exchange.responseHeaders.set("Content-Type", "video/mp4")
            exchange.sendResponseHeaders(200, film.length())
            exchange.responseBody.write(film.readBytes())
            exchange.close()
        }
    }
    // Pages: /page has links; with a "?" and the name of one it is followed at once.
    server.createContext("/page") { exchange ->
        println("served ${exchange.requestURI} ${exchange.requestHeaders.getFirst("Cookie").orEmpty()}")
        val page = """<!doctype html><title>Files</title><a id=file href=/file.bin>A file</a> <a id=saved download href=/file.bin>Saved</a> <a id=window target=_blank href=/page/two>A window</a>
            <a id=magnet href="magnet:?xt=urn:btih:0123456789012345678901234567890123456789">Magnet</a><script>const which = location.search.slice(1); if (which) setTimeout(() => document.getElementById(which).click(), 300)</script>"""
        exchange.responseHeaders.apply {
            set("Content-Type", "text/html; charset=utf-8")
            add("Set-Cookie", "seen=1; Path=/")
        }
        val bytes = page.replace("<title>Files", if (exchange.requestURI.path == "/page") "<title>Files" else "<title>Second").toByteArray()
        exchange.sendResponseHeaders(200, bytes.size.toLong())
        exchange.responseBody.write(bytes)
        exchange.close()
    }
    // A userscript that is newer each time it is asked for, and what it needs.
    val versions = java.util.concurrent.atomic.AtomicInteger()
    for ((path, text) in listOf<Pair<String, () -> String>>(
        "/hello.user.js" to { "// ==UserScript==\n// @name Hello\n// @namespace test\n// @version 1.${versions.incrementAndGet()}\n// @match http://127.0.0.1/*\n// @require http://127.0.0.1:8791/hello.js\n// ==/UserScript==\nhello()\n" },
        "/hello.js" to { "function hello() { document.title = 'Hello' }\n" })) server.createContext(path) { exchange ->
        println("served ${exchange.requestURI}")
        val bytes = text().toByteArray()
        exchange.responseHeaders.set("Content-Type", "text/javascript")
        exchange.sendResponseHeaders(200, bytes.size.toLong())
        exchange.responseBody.write(bytes)
        exchange.close()
    }
    server.start()
    Thread.sleep(600_000)
}
