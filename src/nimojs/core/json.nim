## JSON & host conversion.

import std/json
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

proc appendJSON*(rt: Runtime, v: JsValue): string =
  if v == nil: return "null"
  let sVal = nqjs_json_stringify(rt.qjsCtx, v.raw)
  rt.checkException(sVal)
  defer: nqjs_free_value(rt.qjsCtx, sVal)
  if nqjs_is_undefined(sVal) != 0: return "null"
  toNimString(rt.qjsCtx, sVal)

proc toJson*(rt: Runtime, v: JsValue): JsonNode =
  parseJson(rt.appendJSON(v))

proc fromJson*(rt: Runtime, jn: JsonNode): JsValue =
  rt.parseJSON($jn)

proc unmarshal*[T](rt: Runtime, v: JsValue, opts = DecodeOptions()): T =
  let txt = rt.appendJSON(v)
  if opts.maxBytes > 0 and txt.len > opts.maxBytes:
    raise newException(TooLargeError, "nimojs: decoded JSON exceeds maxBytes (" & $txt.len & " > " & $opts.maxBytes & ")")
  to(parseJson(txt), T)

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
