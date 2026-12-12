## Public embedding API for NimoJS (QuickJS-NG static core + moejs/Pi plugin architecture).

import std/[tables, json, sets, algorithm, locks, strutils, atomics]
import ./nimojs/syntax/[token, parser]
import ./nimojs/ts/strip
import ./nimojs/qjs/quickjs
import ./nimojs/engine/errors

export token.SyntaxError
export parser.StopProc
export errors.NimoJsError, errors.InterruptedError, errors.MemoryLimitError,
       errors.ResolveError, errors.HookNotFoundError, errors.NotCallableError,
       errors.ForeignObjectError, errors.ModulePendingError, errors.TooDeepError,
       errors.TooLargeError, errors.InternalError
export quickjs.RawJSValue, quickjs.JSContext, quickjs.JSRuntime, quickjs.JSModuleDef

type
  PromiseState* = enum
    psPending
    psFulfilled
    psRejected

  PromiseRejectionOp* = enum
    prReject
    prHandle

  Stats* = object
    allocBytes*: int64
    peakBytes*: int64
    calls*: int64
    memoryLimitHits*: int64

  JsException* = object of NimoJsError
    errName*: string
    errMessage*: string
    jsStack*: string

  JsValueObj* = object
    rt*: Runtime
    rtp: pointer             ## same runtime as `rt`, as a plain pointer for =destroy (see below)
    raw*: RawJSValue

  JsValue* = ref JsValueObj
  Value* = JsValue

  NativeFunc* = proc(rt: Runtime, thisVal: JsValue, args: openArray[JsValue]): JsValue {.closure.}

  CompileOptions* = object
    typeScript*: bool
    stop*: StopProc

  FunctionOptions* = object
    async*: bool
    generator*: bool
    stop*: StopProc

  Resolver* = proc(referrerName: string, specifier: string): Module {.closure.}

  Importer* = ref object
    resolve*: Resolver
    initMeta*: proc(rt: Runtime, moduleName: string, meta: JsValue) {.closure.}

  Options* = object
    mutableIntrinsics*: bool
    locale*: string
    importer*: Importer
    maxDynamicSource*: int
    disableDynamicCode*: bool
    memoryLimit*: int64
    maxStackBytes*: int      ## 0 = default (1 MiB)
    timeoutMs*: int64        ## per eval/call wall-clock limit; 0 = none

  Module* = ref object
    nameStr*: string
    jsSource*: string
    ts*: bool
    reqList*: seq[string]
    expList*: seq[string]
    starExpList*: seq[string]
    linkedDeps*: Table[string, Module]
    isLinked*: bool
    resolver*: Resolver

  Script* = ref object
    name*: string
    jsSource*: string

  Hook* = object
    exportName*: string
    members*: seq[string]

  DecodeOptions* = object
    maxBytes*: int
    maxDepth*: int

  RuntimeObj* = object
    id*: uint64
    qjsRt*: JSRuntime
    qjsCtx*: JSContext
    opts*: Options
    interruptFlag*: ptr cint
    interruptReason*: string
    nextCbId*: int64
    callbacks*: Table[int64, NativeFunc]
    loadedMod*: Module
    modNamespace*: JsValue
    moduleMap*: Table[string, Module]
    syntheticModules*: Table[string, JsValue]
    rejectionTracker*: proc(p: JsValue, op: PromiseRejectionOp) {.closure.}
    statsObj*: Stats
    closed*: bool
    tainted*: bool           ## set after timeout/interrupt/OOM; a tainted runtime must not be reused
    liveLock: Lock
    live: HashSet[pointer]   ## addresses of live JsValueObj owned by this runtime

  Runtime* = ref RuntimeObj

var gNextRtId {.global.}: Atomic[uint64]
var gDispatchInstalled {.global.}: Atomic[bool]

# ---------------------------------------------------------------------------
# RAII destructors
# ---------------------------------------------------------------------------

proc `=destroy`*(v: var JsValueObj) =
  # NOTE: under --mm:yrc the collector may already have cleared ref fields (`v.rt`) when this
  # hook runs, so the runtime is reached through the plain pointer `rtp`.
  let rtp = v.rtp
  if rtp != nil:
    let rt = cast[ptr RuntimeObj](rtp)  # plain pointer: no refcount traffic inside =destroy
    acquire(rt.liveLock)
    # `close()` detaches every live value (sets v.rtp = nil) under this same lock.
    if v.rtp != nil and not rt.closed and rt.qjsRt != nil:
      nqjs_free_value_rt(rt.qjsRt, v.raw)
      rt.live.excl(cast[pointer](addr v))
      v.rtp = nil
    release(rt.liveLock)

proc track(rt: Runtime, v: JsValue): JsValue =
  acquire(rt.liveLock)
  rt.live.incl(cast[pointer](v))
  release(rt.liveLock)
  v

proc wrapOwned*(rt: Runtime, raw: RawJSValue): JsValue =
  ## Takes ownership of a JSValue (caller must NOT free `raw`).
  rt.track(JsValue(rt: rt, rtp: cast[pointer](rt), raw: raw))

proc wrapDup*(rt: Runtime, raw: RawJSValue): JsValue =
  ## Duplicates `raw` and returns an owned JsValue.
  rt.track(JsValue(rt: rt, rtp: cast[pointer](rt), raw: nqjs_dup_value(rt.qjsCtx, raw)))

# ---------------------------------------------------------------------------
# Value constructors & predicates
# ---------------------------------------------------------------------------

