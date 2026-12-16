## Promises, async/await, host-settled promises, timers and rejection tracking.
## Mirrors rquickjs async, Python quickjs-ng and quickjs-go promise examples.
## Run: nim c -r examples/async_promises.nim

import std/json
import nimojs
import nimojs/eventloop/eventloop

let rt = newRuntime()
let el = newEventLoop(rt)

# 1. JS async function with timers -> drive the event loop until it settles.
let p = rt.eval("""
  new Promise(resolve => {
    setTimeout(() => resolve({ ok: true, answer: 6 * 7 }), 15);
  });
""")
el.run(timeoutMs = 1000)
let (st, res, ok) = promiseResult(p)
echo "timer promise = ", st, " ", (if ok: rt.appendJSON(res) else: "<none>")

# 2. Host-settled promise exposed to JS.
let (hostP, resolveHost, _) = rt.newPromise()
rt.setGlobal("hostPromise", hostP)
resolveHost(rt.fromJson(%*{"source": "nim"}))
let chained = rt.eval("hostPromise.then(x => x.source + ' -> js')")
let (st2, res2, ok2) = promiseResult(chained)
echo "host promise = ", st2, " ", res2.strVal

# 3. Top-level await in an async script (QuickJS-NG resolves the promise with {value}).
let asyncP = rt.evalWith("globalThis.top = await Promise.resolve(21 * 2); top;", async = true)
let (st3, res3, ok3) = promiseResult(asyncP)
echo "top-level await = ", st3, " ", res3.getProp("value").intVal, " global=", rt.getGlobal("top").intVal

# 4. Settled promise helpers and unhandled rejection tracking.
var rejections = 0
rt.setPromiseRejectionTracker(proc(p: JsValue, op: PromiseRejectionOp) =
  if op == prReject: inc rejections
)
let rejected = rt.newSettledPromise(true, jsStr(rt, "oops"))
let (st4, res4, _) = promiseResult(rejected)
echo "settled rejection = ", st4, " ", res4.strVal
rejected.markPromiseHandled()
echo "tracked rejections = ", rejections
