## Public embedding API for NimoJS (pure-Nim port of MoeForge/moejs for niya plugins).

import std/[tables, json, sets, atomics, algorithm, locks]
import ./nimojs/syntax/[token, parser]
import ./nimojs/bytecode/opcodes
import ./nimojs/compiler/compiler
import ./nimojs/engine/[errors, bigint, value, vm, realm, builtins_collections]

export token.SyntaxError
export errors.NimoJsError, errors.InterruptedError, errors.MemoryLimitError,
       errors.ResolveError, errors.HookNotFoundError, errors.NotCallableError,
       errors.ForeignObjectError, errors.ModulePendingError, errors.TooDeepError,
       errors.TooLargeError, errors.InternalError
export value.JsValue, value.JsValueKind, value.JsObject, value.JsObjectKind,
       value.Realm, value.NativeFunc, value.JsException, value.Stats,
       value.PromiseState, value.PromiseRejectionOp, value.LiveReporter,
       value.jsUndef, value.jsNull, value.jsBool, value.jsNum, value.jsInt,
       value.jsBigInt, value.jsStr, value.jsSym, value.jsObj,
       value.isNullish, value.isObject, value.isCallable,
       value.jsToBoolean, value.jsToNumber, value.jsToInt32, value.jsToUint32,
       value.jsToString, value.getProp, value.setProp, value.hasProp, value.deleteProp,
       value.newJsObject, value.newJsArray, value.newNativeFunc, value.newJsError,
       value.defineMethod, value.defineGetter, value.defineValue, value.chargeMem
export bigint.BigInt, bigint.bigFromInt64, bigint.parseBigInt, bigint.toString
export opcodes.FunctionTemplate

type
  Value* = JsValue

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
    initMeta*: proc(moduleName: string, meta: JsObject) {.closure.}

  Options* = object
    mutableIntrinsics*: bool
    locale*: string
    tzOffsetMinutes*: int
    useCustomTz*: bool
    importer*: Importer
    maxDynamicSource*: int
    disableDynamicCode*: bool
    memoryLimit*: int64

  Module* = ref object
    tmpl*: FunctionTemplate
    ts*: bool
    linkedDeps*: Table[string, Module]
    isLinked*: bool
    resolver*: Resolver

  Script* = ref object
    name*: string
    tmpl*: FunctionTemplate

  Hook* = object
    exportName*: string
    members*: seq[string]

  DecodeOptions* = object
    maxBytes*: int
    maxDepth*: int

  Runtime* = ref object
    realmObj*: Realm
    loadedMod*: Module
    modInst*: ModuleInstance

# ---------------------------------------------------------------------------
# Compilation & Module Linking
# ---------------------------------------------------------------------------

proc compileWith*(name, source: string, opts = CompileOptions()): Module =
  let prog = parseModule(name, source, ParseOptions(typeScript: opts.typeScript, isModule: true, isStrict: true, stop: opts.stop))
  let tmpl = compileModule(prog, opts.stop)
  Module(tmpl: tmpl, ts: opts.typeScript)

proc compile*(name, source: string): Module =
  compileWith(name, source, CompileOptions())

proc compileTS*(name, source: string): Module =
  compileWith(name, source, CompileOptions(typeScript: true))

proc compileScriptWith*(name, source: string, opts = CompileOptions()): Script =
  let prog = parseScript(name, source, ParseOptions(typeScript: opts.typeScript, isModule: false, isStrict: opts.typeScript, stop: opts.stop))
  let tmpl = compileScript(prog, opts.stop)
  Script(name: name, tmpl: tmpl)

proc compileScript*(name, source: string): Script =
  compileScriptWith(name, source, CompileOptions())

proc compileFunction*(name, params, body: string, opts = FunctionOptions()): Script =
  let prog = parseFunctionSource(name, params, body, opts.generator, opts.async, isTypeScript = false, stop = opts.stop)
  let tmpl = compileScript(prog, opts.stop)
  Script(name: name, tmpl: tmpl)

proc compileFunctionTS*(name, params, body: string, opts = FunctionOptions()): Script =
  let prog = parseFunctionSource(name, params, body, opts.generator, opts.async, isTypeScript = true, stop = opts.stop)
  let tmpl = compileScript(prog, opts.stop)
  Script(name: name, tmpl: tmpl)