proc jsUndef*(rt: Runtime): JsValue = wrapOwned(rt, nqjs_undefined())
proc jsNull*(rt: Runtime): JsValue = wrapOwned(rt, nqjs_null())
proc jsBool*(rt: Runtime, b: bool): JsValue = wrapOwned(rt, nqjs_new_bool(rt.qjsCtx, if b: 1 else: 0))
proc jsNum*(rt: Runtime, n: float64): JsValue = wrapOwned(rt, nqjs_new_float64(rt.qjsCtx, n))
proc jsInt*(rt: Runtime, n: int64): JsValue = wrapOwned(rt, nqjs_new_int64(rt.qjsCtx, n))
proc jsStr*(rt: Runtime, s: string): JsValue = wrapOwned(rt, toJsString(rt.qjsCtx, s))
proc newJsObject*(rt: Runtime): JsValue = wrapOwned(rt, JS_NewObject(rt.qjsCtx))
proc newJsArray*(rt: Runtime): JsValue = wrapOwned(rt, JS_NewArray(rt.qjsCtx))

proc isUndefined*(v: JsValue): bool {.inline.} = v == nil or nqjs_is_undefined(v.raw) != 0
proc isNull*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_null(v.raw) != 0
proc isNullish*(v: JsValue): bool {.inline.} = v == nil or nqjs_is_undefined(v.raw) != 0 or nqjs_is_null(v.raw) != 0
proc isBool*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_bool(v.raw) != 0
proc isNumber*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_number(v.raw) != 0
proc isString*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_string(v.raw) != 0
proc isObject*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_object(v.raw) != 0
proc isArray*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_array(v.raw) != 0
proc isPromise*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_promise(v.raw) != 0
proc isCallable*(v: JsValue): bool {.inline.} = v != nil and v.rt != nil and nqjs_is_function(v.rt.qjsCtx, v.raw) != 0

proc boolVal*(v: JsValue): bool =
  if v == nil or v.rt == nil: return false
  nqjs_to_bool(v.rt.qjsCtx, v.raw) != 0

proc numVal*(v: JsValue): float64 =
  if v == nil or v.rt == nil: return 0.0
  var d: float64 = 0.0
  discard nqjs_to_float64(v.rt.qjsCtx, addr d, v.raw)
  d

proc intVal*(v: JsValue): int64 =
  if v == nil or v.rt == nil: return 0
  var i: int64 = 0
  discard nqjs_to_int64(v.rt.qjsCtx, addr i, v.raw)
  i

proc strVal*(v: JsValue): string =
  if v == nil or v.rt == nil: return ""
  toNimString(v.rt.qjsCtx, v.raw)

proc arg*(args: openArray[JsValue], i: int, rt: Runtime = nil): JsValue =
  if i < args.len: return args[i]
  if rt != nil: return jsUndef(rt)
  nil

# ---------------------------------------------------------------------------
# Property helpers
# ---------------------------------------------------------------------------

proc getProp*(obj: JsValue, key: string): JsValue =
  if obj == nil or obj.rt == nil: return nil
  wrapOwned(obj.rt, nqjs_get_prop_str(obj.rt.qjsCtx, obj.raw, key.cstring))

proc setProp*(obj: JsValue, key: string, val: JsValue) =
  if obj == nil or obj.rt == nil: return
  let rawV = if val == nil: nqjs_undefined() else: nqjs_dup_value(obj.rt.qjsCtx, val.raw)
  discard nqjs_set_prop_str(obj.rt.qjsCtx, obj.raw, key.cstring, rawV)

proc hasProp*(obj: JsValue, key: string): bool =
  if obj == nil or obj.rt == nil: return false
  nqjs_has_prop_str(obj.rt.qjsCtx, obj.raw, key.cstring) > 0

proc delProp*(obj: JsValue, key: string): bool {.discardable.} =
  if obj == nil or obj.rt == nil: return false
  nqjs_del_prop_str(obj.rt.qjsCtx, obj.raw, key.cstring) > 0

proc getIndex*(arr: JsValue, idx: int): JsValue =
  if arr == nil or arr.rt == nil: return nil
  wrapOwned(arr.rt, nqjs_get_prop_uint32(arr.rt.qjsCtx, arr.raw, uint32(idx)))

proc setIndex*(arr: JsValue, idx: int, val: JsValue) =
  if arr == nil or arr.rt == nil: return
  let rawV = if val == nil: nqjs_undefined() else: nqjs_dup_value(arr.rt.qjsCtx, val.raw)
  discard nqjs_set_prop_uint32(arr.rt.qjsCtx, arr.raw, uint32(idx), rawV)

proc arrayLen*(arr: JsValue): int =
  if arr == nil or arr.rt == nil: return 0
  int(arr.getProp("length").intVal)

# ---------------------------------------------------------------------------
# Exception extraction (maps QuickJS-NG exceptions to NimoJS error types)
# ---------------------------------------------------------------------------

