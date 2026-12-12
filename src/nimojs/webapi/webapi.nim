## Web APIs package for NimoJS (QuickJS-NG):
## console, URL, URLSearchParams, Headers, Request, Response, fetch (with allowUrl policy & AbortSignal),
## AbortController/AbortSignal, ReadableStream/WritableStream/TransformStream,
## TextEncoder/TextDecoder, atob/btoa, structuredClone, performance, crypto.

import std/[strutils, monotimes, times, uri, sysrand, httpclient, json, base64]
import ../../nimojs
import ../qjs/quickjs

type
  ConsoleHandler* = proc(level: string, args: seq[string]) {.closure.}

  FetchRequest* = object
    url*: string
    httpMethod*: string
    headers*: seq[tuple[name, val: string]]
    body*: string

  FetchResponse* = object
    status*: int
    statusText*: string
    headers*: seq[tuple[name, val: string]]
    body*: string
    url*: string

  FetchHandler* = proc(req: FetchRequest): FetchResponse {.closure.}
  AllowUrlHook* = proc(url: string): bool {.closure.}

  WebApiOptions* = object
    onConsole*: ConsoleHandler
    fetchHandler*: FetchHandler
    enableDefaultHttp*: bool
    allowUrl*: AllowUrlHook
    maxResponseBytes*: int
    maxConsoleEntries*: int   ## console calls forwarded to onConsole; 0 = unlimited
    maxConsoleBytes*: int     ## total bytes forwarded to onConsole; 0 = unlimited

proc monoMsFloat(): float64 =
  float64(inNanoseconds(getMonoTime() - MonoTime())) / 1_000_000.0

