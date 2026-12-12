import std/unittest
import nimojs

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