proc checkException*(rt: Runtime, val: RawJSValue) =
  if nqjs_is_exception(val) == 0:
    return
  let ctx = rt.qjsCtx
  let exc = JS_GetException(ctx)
  defer: nqjs_free_value(ctx, exc)

  var errName = "Error"
  var errMsg = ""
  var errStack = ""
  if nqjs_is_object(exc) != 0:
    let nm = nqjs_get_prop_str(ctx, exc, "name")
    if nqjs_is_string(nm) != 0: errName = toNimString(ctx, nm)
    nqjs_free_value(ctx, nm)

    let ms = nqjs_get_prop_str(ctx, exc, "message")
    if nqjs_is_string(ms) != 0: errMsg = toNimString(ctx, ms)
    nqjs_free_value(ctx, ms)

    let st = nqjs_get_prop_str(ctx, exc, "stack")
    if nqjs_is_string(st) != 0: errStack = toNimString(ctx, st)
    nqjs_free_value(ctx, st)
  else:
    errName = ""
    errMsg = toNimString(ctx, exc)

  # Map interrupt & memory limit errors
  if rt.interruptFlag != nil and nqjs_take_expired(rt.interruptFlag) != 0:
    rt.tainted = true
    raise newInterruptedError("timeout", errStack)
  if rt.interruptFlag != nil and rt.interruptFlag[] != 0:
    let reason = if rt.interruptReason.len > 0: rt.interruptReason else: "interrupted"
    rt.tainted = true
    raise newInterruptedError(reason, errStack)
  let lowMsg = errMsg.toLowerAscii()
  if "interrupted" in lowMsg:
    let reason = if rt.interruptReason.len > 0: rt.interruptReason else: "interrupted"
    rt.tainted = true
    raise newInterruptedError(reason, errStack)
  if "out of memory" in lowMsg or (rt.opts.memoryLimit > 0 and errName == "" and (errMsg == "null" or errMsg == "")):
    inc rt.statsObj.memoryLimitHits
    rt.tainted = true
    raise newMemoryLimitError(rt.opts.memoryLimit, nqjs_memory_used(rt.qjsRt), errStack)

  let fullMsg =
    if errName.len > 0 and errMsg.len > 0: errName & ": " & errMsg
    elif errName.len > 0: errName
    else: errMsg
  var ex = newException(JsException, fullMsg)
  ex.errName = errName
  ex.errMessage = errMsg
  ex.jsStack = if errStack.len > 0: fullMsg & "\n" & errStack else: fullMsg
  raise ex

# ---------------------------------------------------------------------------
# Native callback dispatcher & module loader trampolines
# ---------------------------------------------------------------------------

proc nimHostDispatch(ctx: JSContext, thisVal: RawJSValue, argc: cint, argv: ptr UncheckedArray[RawJSValue], cbId: int64, userData: pointer): RawJSValue {.cdecl.} =
  if userData == nil: return nqjs_undefined()
  let rt = cast[Runtime](userData)
  if cbId notin rt.callbacks: return nqjs_undefined()
  let fn = rt.callbacks[cbId]
  let wrappedThis = wrapDup(rt, thisVal)
  var args = newSeq[JsValue](int(argc))
  for i in 0..<int(argc):
    args[i] = wrapDup(rt, argv[i])
  try:
    let res = fn(rt, wrappedThis, args)
    if res == nil: return nqjs_undefined()
    return nqjs_dup_value(ctx, res.raw)
  except JsException as e:
    let msgStr = if e.errMessage.len > 0: e.errMessage else: e.msg
    let err = nqjs_new_error(ctx, msgStr.cstring)
    if e.errName.len > 0:
      discard nqjs_set_prop_str(ctx, err, "name", toJsString(ctx, e.errName))
    return JS_Throw(ctx, err)
  except CatchableError as e:
    let err = nqjs_new_error(ctx, e.msg.cstring)
    return JS_Throw(ctx, err)

proc newFunction*(rt: Runtime, name: string, length: int, fn: NativeFunc): JsValue =
  let id = rt.nextCbId
  inc rt.nextCbId
  rt.callbacks[id] = fn
  wrapOwned(rt, nqjs_new_host_func(rt.qjsCtx, name.cstring, cint(max(0, length)), id))

proc defineMethod*(obj: JsValue, name: string, length: int, fn: NativeFunc) =
  let f = obj.rt.newFunction(name, length, fn)
  obj.setProp(name, f)

proc synthModuleInit(ctx: JSContext, m: JSModuleDef): cint {.cdecl.} =
  let opaque = JS_GetContextOpaque(ctx)
  if opaque == nil: return -1
  let rt = cast[Runtime](opaque)
  let namePtr = nqjs_get_module_name_cstr(ctx, m)
  if namePtr == nil: return -1
  let modName = $namePtr
  nqjs_free_cstring(ctx, namePtr)
  if modName notin rt.syntheticModules:
    return -1
  let obj = rt.syntheticModules[modName]
  discard nqjs_set_module_export(ctx, m, "default", nqjs_dup_value(ctx, obj.raw))
  # Also export every own enumerable property as a named export
  let keysFn = JS_Eval(ctx, "Object.keys", 11, "<keys>", JS_EVAL_TYPE_GLOBAL)
  var arg0 = obj.raw
  let keysArr = JS_Call(ctx, keysFn, nqjs_undefined(), 1, addr arg0)
  nqjs_free_value(ctx, keysFn)
  if nqjs_is_array(keysArr) != 0:
    let lnVal = nqjs_get_prop_str(ctx, keysArr, "length")
    var ln: int32 = 0
    discard nqjs_to_int32(ctx, addr ln, lnVal)
    nqjs_free_value(ctx, lnVal)
    for i in 0..<int(ln):
      let kVal = nqjs_get_prop_uint32(ctx, keysArr, uint32(i))
      let kStr = toNimString(ctx, kVal)
      nqjs_free_value(ctx, kVal)
      let pVal = nqjs_get_prop_str(ctx, obj.raw, kStr.cstring)
      discard nqjs_set_module_export(ctx, m, kStr.cstring, pVal)
  nqjs_free_value(ctx, keysArr)
  0