const webApiBootstrapJs = """
(function() {
  // console
  const timers = new Map();
  const counts = new Map();
  function emit(lvl, args) {
    const strs = args.map(a => typeof a === "string" ? a : (a instanceof Error ? (a.stack || String(a)) : String(a)));
    __nimo_console(lvl, strs);
  }
  globalThis.console = {
    log: (...a) => emit("log", a),
    info: (...a) => emit("info", a),
    warn: (...a) => emit("warn", a),
    error: (...a) => emit("error", a),
    debug: (...a) => emit("debug", a),
    dir: (...a) => emit("dir", a),
    trace: (...a) => emit("trace", a),
    assert: (cond, ...a) => { if (!cond) emit("error", ["Assertion failed:", ...a]); },
    time: (l = "default") => timers.set(String(l), __nimo_now_ms()),
    timeEnd: (l = "default") => {
      const k = String(l);
      if (timers.has(k)) {
        const dt = (__nimo_now_ms() - timers.get(k)).toFixed(3);
        timers.delete(k);
        emit("log", [k + ": " + dt + "ms"]);
      }
    },
    count: (l = "default") => {
      const k = String(l);
      const n = (counts.get(k) || 0) + 1;
      counts.set(k, n);
      emit("log", [k + ": " + n]);
    },
  };

  // atob / btoa
  globalThis.btoa = (s) => __nimo_b64_encode(String(s));
  globalThis.atob = (s) => __nimo_b64_decode(String(s));

  // TextEncoder / TextDecoder
  globalThis.TextEncoder = class TextEncoder {
    constructor() { this.encoding = "utf-8"; }
    encode(str = "") { return __nimo_utf8_encode(String(str)); }
  };
  globalThis.TextDecoder = class TextDecoder {
    constructor(enc = "utf-8") { this.encoding = String(enc).toLowerCase(); }
    decode(buf) {
      if (buf == null) return "";
      if (buf instanceof ArrayBuffer) return __nimo_utf8_decode(new Uint8Array(buf));
      if (ArrayBuffer.isView(buf)) return __nimo_utf8_decode(new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength));
      return "";
    }
  };

  // structuredClone
  globalThis.structuredClone = function structuredClone(val) {
    const seen = new Map();
    function clone(v) {
      if (v === null || typeof v !== "object") {
        if (typeof v === "function") throw new DOMException("Function could not be cloned", "DataCloneError");
        return v;
      }
      if (seen.has(v)) return seen.get(v);
      if (v instanceof Date) return new Date(v.getTime());
      if (v instanceof RegExp) return new RegExp(v.source, v.flags);
      if (v instanceof ArrayBuffer) return v.slice(0);
      if (ArrayBuffer.isView(v)) return new v.constructor(v.buffer.slice(v.byteOffset, v.byteOffset + v.byteLength));
      if (v instanceof Map) {
        const m = new Map(); seen.set(v, m);
        for (const [k, x] of v) m.set(clone(k), clone(x));
        return m;
      }
      if (v instanceof Set) {
        const s = new Set(); seen.set(v, s);
        for (const x of v) s.add(clone(x));
        return s;
      }
      if (Array.isArray(v)) {
        const a = []; seen.set(v, a);
        for (let i = 0; i < v.length; i++) a[i] = clone(v[i]);
        return a;
      }
      const o = {}; seen.set(v, o);
      for (const k of Object.keys(v)) o[k] = clone(v[k]);
      return o;
    }
    return clone(val);
  };
  if (typeof globalThis.DOMException === "undefined") {
    globalThis.DOMException = class DOMException extends Error {
      constructor(msg = "", name = "Error") { super(msg); this.name = name; }
    };
  }

  // URLSearchParams & URL
  globalThis.URLSearchParams = class URLSearchParams {
    constructor(init = "") {
      this._entries = [];
      if (typeof init === "string") {
        const q = init.startsWith("?") ? init.slice(1) : init;
        if (q.length > 0) {
          for (const part of q.split("&")) {
            if (!part) continue;
            const eq = part.indexOf("=");
            if (eq >= 0) this._entries.push([decodeURIComponent(part.slice(0, eq).replace(/\+/g, " ")), decodeURIComponent(part.slice(eq + 1).replace(/\+/g, " "))]);
            else this._entries.push([decodeURIComponent(part.replace(/\+/g, " ")), ""]);
          }
        }
      } else if (init && typeof init === "object") {
        for (const k of Object.keys(init)) this._entries.push([k, String(init[k])]);
      }
    }
    append(k, v) { this._entries.push([String(k), String(v)]); }
    get(k) { const f = this._entries.find(e => e[0] === String(k)); return f ? f[1] : null; }
    getAll(k) { return this._entries.filter(e => e[0] === String(k)).map(e => e[1]); }
    has(k) { return this._entries.some(e => e[0] === String(k)); }
    set(k, v) {
      const key = String(k), val = String(v);
      let found = false;
      this._entries = this._entries.filter(e => {
        if (e[0] !== key) return true;
        if (!found) { e[1] = val; found = true; return true; }
        return false;
      });
      if (!found) this._entries.push([key, val]);
    }
    delete(k) { this._entries = this._entries.filter(e => e[0] !== String(k)); }
    toString() { return this._entries.map(([k, v]) => encodeURIComponent(k) + "=" + encodeURIComponent(v)).join("&"); }
    *entries() { for (const e of this._entries) yield [e[0], e[1]]; }
    *keys() { for (const e of this._entries) yield e[0]; }
    *values() { for (const e of this._entries) yield e[1]; }
    [Symbol.iterator]() { return this.entries(); }
  };

  globalThis.URL = class URL {
    constructor(input, base) {
      const parsed = __nimo_url_parse(String(input), base != null ? String(base) : "");
      if (!parsed || !parsed.protocol) throw new TypeError("Invalid URL: " + input);
      Object.assign(this, parsed);
      this.searchParams = new URLSearchParams(this.search);
    }
    toString() { return this.href; }
    toJSON() { return this.href; }
  };

  // Headers
  globalThis.Headers = class Headers {
    constructor(init) {
      this._map = new Map();
      if (init instanceof Headers) {
        for (const [k, v] of init._map) this._map.set(k, v);
      } else if (Array.isArray(init)) {
        for (const [k, v] of init) this.append(k, v);
      } else if (init && typeof init === "object") {
        for (const k of Object.keys(init)) this.set(k, init[k]);
      }
    }
    get(k) { const v = this._map.get(String(k).toLowerCase()); return v === undefined ? null : v; }
    set(k, v) { this._map.set(String(k).toLowerCase(), String(v)); }
    append(k, v) {
      const key = String(k).toLowerCase();
      this._map.set(key, this._map.has(key) ? this._map.get(key) + ", " + String(v) : String(v));
    }
    has(k) { return this._map.has(String(k).toLowerCase()); }
    delete(k) { this._map.delete(String(k).toLowerCase()); }
    forEach(cb, thisArg) { for (const [k, v] of this._map) cb.call(thisArg, v, k, this); }
    entries() { return this._map.entries(); }
    keys() { return this._map.keys(); }
    values() { return this._map.values(); }
    [Symbol.iterator]() { return this._map.entries(); }
  };

  // AbortSignal & AbortController
  globalThis.AbortSignal = class AbortSignal {
    constructor() {
      this.aborted = false;
      this.reason = undefined;
      this._listeners = [];
      this.onabort = null;
    }
    throwIfAborted() { if (this.aborted) throw this.reason; }
    addEventListener(type, cb) { if (type === "abort" && typeof cb === "function") this._listeners.push(cb); }
    removeEventListener(type, cb) { if (type === "abort") this._listeners = this._listeners.filter(f => f !== cb); }
    static abort(reason) {
      const s = new AbortSignal();
      s.aborted = true;
      s.reason = reason !== undefined ? reason : new DOMException("The operation was aborted", "AbortError");
      return s;
    }
  };
  globalThis.AbortController = class AbortController {
    constructor() { this.signal = new AbortSignal(); }
    abort(reason) {
      if (this.signal.aborted) return;
      this.signal.aborted = true;
      this.signal.reason = reason !== undefined ? reason : new DOMException("The operation was aborted", "AbortError");
      const ev = { type: "abort" };
      for (const cb of this.signal._listeners) cb.call(this.signal, ev);
      if (typeof this.signal.onabort === "function") this.signal.onabort.call(this.signal, ev);
    }
  };

  // ReadableStream / WritableStream / TransformStream
  globalThis.ReadableStream = class ReadableStream {
    constructor(source = {}) {
      this._chunks = [];
      this._closed = false;
      this._errored = false;
      this._err = undefined;
      this.locked = false;
      this._pull = source.pull;
      this._cancel = source.cancel;
      this._ctrl = {
        enqueue: (ch) => this._chunks.push(ch),
        close: () => { this._closed = true; },
        error: (e) => { this._errored = true; this._err = e; },
      };
      if (typeof source.start === "function") source.start(this._ctrl);
    }
    getReader() {
      if (this.locked) throw new TypeError("ReadableStream is locked to a reader");
      this.locked = true;
      const self = this;
      return {
        async read() {
          if (self._chunks.length === 0 && !self._closed && !self._errored && typeof self._pull === "function") {
            await self._pull(self._ctrl);
          }
          if (self._errored) throw self._err;
          if (self._chunks.length > 0) return { value: self._chunks.shift(), done: false };
          return { value: undefined, done: true };
        },
        releaseLock() { self.locked = false; },
        async cancel(reason) { self._closed = true; self._chunks = []; if (typeof self._cancel === "function") await self._cancel(reason); },
      };
    }
    async cancel(reason) { this._closed = true; this._chunks = []; if (typeof this._cancel === "function") await this._cancel(reason); }
    async pipeTo(dest) {
      const reader = this.getReader();
      const writer = dest.getWriter();
      while (true) {
        const { value, done } = await reader.read();
        if (done) break;
        await writer.write(value);
      }
      await writer.close();
    }
  };
  globalThis.WritableStream = class WritableStream {
    constructor(sink = {}) {
      this._write = sink.write;
      this._close = sink.close;
      this._ctrl = {};
    }
    getWriter() {
      const self = this;
      return {
        async write(chunk) { if (typeof self._write === "function") await self._write(chunk, self._ctrl); },
        async close() { if (typeof self._close === "function") await self._close(); },
      };
    }
  };
  globalThis.TransformStream = class TransformStream {
    constructor(transformer = {}) {
      let rCtrl;
      this.readable = new ReadableStream({ start(c) { rCtrl = c; } });
      this.writable = new WritableStream({
        async write(chunk) {
          if (typeof transformer.transform === "function") await transformer.transform(chunk, rCtrl);
          else rCtrl.enqueue(chunk);
        },
        async close() {
          if (typeof transformer.flush === "function") await transformer.flush(rCtrl);
          rCtrl.close();
        },
      });
    }
  };

  // Response / Request / fetch
  globalThis.Response = class Response {
    constructor(body = "", init = {}) {
      this._body = body == null ? "" : String(body);
      this.status = init.status !== undefined ? Number(init.status) : 200;
      this.statusText = init.statusText !== undefined ? String(init.statusText) : "OK";
      this.ok = this.status >= 200 && this.status <= 299;
      this.url = init.url || "";
      this.headers = new Headers(init.headers);
      this.bodyUsed = false;
    }
    async text() { this.bodyUsed = true; return this._body; }
    async json() { this.bodyUsed = true; return JSON.parse(this._body); }
    async bytes() { this.bodyUsed = true; return __nimo_utf8_encode(this._body); }
    async arrayBuffer() { this.bodyUsed = true; return __nimo_utf8_encode(this._body).buffer; }
    clone() { return new Response(this._body, { status: this.status, statusText: this.statusText, headers: this.headers, url: this.url }); }
    static json(data, init = {}) {
      const h = new Headers(init.headers);
      if (!h.has("content-type")) h.set("content-type", "application/json");
      return new Response(JSON.stringify(data), { ...init, headers: h });
    }
  };
  globalThis.Request = class Request {
    constructor(input, init = {}) {
      this.url = (input && typeof input === "object" && input.url) ? String(input.url) : String(input);
      this.method = (init.method || (input && input.method) || "GET").toUpperCase();
      this.headers = new Headers(init.headers || (input && input.headers));
      this.body = init.body !== undefined ? String(init.body) : null;
    }
  };
  globalThis.fetch = async function fetch(input, init = {}) {
    if (init && init.signal && init.signal.aborted) throw init.signal.reason;
    const req = new Request(input, init);
    const hdrPairs = [];
    for (const [k, v] of req.headers) hdrPairs.push([k, v]);
    const resp = __nimo_fetch(req.url, req.method, hdrPairs, req.body || "");
    return new Response(resp.body, {
      status: resp.status,
      statusText: resp.statusText,
      headers: resp.headers,
      url: resp.url || req.url,
    });
  };

  // performance & crypto
  const startMono = __nimo_now_ms();
  globalThis.performance = {
    timeOrigin: Date.now(),
    now: () => __nimo_now_ms() - startMono,
  };
  globalThis.crypto = {
    randomUUID: () => __nimo_random_uuid(),
    getRandomValues: (ta) => {
      if (!ArrayBuffer.isView(ta)) throw new TypeError("crypto.getRandomValues requires a TypedArray");
      const bytes = __nimo_random_bytes(ta.byteLength);
      new Uint8Array(ta.buffer, ta.byteOffset, ta.byteLength).set(bytes);
      return ta;
    },
  };
})();
"""

