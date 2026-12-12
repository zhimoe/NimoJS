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
