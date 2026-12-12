import std/unittest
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
