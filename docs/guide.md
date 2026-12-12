# NimoJS Developer Guide

NimoJS is a Nim JavaScript & TypeScript runtime built on a statically embedded **QuickJS-NG** core, for hosting isolated, fast, and resource-bounded plugins inside Nim applications (such as `niya`), as well as other languages via its C ABI shared library.

---

## 1. Architecture

```
Source (JS / TS)
   │
   ▼  syntax/ + ts/strip.nim — parses TS, blanks type spans (line/col preserved)
Plain JS source
   │
   ▼  qjs/ — vendored QuickJS-NG (C99) compiled in via {.compile.}, thin C bridge
QuickJS-NG Runtime (ES2024+, JS_SetMemoryLimit, interrupt flag, microtask queue)
   │
   ├── nimojs.nim     Runtime / Module / Hook / RuntimePool / JSON interop
   ├── eventloop/     setTimeout, setInterval, setImmediate, thread-safe post
   ├── webapi/        console, URL, Headers, Request, Response, fetch, Streams, crypto
   ├── node/          sandboxed node:fs, node:fs/promises, node:buffer, node:path, node:process
   ├── plugin/        Pi-style extension host (registerTool / registerCommand / on)
   └── ffi/           C ABI shared library -> Python, C, Rust, Go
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

- **Expose host functions**: `rt.setGlobal("name", proc(r: Runtime, thisVal: JsValue, args: openArray[JsValue]): JsValue = jsStr(r, "..."), length = 1)`; values are built with `jsStr(rt, ..)`, `jsNum(rt, ..)`, `newJsObject(rt)` and read with `.strVal`, `.numVal`, `.getProp(..)`
- **JSON zero-friction interop**: `rt.parseJSON(str)`, `rt.appendJSON(val)`, `rt.fromJson(jsonNode)`, `rt.toJson(val)`, and `rt.unmarshal(val, MyNimStruct, DecodeOptions(maxBytes: ...))`.
- **Concurrent execution**: A single `Runtime` is used by one thread at a time; only `interrupt()` may be called from another thread. Use `RuntimePool` to reuse pre-loaded runtimes across worker threads under `--mm:orc` / `--mm:yrc` (`refc` cannot move Nim refs between threads). See [examples/ts_plugin_pool.nim](../examples/ts_plugin_pool.nim).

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

## 6. CodeMode (`nimojs/codemode`)

CodeMode runs one piece of untrusted, LLM-generated async JS/TS in a fresh
runtime and routes all tool calls through the host:

```nim
import std/json
import nimojs/codemode

let tools = [
  syncTool("read_file", proc(args: JsonNode): JsonNode =
    %*{"path": args[0].getStr, "content": "..."}),
  asyncTool("search", proc(args: JsonNode, ctx: ToolContext) =
    ctx.resolve(%*{"hits": ["a", "b"]})),
]
let r = runCodeMode("""
  const file = await tools.read_file("README.md");
  const found = await tools.search(file.path);
  return {path: file.path, hits: found.hits};
""", tools)
if r.ok:
  echo r.value
else:
  echo r.errorKind, ": ", r.errorMessage
```

- `args` is the JSON array of call arguments; the host revalidates the name,
  JSON-serializability and size limits before invoking a handler.
- The default `defaultCodeModeOptions()` is strict: `codeModeOptions()` limits,
  strict mode, frozen intrinsics, dynamic code disabled, a 5 s overall
  deadline, and tool arg/result/output/log caps.
- `tools` is a Proxy over the authorized names. Node/`require` are not
  installed, `fetch` rejects unless the host configures it, and each call closes
  its runtime on return.
- Async handlers call `ctx.resolve(value)` / `ctx.reject(message)` (safe from
  any thread); `futureTool` adapts `Future[JsonNode]`. Top-level `await` and
  `return` are supported, and error stacks are mapped back to user line numbers.

---

## 7. Calling NimoJS from Python & Other Languages (C ABI)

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


---

## 8. Pi-style & moejs-style Plugins (`nimojs/plugin/plugin`)

```nim
import nimojs/plugin/plugin

let host = newPluginHost(PluginHostOptions(enableWebApi: true, enableEventLoop: true, enableNode: true,
  nodeOpts: NodeOptions(rootDir: workspace, allowWrite: false)))
host.loadExtension("ext.ts", source, isTypeScript = true)   # or loadExtensionFile(path)
echo host.callTool("word_count", %*{"file": "README.md"})
echo host.callCommand("ping", "hi")
discard host.emitEvent("before_tool_call", %*{"tool": "bash"})
```

An extension is an ES module whose `default` export receives the `pi` API object:
`pi.registerTool({name, label, description, parameters, execute})`, `pi.registerCommand(name, {description, handler})`, `pi.on(event, cb)`.
moejs-style plugins (named exports called via `compile` + `hook`) work unchanged. Adapting a plugin to niya is therefore mostly: swap Pi runtime-only imports for the `node:*` modules NimoJS provides, or register extra host modules with `rt.registerSyntheticModule("niya:foo", obj)`.

**Not supported (QuickJS-NG limits / by design):** `enum`/`namespace`/parameter properties in TS, real `node:child_process`/`net`, native addons. Add what a plugin needs through synthetic host modules.