proc name*(m: Module): string =
  if m != nil and m.tmpl != nil: m.tmpl.file else: ""

proc requests*(m: Module): seq[string] =
  if m == nil or m.tmpl == nil or m.tmpl.moduleInfo == nil: return @[]
  for r in m.tmpl.moduleInfo.requests:
    result.add(r.specifier)

proc exports*(m: Module): seq[string] =
  if m == nil or m.tmpl == nil or m.tmpl.moduleInfo == nil: return @[]
  var seen = initHashSet[string]()
  for e in m.tmpl.moduleInfo.exports:
    if not e.isStarAll and e.exportName.len > 0 and e.exportName notin seen:
      seen.incl(e.exportName)
      result.add(e.exportName)
  if m.isLinked:
    for e in m.tmpl.moduleInfo.exports:
      if e.isStarAll:
        let spec = m.tmpl.moduleInfo.requests[e.requestIdx].specifier
        if spec in m.linkedDeps:
          for k in m.linkedDeps[spec].exports():
            if k != "default" and k notin seen:
              seen.incl(k)
              result.add(k)
  result.sort()

proc link*(entry: Module, resolve: Resolver): Module =
  if entry == nil:
    raise newException(NimoJsError, "nimojs: Link of a nil Module")
  var visited = initTable[string, Module]()
  proc linkRec(m: Module): Module =
    if m.name() in visited:
      return visited[m.name()]
    let copyM = Module(tmpl: m.tmpl, ts: m.ts, isLinked: true, resolver: resolve)
    visited[m.name()] = copyM
    if m.tmpl.moduleInfo != nil:
      for req in m.tmpl.moduleInfo.requests:
        if resolve == nil:
          raise newResolveError(m.name(), int(req.line), int(req.col), req.specifier, "no resolver")
        let dep = resolve(m.name(), req.specifier)
        if dep == nil:
          raise newResolveError(m.name(), int(req.line), int(req.col), req.specifier, "module not found")
        copyM.linkedDeps[req.specifier] = linkRec(dep)
    copyM
  linkRec(entry)

proc hook*(m: Module, exportName: string, members: varargs[string]): Hook =
  if m == nil:
    raise newException(HookNotFoundError, "nimojs: hook not found")
  let exps = m.exports()
  if exportName notin exps:
    raise newException(HookNotFoundError, "nimojs: hook not found: " & exportName)
  Hook(exportName: exportName, members: @members)

# ---------------------------------------------------------------------------
# Runtime construction & configuration
# ---------------------------------------------------------------------------

proc newRuntime*(opts = Options()): Runtime =
  let rOpts = RealmOptions(
    mutableIntrinsics: opts.mutableIntrinsics,
    locale: opts.locale,
    tzOffsetMinutes: opts.tzOffsetMinutes,
    useCustomTz: opts.useCustomTz,
    maxDynamicSource: opts.maxDynamicSource,
    disableDynamicCode: opts.disableDynamicCode,
    memoryLimit: opts.memoryLimit
  )
  let r = newRealm(rOpts)
  if opts.importer != nil:
    let imp = opts.importer
    if imp.resolve != nil:
      r.importResolve = proc(refName, spec: string): FunctionTemplate =
        let m = imp.resolve(refName, spec)
        if m != nil: m.tmpl else: nil
    if imp.initMeta != nil:
      r.importMetaInit = imp.initMeta
  Runtime(realmObj: r)

proc realm*(rt: Runtime): Realm {.inline.} = rt.realmObj

proc stats*(rt: Runtime): Stats {.inline.} = rt.realmObj.stats

proc resetAllocation*(rt: Runtime) {.inline.} = rt.realmObj.resetAllocation()

proc releaseCallData*(rt: Runtime) {.inline.} = rt.realmObj.resetAllocation()

proc addLiveRoot*(rt: Runtime, reporter: LiveReporter) =
  rt.realmObj.liveRoots.add(reporter)

proc interrupt*(rt: Runtime, reason = "interrupted") =
  ## Thread-safe: may be called from any thread to stop running JS.
  rt.realmObj.interruptReason = reason
  rt.realmObj.interrupted.store(true, moRelaxed)

