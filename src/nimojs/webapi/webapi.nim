## Web APIs package for nimojs: console, URL, URLSearchParams, Headers, Request, Response,
## fetch (with allow hook & streaming & memory accounting), AbortController/AbortSignal,
## ReadableStream/WritableStream/TransformStream, performance, crypto.

import std/[tables, sets, strutils, monotimes, times, uri, sysrand, httpclient, json]
import ../../nimojs
import ../engine/[value, vm, builtins_binary, builtins_collections]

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

proc argAt(args: openArray[JsValue], i: int): JsValue {.inline.} =
  if i < args.len: args[i] else: jsUndef()

proc monoMsFloat(): float64 =
  float64(inNanoseconds(getMonoTime() - MonoTime())) / 1_000_000.0

proc installConsole(r: Realm, opts: WebApiOptions) =
  let cons = newJsObject(r)
  var timers = initTable[string, float64]()
  var counts = initTable[string, int]()

  proc emitLog(level: string, args: openArray[JsValue]) =
    var strs: seq[string] = @[]
    for a in args:
      if a.kind == vkString: strs.add(a.strVal)
      elif a.isObject() and a.objVal.kind == okError: strs.add(a.objVal.errStack)
      else: strs.add(jsToString(r, a))
    if opts.onConsole != nil:
      opts.onConsole(level, strs)

  proc addConsoleMethod(l: string) =
    r.defineMethod(cons, l, 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
      emitLog(l, a); jsUndef()
    )
  for lvl in ["log", "info", "warn", "error", "debug", "dir", "trace"]:
    addConsoleMethod(lvl)
  r.defineMethod(cons, "assert", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not jsToBoolean(argAt(a, 0)):
      var rest: seq[JsValue] = @[jsStr("Assertion failed:")]
      for i in 1..<a.len: rest.add(a[i])
      emitLog("error", rest)
    jsUndef()
  )
  r.defineMethod(cons, "time", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let lbl = if a.len > 0: jsToString(r, a[0]) else: "default"
    timers[lbl] = monoMsFloat()
    jsUndef()
  )
  r.defineMethod(cons, "timeEnd", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let lbl = if a.len > 0: jsToString(r, a[0]) else: "default"
    if lbl in timers:
      let dt = monoMsFloat() - timers[lbl]
      timers.del(lbl)
      emitLog("log", [jsStr(lbl & ": " & formatFloat(dt, ffDecimal, 3) & "ms")])
    jsUndef()
  )
  r.defineMethod(cons, "count", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let lbl = if a.len > 0: jsToString(r, a[0]) else: "default"
    let c = counts.getOrDefault(lbl, 0) + 1
    counts[lbl] = c
    emitLog("log", [jsStr(lbl & ": " & $c)])
    jsUndef()
  )
  r.globalObj.defineValue("console", jsObj(cons))

