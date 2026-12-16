import std/[unittest, json, strutils]
import nimojs

suite "NimoJS Host Interop: values, objects, bytecode & host classes":
  test "BigInt, Symbol and Date constructors and conversions":
    let rt = newRuntime()
    defer: rt.close()

    check rt.eval("42n").isBigInt
    check not rt.eval("42n").isNumber
    check rt.eval("42n").bigIntVal == 42
    check rt.eval("typeof 1n").strVal == "bigint"
    check rt.eval("2n ** 62n").isBigInt

    let big = rt.jsBigInt(9007199254740993'i64)
    check big.isBigInt and big.bigIntVal == 9007199254740993'i64
    rt.setGlobal("big", big)
    check rt.eval("big === 9007199254740993n").boolVal
    check rt.eval("1").int64ExtVal == 1
    check rt.eval("43n").int64ExtVal == 43

    let sym = rt.jsSymbol("nimo")
    check sym.isSymbol
    rt.setGlobal("sym", sym)
    check rt.eval("typeof sym").strVal == "symbol"
    let gsym = rt.jsSymbol("shared-nimo", true)
    rt.setGlobal("gsym", gsym)
    check rt.eval("Symbol.for('shared-nimo') === gsym").boolVal

    rt.setGlobal("date", rt.jsDate(0.0))
    check rt.eval("date.getTime() === 0").boolVal
    check rt.eval("new RangeError('x')").isError

  test "Uint8Array / ArrayBuffer constructors and byte extraction":
    let rt = newRuntime()
    defer: rt.close()
    let payload = @[1'u8, 2'u8, 3'u8, 255'u8]
    let u8 = rt.jsBytes(payload)
    check u8.isTypedArray
    check u8.typedArrayType == JS_TYPED_ARRAY_UINT8
    check u8.bytesVal == payload
    rt.setGlobal("u8", u8)
    check rt.eval("u8.length === 4 && u8[2] === 3 && u8[3] === 255").boolVal

    let ab = rt.jsArrayBuffer(payload)
    check ab.isArrayBuffer
    check ab.bytesVal == payload
    rt.setGlobal("ab", ab)
    check rt.eval("new Uint8Array(ab)[1] === 2").boolVal

    # TypedArray views respect byteOffset and byteLength.
    let sub = rt.eval("new Uint8Array([9, 8, 7, 6, 5]).subarray(1, 4)")
    check sub.isTypedArray
    check sub.typedArrayType == JS_TYPED_ARRAY_UINT8
    check sub.bytesVal == @[8'u8, 7'u8, 6'u8]

    when cpuEndian == littleEndian:
      let u16 = rt.eval("new Uint16Array([0x1234, 0xabcd])")
      check u16.typedArrayType == JS_TYPED_ARRAY_UINT16
      check u16.bytesVal == @[0x34'u8, 0x12'u8, 0xcd'u8, 0xab'u8]

    check rt.eval("123").bytesVal.len == 0

  test "property descriptors, accessors, prototypes, freeze and equality":
    let rt = newRuntime()
    defer: rt.close()
    let obj = rt.newJsObject(@[("visible", jsInt(rt, 1))])
    check obj.defineProperty("hidden", jsInt(rt, 7), enumerable = false,
                             writable = false, configurable = false)
    check obj.keys == @["visible"]
    check "hidden" in obj.getOwnPropertyNames
    check obj.getProp("hidden").intVal == 7
    rt.setGlobal("obj", obj)
    check rt.eval("obj.hidden === 7 && Object.keys(obj).join(',') === 'visible'").boolVal
    check rt.eval("""
      (() => { const d = Object.getOwnPropertyDescriptor(obj, 'hidden');
        return d.writable === false && d.enumerable === false && d.configurable === false; })()
    """).boolVal

    # Accessor property backed by native getter/setter
    let box = rt.newJsObject()
    let getter = rt.newFunction("getX", 0, proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
      jsInt(r, r.getGlobal("__backing").intVal * 2))
    let setter = rt.newFunction("setX", 1, proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
      r.setGlobal("__backing", arg(a, 0, r))
      jsUndef(r))
    check box.defineAccessor("x", getter, setter)
    rt.setGlobal("box", box)
    rt.setGlobal("__backing", 10'i64)
    check rt.eval("box.x === 20").boolVal
    discard rt.eval("box.x = 21")
    check rt.eval("box.x === 42 && __backing === 21").boolVal

    # Prototype chain
    let proto = rt.newJsObject(@[("greet", rt.eval("(function(){ return 'hi ' + this.name; })"))])
    let child = rt.newJsObject(proto)
    child.setProp("name", jsStr(rt, "nimo"))
    check child.getPrototype().strictEqual(proto)
    check child.getProp("greet").callMethod("call", child).strVal == "hi nimo"
    let child2 = rt.newJsObject()
    check child2.setPrototype(proto)
    check child2.getPrototype().strictEqual(proto)

    # Freeze
    let frozen = rt.newJsObject(@[("a", jsInt(rt, 1))])
    check frozen.freeze
    check not frozen.defineProperty("a", jsInt(rt, 2), writable = true, configurable = true)
    rt.setGlobal("frozen", frozen)
    expect JsException:
      discard rt.eval("'use strict'; frozen.a = 99")
    check frozen.getProp("a").intVal == 1

    # Equality helpers
    check rt.eval("1").strictEqual(rt.eval("1"))
    check not rt.eval("NaN").strictEqual(rt.eval("NaN"))
    check rt.eval("NaN").sameValue(rt.eval("NaN"))
    check not rt.eval("0").sameValue(rt.eval("-0"))

  test "object/array construction, enumeration, callMethod and JSON indentation":
    let rt = newRuntime()
    defer: rt.close()
    let arr = rt.newJsArray(@[jsInt(rt, 10), jsStr(rt, "x"), jsBool(rt, true)])
    check arr.arrayLen == 3
    let vals = arr.arrayValues()
    check vals.len == 3 and vals[0].intVal == 10 and vals[1].strVal == "x"
    rt.setGlobal("arr", arr)
    check rt.eval("arr.join('|') === '10|x|true'").boolVal

    let rec = rt.newJsObject(@[("name", jsStr(rt, "nimo")), ("n", jsInt(rt, 2))])
    rec.defineMethod("sum", 1, proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
      jsInt(r, tv.getProp("n").intVal + arg(a, 0, r).intVal))
    check rec.callMethod("sum", jsInt(rt, 40)).intVal == 42
    rt.setGlobal("rec", rec)
    check rt.eval("rec.sum(8) === 10").boolVal

    let symKey = rt.jsSymbol("secret")
    discard rec.defineProperty("hidden", jsInt(rt, 5))
    var rawKeys = rec.ownKeys()
    check rawKeys.len >= 3
    # Insert a symbol key through JS and confirm ownKeys(includeSymbols=true) sees it.
    rt.setGlobal("symKey", symKey)
    discard rt.eval("rec[symKey] = 99")
    rawKeys = rec.ownKeys(includeSymbols = true)
    var sawSymbol = false
    for k in rawKeys:
      if k.isSymbol: sawSymbol = true
    check sawSymbol
    check rec.keys.len == 3  # name, n, sum; hidden is non-enumerable and symbols excluded

    let pretty = rt.appendJSON(rec, indent = 2)
    check "\n" in pretty
    check parseJson(pretty)["name"].getStr == "nimo"
    check rt.toJson(rec, 2).kind == JObject

  test "marshal / unmarshal, maxDepth and primitive setGlobal/getGlobal":
    type Config = object
      host: string
      port: int
      tls: bool

    let rt = newRuntime()
    defer: rt.close()
    let cfg = Config(host: "localhost", port: 8080, tls: true)
    let jsCfg = rt.marshal(cfg)
    rt.setGlobal("cfg", jsCfg)
    check rt.eval("cfg.host === 'localhost' && cfg.port === 8080 && cfg.tls === true").boolVal
    let back = rt.unmarshal(jsCfg, Config)
    check back == cfg

    rt.setGlobal("s", "hello")
    rt.setGlobal("n", 7'i64)
    rt.setGlobal("f", 2.5'f64)
    rt.setGlobal("b", true)
    check rt.getGlobal("s").strVal == "hello"
    check rt.getGlobal("n").intVal == 7
    check rt.getGlobal("f").numVal == 2.5
    check rt.getGlobal("b").boolVal
    check rt.getGlobal("missing").isUndefined

    let nested = rt.eval("({a: {b: {c: [1, 2, {d: 3}]}}})")
    expect TooDeepError:
      discard rt.unmarshal(nested, JsonNode, DecodeOptions(maxDepth: 3))
    check rt.unmarshal(nested, JsonNode, DecodeOptions(maxDepth: 8)).kind == JObject

  test "bytecode: compile once and evaluate in another runtime":
    let src = """
      const xs = [];
      for (let i = 0; i < 5; i++) xs.push(i * i);
      function sum(a) { return xs.reduce((x, y) => x + y, a); }
      sum(10);
    """
    let rt1 = newRuntime()
    defer: rt1.close()
    let bc = rt1.compileBytecode(src, "squares.js")
    check bc.len > 0
    discard rt1.eval("1 + 1")

    let rt2 = newRuntime()
    defer: rt2.close()
    check rt2.evalBytecode(bc).intVal == 40
    # Bytecode is reusable across fresh runtimes.
    let rt3 = newRuntime()
    defer: rt3.close()
    check rt3.evalBytecode(bc).intVal == 40
    check quickjsVersion().len > 0

    let strictBc = rt1.compileBytecode("undeclaredGlobal = 1", "strict.js", strict = true)
    expect JsException:
      discard rt2.evalBytecode(strictBc)

    expect NimoJsError:
      discard rt2.evalBytecode(newSeq[byte]())

  test "module bytecode: compile TS module and load into a fresh runtime":
    let source = """
      export interface Pair { a: number; b: number; }
      export const marker: string = "mod-bc";
      export function add(p: Pair): number { return p.a + p.b; }
    """
    let rt1 = newRuntime()
    defer: rt1.close()
    let mbc = rt1.compileModuleBytecode("pair.ts", source, isTypeScript = true)
    check mbc.len > 0

    let rt2 = newRuntime()
    defer: rt2.close()
    let ns = rt2.loadModuleBytecode(mbc)
    check ns.isObject
    check rt2.exportVal("pair.ts", "marker").strVal == "mod-bc"
    check rt2.call(Hook(exportName: "add", module: "pair.ts"),
                   rt2.parseJSON("""{"a": 20, "b": 22}""")).intVal == 42
    # Reject empty bytecode cleanly.
    expect NimoJsError:
      discard rt2.loadModuleBytecode(newSeq[byte]())

    # Static imports are resolved through each runtime's loader (synthetic modules here).
    let rt3 = newRuntime()
    defer: rt3.close()
    rt3.registerSyntheticModule("host:x", rt3.newJsObject(@[("base", jsInt(rt3, 40))]))
    let impBc = rt3.compileModuleBytecode("uses-host.js",
      "import { base } from 'host:x'; export function plus(n) { return base + n; }")
    let rt4 = newRuntime()
    defer: rt4.close()
    rt4.registerSyntheticModule("host:x", rt4.newJsObject(@[("base", jsInt(rt4, 40))]))
    discard rt4.loadModuleBytecode(impBc)
    check rt4.call(Hook(exportName: "plus", module: "uses-host.js"), jsInt(rt4, 2)).intVal == 42

  test "multi-module loading keeps separate namespaces and hook routing":
    let rt = newRuntime()
    defer: rt.close()
    let m1 = compile("a.js", "export function who(){ return 'a'; } export const v = 1;")
    let m2 = compile("b.js", """
      import { v as av } from "a.js";
      export function who(){ return 'b'; }
      export const v = 2;
      export function getAv(){ return av; }
    """)
    rt.load(m1)
    rt.load(m2)
    check rt.call(m1.hook("who")).strVal == "a"
    check rt.call(m2.hook("who")).strVal == "b"
    check rt.call(m2.hook("getAv")).intVal == 1
    check rt.exportVal("v").intVal == 2
    check rt.exportVal("a.js", "v").intVal == 1
    check rt.exportVal("b.js", "v").intVal == 2
    check rt.moduleNamespace("a.js").getProp("v").intVal == 1
    check rt.moduleNamespace("missing.js").isUndefined

    let ns = rt.evalModule("inline.ts", "export const x: number = 3; export function d(): number { return x * 2; }",
                           isTypeScript = true)
    check ns.isObject
    check rt.call(Hook(exportName: "d", module: "inline.ts")).intVal == 6

  test "evalWith strict/async flags and structured thrown values":
    let rt = newRuntime()
    defer: rt.close()

    expect JsException:
      discard rt.evalWith("undeclared = 1", strict = true)
    discard rt.evalWith("undeclared2 = 1", strict = false)
    check rt.eval("undeclared2").intVal == 1

    let strictScript = compileScriptWith("s.js", "undeclared3 = 1",
                                         CompileOptions(strict: true))
    expect JsException:
      discard rt.runScript(strictScript)

    let p = rt.evalWith("globalThis.asyncOut = await Promise.resolve(21 * 2); asyncOut;", async = true)
    let (st, res, ok) = promiseResult(p)
    # QuickJS-NG resolves async-eval promises with {value: completionValue}.
    check ok and st == psFulfilled and res.getProp("value").intVal == 42
    check rt.getGlobal("asyncOut").intVal == 42
    let rejected = rt.evalWith("await Promise.reject(new Error('nope'))", async = true)
    let (stRej, resRej, okRej) = promiseResult(rejected)
    check okRej and stRej == psRejected and resRej.getProp("message").strVal == "nope"

    try:
      discard rt.eval("throw new TypeError('boom')")
      check false
    except JsException as e:
      check e.errName == "TypeError"
      check e.errMessage == "boom"
      check e.thrown != nil and e.thrown.isError
      check e.thrown.getProp("message").strVal == "boom"

    try:
      discard rt.eval("throw {code: 7}")
      check false
    except JsException as e:
      check e.thrown.isObject
      check rt.appendJSON(e.thrown) == """{"code":7}"""

  test "runtime controls: memory usage, GC threshold, dynamic setters and promise helpers":
    let rt = newRuntime()
    defer: rt.close()
    check rt.gcThreshold() > 0
    rt.setGCThreshold(2 * 1024 * 1024)
    check rt.gcThreshold() == 2 * 1024 * 1024
    check quickjsVersion() == quickjsVersion()

    discard rt.eval("({a: [1, 2, 3], s: 'hello'})")
    let mu = rt.memoryUsage()
    check mu.mallocSize > 0
    check mu.objCount > 0
    check mu.atomCount > 0
    check rt.stats().allocBytes > 0
    rt.runGC()
    rt.resetAllocation()

    let ps = rt.newSettledPromise(false, jsStr(rt, "ok"))
    let (st1, r1, ok1) = promiseResult(ps)
    check ok1 and st1 == psFulfilled and r1.strVal == "ok"
    let pr = rt.newSettledPromise(true, jsInt(rt, 9))
    let (st2, r2, ok2) = promiseResult(pr)
    check ok2 and st2 == psRejected and r2.intVal == 9
    pr.markPromiseHandled()

    rt.setTimeoutMs(5000)
    check rt.opts.timeoutMs == 5000
    rt.setMemoryLimit(16 * 1024 * 1024)
    check rt.opts.memoryLimit == 16 * 1024 * 1024
    rt.setMaxStackBytes(512 * 1024)
    check rt.opts.maxStackBytes == 512 * 1024

    # In-place limits are enforced.
    let rt2 = newRuntime()
    defer: rt2.close()
    rt2.setTimeoutMs(60)
    expect InterruptedError:
      discard rt2.eval("for (;;) {}")
    rt2.setTimeoutMs(0)
    let rt3 = newRuntime()
    defer: rt3.close()
    rt3.setMemoryLimit(1024 * 1024)
    expect MemoryLimitError:
      discard rt3.eval("let a = []; for (;;) a.push('x'.repeat(4096));")

  test "host classes: opaque data, constructor, methods, instanceof and finalizer":
    var finalized = 0
    var livePointers: seq[pointer] = @[]

    let rt = newRuntime()
    let cls = rt.defineHostClass("Point", proc(p: pointer) =
      inc finalized
      deallocShared(p))

    cls.proto.defineMethod("getX", 0, proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
      let p = cast[ptr int64](tv.hostData(cls))
      if p == nil: return jsInt(r, -1)
      jsInt(r, p[]))

    cls.proto.defineMethod("setX", 1, proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
      let p = cast[ptr int64](tv.hostData(cls))
      if p != nil: p[] = arg(a, 0, r).intVal
      jsUndef(r))

    let ctor = rt.newHostConstructor(cls, "Point", 1,
      proc(r: Runtime, args: openArray[JsValue]): pointer =
        let p = cast[ptr int64](allocShared0(sizeof(int64)))
        p[] = arg(args, 0, r).intVal
        livePointers.add(cast[pointer](p))
        cast[pointer](p))
    rt.setGlobal("Point", ctor)

    check rt.eval("""
      const p = new Point(21);
      globalThis.p = p;
      p instanceof Point && p.constructor === Point && p.getX() === 21;
    """).boolVal
    discard rt.eval("p.setX(99)")
    check rt.eval("p.getX()").intVal == 99

    let pVal = rt.getGlobal("p")
    let data = cast[ptr int64](pVal.hostData(cls))
    check data != nil and data[] == 99

    # A non-host object or a different class yields nil.
    check rt.eval("({})").hostData(cls) == nil
    let other = rt.defineHostClass("Other")
    check pVal.hostData(other) == nil

    let direct = rt.newHostObject(other, nil)
    check direct.hostData(other) == nil
    let otherData = cast[ptr int64](allocShared0(sizeof(int64)))
    otherData[] = 5
    let direct2 = rt.newHostObject(other, cast[pointer](otherData))
    check cast[ptr int64](direct2.hostData(other))[] == 5
    deallocShared(otherData)

    rt.close()
    check finalized >= 1
