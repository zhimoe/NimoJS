## C ABI FFI layer for calling NimoJS (QuickJS-NG core) from Python, C, Rust, Go, etc.

import std/[tables, json]
import ../../nimojs
import ../webapi/webapi

type
  NimoHandle* = int64

const MaxFfiHandles = 4096

var
  gNextHandle: int64 = 1
  gRuntimes: Table[int64, Runtime]
  gInterruptPtrs: array[MaxFfiHandles, ptr cint]
  gModules: Table[int64, Module]
  gLastError: string = ""
  gInitialized: bool = false

proc NimMain() {.importc.}

proc setErr(msg: string) =
  gLastError = msg

proc allocCStr(s: string): cstring =
  let p = cast[ptr UncheckedArray[char]](allocShared0(s.len + 1))
  if s.len > 0:
    copyMem(p, unsafeAddr s[0], s.len)
  p[s.len] = '\0'
  cast[cstring](p)

proc nimojs_init*() {.exportc, dynlib.} =
  if not gInitialized:
    gInitialized = true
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
    let id = gNextHandle
    inc gNextHandle
    gRuntimes[id] = rt
    if id >= 0 and id < MaxFfiHandles:
      gInterruptPtrs[id] = rt.interruptFlag
    return id
  except CatchableError as e:
    setErr(e.msg)
    return 0

proc nimojs_runtime_install_webapi*(rtHandle: NimoHandle): cint {.exportc, dynlib.} =
  gLastError = ""
  if rtHandle notin gRuntimes:
    setErr("invalid runtime handle")
    return 0
  try:
    installWebApi(gRuntimes[rtHandle])
    return 1
  except CatchableError as e:
    setErr(e.msg)
    return 0

proc nimojs_runtime_free*(rtHandle: NimoHandle) {.exportc, dynlib.} =
  if rtHandle >= 0 and rtHandle < MaxFfiHandles:
    gInterruptPtrs[rtHandle] = nil
  if rtHandle in gRuntimes:
    gRuntimes[rtHandle].close()
    gRuntimes.del(rtHandle)

proc nimojs_runtime_interrupt*(rtHandle: NimoHandle, reason: cstring) {.exportc, dynlib.} =
  ## Lock-free, allocation-free, safe to call from any foreign OS thread (e.g. Python threading.Thread).
  if rtHandle >= 0 and rtHandle < MaxFfiHandles:
    let p = gInterruptPtrs[rtHandle]
    if p != nil:
      p[] = 1

proc nimojs_runtime_clear_interrupt*(rtHandle: NimoHandle) {.exportc, dynlib.} =
  if rtHandle >= 0 and rtHandle < MaxFfiHandles:
    let p = gInterruptPtrs[rtHandle]
    if p != nil:
      p[] = 0
  if rtHandle in gRuntimes:
    gRuntimes[rtHandle].clearInterrupt()

proc nimojs_runtime_eval_json*(rtHandle: NimoHandle, code: cstring, name: cstring): cstring {.exportc, dynlib.} =
  gLastError = ""
  if rtHandle notin gRuntimes:
    setErr("invalid runtime handle")
    return nil
  try:
    let rt = gRuntimes[rtHandle]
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
    let id = gNextHandle
    inc gNextHandle
    gModules[id] = m
    return id
  except CatchableError as e:
    setErr(e.msg)
    return 0

proc nimojs_module_free*(modHandle: NimoHandle) {.exportc, dynlib.} =
  if modHandle in gModules:
    gModules.del(modHandle)

proc nimojs_runtime_load*(rtHandle: NimoHandle, modHandle: NimoHandle): cint {.exportc, dynlib.} =
  gLastError = ""
  if rtHandle notin gRuntimes:
    setErr("invalid runtime handle")
    return 0
  if modHandle notin gModules:
    setErr("invalid module handle")
    return 0
  try:
    gRuntimes[rtHandle].load(gModules[modHandle])
    return 1
  except CatchableError as e:
    setErr(e.msg)
    return 0

proc nimojs_runtime_call_json*(rtHandle: NimoHandle, exportName: cstring, argsJsonArray: cstring): cstring {.exportc, dynlib.} =
  gLastError = ""
  if rtHandle notin gRuntimes:
    setErr("invalid runtime handle")
    return nil
  try:
    let rt = gRuntimes[rtHandle]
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