proc installUrlAndParams(r: Realm) =
  type ParamsBox = ref object of RootObj
    entries: seq[tuple[k, v: string]]

  let uspProto = newJsObject(r)
  proc getBox(o: JsObject): ParamsBox =
    if o != nil and o.hostRef != nil: ParamsBox(o.hostRef) else: nil

  proc serializeParams(b: ParamsBox): string =
    var parts: seq[string] = @[]
    for e in b.entries:
      parts.add(encodeUrl(e.k) & "=" & encodeUrl(e.v))
    parts.join("&")

  r.defineMethod(uspProto, "append", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let b = getBox(tv.objVal)
    if b != nil: b.entries.add((jsToString(r, argAt(a, 0)), jsToString(r, argAt(a, 1))))
    jsUndef()
  )
  r.defineMethod(uspProto, "get", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let b = getBox(tv.objVal); let k = jsToString(r, argAt(a, 0))
    if b != nil:
      for e in b.entries:
        if e.k == k: return jsStr(e.v)
    jsNull()
  )
  r.defineMethod(uspProto, "getAll", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let b = getBox(tv.objVal); let k = jsToString(r, argAt(a, 0))
    var outArr: seq[JsValue] = @[]
    if b != nil:
      for e in b.entries:
        if e.k == k: outArr.add(jsStr(e.v))
    jsObj(newJsArray(r, outArr))
  )
  r.defineMethod(uspProto, "has", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let b = getBox(tv.objVal); let k = jsToString(r, argAt(a, 0))
    if b != nil:
      for e in b.entries:
        if e.k == k: return jsBool(true)
    jsBool(false)
  )
  r.defineMethod(uspProto, "set", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let b = getBox(tv.objVal); let k = jsToString(r, argAt(a, 0)); let v = jsToString(r, argAt(a, 1))
    if b != nil:
      var found = false
      var newEntries: seq[tuple[k, v: string]] = @[]
      for e in b.entries:
        if e.k == k:
          if not found:
            newEntries.add((k, v))
            found = true
        else:
          newEntries.add(e)
      if not found: newEntries.add((k, v))
      b.entries = newEntries
    jsUndef()
  )
  r.defineMethod(uspProto, "delete", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let b = getBox(tv.objVal); let k = jsToString(r, argAt(a, 0))
    if b != nil:
      var newEntries: seq[tuple[k, v: string]] = @[]
      for e in b.entries:
        if e.k != k: newEntries.add(e)
      b.entries = newEntries
    jsUndef()
  )
  r.defineMethod(uspProto, "toString", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let b = getBox(tv.objVal)
    jsStr(if b != nil: serializeParams(b) else: "")
  )
  r.defineMethod(uspProto, "entries", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let b = getBox(tv.objVal)
    var idx = 0
    let it = newJsObject(r, r.iteratorProto)
    r.defineMethod(it, "next", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let res = newJsObject(r2)
      if b != nil and idx < b.entries.len:
        let e = b.entries[idx]; inc idx
        res.defineValue("value", jsObj(newJsArray(r2, @[jsStr(e.k), jsStr(e.v)])), enumerable = true)
        res.defineValue("done", jsBool(false), enumerable = true)
      else:
        res.defineValue("value", jsUndef(), enumerable = true)
        res.defineValue("done", jsBool(true), enumerable = true)
      jsObj(res)
    )
    jsObj(it)
  )
  uspProto.symProps[r.symIterator.id] = uspProto.props["entries"]

  proc newUsp(r: Realm, query: string): JsObject =
    let o = newJsObject(r, uspProto)
    let box = ParamsBox()
    var q = query
    if q.startsWith("?"): q = q[1..^1]
    if q.len > 0:
      for part in q.split('&'):
        if part.len == 0: continue
        let eq = part.find('=')
        if eq >= 0:
          box.entries.add((decodeUrl(part[0..<eq]), decodeUrl(part[eq+1..^1])))
        else:
          box.entries.add((decodeUrl(part), ""))
    o.hostRef = box
    o

  let uspCtor = newNativeFunc(r, "URLSearchParams", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let init = argAt(a, 0)
    if init.kind == vkString: return jsObj(newUsp(r, init.strVal))
    let o = newUsp(r, "")
    let box = ParamsBox(o.hostRef)
    if init.isObject():
      for k in ownEnumerableKeys(init.objVal):
        box.entries.add((k, jsToString(r, getProp(r, init.objVal, k))))
    jsObj(o)
  , isCtor = true)
  uspCtor.defineValue("prototype", jsObj(uspProto), writable = false)
  r.globalObj.defineValue("URLSearchParams", jsObj(uspCtor))

  # URL
  let urlProto = newJsObject(r)
  r.defineMethod(urlProto, "toString", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    getProp(r, tv.objVal, "href")
  )
  urlProto.props["toJSON"] = urlProto.props["toString"]

  let urlCtor = newNativeFunc(r, "URL", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let rawUrl = jsToString(r, argAt(a, 0))
    var u = parseUri(rawUrl)
    if a.len > 1 and not a[1].isNullish():
      let base = parseUri(jsToString(r, a[1]))
      u = combine(base, u)
    if u.scheme.len == 0:
      r.raiseTypeError("Invalid URL: " & rawUrl)
    let o = newJsObject(r, urlProto)
    let proto = u.scheme & ":"
    let host = if u.port.len > 0: u.hostname & ":" & u.port else: u.hostname
    let origin = proto & "//" & host
    let pathname = if u.path.len > 0: u.path else: "/"
    let search = if u.query.len > 0: "?" & u.query else: ""
    let hash = if u.anchor.len > 0: "#" & u.anchor else: ""
    let href = origin & pathname & search & hash
    o.defineValue("href", jsStr(href), enumerable = true)
    o.defineValue("origin", jsStr(origin), enumerable = true)
    o.defineValue("protocol", jsStr(proto), enumerable = true)
    o.defineValue("hostname", jsStr(u.hostname), enumerable = true)
    o.defineValue("port", jsStr(u.port), enumerable = true)
    o.defineValue("host", jsStr(host), enumerable = true)
    o.defineValue("pathname", jsStr(pathname), enumerable = true)
    o.defineValue("search", jsStr(search), enumerable = true)
    o.defineValue("hash", jsStr(hash), enumerable = true)
    o.defineValue("searchParams", jsObj(newUsp(r, u.query)), enumerable = true)
    jsObj(o)
  , isCtor = true)
  urlCtor.defineValue("prototype", jsObj(urlProto), writable = false)
  r.globalObj.defineValue("URL", jsObj(urlCtor))