proc installWebApi*(rt: Runtime, opts = WebApiOptions()) =
  let o = opts

  var consoleEntries = 0
  var consoleBytes = 0
  var consoleTruncated = false
  rt.setGlobal("__nimo_console", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let lvl = arg(a, 0, r).strVal
    let arr = arg(a, 1, r)
    var strs: seq[string] = @[]
    for i in 0..<arr.arrayLen():
      strs.add(arr.getIndex(i).strVal)
    if o.onConsole != nil:
      var size = 0
      for x in strs: size += x.len
      let overEntries = o.maxConsoleEntries > 0 and consoleEntries >= o.maxConsoleEntries
      let overBytes = o.maxConsoleBytes > 0 and consoleBytes + size > o.maxConsoleBytes
      if consoleTruncated or overEntries or overBytes:
        if not consoleTruncated:
          consoleTruncated = true
          o.onConsole("warn", @["[console output truncated: limit reached]"])
      else:
        inc consoleEntries
        consoleBytes += size
        o.onConsole(lvl, strs)
    jsUndef(r)
  , length = 2)

  rt.setGlobal("__nimo_now_ms", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsNum(r, monoMsFloat())
  , length = 0)

  rt.setGlobal("__nimo_b64_encode", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsStr(r, encode(arg(a, 0, r).strVal))
  , length = 1)

  rt.setGlobal("__nimo_b64_decode", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsStr(r, decode(arg(a, 0, r).strVal.strip()))
  , length = 1)

  rt.setGlobal("__nimo_utf8_encode", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = arg(a, 0, r).strVal
    let p = if s.len > 0: cast[ptr uint8](unsafeAddr s[0]) else: nil
    wrapOwned(r, nqjs_new_uint8_array_copy(r.qjsCtx, p, csize_t(s.len)))
  , length = 1)

  rt.setGlobal("__nimo_utf8_decode", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let v = arg(a, 0, r)
    var sz: csize_t = 0
    let p = nqjs_get_uint8_array(r.qjsCtx, addr sz, v.raw)
    if p == nil or sz == 0: return jsStr(r, "")
    var s = newString(int(sz))
    copyMem(addr s[0], p, int(sz))
    jsStr(r, s)
  , length = 1)

  rt.setGlobal("__nimo_url_parse", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let rawUrl = arg(a, 0, r).strVal
    let baseStr = if a.len > 1: a[1].strVal else: ""
    var u = parseUri(rawUrl)
    if baseStr.len > 0:
      u = combine(parseUri(baseStr), u)
    if u.scheme.len == 0:
      return jsNull(r)
    let proto = u.scheme & ":"
    let host = if u.port.len > 0: u.hostname & ":" & u.port else: u.hostname
    let origin = proto & "//" & host
    let pathname = if u.path.len > 0: u.path else: "/"
    let search = if u.query.len > 0: "?" & u.query else: ""
    let hash = if u.anchor.len > 0: "#" & u.anchor else: ""
    let href = origin & pathname & search & hash
    r.fromJson(%*{
      "href": href, "origin": origin, "protocol": proto,
      "hostname": u.hostname, "port": u.port, "host": host,
      "pathname": pathname, "search": search, "hash": hash
    })
  , length = 2)

  rt.setGlobal("__nimo_random_uuid", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    var bytes: array[16, byte]
    discard urandom(bytes)
    bytes[6] = (bytes[6] and 0x0F'u8) or 0x40'u8
    bytes[8] = (bytes[8] and 0x3F'u8) or 0x80'u8
    const hex = "0123456789abcdef"
    var s = newStringOfCap(36)
    for i in 0..<16:
      if i in {4, 6, 8, 10}: s.add('-')
      s.add(hex[int(bytes[i] shr 4)])
      s.add(hex[int(bytes[i] and 0xF'u8)])
    jsStr(r, s)
  , length = 0)

  rt.setGlobal("__nimo_random_bytes", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let n = max(0, int(arg(a, 0, r).intVal))
    var buf = newSeq[byte](n)
    if n > 0: discard urandom(buf)
    let p = if n > 0: cast[ptr uint8](addr buf[0]) else: nil
    wrapOwned(r, nqjs_new_uint8_array_copy(r.qjsCtx, p, csize_t(n)))
  , length = 1)

  rt.setGlobal("__nimo_fetch", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    var req = FetchRequest(
      url: arg(a, 0, r).strVal,
      httpMethod: arg(a, 1, r).strVal,
      body: arg(a, 3, r).strVal
    )
    let hdrArr = arg(a, 2, r)
    for i in 0..<hdrArr.arrayLen():
      let pair = hdrArr.getIndex(i)
      req.headers.add((pair.getIndex(0).strVal, pair.getIndex(1).strVal))

    if o.allowUrl != nil and not o.allowUrl(req.url):
      var ex = newException(JsException, "fetch blocked by host policy: " & req.url)
      ex.errName = "TypeError"; ex.errMessage = "fetch blocked by host policy: " & req.url
      raise ex

    var resp: FetchResponse
    if o.fetchHandler != nil:
      resp = o.fetchHandler(req)
    elif o.enableDefaultHttp:
      let client = newHttpClient()
      defer: client.close()
      for kv in req.headers: client.headers[kv.name] = kv.val
      let rHttp = client.request(req.url, httpMethod = parseEnum[HttpMethod]("Http" & req.httpMethod.capitalizeAscii(), HttpGet), body = req.body)
      resp.status = rHttp.code.int
      resp.statusText = rHttp.status
      resp.body = rHttp.body
      resp.url = req.url
      for k, v in rHttp.headers.pairs: resp.headers.add((k, v))
    else:
      var ex = newException(JsException, "fetch is disabled: no HTTP client configured")
      ex.errName = "TypeError"; ex.errMessage = "fetch is disabled: no HTTP client configured"
      raise ex

    if o.maxResponseBytes > 0 and resp.body.len > o.maxResponseBytes:
      var ex = newException(JsException, "fetch response exceeds maxResponseBytes")
      ex.errName = "RangeError"; ex.errMessage = "fetch response exceeds maxResponseBytes"
      raise ex

    var hJson = newJArray()
    for kv in resp.headers: hJson.add(%*[kv.name, kv.val])
    r.fromJson(%*{
      "status": resp.status,
      "statusText": resp.statusText,
      "headers": hJson,
      "body": resp.body,
      "url": if resp.url.len > 0: resp.url else: req.url
    })
  , length = 4)

  discard rt.eval(webApiBootstrapJs, "<webapi>")