proc qjsModuleNormalize(ctx: JSContext, baseName, name: cstring, opaque: pointer): cstring {.cdecl.} =
  let spec = $name
  let p = cast[ptr UncheckedArray[char]](js_malloc(ctx, csize_t(spec.len + 1)))
  if spec.len > 0: copyMem(p, unsafeAddr spec[0], spec.len)
  p[spec.len] = '\0'
  cast[cstring](p)

proc qjsModuleLoader(ctx: JSContext, moduleName: cstring, opaque: pointer): JSModuleDef {.cdecl.} =
  if opaque == nil: return nil
  let rt = cast[Runtime](opaque)
  let spec = $moduleName

  # 1. Synthetic host module (node:fs, node:buffer, node:path, niya:*, etc.)
  if spec in rt.syntheticModules:
    let m = nqjs_new_c_module(ctx, spec.cstring, synthModuleInit)
    if m == nil: return nil
    discard nqjs_add_module_export(ctx, m, "default")
    let obj = rt.syntheticModules[spec]
    let keysFn = JS_Eval(ctx, "Object.keys", 11, "<keys>", JS_EVAL_TYPE_GLOBAL)
    var arg0 = obj.raw
    let keysArr = JS_Call(ctx, keysFn, nqjs_undefined(), 1, addr arg0)
    nqjs_free_value(ctx, keysFn)
    if nqjs_is_array(keysArr) != 0:
      let lnVal = nqjs_get_prop_str(ctx, keysArr, "length")
      var ln: int32 = 0
      discard nqjs_to_int32(ctx, addr ln, lnVal)
      nqjs_free_value(ctx, lnVal)
      for i in 0..<int(ln):
        let kVal = nqjs_get_prop_uint32(ctx, keysArr, uint32(i))
        let kStr = toNimString(ctx, kVal)
        nqjs_free_value(ctx, kVal)
        discard nqjs_add_module_export(ctx, m, kStr.cstring)
    nqjs_free_value(ctx, keysArr)
    return m

  # 2. Linked module map or dynamic Importer
  var depMod: Module = nil
  if spec in rt.moduleMap:
    depMod = rt.moduleMap[spec]
  elif rt.opts.importer != nil and rt.opts.importer.resolve != nil:
    try:
      depMod = rt.opts.importer.resolve("", spec)
    except CatchableError as e:
      discard nqjs_throw_reference_error(ctx, e.msg.cstring)
      return nil

  if depMod == nil:
    discard nqjs_throw_reference_error(ctx, ("cannot resolve module \"" & spec & "\"").cstring)
    return nil

  let funcVal = nqjs_eval_module(ctx, depMod.jsSource.cstring, csize_t(depMod.jsSource.len), depMod.nameStr.cstring)
  if nqjs_is_exception(funcVal) != 0:
    return nil
  let mdef = nqjs_val_to_module_def(funcVal)
  let meta = nqjs_get_import_meta(ctx, mdef)
  if nqjs_is_object(meta) != 0:
    discard nqjs_set_prop_str(ctx, meta, "url", toJsString(ctx, depMod.nameStr))
    if rt.opts.importer != nil and rt.opts.importer.initMeta != nil:
      rt.opts.importer.initMeta(rt, depMod.nameStr, wrapDup(rt, meta))
  nqjs_free_value(ctx, meta)
  nqjs_free_value(ctx, funcVal)
  mdef

proc qjsPromiseRejectionTracker(ctx: JSContext, promise: RawJSValue, reason: RawJSValue, isHandled: bool, opaque: pointer) {.cdecl.} =
  if opaque == nil: return
  let rt = cast[Runtime](opaque)
  if rt.rejectionTracker != nil:
    let op = if isHandled: prHandle else: prReject
    rt.rejectionTracker(wrapDup(rt, promise), op)

# ---------------------------------------------------------------------------
# Compilation & Linking
# ---------------------------------------------------------------------------

proc compileWith*(name, source: string, opts = CompileOptions()): Module =
  let sr = stripAndAnalyze(name, source, isModule = true, isTypeScript = opts.typeScript, stop = opts.stop)
  Module(
    nameStr: name,
    jsSource: sr.jsCode,
    ts: opts.typeScript,
    reqList: sr.requests,
    expList: sr.exports,
    starExpList: sr.starExports
  )

proc compile*(name, source: string): Module =
  compileWith(name, source, CompileOptions())

proc compileTS*(name, source: string): Module =
  compileWith(name, source, CompileOptions(typeScript: true))

proc compileScriptWith*(name, source: string, opts = CompileOptions()): Script =
  let sr = stripAndAnalyze(name, source, isModule = false, isTypeScript = opts.typeScript, stop = opts.stop)
  Script(name: name, jsSource: sr.jsCode)

proc compileScript*(name, source: string): Script =
  compileScriptWith(name, source, CompileOptions())

proc compileFunction*(name, params, body: string, opts = FunctionOptions()): Script =
  let js = stripFunctionSource(name, params, body, opts.generator, opts.async, isTypeScript = false, stop = opts.stop)
  Script(name: name, jsSource: js)

proc compileFunctionTS*(name, params, body: string, opts = FunctionOptions()): Script =
  let js = stripFunctionSource(name, params, body, opts.generator, opts.async, isTypeScript = true, stop = opts.stop)
  Script(name: name, jsSource: js)

