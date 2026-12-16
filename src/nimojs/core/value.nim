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
proc jsBigInt*(rt: Runtime, n: int64): JsValue = wrapOwned(rt, nqjs_new_bigint64(rt.qjsCtx, n))
proc jsStr*(rt: Runtime, s: string): JsValue = wrapOwned(rt, toJsString(rt.qjsCtx, s))
proc jsSymbol*(rt: Runtime, description = "", isGlobal = false): JsValue =
  ## Creates a Symbol; `isGlobal = true` behaves like `Symbol.for(description)`.
  wrapOwned(rt, nqjs_new_symbol(rt.qjsCtx, description.cstring, if isGlobal: 1 else: 0))
proc jsDate*(rt: Runtime, epochMs: float64): JsValue = wrapOwned(rt, nqjs_new_date(rt.qjsCtx, epochMs))
proc newJsObject*(rt: Runtime): JsValue = wrapOwned(rt, JS_NewObject(rt.qjsCtx))
proc newJsObject*(rt: Runtime, proto: JsValue): JsValue =
  let p = if proto == nil: nqjs_undefined() else: proto.raw
  wrapOwned(rt, nqjs_new_object_proto(rt.qjsCtx, p))
proc newJsArray*(rt: Runtime): JsValue = wrapOwned(rt, JS_NewArray(rt.qjsCtx))
proc jsBytes*(rt: Runtime, bytes: openArray[byte]): JsValue =
  ## Creates a Uint8Array copy of `bytes`.
  let p = if bytes.len > 0: cast[ptr uint8](unsafeAddr bytes[0]) else: nil
  wrapOwned(rt, nqjs_new_uint8_array_copy(rt.qjsCtx, p, csize_t(bytes.len)))
proc jsArrayBuffer*(rt: Runtime, bytes: openArray[byte]): JsValue =
  ## Creates an ArrayBuffer copy of `bytes`.
  let p = if bytes.len > 0: cast[ptr uint8](unsafeAddr bytes[0]) else: nil
  wrapOwned(rt, nqjs_new_array_buffer_copy(rt.qjsCtx, p, csize_t(bytes.len)))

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
proc isBigInt*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_bigint(v.raw) != 0
proc isSymbol*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_symbol(v.raw) != 0
proc isError*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_error(v.raw) != 0
proc isArrayBuffer*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_array_buffer(v.raw) != 0
proc isTypedArray*(v: JsValue): bool {.inline.} = v != nil and nqjs_is_typed_array(v.raw) != 0
proc typedArrayType*(v: JsValue): int {.inline.} =
  ## Returns the `JS_TYPED_ARRAY_*` kind, or -1 when `v` is not a TypedArray.
  if v == nil: -1 else: int(nqjs_typed_array_type(v.raw))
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

proc int64ExtVal*(v: JsValue): int64 =
  ## Like `intVal` but also accepts BigInt values.
  if not v.usable: return 0
  var i: int64 = 0
  discard nqjs_to_int64_ext(v.rt.qjsCtx, addr i, v.raw)
  i

proc bigIntVal*(v: JsValue): int64 =
  if not v.usable: return 0
  var i: int64 = 0
  discard nqjs_to_bigint64(v.rt.qjsCtx, addr i, v.raw)
  i

proc strVal*(v: JsValue): string =
  if not v.usable: return ""
  toNimString(v.rt.qjsCtx, v.raw)

proc bytesVal*(v: JsValue): seq[byte] =
  ## Copies the bytes of an ArrayBuffer or any TypedArray (respecting offset/length).
  if not v.usable: return @[]
  let ctx = v.rt.qjsCtx
  var p: ptr uint8 = nil
  var size: csize_t = 0
  if v.isArrayBuffer:
    p = nqjs_get_array_buffer(ctx, addr size, v.raw)
  elif v.isTypedArray:
    p = nqjs_get_typed_array_bytes(ctx, v.raw, addr size)
  else:
    return @[]
  if p == nil or size == 0: return @[]
  result = newSeq[byte](int(size))
  copyMem(addr result[0], p, int(size))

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

proc newJsObject*(rt: Runtime, fields: openArray[(string, JsValue)]): JsValue =
  result = newJsObject(rt)
  for (k, v) in fields: result.setProp(k, v)

proc newJsArray*(rt: Runtime, items: openArray[JsValue]): JsValue =
  result = newJsArray(rt)
  for i, item in items: result.setIndex(i, item)

