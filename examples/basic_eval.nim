## Basic JavaScript evaluation, host functions, and JSON interop.
## Run: nim c -r examples/basic_eval.nim

import std/json
import nimojs

let rt = newRuntime()

# 1. Evaluate JavaScript expressions
let sum = rt.eval("Array.from({ length: 10 }, (_, i) => i + 1).reduce((a, b) => a + b, 0)")
echo "Sum 1..10 = ", sum.numVal

# 2. Expose a native Nim function as a JS global
rt.setGlobal("nimGreet", proc(r: Runtime, thisVal: JsValue, args: openArray[JsValue]): JsValue =
  let name = arg(args, 0, r).strVal
  jsStr(r, "Hello from Nim, " & name & "!")
, length = 1)

echo rt.eval("nimGreet('NimoJS')").strVal

# 3. Pass structured JSON data into JS and read JSON back
rt.setGlobal("config", %*{"env": "prod", "retries": 3})
let res = rt.eval("({ target: config.env, maxAttempts: config.retries + 1 })")
echo "JSON result = ", rt.appendJSON(res)
