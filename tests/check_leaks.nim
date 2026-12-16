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

block:
  # New value/interop APIs: BigInt, Symbol, TypedArray, descriptors, JSON, errors.
  let rt = newRuntime()
  doAssert rt.eval("1n + 2n").bigIntVal == 3
  let sym = rt.jsSymbol("leak-check")
  doAssert sym.isSymbol
  let bytes = rt.jsBytes([1'u8, 2'u8, 3'u8])
  doAssert bytes.bytesVal == @[1'u8, 2'u8, 3'u8]
  let ab = rt.jsArrayBuffer([4'u8, 5'u8])
  doAssert ab.bytesVal == @[4'u8, 5'u8]
  let obj = rt.newJsObject(@[("a", jsInt(rt, 1))])
  doAssert obj.defineProperty("hidden", jsInt(rt, 2))
  doAssert obj.defineAccessor("ro", rt.newFunction("g", 0, proc(r: Runtime, t: JsValue, a: openArray[JsValue]): JsValue = jsInt(r, 9)))
  doAssert obj.freeze
  doAssert rt.appendJSON(obj, 2).len > 0
  discard rt.memoryUsage()
  discard rt.newSettledPromise(true, jsStr(rt, "x"))
  try:
    discard rt.eval("throw {code: 1}")
  except JsException as e:
    doAssert e.thrown.isObject
  discard rt.evalWith("await Promise.resolve(1)", async = true)
  closeChecked(rt)

block:
  # Bytecode (script + module) and host classes with finalizers.
  let rt1 = newRuntime()
  let bc = rt1.compileBytecode("const x = 20; x * 2 + 2;")
  let mbc = rt1.compileModuleBytecode("m.ts", "export const v: number = 7;", isTypeScript = true)
  closeChecked(rt1)

  let rt2 = newRuntime()
  doAssert rt2.evalBytecode(bc).intVal == 42
  doAssert rt2.loadModuleBytecode(mbc).isObject
  doAssert rt2.exportVal("m.ts", "v").intVal == 7
  closeChecked(rt2)

  var freed = 0
  let rt3 = newRuntime()
  let cls = rt3.defineHostClass("Boom", proc(p: pointer) =
    inc freed
    deallocShared(p))
  let ctor = rt3.newHostConstructor(cls, "Boom", 0,
    proc(r: Runtime, args: openArray[JsValue]): pointer =
      cast[pointer](allocShared0(sizeof(int64))))
  rt3.setGlobal("Boom", ctor)
  doAssert rt3.eval("const b = new Boom(); b instanceof Boom").boolVal
  closeChecked(rt3)
  doAssert freed == 1

block:
  # Multi-module namespaces
  let rt = newRuntime()
  let m1 = compile("a.js", "export const x = 1;")
  let m2 = compile("b.js", "export const x = 2;")
  rt.load(m1)
  rt.load(m2)
  doAssert rt.exportVal("a.js", "x").intVal == 1
  doAssert rt.exportVal("b.js", "x").intVal == 2
  closeChecked(rt)

echo "leak check ok"
