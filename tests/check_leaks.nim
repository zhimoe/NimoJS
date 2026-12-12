## QuickJS leak assertion. Build with -d:nimojsDumpLeaks (compiles QuickJS with
## ENABLE_DUMPS); every runtime is closed with JS_ABORT_ON_LEAKS, so any leaked
## object, string, atom or memory block aborts the process instead of passing.

when not defined(nimojsDumpLeaks):
  {.error: "compile tests/check_leaks.nim with -d:nimojsDumpLeaks".}

import std/os
import nimojs
import nimojs/webapi/webapi
import nimojs/node/node
import nimojs/eventloop/eventloop

proc closeChecked(rt: Runtime) =
  rt.setDumpFlags(JS_ABORT_ON_LEAKS or JS_DUMP_LEAKS)
  rt.close()

block:
  let rt = newRuntime()
  discard rt.eval("({a: 1, s: 'x', f(){ return [1,2,3]; }})")
  let keep = rt.eval("'still-alive'")
  discard rt.eval("Promise.resolve(42).then(() => { globalThis.done = true; })")
  rt.drainMicrotasks()
  doAssert keep.strVal == "still-alive"
  closeChecked(rt)
  doAssert keep.strVal == ""

block:
  let rt = newRuntime()
  rt.setGlobal("add", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsInt(r, a[0].intVal + a[1].intVal)
  , length = 2)
  doAssert rt.eval("add(2, 3)").intVal == 5
  closeChecked(rt)

block:
  let rt = newRuntime()
  installWebApi(rt)
  doAssert rt.eval("new URL('https://example.com/a?b=1').hostname").strVal == "example.com"
  doAssert rt.eval("btoa('hi')").strVal == "aGk="
  closeChecked(rt)

block:
  let rt = newRuntime()
  let root = getTempDir() / ("nimojs_leak_check_" & $getCurrentProcessId())
  createDir(root)
  writeFile(root / "a.txt", "hello")
  discard installNode(rt, NodeOptions(rootDir: root, installGlobalBuffer: true))
  doAssert rt.eval("Buffer.from('hi').toString('hex')").strVal == "6869"
  closeChecked(rt)
  removeDir(root)

block:
  let rt = newRuntime()
  let el = newEventLoop(rt)
  var fired = false
  el.post(proc() = fired = true)
  el.run()
  doAssert fired
  closeChecked(rt)

block:
  let m = compile("mod.js", "export function f(x){ return x + 1; }\n")
  let rt = newRuntime()
  rt.load(m)
  doAssert rt.call(m.hook("f"), jsInt(rt, 1)).intVal == 2
  closeChecked(rt)

block:
  let pool = newRuntimePool(compile("pool.js", "export const x = 1;\n"), maxSize = 2)
  let rt = pool.acquire()
  doAssert rt.exportVal("x").intVal == 1
  rt.setDumpFlags(JS_ABORT_ON_LEAKS or JS_DUMP_LEAKS)
  pool.release(rt)
  let rt2 = pool.acquire()
  doAssert rt2.exportVal("x").intVal == 1
  rt2.setDumpFlags(JS_ABORT_ON_LEAKS or JS_DUMP_LEAKS)
  pool.retire(rt2)

echo "leak check ok"
