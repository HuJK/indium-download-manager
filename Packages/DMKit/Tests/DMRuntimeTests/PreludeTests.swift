import DMCore
@testable import DMRuntime
import DMTestSupport
import XCTest

final class PreludeTests: XCTestCase {
    private var host: JSRuntimeHost!
    private let logs = LogCollector()

    override func setUp() {
        super.setUp()
        host = JSRuntimeHost(configuration: JSRuntimeConfiguration(defaultTimeout: 10, logger: logs.logger))
    }

    override func tearDown() {
        host.close()
        host = nil
        super.tearDown()
    }

    func testEvaluateReturnsJSON() async throws {
        let value = try await host.evaluate("({ a: 1, b: [true, null, 'x'], c: 1.5 })")
        XCTAssertEqual(value, ["a": 1, "b": [true, nil, "x"], "c": 1.5])
        let undefinedValue = try await host.evaluate("undefined")
        XCTAssertEqual(undefinedValue, .null)
    }

    func testThrownErrorIsReported() async {
        do {
            _ = try await host.evaluate("throw new TypeError('boom')")
            XCTFail("expected an error")
        } catch let JSRuntimeError.exception(e) {
            XCTAssertEqual(e.name, "TypeError")
            XCTAssertEqual(e.message, "boom")
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testURLParsing() async throws {
        let value = try await host.evaluate("""
        (() => {
          const u = new URL('../c/d?x=1&y=a%20b#frag', 'https://User:Pw@Example.COM:443/a/b/index.html');
          u.searchParams.append('z', '\u{E9} &');
          const rel = new URL('//cdn.example.org/x', 'http://a.com/');
          const t = new URL('https://x.com/user/status/123?s=20');
          t.host = 'twitter.com';
          return {
            href: u.href, origin: u.origin, host: u.host, pathname: u.pathname, search: u.search, hash: u.hash,
            y: u.searchParams.get('y'), username: u.username,
            rel: rel.href, twitter: t.toString(), port: new URL('http://h:8080/').port,
            spaces: new URL('http://h/a b').pathname, idn: new URL('http://b\u{FC}cher.de/').host,
            ipv4: new URL('http://0x7f.1/').host, dots: new URL('http://h/a/./b/../c/').pathname,
            canParse: [URL.canParse('nope'), URL.canParse('mailto:a@b.c')],
            params: new URLSearchParams({ a: '1', b: 'x y' }).toString(),
            location: location.href, aliases: window === globalThis && self === globalThis && global === globalThis,
          };
        })()
        """)
        XCTAssertEqual(value["href"], "https://User:Pw@example.com/a/c/d?x=1&y=a+b&z=%C3%A9+%26#frag")
        XCTAssertEqual(value["origin"], "https://example.com")
        XCTAssertEqual(value["host"], "example.com")
        XCTAssertEqual(value["pathname"], "/a/c/d")
        XCTAssertEqual(value["hash"], "#frag")
        XCTAssertEqual(value["y"], "a b")
        XCTAssertEqual(value["username"], "User")
        XCTAssertEqual(value["rel"], "http://cdn.example.org/x")
        XCTAssertEqual(value["twitter"], "https://twitter.com/user/status/123?s=20")
        XCTAssertEqual(value["port"], "8080")
        XCTAssertEqual(value["spaces"], "/a%20b")
        XCTAssertEqual(value["idn"], "xn--bcher-kva.de")
        XCTAssertEqual(value["ipv4"], "127.0.0.1")
        XCTAssertEqual(value["dots"], "/a/c/")
        XCTAssertEqual(value["canParse"], [false, true])
        XCTAssertEqual(value["params"], "a=1&b=x+y")
        XCTAssertEqual(value["location"], "http://localhost/")
        XCTAssertEqual(value["aliases"], true)
    }

    func testTextEncoderDecoderRoundTrip() async throws {
        let value = try await host.evaluate("""
        (() => {
          const s = 'h\u{E9}llo, \u{4E16}\u{754C} \u{1F389}';
          const bytes = new TextEncoder().encode(s);
          const decoded = new TextDecoder().decode(bytes);
          const d = new TextDecoder();
          const streamed = d.decode(bytes.subarray(0, 9), { stream: true }) + d.decode(bytes.subarray(9));
          const bad = new TextDecoder().decode(new Uint8Array([0x61, 0xff, 0xe4, 0xb8, 0x62]));
          let fatal = false;
          try { new TextDecoder('utf-8', { fatal: true }).decode(new Uint8Array([0xff])); } catch (e) { fatal = e instanceof TypeError; }
          return { length: bytes.length, same: decoded === s, streamed: streamed === s, bad, fatal,
                   b64: btoa('hello\\u00ff'), unb64: atob('aGVsbG8='), first: Array.from(bytes.slice(0, 3)) };
        })()
        """)
        XCTAssertEqual(value["length"], 19)
        XCTAssertEqual(value["same"], true)
        XCTAssertEqual(value["streamed"], true)
        XCTAssertEqual(value["bad"], "a\u{FFFD}\u{FFFD}b")
        XCTAssertEqual(value["fatal"], true)
        XCTAssertEqual(value["b64"], "aGVsbG//")
        XCTAssertEqual(value["unb64"], "hello")
        XCTAssertEqual(value["first"], [104, 195, 169])
    }

    func testTimerOrdering() async throws {
        let value = try await host.evaluate("""
        new Promise((resolve) => {
          const order = [];
          setTimeout(() => order.push('late'), 90); // Windows wakes a thread every 16 ms
          setTimeout(() => order.push('t0a'), 0);
          const cancelled = setTimeout(() => order.push('cancelled'), 5);
          setTimeout(() => order.push('t0b'), 0);
          clearTimeout(cancelled);
          let ticks = 0;
          const iv = setInterval(() => { order.push('iv'); if (++ticks === 2) clearInterval(iv); }, 10);
          queueMicrotask(() => order.push('micro'));
          Promise.resolve().then(() => order.push('promise'));
          order.push('sync');
          setTimeout(() => resolve(order), 140);
        })
        """)
        XCTAssertEqual(value, ["sync", "micro", "promise", "t0a", "t0b", "iv", "iv", "late"])
    }

    func testAsyncAwait() async throws {
        let value = try await host.evaluate("""
        (async () => {
          const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
          const results = await Promise.all([1, 2, 3].map(async (n) => { await sleep(5 * n); return n * 2; }));
          try { await Promise.reject(new RangeError('nope')); } catch (e) { results.push(e.name); }
          return results;
        })()
        """)
        XCTAssertEqual(value, [2, 4, 6, "RangeError"])

        do {
            _ = try await host.evaluate("(async () => { await null; throw new Error('late'); })()")
            XCTFail("expected rejection")
        } catch let JSRuntimeError.exception(e) {
            XCTAssertEqual(e.message, "late")
        }
    }

    func testSubtleDigest() async throws {
        let value = try await host.evaluate("""
        (async () => {
          const hex = (b) => Array.from(new Uint8Array(b), (x) => x.toString(16).padStart(2, '0')).join('');
          const abc = new TextEncoder().encode('abc');
          let unknown = '';
          try { await crypto.subtle.digest('MD5', abc); } catch (e) { unknown = e.name; }
          return {
            sha1: hex(await crypto.subtle.digest('SHA-1', abc)),
            sha256: hex(await crypto.subtle.digest({ name: 'sha-256' }, abc.buffer)),
            sha512: hex(await crypto.subtle.digest('SHA-512', new Uint8Array(0))).slice(0, 16),
            view: hex(await crypto.subtle.digest('SHA-256', new DataView(abc.buffer, 1, 1))),
            unknown,
          };
        })()
        """)
        XCTAssertEqual(value["sha1"], "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(value["sha256"], "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(value["sha512"], "cf83e1357eefb8bd")
        XCTAssertEqual(value["view"], "3e23e8160039594a33894f6564e1b1348bbd7a0088d42c4acb73eeaed59c009d", "only the view's byte")
        XCTAssertEqual(value["unknown"], "NotSupportedError")
    }

    /// The same as in Node.js: Fixtures/crypto.
    func testSubtleIsAsElsewhere() async throws {
        let folder = sourceFile(#filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/crypto")
        let expected = try JSONDecoder().decode([String].self, from: Data(contentsOf: folder.appendingPathComponent("expected.json")))
        // (Keys of every kind, in a program that is not optimized: seconds here, and many more on a busy computer.)
        let value = try await host.evaluate(try String(contentsOf: folder.appendingPathComponent("subtle.js"), encoding: .utf8), timeout: 180)
        let said = (value.arrayValue ?? []).map { $0.stringValue ?? "" }
        XCTAssertEqual(said.count, expected.count)
        for (said, expected) in zip(said, expected) { XCTAssertEqual(said, expected) }
    }

    /// A file whose bytes stay where they are does what every File does, and reads only what is asked for.
    func testAFileThatIsElsewhere() async throws {
        let value = try await host.evaluate("""
        (async () => {
          const all = Uint8Array.from({ length: 3000000 }, (_, i) => i % 251), asked = [];
          const read = (offset, length) => { asked.push([offset, length]); return all.slice(offset, offset + length); };
          const file = __dm_host.fileOf({ name: 'a.bin', size: all.length, type: 'text/plain' }, read);
          const same = (a, b) => a.length === b.length && a.every((x, i) => x === b[i]);
          const facts = [file instanceof File, file instanceof Blob, file.name, file.size, file.type], quiet = asked.length;
          const part = await file.slice(1000, 1010).slice(2, -3).bytes(), few = JSON.stringify(asked);
          const text = await file.slice(65, 68).text(), end = file.slice(-2).size, none = (await file.slice(5, 5).bytes()).length;
          const parts = [];
          for await (const chunk of file.stream()) parts.push(chunk);
          const joined = new Uint8Array(await new Blob(parts).arrayBuffer()), mixed = await new Blob(['<', file.slice(97, 100), '>']).text();
          const form = new FormData();
          form.append('f', file.slice(0, 3), 'x.bin');
          const sent = await new Response(file.slice(97, 100)).text(), length = (await new Request('https://a.test/', { method: 'POST', body: form }).text()).includes('x.bin');
          return { facts, quiet, part: Array.from(part), few, text, end, none, chunks: parts.length, whole: same(joined, all), buffer: same(new Uint8Array(await file.arrayBuffer()), all), mixed, sent, length };
        })()
        """, timeout: 60) // a lot to compute
        XCTAssertEqual(value["facts"], [true, true, "a.bin", 3_000_000, "text/plain"])
        XCTAssertEqual(value["quiet"], 0)
        XCTAssertEqual(value["part"], [.number(Double(1002 % 251)), .number(Double(1003 % 251)), .number(Double(1004 % 251)), .number(Double(1005 % 251)), .number(Double(1006 % 251))])
        XCTAssertEqual(value["few"], "[[1002,5]]", "no more than that is read")
        XCTAssertEqual(value["text"], "ABC")
        XCTAssertEqual(value["end"], 2)
        XCTAssertEqual(value["none"], 0)
        XCTAssertEqual(value["chunks"], 3)
        XCTAssertEqual(value["whole"], true)
        XCTAssertEqual(value["buffer"], true)
        XCTAssertEqual(value["mixed"], "<abc>")
        XCTAssertEqual(value["sent"], "abc")
        XCTAssertEqual(value["length"], true)
    }

    func testBase64() async throws {
        let value = try await host.evaluate("""
        (() => {
          const all = Uint8Array.from({ length: 256 }, (_, i) => i), text = btoa(String.fromCharCode(...all));
          let refused = 0;
          for (const bad of ['a', 'ab=c', '*', 'abcde']) { try { atob(bad); } catch (e) { refused += e.name === 'InvalidCharacterError'; } }
          return { same: atob(text) === String.fromCharCode(...all), text: text.slice(0, 20), end: text.slice(-8),
                   some: [btoa(''), btoa('a'), btoa('ab'), btoa('abc'), atob(' YW\\nJj '), atob('YQ'), atob('YR==')], refused };
        })()
        """)
        XCTAssertEqual(value["same"], true)
        XCTAssertEqual(value["text"], "AAECAwQFBgcICQoLDA0O")
        XCTAssertEqual(value["end"], "/P3+/w==")
        XCTAssertEqual(value["some"], ["", "YQ==", "YWI=", "YWJj", "abc", "a", "a"])
        XCTAssertEqual(value["refused"], 4)
    }

    func testGetRandomValuesAndUUID() async throws {
        let value = try await host.evaluate("""
        (() => {
          const a = crypto.getRandomValues(new Uint8Array(64));
          const b = crypto.getRandomValues(new Uint32Array(4));
          let quota = false;
          try { crypto.getRandomValues(new Uint8Array(65537)); } catch (e) { quota = e.name === 'QuotaExceededError'; }
          let floats = false;
          try { crypto.getRandomValues(new Float64Array(2)); } catch (e) { floats = e.name === 'TypeMismatchError'; }
          return { distinct: new Set(a).size, nonzero: b.some((x) => x !== 0), quota, floats,
                   uuid: crypto.randomUUID(), returnsSame: crypto.getRandomValues(a) === a };
        })()
        """)
        XCTAssertGreaterThan(value["distinct"]?.intValue ?? 0, 20)
        XCTAssertEqual(value["nonzero"], true)
        XCTAssertEqual(value["quota"], true)
        XCTAssertEqual(value["floats"], true)
        XCTAssertEqual(value["returnsSame"], true)
        let uuid = try XCTUnwrap(value["uuid"]?.stringValue)
        XCTAssertNotNil(uuid.range(of: "^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$",
                                   options: .regularExpression), uuid)
    }

    func testMiscWebAPIs() async throws {
        let value = try await host.evaluate("""
        (async () => {
          const ac = new AbortController();
          let aborted = 0;
          ac.signal.onabort = () => aborted++;
          ac.signal.addEventListener('abort', () => aborted++);
          ac.abort();
          const clone = structuredClone({ d: new Date(0), m: new Map([[1, { x: 1 }]]), arr: [1, 2] });
          const blob = new Blob(['ab', new Uint8Array([99])], { type: 'Text/Plain' });
          const fd = new FormData();
          fd.append('a', '1');
          fd.append('f', blob, 'f.txt');
          const res = new Response('{"ok":true}', { status: 201, headers: { 'X-A': '1' } });
          const h = new Headers([['b', '2'], ['A', '1'], ['a', '3']]);
          return {
            aborted, reason: ac.signal.reason.name, cloneDate: clone.d instanceof Date, cloneMap: clone.m.get(1).x,
            blob: [blob.size, blob.type, await blob.text(), await blob.slice(1).text()],
            form: [fd.get('a'), fd.get('f').name, fd.has('x')],
            res: [res.status, res.ok, res.headers.get('x-a'), (await res.json()).ok, res.bodyUsed],
            headers: [...h], typeofFetch: typeof fetch, xhr: typeof XMLHttpRequest, ffmpeg: typeof gopeed,
          };
        })()
        """)
        XCTAssertEqual(value["aborted"], 2)
        XCTAssertEqual(value["reason"], "AbortError")
        XCTAssertEqual(value["cloneDate"], true)
        XCTAssertEqual(value["cloneMap"], 1)
        XCTAssertEqual(value["blob"], [3, "text/plain", "abc", "bc"])
        XCTAssertEqual(value["form"], ["1", "f.txt", false])
        XCTAssertEqual(value["res"], [201, true, "1", true, true])
        XCTAssertEqual(value["headers"], [["a", "1, 3"], ["b", "2"]])
        XCTAssertEqual(value["typeofFetch"], "function")
        XCTAssertEqual(value["xhr"], "function")
    }

    func testConsoleRoutesToLogger() async throws {
        _ = try await host.evaluate("console.log('hello', 1, { a: 2 }); console.warn('careful %s', 'now'); console.error(new Error('bad'))")
        let entries = logs.entries
        XCTAssertTrue(entries.contains { $0.0 == .info && $0.1 == "hello 1 {\"a\":2}" }, "\(entries)")
        XCTAssertTrue(entries.contains { $0.0 == .warn && $0.1 == "careful now" }, "\(entries)")
        XCTAssertTrue(entries.contains { $0.0 == .error && $0.1.hasPrefix("Error: bad") }, "\(entries)")
    }

    func testInfiniteLoopIsInterrupted() async throws {
        let start = Date()
        do {
            _ = try await host.evaluate("while (true) {}", timeout: 0.5)
            XCTFail("expected a timeout")
        } catch JSRuntimeError.timeout {
            XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        }
        // The runtime stays usable afterwards.
        let value = try await host.evaluate("1 + 1")
        XCTAssertEqual(value, 2)

        // A busy loop inside a timer callback is cut off too, and a never-settling promise times out.
        do {
            _ = try await host.evaluate("new Promise(() => setTimeout(() => { for (;;) {} }, 10))", timeout: 0.5)
            XCTFail("expected a timeout")
        } catch JSRuntimeError.timeout {}
    }

    func testMemoryLimitIsEnforced() async throws {
        let small = JSRuntimeHost(configuration: JSRuntimeConfiguration(memoryLimit: 16 << 20, defaultTimeout: 20))
        defer { small.close() }
        do {
            _ = try await small.evaluate("const chunks = []; for (;;) chunks.push(new Array(100000).fill(Math.random()));")
            XCTFail("expected out of memory")
        } catch JSRuntimeError.outOfMemory {
        }
        let value = try await small.evaluate("'still alive'")
        XCTAssertEqual(value, "still alive")
    }

    /// Whatever takes the memory, and wherever: the host knows why it ended, also when the engine had no room left to say it.
    func testWhateverTakesTheMemoryIsToldApart() async throws {
        let small = JSRuntimeHost(configuration: JSRuntimeConfiguration(memoryLimit: 8 << 20, defaultTimeout: 20))
        defer { small.close() }
        for script in ["const all = []; for (;;) all.push({});", "const all = []; for (let i = 0; ; i++) all.push('text ' + i);", "const all = []; for (;;) all.push('x'.repeat(100000) + all.length);",
                       "const all = []; for (;;) all.push(new Uint8Array(1000));", "await null; const all = []; for (let i = 0; ; i++) all.push([i]);",
                       "await new Promise((_, no) => { const all = []; try { for (;;) all.push({}); } catch (e) { no(e); } })"] {
            do {
                _ = try await small.evaluate("(async () => { \(script) })()")
                XCTFail("it came to an end: \(script)")
            } catch JSRuntimeError.outOfMemory {} catch { XCTFail("\(script): \(error)") }
        }
        do {
            _ = try await small.evaluate("throw null")
            XCTFail("it was thrown")
        } catch let JSRuntimeError.exception(e) { XCTAssertEqual(e.message, "null", "a null of the script's own") }
        let value = try await small.evaluate("'still alive'")
        XCTAssertEqual(value, "still alive")
    }

    /// The limit is for one step. Many short ones may take longer together, and leave timers and others their turn.
    func testManyShortStepsAreNotOneLongOne() async throws {
        let quick = JSRuntimeHost(configuration: JSRuntimeConfiguration(defaultTimeout: 0.3, logger: logs.logger))
        defer { quick.close() }
        let busy = "const busy = (ms) => { for (const end = Date.now() + ms; Date.now() < end;); };"
        let value = try await quick.evaluate("""
        (async () => {
          \(busy)
          let turns = 0, steps = 0;
          const timer = setInterval(() => turns++, 10);
          for (; steps < 200; steps++) { await null; busy(5); }
          clearInterval(timer);
          return { steps, turns };
        })()
        """, timeout: 60)
        XCTAssertEqual(value["steps"], 200)
        XCTAssertGreaterThan(value["turns"]?.intValue ?? 0, 0, "a timer has its turn in between")
        XCTAssertFalse(logs.entries.contains { $0.1.contains("Stopped") }, "\(logs.entries)")
        // Steps without an end, which nobody waits for, leave the others alone.
        _ = try await quick.evaluate("globalThis.endless = true; (async () => { while (endless) await null; })(); 1")
        let other = try await quick.evaluate("endless = false; 'still there'", timeout: 30)
        XCTAssertEqual(other, "still there")
        // One step without an end is stopped, and said.
        do {
            _ = try await quick.evaluate("(async () => { await null; for (;;); })()", timeout: 2)
            XCTFail("it came to an end")
        } catch JSRuntimeError.timeout {}
        XCTAssertTrue(logs.entries.contains { $0.1.contains("Stopped: one step took longer than 0.3 seconds") }, "\(logs.entries)")
    }

    func testStackOverflowIsARangeError() async throws {
        do {
            _ = try await host.evaluate("(function f() { return f() + 1; })()")
            XCTFail("expected a stack overflow")
        } catch let JSRuntimeError.exception(e) {
            XCTAssertEqual(e.name, "RangeError", "\(e)")
        }
    }

    func testCloseFailsPendingEvaluation() async throws {
        let local = JSRuntimeHost()
        async let pending = local.evaluate("new Promise(() => {})", timeout: 30)
        try await Task.sleep(nanoseconds: 100_000_000)
        local.close()
        do {
            _ = try await pending
            XCTFail("expected closed")
        } catch JSRuntimeError.closed {}
        do {
            _ = try await local.evaluate("1")
            XCTFail("expected closed")
        } catch JSRuntimeError.closed {}
    }

    func testCustomOps() async throws {
        host.registerSyncOp("add") { args in .number((args["a"]?.doubleValue ?? 0) + (args["b"]?.doubleValue ?? 0)) }
        host.registerAsyncOp("echoLater") { args, completion in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) { completion(.success(args)) }
            return nil
        }
        let value = try await host.evaluate("""
        (async () => {
          const sum = JSON.parse(__host_call('add', JSON.stringify({ a: 2, b: 3 }))).v;
          const echoed = JSON.parse(await __host_async('echoLater', JSON.stringify({ hi: 'there' })));
          return [sum, echoed.hi];
        })()
        """)
        XCTAssertEqual(value, [5, "there"])
    }
}

final class LogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(PluginLogLevel, String)] = []

    var logger: PluginLogger {
        PluginLogger { [self] line in lock.withLock { storage.append((line.level, line.text)) } }
    }

    var entries: [(PluginLogLevel, String)] { lock.withLock { storage } }
}
