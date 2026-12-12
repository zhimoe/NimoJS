## Runtime construction/teardown, native callbacks, module loading,
## execution and promises.

import std/[tables, sets, atomics, strutils]
import ../qjs/quickjs
import ../engine/errors
import ./types
import ./value
import ./exception

const
  disableDynamicCodeJs = staticRead("js/disable_dynamic_code.js")
  capDynamicSourceJs = staticRead("js/cap_dynamic_source.js")
  queueMicrotaskJs = staticRead("js/queue_microtask.js")
  freezeIntrinsicsJs = staticRead("js/freeze_intrinsics.js")

var gNextRtId {.global.}: Atomic[uint64]
var gDispatchInstalled {.global.}: Atomic[bool]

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
    for _, raw in rt.syntheticModules:
      nqjs_free_value_rt(rt.qjsRt, raw)
  rt.modNamespace = nqjs_undefined()
  rt.syntheticModules.clear()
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
  rt.callbacks.clear()
  rt.pluginContext = nil
  rt.nodeContext = nil
  rt.hostRefs.setLen(0)
  # Under ORC a closed runtime object can stay alive because JsValues created
  # before the ORC destructor guard was needed keep a ref to it; drop the
  # payloads so the retained cell stays small.
  rt.loadedMod = nil
  rt.moduleMap.clear()
  rt.opts = Options()
  rt.interruptReason = ""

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
    nextCbId: 1,
    modNamespace: nqjs_undefined()
  )
  result.initRuntimeState()
  JS_SetContextOpaque(qctx, cast[pointer](result))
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

proc resetAllocation*(rt: Runtime) =
  if rt.qjsRt != nil: JS_RunGC(rt.qjsRt)

proc releaseCallData*(rt: Runtime) =
  if rt.qjsRt != nil: JS_RunGC(rt.qjsRt)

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
  if rt.qjsRt != nil and nqjs_is_undefined(rt.modNamespace) == 0:
    nqjs_free_value_rt(rt.qjsRt, rt.modNamespace)
  rt.modNamespace = ns

proc exportVal*(rt: Runtime, name: string): JsValue =
  if nqjs_is_undefined(rt.modNamespace) != 0: return jsUndef(rt)
  wrapOwned(rt, nqjs_get_prop_str(rt.qjsCtx, rt.modNamespace, name.cstring))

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
  if nqjs_is_undefined(rt.modNamespace) != 0: return (false, nil, nil)
  var cur = wrapOwned(rt, nqjs_get_prop_str(rt.qjsCtx, rt.modNamespace, h.exportName.cstring))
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
