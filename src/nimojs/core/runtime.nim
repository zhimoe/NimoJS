## Runtime construction/teardown, native callbacks, module loading,
## execution and promises.

import std/[tables, sets, atomics, strutils]
import ../qjs/quickjs
import ../engine/errors
import ./types
import ./value
import ./exception
import ./module

const
  disableDynamicCodeJs = staticRead("js/disable_dynamic_code.js")
  capDynamicSourceJs = staticRead("js/cap_dynamic_source.js")
  queueMicrotaskJs = staticRead("js/queue_microtask.js")
  freezeIntrinsicsJs = staticRead("js/freeze_intrinsics.js")

var gNextRtId {.global.}: Atomic[uint64]
var gDispatchInstalled {.global.}: Atomic[bool]

proc classFinalizerDispatch(rtOpaque: pointer, classId: uint32, opaque: pointer) {.cdecl.} =
  if rtOpaque == nil or opaque == nil: return
  let rt = cast[Runtime](rtOpaque)
  if classId in rt.hostClassFinalizers:
    let fin = rt.hostClassFinalizers[classId]
    if fin != nil:
      try:
        fin(opaque)
      except CatchableError:
        discard  # never let a Nim exception unwind through QuickJS C frames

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
      # Define our own `name`: a frozen Error.prototype.name is non-writable,
      # so JS_SetPropertyStr would silently fail under the default lockdown.
      discard nqjs_define_prop_str(ctx, err, "name", toJsString(ctx, e.errName),
                                   JS_PROP_CONFIGURABLE or JS_PROP_WRITABLE)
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
  discard nqjs_set_module_export(ctx, m, "default", nqjs_dup_value(ctx, obj))
  # Also export every own enumerable property as a named export
  let keysFn = JS_Eval(ctx, "Object.keys", 11, "<keys>", JS_EVAL_TYPE_GLOBAL)
  var arg0 = obj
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
      let pVal = nqjs_get_prop_str(ctx, obj, kStr.cstring)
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
    var arg0 = obj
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
  # Free every JsValue still referenced from Nim (locals, closures, GC-pending refs) before the
  # context dies; QuickJS asserts on leaked objects. Detached values become inert `undefined`.
  # Do this before clearing Nim tables: their closure environments may hold JsValues whose
  # destructors would otherwise run while `live` is still being torn down.
  rt.detachLiveValues()
  if rt.qjsRt != nil:
    if nqjs_is_undefined(rt.modNamespace) == 0:
      nqjs_free_value_rt(rt.qjsRt, rt.modNamespace)
    for _, raw in rt.moduleNamespaces:
      nqjs_free_value_rt(rt.qjsRt, raw)
    for _, raw in rt.syntheticModules:
      nqjs_free_value_rt(rt.qjsRt, raw)
  rt.modNamespace = nqjs_undefined()
  rt.moduleNamespaces.clear()
  rt.syntheticModules.clear()
  if rt.qjsCtx != nil:
    JS_FreeContext(rt.qjsCtx)
    rt.qjsCtx = nil
  if rt.qjsRt != nil:
    JS_RunGC(rt.qjsRt)
    JS_FreeRuntime(rt.qjsRt)  # runs host-class finalizers via runtime opaque
    rt.qjsRt = nil
  rt.hostClassFinalizers.clear()
  if rt.interruptFlag != nil:
    nqjs_free_limits(rt.interruptFlag)
    rt.interruptFlag = nil
  rt.callbacks.clear()
  rt.pluginContext = nil
  rt.nodeContext = nil
  rt.hostRefs.setLen(0)