proc name*(m: Module): string =
  if m != nil: m.nameStr else: ""

proc requests*(m: Module): seq[string] =
  if m != nil: m.reqList else: @[]

proc exports*(m: Module): seq[string] =
  if m == nil: return @[]
  var seen = initHashSet[string]()
  for e in m.expList:
    if e notin seen: seen.incl(e); result.add(e)
  if m.isLinked:
    for spec in m.starExpList:
      if spec in m.linkedDeps:
        for k in m.linkedDeps[spec].exports():
          if k != "default" and k notin seen:
            seen.incl(k); result.add(k)
  result.sort()

proc link*(entry: Module, resolve: Resolver): Module =
  if entry == nil:
    raise newException(NimoJsError, "nimojs: Link of a nil Module")
  var visited = initTable[string, Module]()
  proc linkRec(m: Module): Module =
    if m.nameStr in visited: return visited[m.nameStr]
    let cp = Module(
      nameStr: m.nameStr,
      jsSource: m.jsSource,
      ts: m.ts,
      reqList: m.reqList,
      expList: m.expList,
      starExpList: m.starExpList,
      isLinked: true,
      resolver: resolve
    )
    visited[m.nameStr] = cp
    for spec in m.reqList:
      if resolve == nil:
        raise newResolveError(m.nameStr, 1, 1, spec, "no resolver")
      let dep = resolve(m.nameStr, spec)
      if dep == nil:
        raise newResolveError(m.nameStr, 1, 1, spec, "module not found")
      cp.linkedDeps[spec] = linkRec(dep)
    cp
  linkRec(entry)

proc hook*(m: Module, exportName: string, members: varargs[string]): Hook =
  if m == nil:
    raise newException(HookNotFoundError, "nimojs: hook not found")
  if exportName notin m.exports():
    raise newException(HookNotFoundError, "nimojs: hook not found: " & exportName)
  Hook(exportName: exportName, members: @members)

# ---------------------------------------------------------------------------
# Runtime construction, teardown, microtasks & sandbox setup
# ---------------------------------------------------------------------------

proc drainMicrotasks*(rt: Runtime) =
  while true:
    let rc = nqjs_execute_pending_job(rt.qjsRt)
    if rc == 0: break
    if rc < 0:
      rt.checkException(nqjs_exception())

proc close*(rt: Runtime) =
  if rt == nil or rt.closed: return
  rt.modNamespace = nil
  rt.syntheticModules.clear()
  rt.callbacks.clear()
  # Free every JsValue still referenced from Nim (locals, closures, GC-pending refs) before the
  # context dies; QuickJS asserts on leaked objects. Detached values become inert `undefined`.
  acquire(rt.liveLock)
  for p in rt.live:
    let o = cast[ptr JsValueObj](p)
    nqjs_free_value_rt(rt.qjsRt, o.raw)
    o.raw = nqjs_undefined()
    o.rt = nil
    o.rtp = nil
  rt.live.clear()
  rt.closed = true
  release(rt.liveLock)
  if rt.qjsCtx != nil:
    JS_FreeContext(rt.qjsCtx)
    rt.qjsCtx = nil
  if rt.qjsRt != nil:
    JS_RunGC(rt.qjsRt)
    JS_FreeRuntime(rt.qjsRt)
    rt.qjsRt = nil
  if rt.interruptFlag != nil:
    nqjs_free_limits(rt.interruptFlag)
    rt.interruptFlag = nil

proc codeModeOptions*(): Options =
  ## Strict defaults for untrusted, LLM-generated code (one-shot runtimes).
  Options(memoryLimit: 32 * 1024 * 1024, maxStackBytes: 512 * 1024, timeoutMs: 5000,
          disableDynamicCode: true)

proc pluginOptions*(): Options =
  ## Defaults for installed (semi-trusted) plugins: intrinsics frozen, bounded hooks.
  Options(memoryLimit: 64 * 1024 * 1024, timeoutMs: 2000)

