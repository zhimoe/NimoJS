## C ABI FFI layer for calling NimoJS (QuickJS-NG core) from Python, C, Rust, Go, etc.
##
## Thread model: handle tables are guarded by `gLock`; a single Runtime is NOT thread-safe and
## must be driven by one thread at a time. `nimojs_runtime_interrupt` / `_clear_interrupt` may be
## called from any thread. The last error message/name is thread-local.

import std/[tables, json, locks, strutils]
import ../../nimojs
import ../webapi/webapi
import ../qjs/quickjs

type
  NimoHandle* = int64

  NimoRuntimeOptions* = object
    ## Mirrors `NimoRuntimeOptions` in include/nimojs.h (int64/cint layout).
    memoryLimitBytes*: int64
    mutableIntrinsics*: cint
    disableDynamicCode*: cint
    timeoutMs*: int64
    maxStackBytes*: int64
    gcThresholdBytes*: int64

  NimoJsHostCallback* = proc(argsJson: cstring, resultJson: ptr cstring,
                             errorMessage: ptr cstring, userData: pointer): cint {.cdecl.}

var
  gLock: Lock
  gNextHandle {.guard: gLock.}: int64 = 1
  gRuntimes {.guard: gLock.}: Table[int64, Runtime]
  gInterruptPtrs {.guard: gLock.}: Table[int64, ptr cint]
  gModules {.guard: gLock.}: Table[int64, Module]
  gInitialized {.guard: gLock.}: bool = false
  gLastError {.threadvar.}: string
  gLastErrorName {.threadvar.}: string

initLock(gLock)

when not defined(windows):
  # Windows DLLs are initialized by the generated DllMain, which calls
  # NimMain. Unix shared libraries need an explicit call from nimojs_init.
  proc NimMain() {.importc, cdecl.}

proc setErr(msg: string, name = "Error") =
  gLastError = msg
  gLastErrorName = if name.len > 0: name else: "Error"

proc errorName(e: ref CatchableError): string =
  if e of JsException:
    let j = cast[ref JsException](e)
    return if j.errName.len > 0: j.errName else: "JsException"
  if e of MemoryLimitError: return "MemoryLimitError"
  if e of InterruptedError: return "InterruptedError"
  if e of SyntaxError: return "SyntaxError"
  if e of ResolveError: return "ResolveError"
  if e of TooLargeError: return "TooLargeError"
  if e of TooDeepError: return "TooDeepError"
  if e of HookNotFoundError: return "HookNotFoundError"
  if e of NotCallableError: return "NotCallableError"
  if e of ForeignObjectError: return "ForeignObjectError"
  if e of ModulePendingError: return "ModulePendingError"
  if e of InternalError: return "InternalError"
  "Error"

proc setErrFrom(e: ref CatchableError) =
  setErr(e.msg, errorName(e))

proc getRt(h: NimoHandle): Runtime =
  withLock gLock:
    result = gRuntimes.getOrDefault(h, nil)

proc getMod(h: NimoHandle): Module =
  withLock gLock:
    result = gModules.getOrDefault(h, nil)

proc allocCStr(s: string): cstring =
  let p = cast[ptr UncheckedArray[char]](allocShared0(s.len + 1))
  if s.len > 0:
    copyMem(p, unsafeAddr s[0], s.len)
  p[s.len] = '\0'
  cast[cstring](p)

proc allocBytes(data: openArray[byte]): ptr UncheckedArray[byte] =
  let p = cast[ptr UncheckedArray[byte]](allocShared0(max(1, data.len)))
  if data.len > 0:
    copyMem(p, unsafeAddr data[0], data.len)
  p

proc nimojs_init*() {.exportc, dynlib.} =
  var first = false
  withLock gLock:
    if not gInitialized:
      gInitialized = true
      first = true
  if first:
    when not defined(windows):
      NimMain()

proc nimojs_version*(): cstring {.exportc, dynlib.} =
  ## NimoJS library version string (static storage).
  NimoJsVersion.cstring

proc nimojs_quickjs_version*(): cstring {.exportc, dynlib.} =
  ## Embedded QuickJS-NG version string (static storage).
  nqjs_version()

