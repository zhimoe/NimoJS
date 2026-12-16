## JSON & host conversion.

import std/json
import std/jsonutils as ju
import ../qjs/quickjs
import ../engine/errors
import ./types
import ./value
import ./exception
import ./runtime

type
  DecodeOptions* = object
    maxBytes*: int
    maxDepth*: int

proc parseJSON*(rt: Runtime, jsonText: string): JsValue =
  let v = nqjs_parse_json(rt.qjsCtx, jsonText.cstring, csize_t(jsonText.len), "<json>")
  rt.checkException(v)
  wrapOwned(rt, v)

proc parseJSONString*(rt: Runtime, jsonText: string): JsValue {.inline.} =
  rt.parseJSON(jsonText)

proc appendJSON*(rt: Runtime, v: JsValue, indent = 0): string =
  ## Serializes a JS value to JSON. `indent` (clamped to 10) produces pretty JSON.
  if v == nil: return "null"
  let ctx = rt.qjsCtx
  var space = nqjs_undefined()
  if indent > 0:
    space = nqjs_new_int32(ctx, min(10, indent).int32)
  let sVal = if indent > 0: nqjs_json_stringify_ex(ctx, v.raw, space)
             else: nqjs_json_stringify(ctx, v.raw)
  if indent > 0: nqjs_free_value(ctx, space)
  rt.checkException(sVal)
  defer: nqjs_free_value(ctx, sVal)
  if nqjs_is_undefined(sVal) != 0: return "null"
  toNimString(ctx, sVal)

proc toJson*(rt: Runtime, v: JsValue, indent = 0): JsonNode =
  parseJson(rt.appendJSON(v, indent))

proc fromJson*(rt: Runtime, jn: JsonNode): JsValue =
  rt.parseJSON($jn)

proc marshal*[T](rt: Runtime, value: T): JsValue =
  ## Converts a Nim value to a JS value via JSON marshaling (`std/jsonutils`).
  rt.fromJson(ju.toJson(value))

proc validateDepth(node: JsonNode, remaining: int) =
  if node == nil: return
  case node.kind
  of JArray:
    if remaining < 1:
      raise newException(TooDeepError, "nimojs: decoded JSON exceeds maxDepth")
    for item in node.items: validateDepth(item, remaining - 1)
  of JObject:
    if remaining < 1:
      raise newException(TooDeepError, "nimojs: decoded JSON exceeds maxDepth")
    for _, val in node.pairs: validateDepth(val, remaining - 1)
  else:
    discard

proc unmarshal*[T](rt: Runtime, v: JsValue, opts = DecodeOptions()): T =
  let txt = rt.appendJSON(v)
  if opts.maxBytes > 0 and txt.len > opts.maxBytes:
    raise newException(TooLargeError, "nimojs: decoded JSON exceeds maxBytes (" & $txt.len & " > " & $opts.maxBytes & ")")
  let node = parseJson(txt)
  if opts.maxDepth > 0:
    validateDepth(node, opts.maxDepth)
  to(node, T)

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

proc getGlobal*(rt: Runtime, name: string): JsValue =
  rt.globalObject().getProp(name)

proc setGlobal*(rt: Runtime, name: string, val: string) =
  rt.setGlobal(name, jsStr(rt, val))

proc setGlobal*(rt: Runtime, name: string, val: bool) =
  rt.setGlobal(name, jsBool(rt, val))

proc setGlobal*(rt: Runtime, name: string, val: int64) =
  rt.setGlobal(name, jsInt(rt, val))

proc setGlobal*(rt: Runtime, name: string, val: float64) =
  rt.setGlobal(name, jsNum(rt, val))
