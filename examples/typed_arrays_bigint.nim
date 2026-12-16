## Binary data, BigInt, Symbol, property descriptors and prototypes.
## Mirrors quickjs-go Marshal/TypedArrays and quickjs-rusty type conversion examples.
## Run: nim c -r examples/typed_arrays_bigint.nim

import std/strutils
import nimojs
import nimojs/webapi/webapi

let rt = newRuntime()
installWebApi(rt)

# --- Binary data -----------------------------------------------------------
let bytes = rt.jsBytes([72'u8, 101'u8, 108'u8, 108'u8, 111'u8])   # Uint8Array copy
rt.setGlobal("payload", bytes)
echo "uint8 decode = ", rt.eval("new TextDecoder().decode(payload)").strVal
echo "roundtrip = ", bytes.bytesVal.len == 5

let ab = rt.jsArrayBuffer([1'u8, 2'u8, 3'u8, 4'u8])
rt.setGlobal("ab", ab)
echo "arraybuffer as Uint16 = ", rt.eval("new Uint16Array(ab)[0]").intVal
let view = rt.eval("new Uint8Array([9, 8, 7, 6, 5]).subarray(1, 4)")
echo "subarray bytes = ", view.bytesVal

# --- BigInt & Symbol -------------------------------------------------------
rt.setGlobal("counter", rt.jsBigInt(9_007_199_254_740_993'i64))
echo "bigint exact = ", rt.eval("counter === 9007199254740993n").boolVal
echo "bigint value = ", rt.getGlobal("counter").bigIntVal

let tag = rt.jsSymbol("nimo-tag")
rt.setGlobal("tag", tag)
echo "symbol = ", rt.eval("typeof tag + ':' + Symbol.keyFor(Symbol.for('shared'))").strVal

# --- Descriptors, accessors, prototypes -----------------------------------
let obj = rt.newJsObject(@[("visible", jsInt(rt, 1))])
discard obj.defineProperty("hidden", jsInt(rt, 42), enumerable = false,
                           writable = false, configurable = false)

let getter = rt.newFunction("getUpper", 0, proc(r: Runtime, tv: JsValue,
                                                args: openArray[JsValue]): JsValue =
  jsStr(r, "NIMO"))
discard obj.defineAccessor("upper", getter)
rt.setGlobal("obj", obj)
echo "keys = ", obj.keys.join(",")
echo "own names = ", obj.getOwnPropertyNames().join(",")
echo "accessor = ", rt.eval("obj.upper").strVal

# Prototype-linked object built from Nim
let base = rt.newJsObject(@[("greet", rt.eval("(function(){ return 'hi ' + this.name; })"))])
let child = rt.newJsObject(base)
child.setProp("name", jsStr(rt, "nim"))
echo "prototype method = ", child.callMethod("greet").strVal

# Frozen object
let frozen = obj.freeze
echo "frozen = ", frozen
