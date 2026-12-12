import std/[unittest, strutils]
import nimojs

suite "NimoJS Core Language & TypeScript":
  test "arithmetic, bitwise, BigInt, comparisons":
    let rt = newRuntime()
    check rt.eval("1 + 2 * 3").numVal == 7.0
    check rt.eval("2 ** 10").numVal == 1024.0
    check rt.eval("(0xff & 0x0f) | 0x10").numVal == 31.0
    check rt.eval("(-8 >> 1) === -4 && (-8 >>> 1) === 2147483644").boolVal == true
    check rt.eval("100000000000000000000n + 23n === 100000000000000000023n").boolVal == true
    check rt.eval("(2n ** 64n).toString()").strVal == "18446744073709551616"
    check rt.eval("null == undefined && null !== undefined").boolVal == true
    check rt.eval("typeof null === 'object' && typeof (() => {}) === 'function'").boolVal == true

  test "scoping, hoisting, closures, per-iteration let":
    let rt = newRuntime()
    let r1 = rt.eval("""
      const fns = [];
      for (let i = 0; i < 4; i++) {
        fns.push(() => i * 2);
      }
      fns.map(f => f()).join(',');
    """)
    check r1.strVal == "0,2,4,6"

    let r2 = rt.eval("""
      const sum = add(10, 32);
      function add(a, b) { return a + b; }
      sum;
    """)
    check r2.numVal == 42.0

  test "destructuring, defaults, rest, spread, optional chaining, nullish":
    let rt = newRuntime()
    let r = rt.eval("""
      const { a, b: { c = 99 }, ...rest } = { a: 1, b: {}, x: 10, y: 20 };
      const [first, , third = 30, ...tail] = [10, 20, undefined, 40, 50];
      const merged = { ...rest, z: 30 };
      const arr = [first, ...tail, third];
      const obj = { nested: { fn: (v) => v + 1 } };
      const opt1 = obj?.nested?.fn?.(5);
      const opt2 = obj?.missing?.fn?.(5) ?? "fallback";
      let k = null;
      k ??= "assigned";
      `${a}|${c}|${merged.x + merged.y + merged.z}|${arr.join('-')}|${opt1}|${opt2}|${k}`;
    """)
    check r.strVal == "1|99|60|10-40-50-30|6|fallback|assigned"

  test "classes, extends, super, fields, private fields, static blocks, getters/setters":
    let rt = newRuntime()
    let r = rt.eval("""
      class Animal {
        #secret = 42;
        static count = 0;
        static { Animal.count = 100; }
        constructor(name) {
          this.name = name;
          Animal.count++;
        }
        getSecret() { return this.#secret; }
        hasSecret(o) { return #secret in o; }
        speak() { return this.name + " makes a noise"; }
      }
      class Dog extends Animal {
        breed = "shiba";
        constructor(name) {
          super(name);
        }
        get label() { return this.name + ":" + this.breed; }
        speak() { return super.speak() + " (woof)"; }
      }
      const d = new Dog("Mochi");
      `${d.speak()}|${d.label}|${d.getSecret()}|${d.hasSecret(d)}|${d.hasSecret({})}|${Animal.count}|${d instanceof Animal}`;
    """)
    check r.strVal == "Mochi makes a noise (woof)|Mochi:shiba|42|true|false|101|true"

  test "control flow, switch, labeled break/continue, try/catch/finally":
    let rt = newRuntime()
    let r = rt.eval("""
      let log = [];
      outer: for (let i = 0; i < 3; i++) {
        for (let j = 0; j < 3; j++) {
          if (i === 1 && j === 1) break outer;
          log.push(`${i}${j}`);
        }
      }
      function testFinally() {
        try {
          return "from-try";
        } finally {
          log.push("fin");
        }
      }
      const ret = testFinally();
      let sw = "";
      switch (2) {
        case 1: sw = "one"; break;
        case 2: sw = "two"; break;
        default: sw = "other";
      }
      `${log.join(',')}|${ret}|${sw}`;
    """)
    check r.strVal == "00,01,02,10,fin|from-try|two"

  test "V8-style stack traces on thrown errors":
    let rt = newRuntime()
    let s = compileScript("app.js", """
      function inner() {
        throw new TypeError("boom");
      }
      function outer() {
        return inner();
      }
      outer();
    """)
    expect JsException:
      try:
        discard rt.runScript(s)
      except JsException as e:
        check e.errName == "TypeError"
        check e.errMessage == "boom"
        check "at inner (app.js:" in e.jsStack
        check "at outer (app.js:" in e.jsStack
        raise

  test "TypeScript type-stripping (compileTS & compileFunctionTS)":
    let m = compileTS("plugin.ts", """
      export interface Task {
        prompt: string;
        count?: number;
      }
      type Result<T> = { ok: boolean; data: T };
      import type { Unused } from "nowhere";

      export function process<T extends Task>(task: T, prefix: string = "hi"): Result<string> {
        const msg = (prefix + ": " + task.prompt.trim()) as string;
        const n = (task.count ?? 1) satisfies number;
        return { ok: true, data: msg.repeat(n) };
      }
    """)
    check m.requests().len == 0
    check m.exports() == @["process"]
    let rt = newRuntime()
    rt.load(m)
    let h = m.hook("process")
    let arg = rt.parseJSON("""{"prompt": " niya ", "count": 2}""")
    let res = rt.call(h, arg)
    check rt.appendJSON(res) == """{"ok":true,"data":"hi: niyahi: niya"}"""

    # Runtime-affecting TypeScript (enum, parameter properties) must fail with SyntaxError
    expect SyntaxError:
      discard compileTS("bad.ts", "enum Color { Red, Green }")
    expect SyntaxError:
      discard compileTS("bad2.ts", "class A { constructor(public x: number) {} }")

  test "arguments, new.target, delete, with, for-in, for-of, call/apply/bind, new Function, eval":
    let rt = newRuntime()
    let r = rt.eval("""
      function sumArgs() {
        let s = 0;
        for (let i = 0; i < arguments.length; i++) s += arguments[i];
        return s;
      }
      function Ctor() {
        if (new.target) { this.mode = "new"; return; }
        return "call";
      }
      const obj = { a: 1, b: 2, c: 3 };
      delete obj.b;
      let keys = [];
      for (const k in obj) keys.push(k);
      let withRes = 0;
      with ({ x: 10, y: 25 }) { withRes = x + y; }
      function greet(p, s) { return p + this.name + s; }
      const bound = greet.bind({ name: "Nimo" }, "[");
      const dynFn = new Function("a", "b", "return a * b;");
      const ev = eval("10 + 32");
      `${sumArgs(1,2,3,4)}|${(new Ctor()).mode}|${Ctor()}|${keys.join(',')}|${withRes}|${bound("]")}|${dynFn(6,7)}|${ev}`;
    """)
    check r.strVal == "10|new|call|a,c|35|[Nimo]|42|42"