proc clearInterrupt*(rt: Runtime) =
  rt.realmObj.interrupted.store(false, moRelaxed)
  rt.realmObj.interruptReason = ""

proc setGlobal*(rt: Runtime, name: string, val: JsValue) =
  discard setProp(rt.realmObj, rt.realmObj.globalObj, name, val)
  if rt.realmObj.frames.len == 0:
    rt.realmObj.resetAllocation()

proc setGlobal*(rt: Runtime, name: string, fn: NativeFunc, length = 0) =
  let f = newNativeFunc(rt.realmObj, name, length, fn)
  rt.setGlobal(name, jsObj(f))

proc setGlobal*(rt: Runtime, name: string, jn: JsonNode) =
  rt.setGlobal(name, jsonNodeToJs(rt.realmObj, jn))

proc function*(rt: Runtime, name: string, length: int, fn: NativeFunc): JsValue =
  jsObj(newNativeFunc(rt.realmObj, name, max(0, length), fn))

# ---------------------------------------------------------------------------
# Execution: Load, RunScript, Eval, Call, Export
# ---------------------------------------------------------------------------

proc load*(rt: Runtime, m: Module) =
  if m == nil:
    raise newException(NimoJsError, "nimojs: Load of a nil Module")
  if rt.loadedMod != nil:
    raise newException(NimoJsError, "nimojs: runtime already loaded module " & rt.loadedMod.name())
  rt.loadedMod = m
  let r = rt.realmObj
  let resolver = proc(refName, spec: string): FunctionTemplate =
    if m.isLinked:
      # Search linked graph for matching module
      proc findInGraph(cur: Module, visited: var HashSet[string]): FunctionTemplate =
        if cur.name() in visited: return nil
        visited.incl(cur.name())
        if cur.name() == refName and spec in cur.linkedDeps:
          return cur.linkedDeps[spec].tmpl
        for _, dep in cur.linkedDeps:
          let found = findInGraph(dep, visited)
          if found != nil: return found
        nil
      var vis = initHashSet[string]()
      let found = findInGraph(m, vis)
      if found != nil: return found
    if m.resolver != nil:
      let dep = m.resolver(refName, spec)
      if dep != nil: return dep.tmpl
    if r.importResolve != nil:
      return r.importResolve(refName, spec)
    nil
  let mi = instantiateModule(r, m.tmpl, resolver)
  rt.modInst = mi
  evaluateModule(r, mi)
  if r.frames.len == 0:
    r.resetAllocation()

proc runScript*(rt: Runtime, s: Script): JsValue =
  if s == nil:
    raise newException(NimoJsError, "nimojs: RunScript of a nil Script")
  runScript(rt.realmObj, s.tmpl)

proc eval*(rt: Runtime, source: string, name = "<eval>"): JsValue =
  let s = compileScript(name, source)
  rt.runScript(s)

proc exportVal*(rt: Runtime, name: string): JsValue =
  if rt.modInst == nil:
    return jsUndef()
  getProp(rt.realmObj, rt.modInst.namespaceObj, name)

proc resolveHook(rt: Runtime, h: Hook): tuple[found: bool, thisVal: JsValue, fnVal: JsValue] =
  if rt.modInst == nil:
    return (false, jsUndef(), jsUndef())
  var cur = getProp(rt.realmObj, rt.modInst.namespaceObj, h.exportName)
  if cur.isNullish():
    return (false, jsUndef(), jsUndef())
  var parent = jsUndef()
  for m in h.members:
    if not cur.isObject():
      return (false, jsUndef(), jsUndef())
    parent = cur
    cur = getProp(rt.realmObj, cur.objVal, m)
    if cur.isNullish():
      return (false, jsUndef(), jsUndef())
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
  result = callValue(rt.realmObj, fnVal, thisVal, args)
  rt.realmObj.drainMicrotasks()

proc callFunction*(rt: Runtime, fnVal: JsValue, thisVal: JsValue, args: varargs[JsValue]): JsValue =
  if not fnVal.isCallable():
    raise newException(NotCallableError, "nimojs: not a function")
  result = callValue(rt.realmObj, fnVal, thisVal, args)
  rt.realmObj.drainMicrotasks()

