## Structured errors, thrown values, limits and memory introspection.
## Run: nim c -r examples/errors_and_stats.nim

import std/strutils
import nimojs

echo "NimoJS ", NimoJsVersion, " / QuickJS-NG ", quickjsVersion()

let rt = newRuntime(Options(memoryLimit: 16 * 1024 * 1024, timeoutMs: 500))

# 1. JS exceptions expose name, message, stack and the thrown value.
try:
  discard rt.eval("function fail() { throw new RangeError('out of range'); } fail()")
except JsException as e:
  echo "caught ", e.errName, ": ", e.errMessage
  echo "thrown message = ", e.thrown.getProp("message").strVal
  echo "stack has frame = ", "fail" in e.jsStack

# 2. Non-Error thrown values are preserved.
try:
  discard rt.eval("throw {code: 404, detail: 'missing'}")
except JsException as e:
  echo "thrown object = ", rt.appendJSON(e.thrown)

# 3. Syntax errors and parse failures.
try:
  discard rt.eval("function (")
except JsException as e:
  echo "syntax = ", e.errName

# 4. Timeouts interrupt runaway code; the runtime is marked tainted.
try:
  discard rt.eval("for (;;) {}")
except InterruptedError as e:
  echo "interrupted: ", e.reason, " tainted=", rt.tainted

# 5. Memory and GC introspection on a healthy runtime.
let rt2 = newRuntime()
discard rt2.eval("const data = Array.from({length: 100}, (_, i) => ({i, s: 'v' + i})); data.length")
let mu = rt2.memoryUsage()
let stats = rt2.stats()
echo "alloc bytes = ", stats.allocBytes, " objects = ", mu.objCount,
     " atoms = ", mu.atomCount, " arrays = ", mu.arrayCount
echo "pretty = ", rt2.appendJSON(rt2.eval("({ok: true, n: [1, 2]})"), indent = 2)
rt2.runGC()
