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

const webApiBootstrapJs = staticRead("bootstrap.js")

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
