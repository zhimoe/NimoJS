import std/[unittest, strutils, random]
import nimojs

proc moduleMeta(src: string, ts = false): tuple[requests, exports, stars: seq[string]] =
  let m = if ts: compileTS("meta.ts", src) else: compile("meta.js", src)
  (m.requests(), m.exports(), m.starExpList)

suite "NimoJS Syntax, Lexer & TypeScript Stripping":
  test "numeric separators, radices, unicode escapes, hashbang, comments":
    let rt = newRuntime()
    check rt.eval("#!/usr/bin/env node\n1_000_000 + 0x1_0 + 0b1010_0101 + 0o7_7").numVal == 1000244.0
    check rt.eval("'\\u0041\\u{1F600}'.length > 1 && '\\x41' === 'A'").boolVal == true
    check rt.eval("/* multi\nline */ 10 // trailing\n + 20").numVal == 30.0

  test "regex vs division disambiguation and tagged templates":
    let rt = newRuntime()
    check rt.eval("const a = 20, b = 2, c = 5; a / b / c").numVal == 2.0
    check rt.eval("function f() { return /ab+c/i.test('ABBC'); } f()").boolVal == true
    check rt.eval("""
      function tag(strings, ...vals) {
        return strings.raw.join('|') + ':' + vals.join(',');
      }
      tag`a\nb${1}c${2}d`;
    """).strVal == """a\nb|c|d:1,2"""

  test "TypeScript advanced type-stripping and runtime TS rejection":
    let m = compileTS("advanced.ts", """
      declare const externalFlag: boolean;
      export interface Box<T> { value: T; }
      export type Maybe<T> = T | null | undefined;
      import { type Box as B } from "./fake";

      abstract class Base {
        protected readonly id: number;
        abstract describe(): string;
        constructor(id: number) { this.id = id; }
      }

      export class Item extends Base implements Box<string> {
        public value!: string;
        override describe(): string {
          return `${this.id}:${this.value}`;
        }
      }

      export const identity = <T extends string | number>(x: T): T => x;
      export function run(): string {
        const it = new Item(7);
        it.value = identity<string>("ok")!;
        const cfg = { mode: "fast" } as const;
        return it.describe() + ":" + cfg.mode;
      }
    """)
    check m.requests().len == 0
    let rt = newRuntime()
    rt.load(m)
    check rt.call(m.hook("run")).strVal == "7:ok:fast"

    expect SyntaxError:
      discard compileTS("e1.ts", "const enum E { A = 1 }")
    expect SyntaxError:
      discard compileTS("e2.ts", "namespace Foo { export const x = 1; }")
    expect SyntaxError:
      discard compileTS("e3.ts", "import x = require('y');")
    expect SyntaxError:
      discard compileTS("e4.ts", "export = 42;")

  test "CompileOptions.stop cancels long compilation":
    var calls = 0
    var bigSrc = ""
    for i in 0..<2500:
      bigSrc.add("const v" & $i & " = " & $i & ";\n")
    expect SyntaxError:
      discard compileScriptWith("big.js", bigSrc, CompileOptions(
        stop: proc(): string =
          inc calls
          if calls >= 2: "compile cancelled" else: ""
      ))

  test "module metadata: imports, exports, re-exports and type-only declarations":
    type MetaCase = object
      name, src: string
      ts: bool
      requests, exports, stars: seq[string]
    let cases = [
      MetaCase(
        name: "imports",
        src: """
import a from "./a";
import { b as c } from "./b";
import * as ns from "./c";
import d, { e } from "./d";
import "./side";
""",
        requests: @["./a", "./b", "./c", "./d", "./side"]),
      MetaCase(
        name: "destructuring exports",
        src: """
export default 1;
export const x = 1, { y, z: q = 2, ...rest } = o;
export let [m, , n = 3] = arr;
""",
        exports: @["default", "m", "n", "q", "rest", "x", "y"]),
      MetaCase(
        name: "re-exports",
        src: """
import { a } from "./a";
export { a as b } from "./a";
export { default as d } from "./d";
export * from "./star";
export * as ns from "./ns";
""",
        requests: @["./a", "./d", "./star", "./ns"],
        exports: @["b", "d", "ns"],
        stars: @["./star"]),
      MetaCase(
        name: "declarations and local aliases",
        src: """
export function f() {}
export async function g() {}
export function* h() {}
export class C {}
export { f as default };
const a = 1, b = 2;
export { a as c, b };
const x = 1;
export { x as "x-name" };
""",
        exports: @["C", "b", "c", "default", "f", "g", "h", "x-name"]),
      MetaCase(
        name: "duplicate requests",
        src: """
import { a } from "./m";
import { b } from "./m";
export * from "./m";
""",
        requests: @["./m"],
        stars: @["./m"]),
      MetaCase(
        name: "type-only declarations",
        src: """
import type { T } from "./t";
import { type U, v } from "./u";
export type { V } from "./v";
export interface I { x: number }
export declare const d: number;
export const real = 1;
""",
        ts: true,
        requests: @["./u"],
        exports: @["real"]),
      MetaCase(
        name: "type-only re-exports",
        src: """
export { type B } from "./m";
export type * from "./n";
export type * as ns from "./o";
""",
        ts: true),
      MetaCase(
        name: "dynamic imports",
        src: """
const p = import("./lazy");
export const q = import("./lazy2");
""",
        exports: @["q"]),
      MetaCase(
        name: "default named class",
        src: "export default class C {}\n",
        exports: @["default"]),
      MetaCase(
        name: "default type-only interface",
        src: """
export default interface Foo { x: number }
export const v = 1;
""",
        ts: true,
        exports: @["v"]),
      MetaCase(
        name: "default abstract class",
        src: "export default abstract class Bar { abstract m(): void; }\n",
        ts: true,
        exports: @["default"]),
    ]
    for c in cases:
      checkpoint c.name
      let got = moduleMeta(c.src, c.ts)
      check got.requests == c.requests
      check got.exports == c.exports
      check got.stars == c.stars

  test "TypeScript stripping: exported overloads and default type declarations":
    let src = """
export function f(x: string): string;
export function f(x: number): number;
export function f(x: any): any { return x; }
export default abstract class Base { abstract describe(): string; }
export class Impl extends Base { describe(): string { return "ok"; } }
export function run(): string { return f("ok") + ":" + new Impl().describe(); }
"""
    let m = compileTS("overloads.ts", src)
    check m.jsSource.countLines == src.countLines
    check "default" in m.exports()
    check "f" in m.exports()
    let rt = newRuntime()
    rt.load(m)
    check rt.exportVal("default").isCallable()
    check rt.call(m.hook("run")).strVal == "ok:ok"

    let iface = compileTS("iface.ts", "export default interface I { x: number }\nexport const v = 1;\n")
    check iface.exports() == @["v"]
    let rtIface = newRuntime()
    rtIface.load(iface)
    check rtIface.exportVal("v").intVal == 1'i64

  test "TypeScript stripping: stripped modules load and run":
    let cases = [
      (name: "satisfies",
       src: """const cfg = { mode: "fast" } as const satisfies { mode: string };
export function run(): string { const x: string | null = "ok"; return x! + ":" + cfg.mode; }""",
       expected: "ok:fast"),
      (name: "types",
       src: """type M<T> = { readonly [K in keyof T]?: T[K] };
type C<T> = T extends string ? "s" : "n";
type E<T> = T extends Array<infer U> ? U : never;
type L = `a${string}b`;
export function run(): string {
  const m: M<{a: number}> = { a: 1 };
  const c: C<string> = "s";
  const e: E<number[]> = 2;
  const l: L = "a-b";
  return String(m.a) + ":" + c + ":" + String(e) + ":" + l;
}""",
       expected: "1:s:2:a-b"),
      (name: "declare",
       src: """declare global { interface Window { x: number } }
declare module "x" { export const y: number }
export function run(): string { return "ok"; }""",
       expected: "ok"),
      (name: "type_only",
       src: """import type { T } from "./does-not-exist";
export type { V } from "./also-missing";
export function run(): string { return "ok"; }""",
       expected: "ok"),
    ]
    for c in cases:
      checkpoint c.name
      let m = compileTS(c.name & ".ts", c.src)
      let rt = newRuntime()
      rt.load(m)
      check rt.call(m.hook("run")).strVal == c.expected

  test "TypeScript stripping preserves line and column layout":
    let src = "export function boom() {\n" &
              "  const x: number = 1;\n" &
              "  throw new Error(\"boom\");\n" &
              "}\n"
    let m = compileTS("lines.ts", src)
    check m.jsSource.len == src.len
    check m.jsSource.countLines == src.countLines
    check m.jsSource.find("throw") == src.find("throw")
    let rt = newRuntime()
    rt.load(m)
    var stack = ""
    try:
      discard rt.call(m.hook("boom"))
    except JsException as e:
      stack = e.jsStack
    check stack.contains("lines.ts:3")

  test "parser accepts tricky ECMAScript constructs":
    let scripts = [
      ("regex-vs-division", "var a = (1 + 2) / 3;\nif (/x/.test('x')) {}\nvar b = [/y/, {r: /z/g}];\n"),
      ("asi", "function f(){ return\n1 }\nvar a = 1, b = 2;\na\n++b\n"),
      ("nested-template", "var s = `a${`b${c}`}d`;\n"),
      ("private-static-blocks", "class C { #x = 1; static #y; m(){ return this.#x; } static { this.y = 1; } }\n"),
      ("optional-chain", "var x = a?.b?.[c]?.(d) ?? e;\n"),
      ("destructuring", "var {a: {b}, c: [d, ...e]} = obj; var [f, , g = 1] = arr;\n"),
      ("async-generators", "var f = async () => {}; var g = async x => x;\nfunction* h(){ yield* it; }\n"),
      ("object-methods", "var o = { m(){}, get x(){ return 1; }, async n(){}, *g(){} };\n"),
      ("class-expression", "var C = class extends B { constructor(){ super(); } };\n"),
      ("with-statement", "with (obj) { x = 1; }\n"),
      ("html-comments", "<!-- comment\nvar x = 1;\n-->\n"),
    ]
    for (name, src) in scripts:
      checkpoint name
      check compileScript(name & ".js", src).jsSource == src
    let modules = [
      "export { a as b } from './a';\nexport * from './s';\nexport * as ns from './n';\n",
      "const x = await import('./x');\nexport { x };\n",
      "var u = import.meta.url;\n",
    ]
    for i, src in modules:
      checkpoint $i
      check compile("mod" & $i & ".js", src).jsSource == src

  test "parser fuzz: prefixes and byte mutations raise only SyntaxError":
    const fuzzJs = """
export default class C extends B {
  #x = 1;
  static { this.y = /re/g; }
  async m(a = 1, {b}, ...c) {
    const t = `x${a + `y${b}`}z`;
    for await (const v of c) { if (v?.k ?? false) continue; }
    return {a, b, c};
  }
}
import x, {y as z} from "./m";
export {z as q};
"""
    const fuzzTs = """
import type { T } from "./t";
interface Box<T extends object = {}> { value: T; m?(): void }
export abstract class C<T> implements Box<T> {
  protected readonly value!: T;
  abstract describe(): string;
  constructor(value: T) { this.value = value; }
}
export const make = <U extends string | number>(x: U): Box<U> => ({ value: x } as Box<U>);
export function run(): string { return make("ok").value!; }
"""
    proc fuzzCompile(src: string, ts: bool) =
      var stopCalls = 0
      let stop = proc(): string =
        inc stopCalls
        if stopCalls > 2000: "fuzz budget exceeded" else: ""
      var opts = CompileOptions(stop: stop)
      if ts: opts.typeScript = true
      let name = if ts: "fuzz.ts" else: "fuzz.js"
      try:
        let m = compileWith(name, src, opts)
        if ts:
          doAssert m.jsSource.len == src.len
          doAssert m.jsSource.countLines == src.countLines
        else:
          doAssert m.jsSource == src
      except SyntaxError:
        discard

    for n in 0 .. fuzzJs.len:
      fuzzCompile(fuzzJs[0 ..< n], false)
    for n in 0 .. fuzzTs.len:
      fuzzCompile(fuzzTs[0 ..< n], true)

    var r = initRand(0x5EED)
    for i in 0 ..< 3000:
      var src = if (i and 1) == 0: fuzzJs else: fuzzTs
      let ts = (i and 1) != 0
      let pos = r.rand(src.len - 1)
      case r.rand(2)
      of 0: src[pos] = chr(r.rand(255))
      of 1: src.delete(pos .. pos)
      else: src.insert($chr(r.rand(255)), pos)
      fuzzCompile(src, ts)

  test "invalid UTF-8 is a SyntaxError, not a crash":
    try:
      discard compile("truncated.js", "export const a" & "\xE2\x82")
      check false
    except SyntaxError as e:
      check e.line == 1
      check e.detail == "Invalid UTF-8 byte sequence"
    expect SyntaxError:
      discard compile("stray.js", "export const na" & "\xFF" & "me = 1")