proc arrayLen*(arr: JsValue): int =
  if not arr.usable: return 0
  int(arr.getProp("length").intVal)

proc arrayValues*(arr: JsValue): seq[JsValue] =
  ## Copies an array-like value into a Nim sequence of owned `JsValue`s.
  result = @[]
  if not arr.usable: return
  let n = arr.arrayLen()
  result = newSeq[JsValue](n)
  for i in 0..<n: result[i] = arr.getIndex(i)

# ---------------------------------------------------------------------------
# Property descriptors, prototypes, equality & enumeration
# ---------------------------------------------------------------------------

proc defineProperty*(obj: JsValue, key: string, val: JsValue,
                     enumerable = false, writable = false, configurable = false): bool =
  ## Defines an own data property with explicit attributes.
  if not obj.usable: return false
  let flags =
    (if enumerable: JS_PROP_ENUMERABLE else: 0) or
    (if writable: JS_PROP_WRITABLE else: 0) or
    (if configurable: JS_PROP_CONFIGURABLE else: 0)
  let rawVal = if val == nil: nqjs_undefined() else: nqjs_dup_value(obj.rt.qjsCtx, val.raw)
  nqjs_define_prop_str(obj.rt.qjsCtx, obj.raw, key.cstring, rawVal, flags.cint) > 0

proc defineAccessor*(obj: JsValue, key: string, getter: JsValue, setter: JsValue = nil,
                     enumerable = true, configurable = true): bool =
  ## Defines a getter/setter accessor property. Pass `nil` for an absent half.
  if not obj.usable or getter == nil: return false
  let flags =
    (if enumerable: JS_PROP_ENUMERABLE else: 0) or
    (if configurable: JS_PROP_CONFIGURABLE else: 0)
  let ctx = obj.rt.qjsCtx
  let rawSetter = if setter == nil: nqjs_undefined() else: setter.raw
  nqjs_define_getset_str(ctx, obj.raw, key.cstring, getter.raw, rawSetter, flags.cint) > 0

proc freeze*(obj: JsValue): bool =
  if not obj.usable: return false
  nqjs_freeze_object(obj.rt.qjsCtx, obj.raw) > 0

proc getPrototype*(obj: JsValue): JsValue =
  if not obj.usable: return nil
  wrapOwned(obj.rt, nqjs_get_prototype(obj.rt.qjsCtx, obj.raw))

proc setPrototype*(obj: JsValue, proto: JsValue): bool =
  if not obj.usable: return false
  let p = if proto == nil: nqjs_null() else: proto.raw
  nqjs_set_prototype(obj.rt.qjsCtx, obj.raw, p) > 0

proc instanceOf*(val, ctor: JsValue): bool =
  if val == nil or ctor == nil or not val.usable: return false
  nqjs_is_instance_of(val.rt.qjsCtx, val.raw, ctor.raw) > 0

proc strictEqual*(a, b: JsValue): bool =
  if a == nil or b == nil or not a.usable or a.rt != b.rt: return a == b
  nqjs_strict_equal(a.rt.qjsCtx, a.raw, b.raw) != 0

proc sameValue*(a, b: JsValue): bool =
  if a == nil or b == nil or not a.usable or a.rt != b.rt: return a == b
  nqjs_same_value(a.rt.qjsCtx, a.raw, b.raw) != 0

proc keys*(obj: JsValue): seq[string] =
  ## Own enumerable string keys (`Object.keys` order).
  result = @[]
  if not obj.usable: return
  let arr = wrapOwned(obj.rt, nqjs_own_keys(obj.rt.qjsCtx, obj.raw, 1, 0))
  for v in arr.arrayValues(): result.add(v.strVal)

proc ownKeys*(obj: JsValue, includeSymbols = false): seq[JsValue] =
  ## All own property keys as JS values (strings, and symbols when requested).
  result = @[]
  if not obj.usable: return
  let arr = wrapOwned(obj.rt, nqjs_own_keys(obj.rt.qjsCtx, obj.raw, 0, if includeSymbols: 1 else: 0))
  result = arr.arrayValues()

proc getOwnPropertyNames*(obj: JsValue): seq[string] =
  ## All own string property names (enumerable or not).
  result = @[]
  if not obj.usable: return
  let arr = wrapOwned(obj.rt, nqjs_own_keys(obj.rt.qjsCtx, obj.raw, 0, 0))
  for v in arr.arrayValues(): result.add(v.strVal)