proc newRuntime*(opts = Options()): Runtime =
  if not gDispatchInstalled.exchange(true, moRelaxed):
    nqjs_set_dispatch(nimHostDispatch)
    nqjs_set_class_finalizer_dispatch(classFinalizerDispatch)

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
    nextCbId: 1,
    modNamespace: nqjs_undefined()
  )
  result.initRuntimeState()
  JS_SetContextOpaque(qctx, cast[pointer](result))
  JS_SetRuntimeOpaque(qrt, cast[pointer](result))
  if opts.gcThreshold > 0:
    JS_SetGCThreshold(qrt, csize_t(opts.gcThreshold))
  nqjs_set_module_loader(qrt, cast[pointer](qjsModuleNormalize), cast[pointer](qjsModuleLoader), cast[pointer](result))
  JS_SetHostPromiseRejectionTracker(qrt, qjsPromiseRejectionTracker, cast[pointer](result))

  # Configure dynamic code restrictions & frozen intrinsics (moejs lockdown model)
  if opts.disableDynamicCode:
    let r = JS_Eval(qctx, disableDynamicCodeJs.cstring, csize_t(disableDynamicCodeJs.len), "<init>", JS_EVAL_TYPE_GLOBAL)
    nqjs_free_value(qctx, r)
  elif opts.maxDynamicSource > 0:
    let capJs = capDynamicSourceJs.replace("__NIMO_MAX_DYNAMIC_SOURCE__", $opts.maxDynamicSource)
    let r = JS_Eval(qctx, capJs.cstring, csize_t(capJs.len), "<init>", JS_EVAL_TYPE_GLOBAL)
    nqjs_free_value(qctx, r)

  # Install queueMicrotask if not present
  let qr = JS_Eval(qctx, queueMicrotaskJs.cstring, csize_t(queueMicrotaskJs.len), "<init>", JS_EVAL_TYPE_GLOBAL)
  nqjs_free_value(qctx, qr)

  if not opts.mutableIntrinsics:
    let fr = JS_Eval(qctx, freezeIntrinsicsJs.cstring, csize_t(freezeIntrinsicsJs.len), "<init>", JS_EVAL_TYPE_GLOBAL)
    nqjs_free_value(qctx, fr)

proc updateStackTop*(rt: Runtime) =
  ## Refresh QuickJS's stack base for the calling thread. A runtime reused on a
  ## different thread (RuntimePool.acquire) must do this or stack-limit checks
  ## compare against the creating thread's stack and report a false overflow.
  if rt.qjsRt != nil: JS_UpdateStackTop(rt.qjsRt)

proc stats*(rt: Runtime): Stats =
  result = rt.statsObj
  if rt.qjsRt != nil:
    let cur = nqjs_memory_used(rt.qjsRt)
    result.allocBytes = cur
    if cur > result.peakBytes: result.peakBytes = cur

proc memoryUsage*(rt: Runtime): MemoryUsage =
  ## Detailed QuickJS heap accounting (counts and sizes by object kind).
  if rt == nil or rt.qjsRt == nil: return
  var raw: array[26, int64]
  nqjs_memory_usage(rt.qjsRt, addr raw[0])
  result.mallocSize = raw[0]
  result.mallocLimit = raw[1]
  result.memoryUsedSize = raw[2]
  result.mallocCount = raw[3]
  result.memoryUsedCount = raw[4]
  result.atomCount = raw[5]
  result.atomSize = raw[6]
  result.strCount = raw[7]
  result.strSize = raw[8]
  result.objCount = raw[9]
  result.objSize = raw[10]
  result.propCount = raw[11]
  result.propSize = raw[12]
  result.shapeCount = raw[13]
  result.shapeSize = raw[14]
  result.jsFuncCount = raw[15]
  result.jsFuncSize = raw[16]
  result.jsFuncCodeSize = raw[17]
  result.jsFuncPc2lineCount = raw[18]
  result.jsFuncPc2lineSize = raw[19]
  result.cFuncCount = raw[20]
  result.arrayCount = raw[21]
  result.fastArrayCount = raw[22]
  result.fastArrayElements = raw[23]
  result.binaryObjectCount = raw[24]
  result.binaryObjectSize = raw[25]

proc resetAllocation*(rt: Runtime) =
  if rt.qjsRt != nil: JS_RunGC(rt.qjsRt)

proc releaseCallData*(rt: Runtime) =
  if rt.qjsRt != nil: JS_RunGC(rt.qjsRt)

proc runGC*(rt: Runtime) =
  if rt.qjsRt != nil: JS_RunGC(rt.qjsRt)

