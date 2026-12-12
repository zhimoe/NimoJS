## C ABI FFI layer for calling NimoJS (QuickJS-NG core) from Python, C, Rust, Go, etc.
##
## Thread model: handle tables are guarded by `gLock`; a single Runtime is NOT thread-safe and
## must be driven by one thread at a time. `nimojs_runtime_interrupt` / `_clear_interrupt` may be
## called from any thread. The last error message is thread-local.

import std/[tables, json, locks]
import ../../nimojs
import ../webapi/webapi

type
  NimoHandle* = int64

var
  gLock: Lock
  gNextHandle {.guard: gLock.}: int64 = 1
  gRuntimes {.guard: gLock.}: Table[int64, Runtime]
  gInterruptPtrs {.guard: gLock.}: Table[int64, ptr cint]
  gModules {.guard: gLock.}: Table[int64, Module]
  gInitialized {.guard: gLock.}: bool = false
  gLastError {.threadvar.}: string

initLock(gLock)

when not defined(windows):
  # Windows DLLs are initialized by the generated DllMain, which calls
  # NimMain. Unix shared libraries need an explicit call from nimojs_init.
  proc NimMain() {.importc, cdecl.}

proc setErr(msg: string) =
  gLastError = msg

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

proc nimojs_init*() {.exportc, dynlib.} =
  var first = false
  withLock gLock:
    if not gInitialized:
      gInitialized = true
      first = true
  if first:
    when not defined(windows):
      NimMain()

proc nimojs_free_string*(s: cstring) {.exportc, dynlib.} =
  if s != nil:
    deallocShared(cast[pointer](s))

proc nimojs_last_error*(): cstring {.exportc, dynlib.} =
  allocCStr(gLastError)

proc nimojs_runtime_new*(memoryLimitBytes: int64, mutableIntrinsics: cint, disableDynamicCode: cint): NimoHandle {.exportc, dynlib.} =
  gLastError = ""
  try:
    let rt = newRuntime(Options(
      memoryLimit: memoryLimitBytes,
      mutableIntrinsics: mutableIntrinsics != 0,
      disableDynamicCode: disableDynamicCode != 0
    ))
    var id: int64
    withLock gLock:
      id = gNextHandle
      inc gNextHandle
      gRuntimes[id] = rt
      gInterruptPtrs[id] = rt.interruptFlag
    return id
  except CatchableError as e:
    setErr(e.msg)
    return 0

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
    setErr(e.msg)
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
  withLock gLock:
    let p = gInterruptPtrs.getOrDefault(rtHandle, nil)
    if p != nil:
      p[] = 1

proc nimojs_runtime_clear_interrupt*(rtHandle: NimoHandle) {.exportc, dynlib.} =
  withLock gLock:
    let p = gInterruptPtrs.getOrDefault(rtHandle, nil)
    if p != nil:
      p[] = 0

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
    setErr(e.msg)
    return nil

proc nimojs_compile*(name: cstring, source: cstring, isTypeScript: cint): NimoHandle {.exportc, dynlib.} =
  gLastError = ""
  try:
    let m =
      if isTypeScript != 0: compileTS($name, $source)
      else: compile($name, $source)
    var id: int64
    withLock gLock:
      id = gNextHandle
      inc gNextHandle
      gModules[id] = m
    return id
  except CatchableError as e:
    setErr(e.msg)
    return 0

proc nimojs_module_free*(modHandle: NimoHandle) {.exportc, dynlib.} =
  withLock gLock:
    gModules.del(modHandle)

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
    setErr(e.msg)
    return 0

proc nimojs_runtime_call_json*(rtHandle: NimoHandle, exportName: cstring, argsJsonArray: cstring): cstring {.exportc, dynlib.} =
  gLastError = ""
  let rt = getRt(rtHandle)
  if rt == nil:
    setErr("invalid runtime handle")
    return nil
  try:
    let h = Hook(exportName: $exportName)
    var jsArgs: seq[JsValue] = @[]
    if argsJsonArray != nil and ($argsJsonArray).len > 0:
      let jn = parseJson($argsJsonArray)
      if jn.kind == JArray:
        for item in jn.items:
          jsArgs.add(rt.fromJson(item))
      else:
        jsArgs.add(rt.fromJson(jn))
    let res = rt.call(h, jsArgs)
    return allocCStr(rt.appendJSON(res))
  except CatchableError as e:
    setErr(e.msg)
    return nil