proc nimojs_alloc_string*(s: cstring): cstring {.exportc, dynlib.} =
  ## Allocates a copy of `s` with the library allocator; free with nimojs_free_string.
  ## Host callbacks use this for `result_json` / `error_message`.
  if s == nil: return nil
  allocCStr($s)

proc nimojs_free_string*(s: cstring) {.exportc, dynlib.} =
  if s != nil:
    deallocShared(cast[pointer](s))

proc nimojs_free_bytes*(p: pointer) {.exportc, dynlib.} =
  if p != nil:
    deallocShared(p)

proc nimojs_last_error*(): cstring {.exportc, dynlib.} =
  allocCStr(gLastError)

proc nimojs_last_error_name*(): cstring {.exportc, dynlib.} =
  ## Thread-local error kind name (e.g. "TypeError", "SyntaxError",
  ## "InterruptedError", "MemoryLimitError"). Valid until the next call on this thread.
  if gLastErrorName.len > 0: gLastErrorName.cstring else: "Error".cstring

proc nimojs_runtime_new_ex*(opts: ptr NimoRuntimeOptions): NimoHandle {.exportc, dynlib.} =
  gLastError = ""
  try:
    var o: NimoRuntimeOptions
    if opts != nil: o = opts[]
    let rt = newRuntime(Options(
      memoryLimit: max(0'i64, o.memoryLimitBytes),
      mutableIntrinsics: o.mutableIntrinsics != 0,
      disableDynamicCode: o.disableDynamicCode != 0,
      timeoutMs: max(0'i64, o.timeoutMs),
      maxStackBytes: int(max(0'i64, o.maxStackBytes)),
      gcThreshold: max(0'i64, o.gcThresholdBytes)
    ))
    var id: int64
    withLock gLock:
      id = gNextHandle
      inc gNextHandle
      gRuntimes[id] = rt
      gInterruptPtrs[id] = rt.interruptFlag
    return id
  except CatchableError as e:
    setErrFrom(e)
    return 0

proc nimojs_runtime_new*(memoryLimitBytes: int64, mutableIntrinsics: cint, disableDynamicCode: cint): NimoHandle {.exportc, dynlib.} =
  var o = NimoRuntimeOptions(memoryLimitBytes: memoryLimitBytes,
                             mutableIntrinsics: mutableIntrinsics,
                             disableDynamicCode: disableDynamicCode)
  nimojs_runtime_new_ex(addr o)

proc nimojs_runtime_set_memory_limit*(rtHandle: NimoHandle, bytes: int64): cint {.exportc, dynlib.} =
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return 0
  rt.setMemoryLimit(bytes)
  1

proc nimojs_runtime_set_timeout_ms*(rtHandle: NimoHandle, ms: int64): cint {.exportc, dynlib.} =
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return 0
  rt.setTimeoutMs(ms)
  1

proc nimojs_runtime_set_max_stack_size*(rtHandle: NimoHandle, bytes: int64): cint {.exportc, dynlib.} =
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return 0
  rt.setMaxStackBytes(int(max(0'i64, bytes)))
  1

proc nimojs_runtime_gc*(rtHandle: NimoHandle): cint {.exportc, dynlib.} =
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return 0
  rt.runGC()
  1

proc nimojs_runtime_stats_json*(rtHandle: NimoHandle): cstring {.exportc, dynlib.} =
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return nil
  try:
    let s = rt.stats()
    let mu = rt.memoryUsage()
    let node = %*{
      "allocBytes": s.allocBytes,
      "peakBytes": s.peakBytes,
      "calls": s.calls,
      "memoryLimitHits": s.memoryLimitHits,
      "memoryUsage": {
        "mallocSize": mu.mallocSize, "mallocLimit": mu.mallocLimit,
        "memoryUsedSize": mu.memoryUsedSize, "mallocCount": mu.mallocCount,
        "memoryUsedCount": mu.memoryUsedCount,
        "atomCount": mu.atomCount, "atomSize": mu.atomSize,
        "strCount": mu.strCount, "strSize": mu.strSize,
        "objCount": mu.objCount, "objSize": mu.objSize,
        "propCount": mu.propCount, "propSize": mu.propSize,
        "shapeCount": mu.shapeCount, "shapeSize": mu.shapeSize,
        "jsFuncCount": mu.jsFuncCount, "jsFuncSize": mu.jsFuncSize,
        "jsFuncCodeSize": mu.jsFuncCodeSize,
        "cFuncCount": mu.cFuncCount, "arrayCount": mu.arrayCount,
        "fastArrayCount": mu.fastArrayCount, "fastArrayElements": mu.fastArrayElements,
        "binaryObjectCount": mu.binaryObjectCount, "binaryObjectSize": mu.binaryObjectSize
      }
    }
    allocCStr($node)
  except CatchableError as e:
    setErrFrom(e)
    nil

proc nimojs_runtime_install_webapi*(rtHandle: NimoHandle): cint {.exportc, dynlib.} =
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return 0
  try:
    installWebApi(rt)
    return 1
  except CatchableError as e:
    setErrFrom(e)
    return 0

proc nimojs_runtime_free*(rtHandle: NimoHandle) {.exportc, dynlib.} =
  var rt: Runtime = nil
  # Unpublish first so a concurrent interrupt can never touch a freed flag.
  withLock gLock:
    gInterruptPtrs.del(rtHandle)
    if rtHandle in gRuntimes:
      rt = gRuntimes[rtHandle]
      gRuntimes.del(rtHandle)
  if rt != nil:
    rt.close()

proc nimojs_runtime_interrupt*(rtHandle: NimoHandle, reason: cstring) {.exportc, dynlib.} =
  ## Safe to call from any foreign OS thread (e.g. Python threading.Thread).
  let why = if reason != nil and ($reason).len > 0: $reason else: "interrupted"
  withLock gLock:
    let p = gInterruptPtrs.getOrDefault(rtHandle, nil)
    if p != nil:
      let rt = gRuntimes.getOrDefault(rtHandle, nil)
      if rt != nil: rt.setInterruptReason(why)
      p[] = 1

proc nimojs_runtime_clear_interrupt*(rtHandle: NimoHandle) {.exportc, dynlib.} =
  withLock gLock:
    let p = gInterruptPtrs.getOrDefault(rtHandle, nil)
    if p != nil:
      p[] = 0
      let rt = gRuntimes.getOrDefault(rtHandle, nil)
      if rt != nil: rt.setInterruptReason("")

proc nimojs_runtime_eval_json*(rtHandle: NimoHandle, code: cstring, name: cstring): cstring {.exportc, dynlib.} =
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return nil
  try:
    let fname = if name != nil and ($name).len > 0: $name else: "<eval>"
    let val = rt.eval($code, fname)
    return allocCStr(rt.appendJSON(val))
  except CatchableError as e:
    setErrFrom(e)
    return nil

proc nimojs_runtime_eval_script_json*(rtHandle: NimoHandle, code: cstring, name: cstring,
                                      isTypeScript: cint, strict: cint): cstring {.exportc, dynlib.} =
  ## Evaluates a classic script (JS or type-stripped TS); `strict != 0` forces strict mode.
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return nil
  try:
    let fname = if name != nil and ($name).len > 0: $name else: "<eval>"
    let src = if code != nil: $code else: ""
    let val =
      if isTypeScript != 0:
        let script = compileScriptWith(fname, src, CompileOptions(typeScript: true, strict: strict != 0))
        rt.runScript(script)
      else:
        rt.evalWith(src, fname, strict = strict != 0)
    return allocCStr(rt.appendJSON(val))
  except CatchableError as e:
    setErrFrom(e)
    return nil

proc nimojs_compile*(name: cstring, source: cstring, isTypeScript: cint): NimoHandle {.exportc, dynlib.} =
  gLastError = ""
  try:
    let nm = if name != nil: $name else: "<module>"
    let src = if source != nil: $source else: ""
    let m =
      if isTypeScript != 0: compileTS(nm, src)
      else: compile(nm, src)
    var id: int64
    withLock gLock:
      id = gNextHandle
      inc gNextHandle
      gModules[id] = m
    return id
  except CatchableError as e:
    setErrFrom(e)
    return 0

proc nimojs_module_free*(modHandle: NimoHandle) {.exportc, dynlib.} =
  withLock gLock:
    gModules.del(modHandle)

proc nimojs_module_name*(modHandle: NimoHandle): cstring {.exportc, dynlib.} =
  let md = getMod(modHandle)
  if md == nil:
    setErr("invalid module handle")
    return nil
  allocCStr(md.name)

proc nimojs_module_exports_json*(modHandle: NimoHandle): cstring {.exportc, dynlib.} =
  let md = getMod(modHandle)
  if md == nil:
    setErr("invalid module handle")
    return nil
  var arr = newJArray()
  for e in md.exports(): arr.add(%e)
  allocCStr($arr)

proc nimojs_runtime_load*(rtHandle: NimoHandle, modHandle: NimoHandle): cint {.exportc, dynlib.} =
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return 0
  let md = getMod(modHandle)
  if md == nil:
    setErr("invalid module handle")
    return 0
  try:
    rt.load(md)
    return 1
  except CatchableError as e:
    setErrFrom(e)
    return 0

proc parseArgsJson(rt: Runtime, argsJsonArray: cstring): seq[JsValue] =
  result = @[]
  if argsJsonArray != nil and ($argsJsonArray).len > 0:
    let jn = parseJson($argsJsonArray)
    if jn.kind == JArray:
      for item in jn.items:
        result.add(rt.fromJson(item))
    else:
      result.add(rt.fromJson(jn))

proc nimojs_runtime_call_json*(rtHandle: NimoHandle, exportName: cstring, argsJsonArray: cstring): cstring {.exportc, dynlib.} =
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return nil
  try:
    let h = Hook(exportName: if exportName != nil: $exportName else: "default")
    let jsArgs = parseArgsJson(rt, argsJsonArray)
    let res = rt.call(h, jsArgs)
    return allocCStr(rt.appendJSON(res))
  except CatchableError as e:
    setErrFrom(e)
    return nil

proc nimojs_runtime_call_export_json*(rtHandle: NimoHandle, moduleName: cstring,
                                      exportName: cstring, argsJsonArray: cstring): cstring {.exportc, dynlib.} =
  ## Calls an export from a specific loaded module (moduleName NULL/"" = latest).
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return nil
  try:
    var h = Hook(exportName: if exportName != nil: $exportName else: "default")
    if moduleName != nil and ($moduleName).len > 0:
      h.module = $moduleName
    let jsArgs = parseArgsJson(rt, argsJsonArray)
    let res = rt.call(h, jsArgs)
    return allocCStr(rt.appendJSON(res))
  except CatchableError as e:
    setErrFrom(e)
    return nil

proc nimojs_runtime_get_export_json*(rtHandle: NimoHandle, moduleName: cstring, exportName: cstring): cstring {.exportc, dynlib.} =
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return nil
  try:
    let ex = if exportName != nil: $exportName else: ""
    let val =
      if moduleName != nil and ($moduleName).len > 0:
        rt.exportVal($moduleName, ex)
      else:
        rt.exportVal(ex)
    allocCStr(rt.appendJSON(val))
  except CatchableError as e:
    setErrFrom(e)
    nil

proc resolveGlobalPath(rt: Runtime, path: string): tuple[parent: JsValue, fnVal: JsValue] =
  let parts = path.split('.')
  if parts.len == 0 or parts[0].len == 0:
    raise newException(NotCallableError, "nimojs: empty global path")
  var parent = rt.globalObject()
  var cur = parent
  for i, part in parts:
    if i > 0:
      parent = cur
      cur = cur.getProp(part)
    else:
      cur = parent.getProp(part)
    if cur == nil or cur.isNullish():
      raise newException(HookNotFoundError, "nimojs: global not found: " & path)
  (parent, cur)

proc nimojs_runtime_call_global_json*(rtHandle: NimoHandle, path: cstring, argsJsonArray: cstring): cstring {.exportc, dynlib.} =
  ## Calls a global function (supports dotted paths like "obj.method").
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return nil
  try:
    let p = if path != nil: $path else: ""
    let (parent, fnVal) = resolveGlobalPath(rt, p)
    if not fnVal.isCallable():
      setErr("not a function: " & p, "NotCallableError")
      return nil
    let jsArgs = parseArgsJson(rt, argsJsonArray)
    let res = rt.callFunction(fnVal, parent, jsArgs)
    allocCStr(rt.appendJSON(res))
  except CatchableError as e:
    setErrFrom(e)
    nil

proc nimojs_runtime_get_global_json*(rtHandle: NimoHandle, name: cstring): cstring {.exportc, dynlib.} =
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return nil
  try:
    if name == nil:
      setErr("global name is NULL", "TypeError")
      return nil
    let val = rt.getGlobal($name)
    allocCStr(rt.appendJSON(val))
  except CatchableError as e:
    setErrFrom(e)
    nil

proc nimojs_runtime_set_global_json*(rtHandle: NimoHandle, name: cstring, jsonText: cstring): cint {.exportc, dynlib.} =
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return 0
  try:
    if name == nil or jsonText == nil:
      setErr("name or JSON is NULL", "TypeError")
      return 0
    let val = rt.parseJSON($jsonText)
    rt.setGlobal($name, val)
    return 1
  except CatchableError as e:
    setErrFrom(e)
    0

proc nimojs_runtime_set_function*(rtHandle: NimoHandle, name: cstring,
                                  cb: NimoJsHostCallback, userData: pointer,
                                  length: cint): cint {.exportc, dynlib.} =
  ## Installs a native host function. The callback receives a JSON array of
  ## arguments and returns 1 with *result_json (JSON text) or 0 with
  ## *error_message. Both out-strings must be allocated with nimojs_alloc_string
  ## (the library frees them with nimojs_free_string).
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return 0
  if name == nil or cb == nil:
    setErr("name or callback is NULL", "TypeError")
    return 0
  try:
    let fname = $name
    let cbFn = cb
    rt.setGlobal(fname, proc(r: Runtime, thisVal: JsValue, args: openArray[JsValue]): JsValue =
      var arr = newJArray()
      for a in args:
        arr.add(r.toJson(a))
      let argsStr = $arr
      var resPtr: cstring = nil
      var errPtr: cstring = nil
      let ok = cbFn(argsStr.cstring, addr resPtr, addr errPtr, userData)
      defer:
        if resPtr != nil: deallocShared(cast[pointer](resPtr))
        if errPtr != nil: deallocShared(cast[pointer](errPtr))
      if ok == 0:
        let msg = if errPtr != nil and ($errPtr).len > 0: $errPtr else: "host function failed"
        var ex = newException(JsException, msg)
        ex.errName = "Error"
        ex.errMessage = msg
        raise ex
      if resPtr == nil or ($resPtr).len == 0:
        return jsUndef(r)
      r.parseJSON($resPtr)
    , length = int(length))
    return 1
  except CatchableError as e:
    setErrFrom(e)
    0

proc nimojs_compile_bytecode*(rtHandle: NimoHandle, name: cstring, source: cstring,
                              isTypeScript: cint, outLen: ptr csize_t): ptr UncheckedArray[byte] {.exportc, dynlib.} =
  ## Compiles a classic script to bytecode. Free the result with nimojs_free_bytes.
  gLastError = ""
  if outLen != nil: outLen[] = 0
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return nil
  try:
    let nm = if name != nil and ($name).len > 0: $name else: "<bytecode>"
    let src = if source != nil: $source else: ""
    var data: seq[byte]
    if isTypeScript != 0:
      let script = compileScriptWith(nm, src, CompileOptions(typeScript: true))
      data = rt.compileBytecode(script.jsSource, nm)
    else:
      data = rt.compileBytecode(src, nm)
    if outLen != nil: outLen[] = csize_t(data.len)
    return allocBytes(data)
  except CatchableError as e:
    setErrFrom(e)
    nil

proc nimojs_runtime_eval_bytecode_json*(rtHandle: NimoHandle, data: ptr UncheckedArray[byte],
                                        length: csize_t): cstring {.exportc, dynlib.} =
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return nil
  if data == nil or length == 0:
    setErr("empty bytecode", "TypeError")
    return nil
  try:
    let val = rt.evalBytecode(cast[ptr UncheckedArray[byte]](data).toOpenArray(0, int(length) - 1))
    allocCStr(rt.appendJSON(val))
  except CatchableError as e:
    setErrFrom(e)
    nil