proc installAbortAndStreams(r: Realm) =
  # AbortSignal / AbortController
  let sigProto = newJsObject(r)
  type SignalBox = ref object of RootObj
    aborted: bool
    reason: JsValue
    listeners: seq[JsValue]

  r.defineGetter(sigProto, "aborted", proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsBool(SignalBox(tv.objVal.hostRef).aborted)
  )
  r.defineGetter(sigProto, "reason", proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    SignalBox(tv.objVal.hostRef).reason
  )
  r.defineMethod(sigProto, "throwIfAborted", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let sb = SignalBox(tv.objVal.hostRef)
    if sb.aborted: raise newJsException(r, sb.reason)
    jsUndef()
  )
  r.defineMethod(sigProto, "addEventListener", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let ev = jsToString(r, argAt(a, 0)); let cb = argAt(a, 1)
    if ev == "abort" and cb.isCallable():
      SignalBox(tv.objVal.hostRef).listeners.add(cb)
    jsUndef()
  )
  r.defineMethod(sigProto, "removeEventListener", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let ev = jsToString(r, argAt(a, 0)); let cb = argAt(a, 1)
    if ev == "abort":
      let sb = SignalBox(tv.objVal.hostRef)
      for i in countdown(sb.listeners.high, 0):
        if strictEqual(sb.listeners[i], cb): sb.listeners.delete(i)
    jsUndef()
  )

  let sigCtor = newNativeFunc(r, "AbortSignal", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    r.raiseTypeError("Illegal constructor")
  , isCtor = true)
  r.defineMethod(sigCtor, "abort", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = newJsObject(r, sigProto)
    let reason = if a.len > 0 and a[0].kind != vkUndefined: a[0] else: jsObj(newJsError(r, "AbortError", "The operation was aborted"))
    s.hostRef = SignalBox(aborted: true, reason: reason)
    jsObj(s)
  )
  r.globalObj.defineValue("AbortSignal", jsObj(sigCtor))

  let acProto = newJsObject(r)
  r.defineMethod(acProto, "abort", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let sigObj = getProp(r, tv.objVal, "signal").objVal
    let sb = SignalBox(sigObj.hostRef)
    if not sb.aborted:
      sb.aborted = true
      sb.reason = if a.len > 0 and a[0].kind != vkUndefined: a[0] else: jsObj(newJsError(r, "AbortError", "The operation was aborted"))
      let evObj = newJsObject(r)
      evObj.defineValue("type", jsStr("abort"), enumerable = true)
      for cb in sb.listeners:
        discard callValue(r, cb, jsObj(sigObj), [jsObj(evObj)])
      let onAbort = getProp(r, sigObj, "onabort")
      if onAbort.isCallable():
        discard callValue(r, onAbort, jsObj(sigObj), [jsObj(evObj)])
    jsUndef()
  )
  let acCtor = newNativeFunc(r, "AbortController", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let sig = newJsObject(r, sigProto)
    sig.hostRef = SignalBox(aborted: false, reason: jsUndef())
    let ac = newJsObject(r, acProto)
    ac.defineValue("signal", jsObj(sig), writable = false, enumerable = true)
    jsObj(ac)
  , isCtor = true)
  acCtor.defineValue("prototype", jsObj(acProto), writable = false)
  r.globalObj.defineValue("AbortController", jsObj(acCtor))

  # ReadableStream / WritableStream / TransformStream
  type StreamQueue = ref object of RootObj
    chunks: seq[JsValue]
    closed: bool
    errored: bool
    errorVal: JsValue
    locked: bool
    pullFn: JsValue
    cancelFn: JsValue
    writeFn: JsValue
    closeFn: JsValue
    controller: JsObject

  let rsProto = newJsObject(r)
  r.defineGetter(rsProto, "locked", proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsBool(StreamQueue(tv.objVal.hostRef).locked)
  )
  r.defineMethod(rsProto, "getReader", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let q = StreamQueue(tv.objVal.hostRef)
    if q.locked: r.raiseTypeError("ReadableStream is locked to a reader")
    q.locked = true
    let reader = newJsObject(r)
    r.defineMethod(reader, "read", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let p = newPromiseObj(r2)
      if q.chunks.len == 0 and not q.closed and not q.errored and q.pullFn.isCallable():
        try:
          discard callValue(r2, q.pullFn, jsUndef(), [jsObj(q.controller)])
        except JsException as e:
          q.errored = true; q.errorVal = e.thrown
      if q.errored:
        settlePromise(r2, p, q.errorVal, true)
      elif q.chunks.len > 0:
        let ch = q.chunks[0]; q.chunks.delete(0)
        let res = newJsObject(r2)
        res.defineValue("value", ch, enumerable = true)
        res.defineValue("done", jsBool(false), enumerable = true)
        settlePromise(r2, p, jsObj(res), false)
      else:
        let res = newJsObject(r2)
        res.defineValue("value", jsUndef(), enumerable = true)
        res.defineValue("done", jsBool(true), enumerable = true)
        settlePromise(r2, p, jsObj(res), false)
      jsObj(p)
    )
    r.defineMethod(reader, "releaseLock", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      q.locked = false; jsUndef()
    )
    r.defineMethod(reader, "cancel", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      q.closed = true; q.chunks.setLen(0)
      if q.cancelFn.isCallable(): discard callValue(r2, q.cancelFn, jsUndef(), a2)
      let p = newPromiseObj(r2); settlePromise(r2, p, jsUndef(), false); jsObj(p)
    )
    jsObj(reader)
  )
  r.defineMethod(rsProto, "cancel", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let q = StreamQueue(tv.objVal.hostRef)
    q.closed = true; q.chunks.setLen(0)
    if q.cancelFn.isCallable(): discard callValue(r, q.cancelFn, jsUndef(), a)
    let p = newPromiseObj(r); settlePromise(r, p, jsUndef(), false); jsObj(p)
  )
  r.defineMethod(rsProto, "pipeTo", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let dest = argAt(a, 0)
    let p = newPromiseObj(r)
    let q = StreamQueue(tv.objVal.hostRef)
    let writer = callValue(r, getProp(r, dest.objVal, "getWriter"), dest, [])
    let writeFn = getProp(r, writer.objVal, "write")
    let closeFn = getProp(r, writer.objVal, "close")
    while q.chunks.len > 0:
      let ch = q.chunks[0]; q.chunks.delete(0)
      discard callValue(r, writeFn, writer, [ch])
    discard callValue(r, closeFn, writer, [])
    settlePromise(r, p, jsUndef(), false)
    jsObj(p)
  )
  let rsCtor = newNativeFunc(r, "ReadableStream", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let q = StreamQueue()
    let ctrl = newJsObject(r)
    r.defineMethod(ctrl, "enqueue", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      q.chunks.add(argAt(a2, 0)); jsUndef()
    )
    r.defineMethod(ctrl, "close", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      q.closed = true; jsUndef()
    )
    r.defineMethod(ctrl, "error", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      q.errored = true; q.errorVal = argAt(a2, 0); jsUndef()
    )
    q.controller = ctrl
    let rs = newJsObject(r, rsProto)
    rs.hostRef = q
    let src = argAt(a, 0)
    if src.isObject():
      q.pullFn = getProp(r, src.objVal, "pull")
      q.cancelFn = getProp(r, src.objVal, "cancel")
      let startFn = getProp(r, src.objVal, "start")
      if startFn.isCallable():
        discard callValue(r, startFn, src, [jsObj(ctrl)])
    jsObj(rs)
  , isCtor = true)
  rsCtor.defineValue("prototype", jsObj(rsProto), writable = false)
  r.globalObj.defineValue("ReadableStream", jsObj(rsCtor))

  # WritableStream
  let wsProto = newJsObject(r)
  r.defineMethod(wsProto, "getWriter", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let q = StreamQueue(tv.objVal.hostRef)
    let writer = newJsObject(r)
    r.defineMethod(writer, "write", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let p = newPromiseObj(r2)
      try:
        if q.writeFn.isCallable(): discard callValue(r2, q.writeFn, jsUndef(), [argAt(a2, 0), jsObj(q.controller)])
        settlePromise(r2, p, jsUndef(), false)
      except JsException as e:
        settlePromise(r2, p, e.thrown, true)
      jsObj(p)
    )
    r.defineMethod(writer, "close", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let p = newPromiseObj(r2)
      if q.closeFn.isCallable(): discard callValue(r2, q.closeFn, jsUndef(), [])
      q.closed = true
      settlePromise(r2, p, jsUndef(), false)
      jsObj(p)
    )
    jsObj(writer)
  )
  let wsCtor = newNativeFunc(r, "WritableStream", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let q = StreamQueue(controller: newJsObject(r))
    let sink = argAt(a, 0)
    if sink.isObject():
      q.writeFn = getProp(r, sink.objVal, "write")
      q.closeFn = getProp(r, sink.objVal, "close")
    let ws = newJsObject(r, wsProto)
    ws.hostRef = q
    jsObj(ws)
  , isCtor = true)
  wsCtor.defineValue("prototype", jsObj(wsProto), writable = false)
  r.globalObj.defineValue("WritableStream", jsObj(wsCtor))

  # TransformStream
  let tsCtor = newNativeFunc(r, "TransformStream", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let transformer = argAt(a, 0)
    let transformFn = if transformer.isObject(): getProp(r, transformer.objVal, "transform") else: jsUndef()
    let rq = StreamQueue()
    let ctrl = newJsObject(r)
    r.defineMethod(ctrl, "enqueue", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      rq.chunks.add(argAt(a2, 0)); jsUndef()
    )
    rq.controller = ctrl
    let readable = newJsObject(r, rsProto); readable.hostRef = rq

    let wq = StreamQueue(controller: ctrl)
    wq.writeFn = jsObj(newNativeFunc(r, "write", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let chunk = argAt(a2, 0)
      if transformFn.isCallable(): discard callValue(r2, transformFn, transformer, [chunk, jsObj(ctrl)])
      else: rq.chunks.add(chunk)
      jsUndef()
    ))
    wq.closeFn = jsObj(newNativeFunc(r, "close", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      rq.closed = true; jsUndef()
    ))
    let writable = newJsObject(r, wsProto); writable.hostRef = wq
    let ts = newJsObject(r)
    ts.defineValue("readable", jsObj(readable), enumerable = true)
    ts.defineValue("writable", jsObj(writable), enumerable = true)
    jsObj(ts)
  , isCtor = true)
  r.globalObj.defineValue("TransformStream", jsObj(tsCtor))

