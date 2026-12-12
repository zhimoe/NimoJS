import std/[unittest, os, strutils, json]
import nimojs

type
  PluginReq = object
    `method`: string
    url: string
    prompt: string
    n: int

suite "NimoJS Async, Generators, ES Modules & Host Embedding":
  test "Promises, async/await, Promise combinators":
    let rt = newRuntime()
    let p = rt.eval("""
      async function compute(x) {
        const a = await Promise.resolve(x * 2);
        const [b, c] = await Promise.all([Promise.resolve(a + 1), Promise.resolve(a + 2)]);
        return b + c;
      }
      compute(10);
    """)
    let (st, res, ok) = promiseResult(p)
    check ok == true
    check st == psFulfilled
    check res.numVal == 43.0

  test "Generators and yield":
    let rt = newRuntime()
    let r = rt.eval("""
      function* fib(n) {
        let a = 0, b = 1;
        for (let i = 0; i < n; i++) {
          yield a;
          [a, b] = [b, a + b];
        }
      }
      [...fib(7)].join(',');
    """)
    check r.strVal == "0,1,1,2,3,5,8"

  test "ES Modules: compile, link, re-exports, export *, import.meta, top-level await":
    let mathMod = compile("math.js", """
      export let counter = 1;
      export function inc() { counter++; return counter; }
      export const PI = 3.14;
    """)
    let reexpMod = compile("reexp.js", """
      export * from "./math.js";
      export { inc as bump } from "./math.js";
    """)
    let entryMod = compile("entry.js", """
      import { counter, bump, PI } from "./reexp.js";
      const start = await Promise.resolve(10);
      export const initVal = start + bump();
      export function getInfo() {
        return { counter, pi: PI, url: import.meta.url };
      }
    """)
    let linked = link(entryMod, proc(refName, spec: string): Module =
      case spec
      of "./math.js": mathMod
      of "./reexp.js": reexpMod
      else: nil
    )
    let rt = newRuntime()
    rt.load(linked)
    check rt.exportVal("initVal").numVal == 12.0
    let info = rt.call(linked.hook("getInfo"))
    check rt.appendJSON(info) == """{"counter":2,"pi":3.14,"url":"entry.js"}"""

  test "Host plugin pattern: Hook, SetGlobal, ParseJSON, Unmarshal, RuntimePool":
    let pluginMod = compile("plugin.js", """
      export const handlers = {
        build(task) {
          return {
            method: "POST",
            url: "https://api.example.com/v1/chat",
            prompt: task.prompt.trim() + " [" + utils.env("KEY") + "]",
            n: task.n ?? 1,
          };
        }
      };
    """)
    let hook = pluginMod.hook("handlers", "build")
    let pool = newRuntimePool(pluginMod, maxSize = 4, setupFn = proc(rt: Runtime) =
      let utilsObj = newJsObject(rt)
      utilsObj.defineMethod("env", 1, proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
        if arg(a, 0, r).strVal == "KEY": jsStr(r, "secret-123") else: jsStr(r, "")
      )
      rt.setGlobal("utils", utilsObj)
    )
    let rt = pool.acquire()
    defer: pool.release(rt)
    let argVal = rt.parseJSONString("""{"prompt": " hello ", "n": 3}""")
    let resVal = rt.call(hook, argVal)
    let req = rt.unmarshal(resVal, PluginReq)
    check req.`method` == "POST"
    check req.url == "https://api.example.com/v1/chat"
    check req.prompt == "hello [secret-123]"
    check req.n == 3

  # A Runtime ref must not cross threads under refc/orc; only yrc is safe.
  when defined(gcYrc):
    test "Thread-safe Interrupt stops infinite loop":
      let rt = newRuntime()
      var thr: Thread[Runtime]
      proc stopper(r: Runtime) {.thread.} =
        sleep(40)
        r.interrupt("timeout exceeded")
      createThread(thr, stopper, rt)
      expect InterruptedError:
        discard rt.eval("for (;;) {}")
      joinThread(thr)
      rt.clearInterrupt()
      check rt.eval("1 + 1").numVal == 2.0

  test "MemoryLimit, DisableDynamicCode, Frozen vs MutableIntrinsics":
    let rtMem = newRuntime(Options(memoryLimit: 256 * 1024))
    expect MemoryLimitError:
      discard rtMem.eval("let arr = []; for (let i = 0; i < 100000; i++) arr.push('x'.repeat(100));")

    let rtNoEval = newRuntime(Options(disableDynamicCode: true))
    expect JsException:
      discard rtNoEval.eval("eval('1 + 1')")

    # Default intrinsics are frozen
    let rtFrozen = newRuntime()
    expect JsException:
      discard rtFrozen.eval("'use strict'; Array.prototype.hacked = 1;")

    # MutableIntrinsics allows patching prototypes
    let rtMut = newRuntime(Options(mutableIntrinsics: true))
    check rtMut.eval("Array.prototype.first = function() { return this[0]; }; [7, 8].first();").numVal == 7.0

  test "Dynamic import(), compileFunctionTS, and PromiseRejectionTracker":
    let depMod = compile("dep.js", "export const answer = 42;")
    let rt = newRuntime(Options(
      importer: Importer(
        resolve: proc(refName, spec: string): Module =
          if spec == "./dep.js": depMod else: nil
      )
    ))
    let p = rt.eval("""
      async function loadDep() {
        const m = await import("./dep.js");
        return m.answer;
      }
      loadDep();
    """)
    let (st, res, ok) = promiseResult(p)
    check ok and st == psFulfilled and res.numVal == 42.0

    # compileFunctionTS
    let fnScript = compileFunctionTS("dyn.ts", "a: number, b: number = 5", "return a + b;")
    let fnVal = rt.runScript(fnScript)
    check rt.callFunction(fnVal, jsUndef(rt), jsInt(rt, 10)).numVal == 15.0

    # PromiseRejectionTracker
    var rejectedCount = 0
    var handledCount = 0
    rt.setPromiseRejectionTracker(proc(p: JsValue, op: PromiseRejectionOp) =
      if op == prReject: inc rejectedCount
      elif op == prHandle: inc handledCount
    )
    discard rt.eval("""
      const p = Promise.reject("oops");
      p.catch(() => {});
    """)
    check rejectedCount == 1
    check handledCount == 1

  test "Promise combinators (allSettled, race, any, withResolvers, try, finally) and Generator two-way":
    let rt = newRuntime()
    let p = rt.eval("""
      async function run() {
        const settled = await Promise.allSettled([Promise.resolve(1), Promise.reject("bad")]);
        const raced = await Promise.race([Promise.resolve("fast"), new Promise(() => {})]);
        const anyOk = await Promise.any([Promise.reject("e1"), Promise.resolve("win")]);
        let anyFail = false;
        try { await Promise.any([Promise.reject("e1"), Promise.reject("e2")]); }
        catch (e) { anyFail = (e.name === "AggregateError" && e.errors.length === 2); }
        const { promise, resolve } = Promise.withResolvers();
        resolve(77);
        const wr = await promise;
        const tried = await Promise.try(() => 99);
        let finRan = false;
        const finVal = await Promise.resolve("ok").finally(() => { finRan = true; });
        return `${settled[0].status}:${settled[1].status}|${raced}|${anyOk}|${anyFail}|${wr}|${tried}|${finVal}:${finRan}`;
      }
      run();
    """)
    let (st, res, ok) = promiseResult(p)
    check ok and st == psFulfilled
    check res.strVal == "fulfilled:rejected|fast|win|true|77|99|ok:true"

    let genRes = rt.eval("""
      function* echo() {
        const a = yield 1;
        const b = yield a + 10;
        return b * 2;
      }
      const g = echo();
      const r1 = g.next().value;
      const r2 = g.next(5).value;
      const r3 = g.next(7);
      `${r1}|${r2}|${r3.value}|${r3.done}`;
    """)
    check genRes.strVal == "1|15|14|true"

  test "Host errors: DecodeOptions.maxBytes, HookNotFound, NotCallable, MaxDynamicSource, ForeignObject, Stats":
    let m = compile("h.js", "export const notFn = 123; export function big() { return { data: 'x'.repeat(200) }; }")
    let rt = newRuntime(Options(maxDynamicSource: 16))
    rt.load(m)

    expect HookNotFoundError:
      discard m.hook("missing")
    expect NotCallableError:
      discard rt.call(m.hook("notFn"))
    expect TooLargeError:
      let res = rt.call(m.hook("big"))
      discard rt.unmarshal(res, JsonNode, DecodeOptions(maxBytes: 50))
    expect JsException:
      discard rt.eval("eval('1 + 2 + 3 + 4 + 5 + 6 + 7')")

    # Foreign function rejected across runtimes
    let rt2 = newRuntime()
    let fnFromRt2 = rt2.eval("() => 42")
    expect ForeignObjectError:
      discard rt.callFunction(fnFromRt2, jsUndef(rt))

    check rt.stats().calls > 0
    check rt.stats().allocBytes > 0
