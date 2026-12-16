## Exception extraction: maps QuickJS-NG exceptions to NimoJS error types.

import std/strutils
import ../qjs/quickjs
import ../engine/errors
import ./types

proc checkException*(rt: Runtime, val: RawJSValue) =
  if nqjs_is_exception(val) == 0:
    return
  let ctx = rt.qjsCtx
  let exc = JS_GetException(ctx)
  defer: nqjs_free_value(ctx, exc)
  let thrownVal = wrapOwned(rt, nqjs_dup_value(ctx, exc))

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
  let interruptReason = rt.getInterruptReason()
  if rt.interruptFlag != nil and nqjs_take_expired(rt.interruptFlag) != 0:
    rt.tainted = true
    raise newInterruptedError("timeout", errStack)
  if rt.interruptFlag != nil and rt.interruptFlag[] != 0:
    let reason = if interruptReason.len > 0: interruptReason else: "interrupted"
    rt.tainted = true
    raise newInterruptedError(reason, errStack)
  let lowMsg = errMsg.toLowerAscii()
  if "interrupted" in lowMsg:
    let reason = if interruptReason.len > 0: interruptReason else: "interrupted"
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
  ex.thrown = thrownVal
  raise ex