proc setMemoryLimit*(rt: Runtime, bytes: int64) =
  ## Updates the heap limit in place (0 = unlimited).
  if rt == nil: return
  rt.opts.memoryLimit = max(0'i64, bytes)
  if rt.qjsRt != nil: JS_SetMemoryLimit(rt.qjsRt, csize_t(rt.opts.memoryLimit))

proc setTimeoutMs*(rt: Runtime, ms: int64) =
  ## Updates the per-call wall-clock limit in place (0 = none).
  if rt != nil: rt.opts.timeoutMs = max(0'i64, ms)

proc setMaxStackBytes*(rt: Runtime, bytes: int) =
  ## Updates the JS stack limit (0 restores the 1 MiB default).
  if rt == nil: return
  rt.opts.maxStackBytes = max(0, bytes)
  if rt.qjsRt != nil:
    JS_SetMaxStackSize(rt.qjsRt, csize_t(if rt.opts.maxStackBytes > 0: rt.opts.maxStackBytes else: 1024 * 1024))

proc gcThreshold*(rt: Runtime): int64 =
  if rt == nil or rt.qjsRt == nil: return 0
  int64(JS_GetGCThreshold(rt.qjsRt))

proc setGCThreshold*(rt: Runtime, bytes: int64) =
  if rt == nil: return
  rt.opts.gcThreshold = max(0'i64, bytes)
  if rt.qjsRt != nil: JS_SetGCThreshold(rt.qjsRt, csize_t(rt.opts.gcThreshold))

proc quickjsVersion*(): string =
  ## Version of the embedded QuickJS-NG engine, e.g. "0.18.0".
  $nqjs_version()

proc interrupt*(rt: Runtime, reason = "interrupted") =
  ## Thread-safe: may be called from any thread.
  rt.setInterruptReason(reason)
  if rt.interruptFlag != nil:
    rt.interruptFlag[] = 1

proc clearInterrupt*(rt: Runtime) =
  if rt.interruptFlag != nil:
    rt.interruptFlag[] = 0
  rt.setInterruptReason("")

proc globalObject*(rt: Runtime): JsValue =
  wrapOwned(rt, JS_GetGlobalObject(rt.qjsCtx))

proc registerSyntheticModule*(rt: Runtime, specifier: string, exportsObj: JsValue) =
  if exportsObj == nil:
    raise newException(NimoJsError, "nimojs: nil synthetic module")
  if specifier in rt.syntheticModules and rt.qjsRt != nil:
    nqjs_free_value_rt(rt.qjsRt, rt.syntheticModules[specifier])
  rt.syntheticModules[specifier] = nqjs_dup_value(rt.qjsCtx, exportsObj.raw)

proc setDumpFlags*(rt: Runtime, flags: uint64) =
  ## Enables QuickJS runtime dumps (e.g. `JS_DUMP_LEAKS`). Dump output is only
  ## compiled in when the library is built with `-d:nimojsDumpLeaks`.
  if rt.qjsRt != nil: JS_SetDumpFlags(rt.qjsRt, flags)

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

proc evalWith*(rt: Runtime, source: string, name = "<eval>", strict = false, async = false): JsValue =
  ## Evaluates a classic script. `strict` forces strict mode; `async` allows top-level
  ## await (the return value is then a Promise).
  inc rt.statsObj.calls
  var flags = JS_EVAL_TYPE_GLOBAL
  if strict: flags = flags or JS_EVAL_FLAG_STRICT
  if async: flags = flags or JS_EVAL_FLAG_ASYNC
  withDeadline(rt):
    let v = nqjs_eval_flags(rt.qjsCtx, source.cstring, csize_t(source.len), name.cstring, flags)
    rt.checkException(v)
    result = wrapOwned(rt, v)
    rt.drainMicrotasks()

proc eval*(rt: Runtime, source: string, name = "<eval>"): JsValue =
  rt.evalWith(source, name)

proc runScript*(rt: Runtime, s: Script): JsValue =
  if s == nil:
    raise newException(NimoJsError, "nimojs: RunScript of a nil Script")
  rt.evalWith(s.jsSource, s.name, strict = s.strict)

proc registerModuleGraph(rt: Runtime, m: Module, visited: var HashSet[string]) =
  if m == nil or m.nameStr in visited: return
  visited.incl(m.nameStr)
  rt.moduleMap[m.nameStr] = m
  for spec, dep in m.linkedDeps:
    rt.moduleMap[spec] = dep
    rt.registerModuleGraph(dep, visited)

proc initImportMeta(rt: Runtime, mdef: JSModuleDef, name: string) =
  let meta = nqjs_get_import_meta(rt.qjsCtx, mdef)
  if nqjs_is_object(meta) != 0:
    discard nqjs_set_prop_str(rt.qjsCtx, meta, "url", toJsString(rt.qjsCtx, name))
    if rt.opts.importer != nil and rt.opts.importer.initMeta != nil:
      rt.opts.importer.initMeta(rt, name, wrapDup(rt, meta))
  nqjs_free_value(rt.qjsCtx, meta)

proc evalCompiledModule(rt: Runtime, funcVal: RawJSValue, mdef: JSModuleDef, modName: string) =
  ## Consumes `funcVal`, evaluates it, checks top-level await and records the
  ## module namespace under `modName`.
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
  if modName in rt.moduleNamespaces:
    nqjs_free_value_rt(rt.qjsRt, rt.moduleNamespaces[modName])
  rt.moduleNamespaces[modName] = nqjs_dup_value(rt.qjsCtx, ns)
  if nqjs_is_undefined(rt.modNamespace) == 0:
    nqjs_free_value_rt(rt.qjsRt, rt.modNamespace)
  rt.modNamespace = ns

proc load*(rt: Runtime, m: Module) =
  ## Instantiates and evaluates a module (or linked graph). Multiple modules may
  ## be loaded into the same runtime; hooks and `exportVal(moduleName, ...)`
  ## address each module's own namespace, while `exportVal(name)` uses the latest.
  if m == nil:
    raise newException(NimoJsError, "nimojs: Load of a nil Module")
  var vis = initHashSet[string]()
  rt.registerModuleGraph(m, vis)

  let funcVal = nqjs_eval_module(rt.qjsCtx, m.jsSource.cstring, csize_t(m.jsSource.len), m.nameStr.cstring)
  rt.checkException(funcVal)
  let mdef = nqjs_val_to_module_def(funcVal)
  try:
    initImportMeta(rt, mdef, m.nameStr)
  except CatchableError:
    nqjs_free_value(rt.qjsCtx, funcVal)
    raise
  rt.loadedMod = m
  rt.evalCompiledModule(funcVal, mdef, m.nameStr)

proc moduleNamespace*(rt: Runtime, moduleName: string): JsValue =
  ## Returns the namespace object of a loaded module (undefined if not loaded).
  if moduleName in rt.moduleNamespaces:
    return wrapDup(rt, rt.moduleNamespaces[moduleName])
  jsUndef(rt)

proc exportVal*(rt: Runtime, name: string): JsValue =
  if nqjs_is_undefined(rt.modNamespace) != 0: return jsUndef(rt)
  wrapOwned(rt, nqjs_get_prop_str(rt.qjsCtx, rt.modNamespace, name.cstring))

proc exportVal*(rt: Runtime, moduleName, name: string): JsValue =
  ## Reads an export from a specific loaded module.
  if moduleName notin rt.moduleNamespaces: return jsUndef(rt)
  wrapOwned(rt, nqjs_get_prop_str(rt.qjsCtx, rt.moduleNamespaces[moduleName], name.cstring))

proc evalModule*(rt: Runtime, name, source: string, isTypeScript = false): JsValue =
  ## Compiles and evaluates an inline ES module and returns its namespace object.
  let m = if isTypeScript: compileTS(name, source) else: compile(name, source)
  rt.load(m)
  rt.moduleNamespace(name)

proc compileBytecode*(rt: Runtime, source: string, name = "<bytecode>", strict = false): seq[byte] =
  ## Compiles a classic script to QuickJS bytecode. Bytecode is tied to the
  ## QuickJS-NG version/architecture and must only come from trusted input.
  var flags = JS_EVAL_TYPE_GLOBAL or JS_EVAL_FLAG_COMPILE_ONLY
  if strict: flags = flags or JS_EVAL_FLAG_STRICT
  let funVal = nqjs_eval_flags(rt.qjsCtx, source.cstring, csize_t(source.len), name.cstring, flags)
  rt.checkException(funVal)
  defer: nqjs_free_value(rt.qjsCtx, funVal)
  var sz: csize_t = 0
  let p = nqjs_write_object(rt.qjsCtx, addr sz, funVal, JS_WRITE_OBJ_BYTECODE)
  if p == nil:
    raise newException(InternalError, "nimojs: failed to serialize script bytecode")
  defer: nqjs_free_bytes(rt.qjsCtx, p)
  result = newSeq[byte](int(sz))
  if sz > 0: copyMem(addr result[0], p, int(sz))

proc evalBytecode*(rt: Runtime, bytecode: openArray[byte]): JsValue =
  ## Evaluates script bytecode produced by `compileBytecode`.
  if bytecode.len == 0:
    raise newException(NimoJsError, "nimojs: empty bytecode")
  let buf = cast[ptr uint8](unsafeAddr bytecode[0])
  let funVal = nqjs_read_object(rt.qjsCtx, buf, csize_t(bytecode.len), JS_READ_OBJ_BYTECODE)
  rt.checkException(funVal)
  inc rt.statsObj.calls
  withDeadline(rt):
    let res = JS_EvalFunction(rt.qjsCtx, funVal)
    rt.checkException(res)
    result = wrapOwned(rt, res)
    rt.drainMicrotasks()

proc compileModuleBytecode*(rt: Runtime, name, source: string, isTypeScript = false): seq[byte] =
  ## Compiles an ES module (optionally TypeScript) to bytecode.
  let m = if isTypeScript: compileTS(name, source) else: compile(name, source)
  let modVal = nqjs_eval_module(rt.qjsCtx, m.jsSource.cstring, csize_t(m.jsSource.len), m.nameStr.cstring)
  rt.checkException(modVal)
  defer: nqjs_free_value(rt.qjsCtx, modVal)
  var sz: csize_t = 0
  let p = nqjs_write_object(rt.qjsCtx, addr sz, modVal, JS_WRITE_OBJ_BYTECODE)
  if p == nil:
    raise newException(InternalError, "nimojs: failed to serialize module bytecode")
  defer: nqjs_free_bytes(rt.qjsCtx, p)
  result = newSeq[byte](int(sz))
  if sz > 0: copyMem(addr result[0], p, int(sz))

proc loadModuleBytecode*(rt: Runtime, bytecode: openArray[byte], name = ""): JsValue =
  ## Loads module bytecode produced by `compileModuleBytecode` and returns its namespace.
  if bytecode.len == 0:
    raise newException(NimoJsError, "nimojs: empty module bytecode")
  let buf = cast[ptr uint8](unsafeAddr bytecode[0])
  let modVal = nqjs_read_object(rt.qjsCtx, buf, csize_t(bytecode.len), JS_READ_OBJ_BYTECODE)
  rt.checkException(modVal)
  let mdef = nqjs_val_to_module_def(modVal)
  if nqjs_resolve_module(rt.qjsCtx, modVal) < 0:
    nqjs_free_value(rt.qjsCtx, modVal)
    rt.checkException(nqjs_exception())
    raise newException(InternalError, "nimojs: failed to resolve module bytecode")
  var modName = name
  if modName.len == 0:
    let p = nqjs_get_module_name_cstr(rt.qjsCtx, mdef)
    if p != nil:
      modName = $p
      nqjs_free_cstring(rt.qjsCtx, p)
  try:
    initImportMeta(rt, mdef, modName)
  except CatchableError:
    nqjs_free_value(rt.qjsCtx, modVal)
    raise
  rt.evalCompiledModule(modVal, mdef, modName)
  rt.moduleNamespace(modName)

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
  var nsRaw = rt.modNamespace
  if h.module.len > 0:
    if h.module in rt.moduleNamespaces:
      nsRaw = rt.moduleNamespaces[h.module]
    elif rt.loadedMod == nil or rt.loadedMod.nameStr != h.module:
      # The hook was created from a module that was not loaded under that name
      # (for example a manually constructed Hook). Fall back to the latest module.
      discard
  if nqjs_is_undefined(nsRaw) != 0: return (false, nil, nil)
  var cur = wrapOwned(rt, nqjs_get_prop_str(rt.qjsCtx, nsRaw, h.exportName.cstring))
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

proc callMethod*(obj: JsValue, name: string, args: varargs[JsValue]): JsValue =
  ## Calls `obj[name](args...)` with `this = obj`.
  if obj == nil or not obj.usable:
    raise newException(NotCallableError, "nimojs: not a function: " & name)
  let fnVal = obj.getProp(name)
  if not fnVal.isCallable():
    raise newException(NotCallableError, "nimojs: not a function: " & name)
  obj.rt.callFunction(fnVal, obj, args)

# ---------------------------------------------------------------------------
# Host classes (custom JS classes with opaque native data)
# ---------------------------------------------------------------------------

proc defineHostClass*(rt: Runtime, name: string,
                      finalizer: proc(p: pointer) {.closure.} = nil): HostClass =
  ## Registers a custom QuickJS class. Objects created with `newHostObject`
  ## carry an opaque native pointer; `finalizer` is invoked with that pointer
  ## when the object is collected or the runtime is freed.
  var classId: uint32 = 0
  if nqjs_new_class(rt.qjsRt, name.cstring, addr classId) != 0:
    raise newException(InternalError, "nimojs: failed to define host class " & name)
  let ctx = rt.qjsCtx
  let protoRaw = JS_NewObject(ctx)
  rt.checkException(protoRaw)
  nqjs_set_class_proto(ctx, classId, nqjs_dup_value(ctx, protoRaw))
  let proto = wrapOwned(rt, protoRaw)
  if finalizer != nil:
    rt.hostClassFinalizers[classId] = finalizer
  HostClass(classId: classId, name: name, proto: proto)

proc newHostObject*(rt: Runtime, cls: HostClass, data: pointer): JsValue =
  ## Creates an instance of `cls` wrapping `data` (ownership of `data` moves to
  ## the JS object and is released by the class finalizer, if any).
  if cls == nil:
    raise newException(NimoJsError, "nimojs: nil HostClass")
  let v = nqjs_new_object_class(rt.qjsCtx, cls.classId)
  rt.checkException(v)
  if data != nil and nqjs_set_opaque(v, data) != 0:
    nqjs_free_value(rt.qjsCtx, v)
    raise newException(InternalError, "nimojs: failed to attach host data")
  wrapOwned(rt, v)

proc hostData*(obj: JsValue, cls: HostClass): pointer =
  ## Returns the native pointer stored in a host object, or nil if `obj` is not
  ## an instance of `cls`.
  if obj == nil or cls == nil or not obj.usable: return nil
  if nqjs_get_class_id(obj.raw) != cls.classId: return nil
  nqjs_get_opaque(obj.raw, cls.classId)

proc newHostConstructor*(rt: Runtime, cls: HostClass, name: string, length = 0,
                         ctor: proc(rt: Runtime, args: openArray[JsValue]): pointer {.closure.}): JsValue =
  ## Creates a JS constructor function for `cls`. Calling it with `new` invokes
  ## `ctor` and returns a new host object wrapping its pointer. The returned
  ## function's `.prototype` is the class prototype, so `instanceof` works.
  if cls == nil:
    raise newException(NimoJsError, "nimojs: nil HostClass")
  if rt.nextCbId > int32.high.int64:
    raise newException(InternalError, "nimojs: too many native callbacks")
  let id = rt.nextCbId
  inc rt.nextCbId
  rt.callbacks[id] = proc(r: Runtime, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let data = ctor(r, args)
    r.newHostObject(cls, data)
  let rawFn = nqjs_new_host_constructor(rt.qjsCtx, name.cstring, cint(max(0, length)),
                                        cint(id), cls.proto.raw)
  rt.checkException(rawFn)
  wrapOwned(rt, rawFn)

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

proc newSettledPromise*(rt: Runtime, isReject: bool, value: JsValue): JsValue =
  ## Creates an already-fulfilled or already-rejected Promise.
  let rawVal = if value == nil: nqjs_undefined() else: value.raw
  let p = nqjs_new_settled_promise(rt.qjsCtx, if isReject: 1 else: 0, rawVal)
  rt.checkException(p)
  wrapOwned(rt, p)

proc markPromiseHandled*(p: JsValue) =
  ## Marks a rejected Promise as handled so no unhandled-rejection hook fires.
  if p != nil and p.usable:
    nqjs_promise_mark_as_handled(p.rt.qjsCtx, p.raw)

proc setPromiseRejectionTracker*(rt: Runtime, cb: proc(p: JsValue, op: PromiseRejectionOp) {.closure.}) =
  rt.rejectionTracker = cb
