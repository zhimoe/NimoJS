import std/[unittest, strutils]
import ../src/nimojs

suite "resource limits":
  test "timeoutMs interrupts infinite loop and runtime stays usable":
    let rt = newRuntime(Options(timeoutMs: 100))
    defer: rt.close()
    expect InterruptedError:
      discard rt.eval("while(true){}")
    check rt.eval("1+2").intVal == 3

  test "timeout applies to hook calls":
    let rt = newRuntime(Options(timeoutMs: 100))
    defer: rt.close()
    let m = compile("m.js", "export function spin(){ for(;;){} }\nexport function ok(){ return 7 }")
    rt.load(m)
    expect InterruptedError:
      discard rt.call(m.hook("spin"))
    check rt.call(m.hook("ok")).intVal == 7

  test "memoryLimit raises MemoryLimitError and taints the runtime":
    let rt = newRuntime(Options(memoryLimit: 2 * 1024 * 1024, timeoutMs: 3000))
    defer: rt.close()
    expect MemoryLimitError:
      discard rt.eval("let a = []; for (;;) a.push('x'.repeat(10000));")
    check rt.tainted

  test "maxStackBytes bounds recursion":
    let rt = newRuntime(Options(maxStackBytes: 64 * 1024))
    defer: rt.close()
    expect JsException:
      discard rt.eval("function f(){ return f()+1 } f()")

  test "Atomics.wait cannot block":
    let rt = newRuntime(Options(timeoutMs: 1000))
    defer: rt.close()
    var raised = false
    try:
      discard rt.eval("Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 5000)")
    except CatchableError:
      raised = true
    check raised

  test "host error names survive frozen Error.prototype":
    let rt = newRuntime()
    defer: rt.close()
    rt.setGlobal("boom", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
      var e = newException(JsException, "nope")
      e.errName = "RangeError"
      e.errMessage = "nope"
      raise e)
    check rt.eval("""
      try { boom(); "no"; } catch (e) { e.name + ":" + e.message; }
    """).strVal == "RangeError:nope"

  test "presets set limits":
    check codeModeOptions().memoryLimit > 0
    check codeModeOptions().timeoutMs > 0
    let rt = newRuntime(codeModeOptions())
    defer: rt.close()
    expect JsException:
      discard rt.eval("eval('1')")

suite "runtime lifecycle":
  test "close() with live JsValues, hooks and callbacks does not leak or crash":
    let rt = newRuntime()
    let m = compile("m.js", "export function ok(){ return {a:[1,2,3]} }")
    rt.load(m)
    let held = rt.call(m.hook("ok"))
    rt.setGlobal("f", proc(r: Runtime, t: JsValue, a: openArray[JsValue]): JsValue = r.jsInt(1))
    check rt.eval("f()").intVal == 1
    rt.close()
    rt.close()  # idempotent
    check held.isUndefined

  test "values dropped after close are harmless":
    var vals: seq[JsValue]
    let rt = newRuntime()
    for i in 0 ..< 100: vals.add rt.eval("({i: " & $i & "})")
    rt.close()
    vals.setLen(0)
    GC_fullCollect()

suite "runtime pool":
  const src = "let n = 0; export function bump(){ return ++n } export function spin(){ for(;;){} }"
  test "healthy runtimes are reused, state included":
    let pool = newRuntimePool(compile("p.js", src), maxSize = 2)
    let a = pool.acquire()
    discard a.call(Hook(exportName: "bump"))
    pool.release(a)
    let b = pool.acquire()
    check b == a
    check b.call(Hook(exportName: "bump")).intVal == 2
    pool.release(b)

  test "timed-out runtime is discarded, not reused":
    let pool = newRuntimePool(compile("p.js", src), opts = Options(timeoutMs: 50))
    let a = pool.acquire()
    expect InterruptedError:
      discard a.call(Hook(exportName: "spin"))
    check a.tainted
    pool.release(a)
    check a.closed
    check pool.discarded == 1
    let b = pool.acquire()
    check b != a
    check b.call(Hook(exportName: "bump")).intVal == 1
    pool.release(b)

  test "OOM runtime is discarded, not reused":
    let pool = newRuntimePool(
      compile("p.js", "export function blow(){ let a=[]; for(;;) a.push('x'.repeat(10000)); }"),
      opts = Options(memoryLimit: 2 * 1024 * 1024, timeoutMs: 3000))
    let a = pool.acquire()
    expect MemoryLimitError:
      discard a.call(Hook(exportName: "blow"))
    check a.tainted
    pool.release(a)
    check a.closed
    check pool.discarded == 1

  test "memory high-water mark discards fat runtimes":
    let pool = newRuntimePool(compile("p.js", "export function f(){ globalThis.x = new Array(200000).fill(1) }"),
                              maxRetainedBytes = 100_000)
    let a = pool.acquire()
    discard a.call(Hook(exportName: "f"))
    pool.release(a)
    check a.closed

  test "pool full closes extras":
    let pool = newRuntimePool(compile("p.js", src), maxSize = 1)
    let a = pool.acquire()
    let b = pool.acquire()
    pool.release(a)
    pool.release(b)
    check b.closed

import ../src/nimojs/webapi/webapi

suite "console limits":
  test "entries and bytes are capped with a single truncation notice":
    var got: seq[string]
    let rt = newRuntime()
    defer: rt.close()
    installWebApi(rt, WebApiOptions(
      onConsole: proc(l: string, a: seq[string]) = got.add(l & ":" & a.join(" ")),
      maxConsoleEntries: 3, maxConsoleBytes: 1000))
    discard rt.eval("for (let i=0;i<100;i++) console.log('x'+i)")
    check got.len == 4
    check got[3].contains("truncated")
    got.setLen(0)
    let rt2 = newRuntime()
    defer: rt2.close()
    installWebApi(rt2, WebApiOptions(
      onConsole: proc(l: string, a: seq[string]) = got.add(a.join(" ")),
      maxConsoleBytes: 50))
    discard rt2.eval("console.log('a'.repeat(40)); console.log('b'.repeat(40)); console.log('c')")
    check got.len == 2

suite "value release":
  test "dropped JsValues release their JS references (no leak under the active mm)":
    let rt = newRuntime(Options(memoryLimit: 20 * 1024 * 1024))
    defer: rt.close()
    for i in 0 ..< 5000:
      discard rt.eval("'x'.repeat(10000) + " & $i)   # ~50 MB if every result leaked
    check rt.stats().allocBytes < 20 * 1024 * 1024