proc installFetchApi(r: Realm, opts: WebApiOptions) =
  # Headers
  type HeadersBox = ref object of RootObj
    items: OrderedTable[string, string]

  let hdrProto = newJsObject(r)
  r.defineMethod(hdrProto, "get", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let b = HeadersBox(tv.objVal.hostRef); let k = jsToString(r, argAt(a, 0)).toLowerAscii()
    if k in b.items: jsStr(b.items[k]) else: jsNull()
  )
  r.defineMethod(hdrProto, "set", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let b = HeadersBox(tv.objVal.hostRef)
    b.items[jsToString(r, argAt(a, 0)).toLowerAscii()] = jsToString(r, argAt(a, 1))
    jsUndef()
  )
  r.defineMethod(hdrProto, "append", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let b = HeadersBox(tv.objVal.hostRef); let k = jsToString(r, argAt(a, 0)).toLowerAscii(); let v = jsToString(r, argAt(a, 1))
    if k in b.items: b.items[k] = b.items[k] & ", " & v
    else: b.items[k] = v
    jsUndef()
  )
  r.defineMethod(hdrProto, "has", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsBool(jsToString(r, argAt(a, 0)).toLowerAscii() in HeadersBox(tv.objVal.hostRef).items)
  )
  r.defineMethod(hdrProto, "delete", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    HeadersBox(tv.objVal.hostRef).items.del(jsToString(r, argAt(a, 0)).toLowerAscii())
    jsUndef()
  )
  r.defineMethod(hdrProto, "forEach", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0); let b = HeadersBox(tv.objVal.hostRef)
    for k, v in b.items: discard callValue(r, cb, argAt(a, 1), [jsStr(v), jsStr(k), tv])
    jsUndef()
  )
  let hdrCtor = newNativeFunc(r, "Headers", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let h = newJsObject(r, hdrProto)
    let box = HeadersBox()
    let init = argAt(a, 0)
    if init.isObject():
      if init.objVal.hostRef != nil and init.objVal.hostRef of HeadersBox:
        box.items = HeadersBox(init.objVal.hostRef).items
      else:
        for k in ownEnumerableKeys(init.objVal):
          box.items[k.toLowerAscii()] = jsToString(r, getProp(r, init.objVal, k))
    h.hostRef = box
    jsObj(h)
  , isCtor = true)
  hdrCtor.defineValue("prototype", jsObj(hdrProto), writable = false)
  r.globalObj.defineValue("Headers", jsObj(hdrCtor))

  # Response
  proc makeResponseObj(r: Realm, bodyStr: string, status: int, statusText: string, hdrs: seq[tuple[name, val: string]], urlStr: string): JsObject =
    let res = newJsObject(r)
    let hObj = newJsObject(r, hdrProto)
    let hBox = HeadersBox()
    for kv in hdrs: hBox.items[kv.name.toLowerAscii()] = kv.val
    hObj.hostRef = hBox

    var used = false
    res.defineValue("status", jsInt(int64(status)), enumerable = true)
    res.defineValue("statusText", jsStr(statusText), enumerable = true)
    res.defineValue("ok", jsBool(status >= 200 and status <= 299), enumerable = true)
    res.defineValue("url", jsStr(urlStr), enumerable = true)
    res.defineValue("headers", jsObj(hObj), enumerable = true)
    r.defineGetter(res, "bodyUsed", proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue = jsBool(used))
    r.defineMethod(res, "text", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let p = newPromiseObj(r2)
      used = true
      r2.chargeMem(int64(bodyStr.len))
      settlePromise(r2, p, jsStr(bodyStr), false)
      jsObj(p)
    )
    r.defineMethod(res, "json", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let p = newPromiseObj(r2)
      used = true
      try:
        let jn = parseJson(bodyStr)
        settlePromise(r2, p, jsonNodeToJs(r2, jn), false)
      except JsonParsingError as e:
        settlePromise(r2, p, jsObj(newJsError(r2, "SyntaxError", e.msg)), true)
      jsObj(p)
    )
    r.defineMethod(res, "arrayBuffer", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let p = newPromiseObj(r2)
      used = true
      let ab = newArrayBuffer(r2, bodyStr.len)
      for i, c in bodyStr: ab.bufData[i] = byte(ord(c))
      settlePromise(r2, p, jsObj(ab), false)
      jsObj(p)
    )
    r.defineMethod(res, "bytes", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let p = newPromiseObj(r2)
      used = true
      let ab = newArrayBuffer(r2, bodyStr.len)
      for i, c in bodyStr: ab.bufData[i] = byte(ord(c))
      settlePromise(r2, p, jsObj(newTypedArray(r2, taUint8, ab, 0, bodyStr.len)), false)
      jsObj(p)
    )
    r.defineMethod(res, "clone", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      jsObj(makeResponseObj(r2, bodyStr, status, statusText, hdrs, urlStr))
    )
    res

  let respCtor = newNativeFunc(r, "Response", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let bodyStr = if a.len > 0 and not a[0].isNullish(): jsToString(r, a[0]) else: ""
    var status = 200
    var statusText = "OK"
    var hdrs: seq[tuple[name, val: string]] = @[]
    if a.len > 1 and a[1].isObject():
      let init = a[1].objVal
      if hasProp(r, init, "status"): status = int(jsToInt32(r, getProp(r, init, "status")))
      if hasProp(r, init, "statusText"): statusText = jsToString(r, getProp(r, init, "statusText"))
      if hasProp(r, init, "headers"):
        let hVal = getProp(r, init, "headers")
        if hVal.isObject():
          if hVal.objVal.hostRef != nil and hVal.objVal.hostRef of HeadersBox:
            for k, v in HeadersBox(hVal.objVal.hostRef).items: hdrs.add((k, v))
          else:
            for k in ownEnumerableKeys(hVal.objVal): hdrs.add((k, jsToString(r, getProp(r, hVal.objVal, k))))
    jsObj(makeResponseObj(r, bodyStr, status, statusText, hdrs, ""))
  , isCtor = true)
  r.defineMethod(respCtor, "json", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    var stack = initHashSet[pointer]()
    let (_, txt) = jsToJsonString(r, argAt(a, 0), "", 0, stack)
    jsObj(makeResponseObj(r, txt, 200, "OK", @[("content-type", "application/json")], ""))
  )
  r.globalObj.defineValue("Response", jsObj(respCtor))

  # Request
  let reqCtor = newNativeFunc(r, "Request", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let reqObj = newJsObject(r)
    let inp = argAt(a, 0)
    let url = if inp.isObject() and hasProp(r, inp.objVal, "url"): jsToString(r, getProp(r, inp.objVal, "url"))
              else: jsToString(r, inp)
    var meth = "GET"
    var bodyStr = ""
    var hObj = newJsObject(r, hdrProto)
    hObj.hostRef = HeadersBox()
    if a.len > 1 and a[1].isObject():
      let init = a[1].objVal
      if hasProp(r, init, "method"): meth = jsToString(r, getProp(r, init, "method")).toUpperAscii()
      if hasProp(r, init, "body"): bodyStr = jsToString(r, getProp(r, init, "body"))
      if hasProp(r, init, "headers"):
        let hv = getProp(r, init, "headers")
        if hv.isObject():
          for k in ownEnumerableKeys(hv.objVal):
            HeadersBox(hObj.hostRef).items[k.toLowerAscii()] = jsToString(r, getProp(r, hv.objVal, k))
    reqObj.defineValue("url", jsStr(url), enumerable = true)
    reqObj.defineValue("method", jsStr(meth), enumerable = true)
    reqObj.defineValue("headers", jsObj(hObj), enumerable = true)
    reqObj.defineValue("body", if bodyStr.len > 0: jsStr(bodyStr) else: jsNull(), enumerable = true)
    jsObj(reqObj)
  , isCtor = true)
  r.globalObj.defineValue("Request", jsObj(reqCtor))

  # fetch
  r.defineMethod(r.globalObj, "fetch", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let p = newPromiseObj(r)
    let inp = argAt(a, 0)
    let initVal = argAt(a, 1)
    var req = FetchRequest(httpMethod: "GET")
    if inp.isObject() and hasProp(r, inp.objVal, "url"):
      req.url = jsToString(r, getProp(r, inp.objVal, "url"))
      if hasProp(r, inp.objVal, "method"): req.httpMethod = jsToString(r, getProp(r, inp.objVal, "method")).toUpperAscii()
    else:
      req.url = jsToString(r, inp)

    if initVal.isObject():
      let init = initVal.objVal
      if hasProp(r, init, "signal"):
        let sig = getProp(r, init, "signal")
        if sig.isObject() and jsToBoolean(getProp(r, sig.objVal, "aborted")):
          settlePromise(r, p, getProp(r, sig.objVal, "reason"), true)
          return jsObj(p)
      if hasProp(r, init, "method"): req.httpMethod = jsToString(r, getProp(r, init, "method")).toUpperAscii()
      if hasProp(r, init, "body") and not getProp(r, init, "body").isNullish():
        req.body = jsToString(r, getProp(r, init, "body"))
      if hasProp(r, init, "headers"):
        let hv = getProp(r, init, "headers")
        if hv.isObject():
          if hv.objVal.hostRef != nil and hv.objVal.hostRef of HeadersBox:
            for k, v in HeadersBox(hv.objVal.hostRef).items: req.headers.add((k, v))
          else:
            for k in ownEnumerableKeys(hv.objVal): req.headers.add((k, jsToString(r, getProp(r, hv.objVal, k))))

    if opts.allowUrl != nil and not opts.allowUrl(req.url):
      settlePromise(r, p, jsObj(newJsError(r, "TypeError", "fetch blocked by host policy: " & req.url)), true)
      return jsObj(p)

    try:
      var resp: FetchResponse
      if opts.fetchHandler != nil:
        resp = opts.fetchHandler(req)
      elif opts.enableDefaultHttp:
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
        settlePromise(r, p, jsObj(newJsError(r, "TypeError", "fetch is disabled: no HTTP client configured")), true)
        return jsObj(p)

      if opts.maxResponseBytes > 0 and resp.body.len > opts.maxResponseBytes:
        settlePromise(r, p, jsObj(newJsError(r, "RangeError", "fetch response exceeds maxResponseBytes")), true)
        return jsObj(p)
      r.chargeMem(int64(resp.body.len))
      let resObj = makeResponseObj(r, resp.body, resp.status, resp.statusText, resp.headers, if resp.url.len > 0: resp.url else: req.url)
      settlePromise(r, p, jsObj(resObj), false)
    except CatchableError as e:
      settlePromise(r, p, jsObj(newJsError(r, "TypeError", "fetch failed: " & e.msg)), true)
    jsObj(p)
  )

