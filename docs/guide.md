# NimoJS Developer Guide

NimoJS is a pure-Nim JavaScript & TypeScript runtime built for hosting isolated, fast, and resource-bounded plugins inside Nim applications (such as `niya`), as well as other languages via its C ABI shared library.

---

## 1. Architecture

```
Source (JS / TS)
   │
   ▼  syntax/ (lexer.nim, parser.nim — strips TS types in-place)
  AST
   │
   ▼  compiler/ (compiler.nim — scopes, hoisting, closures, classes, modules)
Register Bytecode (bytecode/opcodes.nim)
   │
   ▼  engine/ (vm.nim, value.nim, realm.nim, builtins_*.nim, regexp.nim, bigint.nim)
Runtime Execution (isolated Realm, microtasks, interrupt & memory accounting)
   │
   ├── eventloop/  (setTimeout, setInterval, setImmediate, thread-safe post)
   ├── webapi/     (console, URL, Headers, Request, Response, fetch, Streams, AbortController, crypto)
   ├── node/       (sandboxed node:fs, node:fs/promises, node:buffer, node:path)
   └── ffi/        (C ABI shared library -> Python, C, Rust, Go, etc.)
```

---

## 2. Compiling & Running Code

### Classic Scripts
```nim
import nimojs

let rt = newRuntime()
let val = rt.eval("1 + 2 * 3")
echo val.numVal # 7.0

# Compile once, run many times:
let script = compileScript("calc.js", "let x = 10; x * 4;")
echo rt.runScript(script).numVal # 40.0
```

### ES Modules & TypeScript (`compile` / `compileTS`)
A `Module` is immutable and can be compiled once and loaded into any number of `Runtime` instances concurrently:

```nim
let m = compileTS("plugin.ts", """
  export interface Input { text: string; }
  export function transform(inp: Input): string {
    return inp.text.trim().toUpperCase();
  }
""")
let hook = m.hook("transform")

let rt = newRuntime()
rt.load(m)
let res = rt.call(hook, rt.parseJSON("""{"text": " hello "}"""))
echo res.strVal # "HELLO"
```

TypeScript erasure rules (matching Node.js / `moejs`):
- Erased at parse time: type annotations, `interface`, `type` aliases, `declare`, `abstract`, `implements`, `readonly`/`public`/`private`/`protected`/`override`, generic parameters & arguments, `as`, `satisfies`, non-null `!`, `import type`, `export type`.
- Rejected with `SyntaxError`: runtime-affecting TS constructs (`enum`, `const enum`, `namespace`, constructor parameter properties `constructor(public x: number)`, `import = require`, `export =`).

### Module Graphs (`link`) & Dynamic `import()`
NimoJS never reads files or the network implicitly. The host supplies a `Resolver`:

```nim
let linked = link(entryMod, proc(referrer, specifier: string): Module =
  modulesByName.getOrDefault(specifier, nil)
)
rt.load(linked)
```

For dynamic `import()` and `import.meta`, configure `Options.importer`:

```nim
let rt = newRuntime(Options(
  importer: Importer(
    resolve: proc(referrer, specifier: string): Module = ...,
    initMeta: proc(modName: string, meta: JsObject) =
      meta.defineValue("url", jsStr("file://" & modName), enumerable = true)
  )
))
```

---

## 3. Host Interop & Runtime Pools

- **Expose host functions**: `rt.setGlobal("name", proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue = ...)`
- **JSON zero-friction interop**: `rt.parseJSON(str)`, `rt.appendJSON(val)`, `rt.fromJson(jsonNode)`, `rt.toJson(val)`, and `rt.unmarshal(val, MyNimStruct, DecodeOptions(maxBytes: ...))`.
- **Concurrent execution**: A single `Runtime` is used by one thread at a time (except `interrupt` / `clearInterrupt`). Use `RuntimePool` to reuse pre-loaded runtimes across worker threads. See [examples/ts_plugin_pool.nim](../examples/ts_plugin_pool.nim).

---

## 4. Isolation, Timeouts & Memory Limits

- **Frozen intrinsics (default)**: Built-in prototypes (`Object.prototype`, `Array.prototype`, etc.) are frozen by default. Pass `Options(mutableIntrinsics: true)` if a plugin needs to monkey-patch builtins.
- **Interrupts**: Call `rt.interrupt("timeout")` from any thread to immediately stop an infinite loop with `InterruptedError`. Call `rt.clearInterrupt()` before reusing the runtime.
- **Memory limit**: Set `Options(memoryLimit: 16 * 1024 * 1024)`. Exceeding it raises `MemoryLimitError` (uncatchable by JS). Setup calls (`setGlobal`, `load`) reset the request allocation counter automatically; call `rt.releaseCallData()` between requests.
- **Dynamic code control**: Set `Options(disableDynamicCode: true)` to block `eval` and `new Function`, or `Options(maxDynamicSource: 65536)` to cap their source length.

---

## 5. Event Loop, Web APIs & Sandboxed Node Modules

- **Event Loop**: `let el = newEventLoop(rt)` installs `setTimeout`, `setInterval`, `setImmediate`, `clear*`. Call `el.run(timeoutMs)` to drive timers and microtasks, or `el.post(cb)` from another thread to settle host promises safely.
- **Web APIs**: `installWebApi(rt, WebApiOptions(...))` installs `console`, `URL`, `URLSearchParams`, `Headers`, `Request`, `Response`, `fetch`, `AbortController`, `AbortSignal`, `ReadableStream`, `WritableStream`, `TransformStream`, `performance`, and `crypto`. By default `fetch` has no network access unless you provide `fetchHandler` or set `enableDefaultHttp: true` (always pair with `allowUrl` for untrusted code!).
- **Node.js Sandbox**: `let nodeRes = installNode(rt, NodeOptions(rootDir: dir, allowWrite: false))` provides `node:fs`, `node:fs/promises`, `node:buffer`, `node:path`. Every path is canonicalized and confined inside `rootDir` (blocking `..` and symlink escapes with `EACCES`). Writes fail with `EROFS` unless `allowWrite: true`.

---

## 6. Calling NimoJS from Python & Other Languages (C ABI)

NimoJS compiles into a native shared library (`libnimojs.dylib` / `libnimojs.so` / `nimojs.dll`) exposing a stable C ABI ([include/nimojs.h](../include/nimojs.h)):

```sh
nimble build_lib
```

### Python (`ctypes`, zero pip dependencies)
Use [bindings/python/nimojs.py](../bindings/python/nimojs.py):

```python
from nimojs import Runtime

with Runtime(memory_limit=8 * 1024 * 1024, webapi=True) as rt:
    print(rt.eval("1 + 2 * 3"))
    with rt.compile("mod.ts", "export const add = (a: number, b: number) => a + b;", typescript=True) as m:
        rt.load(m)
        print(rt.call("add", 10, 32))  # 42
```

See [examples/python_demo.py](../examples/python_demo.py) for a full runnable demo including multi-threaded timeout interrupts.