# ---------------------------------------------------------------------------
# Promises
# ---------------------------------------------------------------------------

proc newPromise*(rt: Runtime): tuple[promise: JsValue, resolve: proc(v: JsValue) {.closure.}, reject: proc(v: JsValue) {.closure.}] =
  let p = newPromiseObj(rt.realmObj)
  let r = rt.realmObj
  let resCb = proc(v: JsValue) =
    settlePromise(r, p, v, false)
    r.drainMicrotasks()
  let rejCb = proc(v: JsValue) =
    settlePromise(r, p, v, true)
    r.drainMicrotasks()
  (jsObj(p), resCb, rejCb)

proc promiseResult*(p: JsValue): tuple[state: PromiseState, result: JsValue, ok: bool] =
  if not p.isObject() or p.objVal.kind != okPromise:
    return (psPending, jsUndef(), false)
  (p.objVal.promiseState, p.objVal.promiseResult, true)

proc setPromiseRejectionTracker*(rt: Runtime, cb: proc(p: JsValue, op: PromiseRejectionOp) {.closure.}) =
  rt.realmObj.rejectionTracker = cb

# ---------------------------------------------------------------------------
# JSON & Host Conversion / Unmarshal
# ---------------------------------------------------------------------------

proc parseJSON*(rt: Runtime, jsonText: string): JsValue =
  let jn =
    try: parseJson(jsonText)
    except JsonParsingError as e: rt.realmObj.raiseSyntaxError("JSON.parse: " & e.msg)
  jsonNodeToJs(rt.realmObj, jn)

proc parseJSONString*(rt: Runtime, jsonText: string): JsValue {.inline.} =
  rt.parseJSON(jsonText)

proc appendJSON*(rt: Runtime, v: JsValue): string =
  var stack = initHashSet[pointer]()
  let (ok, txt) = jsToJsonString(rt.realmObj, v, "", 0, stack)
  if not ok: return "null"
  txt

proc toJson*(rt: Runtime, v: JsValue): JsonNode =
  let txt = rt.appendJSON(v)
  parseJson(txt)

proc fromJson*(rt: Runtime, jn: JsonNode): JsValue =
  jsonNodeToJs(rt.realmObj, jn)

proc unmarshal*[T](rt: Runtime, v: JsValue, opts = DecodeOptions()): T =
  let txt = rt.appendJSON(v)
  if opts.maxBytes > 0 and txt.len > opts.maxBytes:
    raise newException(TooLargeError, "nimojs: decoded JSON exceeds maxBytes (" & $txt.len & " > " & $opts.maxBytes & ")")
  let jn = parseJson(txt)
  to(jn, T)

proc unmarshal*[T](rt: Runtime, v: JsValue, target: typedesc[T], opts = DecodeOptions()): T =
  unmarshal[T](rt, v, opts)

proc arg*(args: openArray[JsValue], i: int): JsValue {.inline.} =
  if i < args.len: args[i] else: jsUndef()

# ---------------------------------------------------------------------------
# Thread-safe Runtime Pool (for concurrent plugin calls)
# ---------------------------------------------------------------------------

type
  RuntimePool* = ref object
    modObj*: Module
    opts*: Options
    setupFn*: proc(rt: Runtime) {.closure.}
    lock*: Lock
    idle*: seq[Runtime]
    maxSize*: int

proc newRuntimePool*(m: Module, maxSize = 8, opts = Options(), setupFn: proc(rt: Runtime) {.closure.} = nil): RuntimePool =
  result = RuntimePool(modObj: m, opts: opts, setupFn: setupFn, maxSize: max(1, maxSize))
  initLock(result.lock)

proc acquire*(pool: RuntimePool): Runtime =
  acquire(pool.lock)
  if pool.idle.len > 0:
    result = pool.idle.pop()
    release(pool.lock)
    return result
  release(pool.lock)
  result = newRuntime(pool.opts)
  if pool.setupFn != nil:
    pool.setupFn(result)
  result.load(pool.modObj)

proc release*(pool: RuntimePool, rt: Runtime) =
  if rt == nil: return
  rt.clearInterrupt()
  rt.releaseCallData()
  acquire(pool.lock)
  if pool.idle.len < pool.maxSize:
    pool.idle.add(rt)
  release(pool.lock)