proc installPerfAndCrypto(r: Realm) =
  # performance
  let originMs = float64(getTime().toUnix()) * 1000.0
  let startMono = monoMsFloat()
  let perf = newJsObject(r)
  perf.defineValue("timeOrigin", jsNum(originMs), writable = false, enumerable = true)
  r.defineMethod(perf, "now", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsNum(monoMsFloat() - startMono)
  )
  r.globalObj.defineValue("performance", jsObj(perf))

  # crypto
  let cryptoObj = newJsObject(r)
  r.defineMethod(cryptoObj, "randomUUID", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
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
    jsStr(s)
  )
  r.defineMethod(cryptoObj, "getRandomValues", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let arr = argAt(a, 0)
    if not arr.isObject() or arr.objVal.kind != okTypedArray:
      r.raiseTypeError("crypto.getRandomValues requires a TypedArray")
    let ta = arr.objVal
    if ta.taByteLen > 0:
      var tmp = newSeq[byte](ta.taByteLen)
      discard urandom(tmp)
      for i in 0..<ta.taByteLen:
        ta.taBuffer.bufData[ta.taByteOffset + i] = tmp[i]
    arr
  )
  r.globalObj.defineValue("crypto", jsObj(cryptoObj))

proc installWebApi*(rt: Runtime, opts = WebApiOptions()) =
  let r = rt.realm()
  installConsole(r, opts)
  installUrlAndParams(r)
  installAbortAndStreams(r)
  installFetchApi(r, opts)
  installPerfAndCrypto(r)
  r.resetAllocation()
