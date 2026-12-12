## JsValue ownership, constructors, predicates and property helpers.

import ../qjs/quickjs
import ./types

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

proc usable*(v: JsValue): bool {.inline.} =
  ## Values detached by `Runtime.close()` stay inert even though they keep a
  ## reference to the (closed) runtime.
  v != nil and v.rt != nil and not v.rt.closed

proc isUndefined*(v: JsValue): bool {.inline.} = v == nil or nqjs_is_undefined(v.raw) != 0
proc isNull*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_null(v.raw) != 0
proc isNullish*(v: JsValue): bool {.inline.} = v == nil or nqjs_is_undefined(v.raw) != 0 or nqjs_is_null(v.raw) != 0
proc isBool*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_bool(v.raw) != 0
proc isNumber*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_number(v.raw) != 0
proc isString*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_string(v.raw) != 0
proc isObject*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_object(v.raw) != 0
proc isArray*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_array(v.raw) != 0
proc isPromise*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_promise(v.raw) != 0
proc isCallable*(v: JsValue): bool {.inline.} = v.usable and nqjs_is_function(v.rt.qjsCtx, v.raw) != 0

proc boolVal*(v: JsValue): bool =
  if not v.usable: return false
  nqjs_to_bool(v.rt.qjsCtx, v.raw) != 0

proc numVal*(v: JsValue): float64 =
  if not v.usable: return 0.0
  var d: float64 = 0.0
  discard nqjs_to_float64(v.rt.qjsCtx, addr d, v.raw)
  d

proc intVal*(v: JsValue): int64 =
  if not v.usable: return 0
  var i: int64 = 0
  discard nqjs_to_int64(v.rt.qjsCtx, addr i, v.raw)
  i

proc strVal*(v: JsValue): string =
  if not v.usable: return ""
  toNimString(v.rt.qjsCtx, v.raw)

proc arg*(args: openArray[JsValue], i: int, rt: Runtime = nil): JsValue =
  if i < args.len: return args[i]
  if rt != nil: return jsUndef(rt)
  nil

# ---------------------------------------------------------------------------
# Property helpers
# ---------------------------------------------------------------------------

proc getProp*(obj: JsValue, key: string): JsValue =
  if not obj.usable: return nil
  wrapOwned(obj.rt, nqjs_get_prop_str(obj.rt.qjsCtx, obj.raw, key.cstring))

proc setProp*(obj: JsValue, key: string, val: JsValue) =
  if not obj.usable: return
  let rawV = if val == nil: nqjs_undefined() else: nqjs_dup_value(obj.rt.qjsCtx, val.raw)
  discard nqjs_set_prop_str(obj.rt.qjsCtx, obj.raw, key.cstring, rawV)

proc hasProp*(obj: JsValue, key: string): bool =
  if not obj.usable: return false
  nqjs_has_prop_str(obj.rt.qjsCtx, obj.raw, key.cstring) > 0

proc delProp*(obj: JsValue, key: string): bool {.discardable.} =
  if not obj.usable: return false
  nqjs_del_prop_str(obj.rt.qjsCtx, obj.raw, key.cstring) > 0

proc getIndex*(arr: JsValue, idx: int): JsValue =
  if not arr.usable: return nil
  wrapOwned(arr.rt, nqjs_get_prop_uint32(arr.rt.qjsCtx, arr.raw, uint32(idx)))

proc setIndex*(arr: JsValue, idx: int, val: JsValue) =
  if not arr.usable: return
  let rawV = if val == nil: nqjs_undefined() else: nqjs_dup_value(arr.rt.qjsCtx, val.raw)
  discard nqjs_set_prop_uint32(arr.rt.qjsCtx, arr.raw, uint32(idx), rawV)

proc arrayLen*(arr: JsValue): int =
  if not arr.usable: return 0
  int(arr.getProp("length").intVal)