proc newRuntime*(opts = Options()): Runtime =
  if not gDispatchInstalled.exchange(true, moRelaxed):
    nqjs_set_dispatch(nimHostDispatch)

  let qrt = JS_NewRuntime()
  if qrt == nil:
    raise newException(InternalError, "nimojs: failed to allocate QuickJS-NG runtime")
  JS_SetMaxStackSize(qrt, csize_t(if opts.maxStackBytes > 0: opts.maxStackBytes else: 1024 * 1024))
  JS_SetCanBlock(qrt, false)
  if opts.memoryLimit > 0:
    JS_SetMemoryLimit(qrt, csize_t(opts.memoryLimit))

  let qctx = JS_NewContext(qrt)
  if qctx == nil:
    JS_FreeRuntime(qrt)
    raise newException(InternalError, "nimojs: failed to allocate QuickJS-NG context")

  let flagPtr = nqjs_new_limits()
  nqjs_install_interrupt_flag(qrt, flagPtr)

  result = Runtime(
    id: gNextRtId.fetchAdd(1'u64) + 1'u64,
    qjsRt: qrt,
    qjsCtx: qctx,
    opts: opts,
    interruptFlag: flagPtr,
    nextCbId: 1
  )
  initLock(result.liveLock)
  result.live = initHashSet[pointer]()
  JS_SetContextOpaque(qctx, cast[pointer](result))
  nqjs_set_module_loader(qrt, cast[pointer](qjsModuleNormalize), cast[pointer](qjsModuleLoader), cast[pointer](result))
  JS_SetHostPromiseRejectionTracker(qrt, qjsPromiseRejectionTracker, cast[pointer](result))

  # Configure dynamic code restrictions & frozen intrinsics (moejs lockdown model)
  if opts.disableDynamicCode:
    let disableJs = """
      (function() {
        const deny = function() { throw new EvalError("Dynamic code evaluation is disabled"); };
        globalThis.eval = deny;
        globalThis.Function = deny;
      })();
    """
    let r = JS_Eval(qctx, disableJs.cstring, csize_t(disableJs.len), "<init>", JS_EVAL_TYPE_GLOBAL)
    nqjs_free_value(qctx, r)
  elif opts.maxDynamicSource > 0:
    let capJs = """
      (function() {
        const origEval = globalThis.eval;
        const maxLen = """ & $opts.maxDynamicSource & """;
        globalThis.eval = function(src) {
          if (typeof src === "string" && src.length > maxLen) {
            throw new RangeError("Dynamic source exceeds maximum length (" + maxLen + " bytes)");
          }
          return origEval(src);
        };
      })();
    """
    let r = JS_Eval(qctx, capJs.cstring, csize_t(capJs.len), "<init>", JS_EVAL_TYPE_GLOBAL)
    nqjs_free_value(qctx, r)

  # Install queueMicrotask if not present
  let qmtJs = """
    if (typeof globalThis.queueMicrotask !== "function") {
      globalThis.queueMicrotask = function(cb) {
        if (typeof cb !== "function") throw new TypeError("queueMicrotask requires a function");
        Promise.resolve().then(cb);
      };
    }
  """
  let qr = JS_Eval(qctx, qmtJs.cstring, csize_t(qmtJs.len), "<init>", JS_EVAL_TYPE_GLOBAL)
  nqjs_free_value(qctx, qr)

  if not opts.mutableIntrinsics:
    let freezeJs = """
      (function() {
        for (const p of [
          Object.prototype, Array.prototype, Function.prototype, String.prototype,
          Number.prototype, Boolean.prototype, RegExp.prototype, Promise.prototype,
          Map.prototype, Set.prototype, Error.prototype, TypeError.prototype
        ]) {
          try { Object.freeze(p); } catch (_) {}
        }
      })();
    """
    let fr = JS_Eval(qctx, freezeJs.cstring, csize_t(freezeJs.len), "<init>", JS_EVAL_TYPE_GLOBAL)
    nqjs_free_value(qctx, fr)

proc stats*(rt: Runtime): Stats =
  result = rt.statsObj
  if rt.qjsRt != nil:
    let cur = nqjs_memory_used(rt.qjsRt)
    result.allocBytes = cur
    if cur > result.peakBytes: result.peakBytes = cur

proc resetAllocation*(rt: Runtime) =
  if rt.qjsRt != nil: JS_RunGC(rt.qjsRt)

proc releaseCallData*(rt: Runtime) =
  if rt.qjsRt != nil: JS_RunGC(rt.qjsRt)

proc interrupt*(rt: Runtime, reason = "interrupted") =
  ## Thread-safe: may be called from any thread.
  rt.interruptReason = reason
  if rt.interruptFlag != nil:
    rt.interruptFlag[] = 1

proc clearInterrupt*(rt: Runtime) =
  if rt.interruptFlag != nil:
    rt.interruptFlag[] = 0
  rt.interruptReason = ""

proc globalObject*(rt: Runtime): JsValue =
  wrapOwned(rt, JS_GetGlobalObject(rt.qjsCtx))

proc registerSyntheticModule*(rt: Runtime, specifier: string, exportsObj: JsValue) =
  rt.syntheticModules[specifier] = exportsObj

# ---------------------------------------------------------------------------
# JSON & Host Conversion
# ---------------------------------------------------------------------------

proc parseJSON*(rt: Runtime, jsonText: string): JsValue =
  let v = nqjs_parse_json(rt.qjsCtx, jsonText.cstring, csize_t(jsonText.len), "<json>")
  rt.checkException(v)
  wrapOwned(rt, v)

proc parseJSONString*(rt: Runtime, jsonText: string): JsValue {.inline.} =
  rt.parseJSON(jsonText)

proc appendJSON*(rt: Runtime, v: JsValue): string =
  if v == nil: return "null"
  let sVal = nqjs_json_stringify(rt.qjsCtx, v.raw)
  rt.checkException(sVal)
  defer: nqjs_free_value(rt.qjsCtx, sVal)
  if nqjs_is_undefined(sVal) != 0: return "null"
  toNimString(rt.qjsCtx, sVal)

proc toJson*(rt: Runtime, v: JsValue): JsonNode =
  parseJson(rt.appendJSON(v))

proc fromJson*(rt: Runtime, jn: JsonNode): JsValue =
  rt.parseJSON($jn)

proc unmarshal*[T](rt: Runtime, v: JsValue, opts = DecodeOptions()): T =
  let txt = rt.appendJSON(v)
  if opts.maxBytes > 0 and txt.len > opts.maxBytes:
    raise newException(TooLargeError, "nimojs: decoded JSON exceeds maxBytes (" & $txt.len & " > " & $opts.maxBytes & ")")
  to(parseJson(txt), T)

proc unmarshal*[T](rt: Runtime, v: JsValue, target: typedesc[T], opts = DecodeOptions()): T =
  unmarshal[T](rt, v, opts)

proc setGlobal*(rt: Runtime, name: string, val: JsValue) =
  let g = rt.globalObject()
  g.setProp(name, val)

proc setGlobal*(rt: Runtime, name: string, fn: NativeFunc, length = 0) =
  let f = rt.newFunction(name, length, fn)
  rt.setGlobal(name, f)

proc setGlobal*(rt: Runtime, name: string, jn: JsonNode) =
  rt.setGlobal(name, rt.fromJson(jn))

# ---------------------------------------------------------------------------
# Execution: Eval, RunScript, Load, Call, CallFunction, Export
# ---------------------------------------------------------------------------

template withDeadline(rt: Runtime, body: untyped) =
  ## Applies Options.timeoutMs to the enclosed call; nested calls keep the tighter deadline.
  let prevDeadline = if rt.interruptFlag != nil: nqjs_push_deadline(rt.interruptFlag, rt.opts.timeoutMs) else: 0'i64
  try:
    body
  finally:
    if rt.interruptFlag != nil:
      nqjs_restore_deadline(rt.interruptFlag, prevDeadline)
      if prevDeadline == 0: discard nqjs_take_expired(rt.interruptFlag)

proc eval*(rt: Runtime, source: string, name = "<eval>"): JsValue =
  inc rt.statsObj.calls
  withDeadline(rt):
    let v = JS_Eval(rt.qjsCtx, source.cstring, csize_t(source.len), name.cstring, JS_EVAL_TYPE_GLOBAL)
    rt.checkException(v)
    result = wrapOwned(rt, v)
    rt.drainMicrotasks()

proc runScript*(rt: Runtime, s: Script): JsValue =
  if s == nil:
    raise newException(NimoJsError, "nimojs: RunScript of a nil Script")
  rt.eval(s.jsSource, s.name)

proc registerModuleGraph(rt: Runtime, m: Module, visited: var HashSet[string]) =
  if m == nil or m.nameStr in visited: return
  visited.incl(m.nameStr)
  rt.moduleMap[m.nameStr] = m
  for spec, dep in m.linkedDeps:
    rt.moduleMap[spec] = dep
    rt.registerModuleGraph(dep, visited)

proc load*(rt: Runtime, m: Module) =
  if m == nil:
    raise newException(NimoJsError, "nimojs: Load of a nil Module")
  if rt.loadedMod != nil:
    raise newException(NimoJsError, "nimojs: runtime already loaded module " & rt.loadedMod.nameStr)
  rt.loadedMod = m
  var vis = initHashSet[string]()
  rt.registerModuleGraph(m, vis)

  let funcVal = nqjs_eval_module(rt.qjsCtx, m.jsSource.cstring, csize_t(m.jsSource.len), m.nameStr.cstring)
  rt.checkException(funcVal)
  let mdef = nqjs_val_to_module_def(funcVal)
  let meta = nqjs_get_import_meta(rt.qjsCtx, mdef)
  if nqjs_is_object(meta) != 0:
    discard nqjs_set_prop_str(rt.qjsCtx, meta, "url", toJsString(rt.qjsCtx, m.nameStr))
    if rt.opts.importer != nil and rt.opts.importer.initMeta != nil:
      rt.opts.importer.initMeta(rt, m.nameStr, wrapDup(rt, meta))
  nqjs_free_value(rt.qjsCtx, meta)

  var evalWrapped: JsValue
  withDeadline(rt):
    let evalRes = JS_EvalFunction(rt.qjsCtx, funcVal)
    rt.checkException(evalRes)
    evalWrapped = wrapOwned(rt, evalRes)
    rt.drainMicrotasks()

  # Check top-level await promise result if module evaluated asynchronously
  if evalWrapped.isPromise():
    let st = nqjs_promise_state(rt.qjsCtx, evalWrapped.raw)
    if st == JS_PROMISE_REJECTED:
      let reason = nqjs_promise_result(rt.qjsCtx, evalWrapped.raw)
      discard JS_Throw(rt.qjsCtx, reason)
      rt.checkException(nqjs_exception())
    elif st == JS_PROMISE_PENDING:
      raise newException(ModulePendingError, "nimojs: module evaluation still pending (top-level await)")

  let ns = nqjs_get_module_namespace(rt.qjsCtx, mdef)
  rt.checkException(ns)
  rt.modNamespace = wrapOwned(rt, ns)

proc exportVal*(rt: Runtime, name: string): JsValue =
  if rt.modNamespace == nil: return jsUndef(rt)
  rt.modNamespace.getProp(name)

proc callFunction*(rt: Runtime, fnVal: JsValue, thisVal: JsValue, args: varargs[JsValue]): JsValue =
  if fnVal == nil or not fnVal.isCallable():
    raise newException(NotCallableError, "nimojs: not a function")
  if fnVal.rt != nil and fnVal.rt.id != rt.id:
    raise newException(ForeignObjectError, "nimojs: foreign function from another runtime")
  inc rt.statsObj.calls
  var rawArgs = newSeq[RawJSValue](args.len)
  for i, a in args:
    if a != nil and a.rt != nil and a.rt.id != rt.id:
      raise newException(ForeignObjectError, "nimojs: foreign value from another runtime")
    rawArgs[i] = if a == nil: nqjs_undefined() else: a.raw
  let tv = if thisVal == nil: nqjs_undefined() else: thisVal.raw
  let argvPtr = if rawArgs.len > 0: addr rawArgs[0] else: nil
  withDeadline(rt):
    let res = JS_Call(rt.qjsCtx, fnVal.raw, tv, cint(rawArgs.len), argvPtr)
    rt.checkException(res)
    result = wrapOwned(rt, res)
    rt.drainMicrotasks()

proc resolveHook(rt: Runtime, h: Hook): tuple[found: bool, thisVal: JsValue, fnVal: JsValue] =
  if rt.modNamespace == nil: return (false, nil, nil)
  var cur = rt.modNamespace.getProp(h.exportName)
  if cur.isNullish(): return (false, nil, nil)
  var parent: JsValue = jsUndef(rt)
  for m in h.members:
    if not cur.isObject(): return (false, nil, nil)
    parent = cur
    cur = cur.getProp(m)
    if cur.isNullish(): return (false, nil, nil)
  (true, parent, cur)

proc has*(rt: Runtime, h: Hook): bool =
  let (found, _, fnVal) = rt.resolveHook(h)
  found and fnVal.isCallable()

proc call*(rt: Runtime, h: Hook, args: varargs[JsValue]): JsValue =
  let (found, thisVal, fnVal) = rt.resolveHook(h)
  if not found:
    raise newException(HookNotFoundError, "nimojs: hook not found: " & h.exportName)
  if not fnVal.isCallable():
    raise newException(NotCallableError, "nimojs: not a function: " & h.exportName)
  rt.callFunction(fnVal, thisVal, args)

# ---------------------------------------------------------------------------
# Promises
# ---------------------------------------------------------------------------

proc newPromise*(rt: Runtime): tuple[promise: JsValue, resolve: proc(v: JsValue) {.closure.}, reject: proc(v: JsValue) {.closure.}] =
  var funcs: array[2, RawJSValue]
  let pRaw = nqjs_new_promise_capability(rt.qjsCtx, addr funcs[0])
  rt.checkException(pRaw)
  let p = wrapOwned(rt, pRaw)
  let resFn = wrapOwned(rt, funcs[0])
  let rejFn = wrapOwned(rt, funcs[1])
  let resCb = proc(v: JsValue) =
    discard rt.callFunction(resFn, jsUndef(rt), if v == nil: jsUndef(rt) else: v)
  let rejCb = proc(v: JsValue) =
    discard rt.callFunction(rejFn, jsUndef(rt), if v == nil: jsUndef(rt) else: v)
  (p, resCb, rejCb)

proc promiseResult*(p: JsValue): tuple[state: PromiseState, result: JsValue, ok: bool] =
  if p == nil or p.rt == nil or not p.isPromise():
    return (psPending, nil, false)
  let st = nqjs_promise_state(p.rt.qjsCtx, p.raw)
  let pState = case st
    of JS_PROMISE_FULFILLED: psFulfilled
    of JS_PROMISE_REJECTED: psRejected
    else: psPending
  let resRaw = nqjs_promise_result(p.rt.qjsCtx, p.raw)
  (pState, wrapOwned(p.rt, resRaw), true)

proc setPromiseRejectionTracker*(rt: Runtime, cb: proc(p: JsValue, op: PromiseRejectionOp) {.closure.}) =
  rt.rejectionTracker = cb

# ---------------------------------------------------------------------------
# Thread-safe Runtime Pool
# ---------------------------------------------------------------------------

type
  RuntimePool* = ref object
    modObj*: Module
    opts*: Options
    setupFn*: proc(rt: Runtime) {.closure.}
    lock*: Lock
    idle*: seq[Runtime]
    maxSize*: int
    maxRetainedBytes*: int64  ## idle runtimes using more heap than this are discarded (0 = no check)
    discarded*: int64         ## runtimes destroyed instead of being returned to the pool

proc newRuntimePool*(m: Module, maxSize = 8, opts = Options(), setupFn: proc(rt: Runtime) {.closure.} = nil,
                     maxRetainedBytes: int64 = 0): RuntimePool =
  result = RuntimePool(modObj: m, opts: opts, setupFn: setupFn, maxSize: max(1, maxSize),
                       maxRetainedBytes: maxRetainedBytes)
  initLock(result.lock)

proc acquire*(pool: RuntimePool): Runtime =
  acquire(pool.lock)
  if pool.idle.len > 0:
    result = pool.idle.pop()
    release(pool.lock)
    return result
  release(pool.lock)
  result = newRuntime(pool.opts)
  try:
    if pool.setupFn != nil:
      pool.setupFn(result)
    result.load(pool.modObj)
  except CatchableError:
    result.close()
    raise

proc retire*(pool: RuntimePool, rt: Runtime) =
  ## Destroys `rt` instead of returning it to the pool.
  if rt == nil: return
  rt.close()
  acquire(pool.lock)
  inc pool.discarded
  release(pool.lock)

proc release*(pool: RuntimePool, rt: Runtime) =
  ## Returns `rt` for reuse unless it is tainted (timeout/interrupt/OOM), closed, over the
  ## retained-memory high-water mark, or the pool is full; those are destroyed.
  if rt == nil: return
  if rt.closed: return
  var dirty = rt.tainted
  if not dirty:
    rt.clearInterrupt()
    rt.releaseCallData()
    if pool.maxRetainedBytes > 0 and rt.stats().allocBytes > pool.maxRetainedBytes:
      dirty = true
  if dirty:
    pool.retire(rt)
    return
  acquire(pool.lock)
  if pool.idle.len < pool.maxSize:
    pool.idle.add(rt)
    release(pool.lock)
  else:
    release(pool.lock)
    rt.close()
