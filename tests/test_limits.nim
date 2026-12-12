import std/unittest
import ../src/nimojs

suite "resource limits":
  test "timeoutMs interrupts infinite loop and runtime stays usable":
    let rt = newRuntime(Options(timeoutMs: 100))
    expect InterruptedError:
      discard rt.eval("while(true){}")
    check rt.eval("1+2").intVal == 3

  test "timeout applies to hook calls":
    let rt = newRuntime(Options(timeoutMs: 100))
    let m = compile("m.js", "export function spin(){ for(;;){} }\nexport function ok(){ return 7 }")
    rt.load(m)
    expect InterruptedError:
      discard rt.call(m.hook("spin"))
    check rt.call(m.hook("ok")).intVal == 7

  test "maxStackBytes bounds recursion":
    let rt = newRuntime(Options(maxStackBytes: 64 * 1024))
    expect JsException:
      discard rt.eval("function f(){ return f()+1 } f()")

  test "Atomics.wait cannot block":
    let rt = newRuntime(Options(timeoutMs: 1000))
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
    expect JsException:
      discard rt.eval("eval('1')")
