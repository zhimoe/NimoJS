# NimoJS

[![CI](https://github.com/zhimoe/NimoJS/actions/workflows/ci.yml/badge.svg)](https://github.com/zhimoe/NimoJS/actions/workflows/ci.yml)

**NimoJS** is a Nim JavaScript & TypeScript runtime combining a **statically embedded QuickJS-NG engine** (QuickJS-NG 0.18.0, full ES2023/ES2024 test262 conformance, single binary, zero external DLLs) with **MoeForge/moejs's sandbox & host architecture** and **Pi-compatible extension support** for `niya` and custom Nim agents — plus a stable C ABI and zero-dependency Python binding for other languages.

## Features

- **Engine Core**: Vendored [QuickJS-NG](https://github.com/quickjs-ng/quickjs) (MIT, C99) statically compiled via Nim `{.compile.}` — zero external runtime dependencies, native `JS_SetMemoryLimit`, thread-safe `JS_SetInterruptHandler`, full ES2024+ standard library.
- **TypeScript Type-Stripping (`compileTS` / `compileFunctionTS`)**: Pure-Nim line-preserving TS parser & span stripper so QuickJS-NG runs TypeScript directly with accurate line numbers in stack traces.
- **Full Embedding API**:
  - Values: BigInt, Symbol, Date, `Uint8Array`/`ArrayBuffer` bytes, property descriptors & accessors, prototypes, `freeze`, `===`/`Object.is`, JSON indentation, `marshal`/`unmarshal` (with `maxBytes`/`maxDepth`).
  - **Host classes**: custom JS classes with opaque native data, constructors, methods, `instanceof` and finalizers.
  - **Bytecode**: compile scripts and TS/JS modules once, evaluate across fresh runtimes.
  - **Multi-module runtimes**: load multiple ES modules with per-module namespaces and hook routing; opt-in sandboxed file loader (`nimojs/loader`).
  - **Resource controls**: memory limit, stack limit, wall-clock timeout, in-place limit setters, memory/GC introspection, GC threshold, thread-safe interrupts, `JsException.thrown`.
- **Plugin Ecosystems Supported**:
  - **Pi-style Agent Extensions (`nimojs/plugin/plugin`)**: `export default function (pi) { pi.registerTool(...); pi.registerCommand(...); pi.on(...); }`. Each plugin runs in its own runtime under a `PluginManifest` (capabilities, limits, hook allowlist) under `refc`, `orc` and `yrc`.
  - **moejs-style Hook Plugins**: `compile` / `compileTS` / `link` / `hook` / `RuntimePool` / `unmarshal`
- **Built-in Sandbox Extensions**:
  - `nimojs/eventloop/eventloop`: `setTimeout`, `setInterval`, `setImmediate`, `clear*`, thread-safe `post()`.
  - `nimojs/webapi/webapi`: `console`, `URL`, `URLSearchParams`, `Headers`, `Request`, `Response`, `fetch` (with `allowUrl` policy & `AbortSignal`), `ReadableStream`/`WritableStream`/`TransformStream`, `TextEncoder`/`TextDecoder`, `structuredClone`, `atob`/`btoa`, `performance`, `crypto`.
  - `nimojs/node/node`: Sandboxed `node:fs`, `node:fs/promises`, `node:buffer`, `node:path`, `node:process` confined strictly to `rootDir` (blocks `..` & symlink escapes with `EACCES`, read-only `EROFS` by default, `allowHook`).
- **CodeMode (`nimojs/codemode`)**: Run untrusted, LLM-generated async JS/TS with a host-routed `tools` Proxy, captured console logs, per-run timeout/memory limits, and a structured `ExecResult` (value, logs, error kind/message/stack, metrics). Supports sync, callback-async and `Future` tools plus top-level `await`/`return`.
- **Cross-Language FFI**: Compiles to `libnimojs.dylib`/`.so`/`.dll` ([include/nimojs.h](include/nimojs.h)) with a zero-dependency Python binding ([bindings/python/nimojs.py](bindings/python/nimojs.py)): host callables, bytecode, TS scripts/modules, multi-module calls, globals, limits, stats, structured errors and a thread-safe `Function` helper.

## Installation (Nimble)

Add NimoJS to your `.nimble` file:

```nim
requires "https://github.com/zhimoe/NimoJS >= 0.3.0"
```

Then install dependencies:

```sh
nimble install -d
```

## Quick Start

```nim
import nimojs

type
  TaskOut = object
    ok: bool
    message: string

let m = compileTS("plugin.ts", """
  export interface Task { prompt: string; }
  export function run(task: Task): { ok: boolean; message: string } {
    return { ok: true, message: "Hello, " + task.prompt.trim() };
  }
""")
let hook = m.hook("run")

let rt = newRuntime(Options(memoryLimit: 16 * 1024 * 1024))
rt.load(m)
let arg = rt.parseJSON("""{"prompt": " niya "}""")
let res = rt.call(hook, arg)
let decoded = rt.unmarshal(res, TaskOut)
echo decoded.message # Hello, niya
```

### Host classes

```nim
import nimojs

let rt = newRuntime()
let cls = rt.defineHostClass("Counter", proc(p: pointer) = deallocShared(p))
cls.proto.defineMethod("value", 0, proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  jsInt(r, cast[ptr int64](tv.hostData(cls))[]))

let ctor = rt.newHostConstructor(cls, "Counter", 0,
  proc(r: Runtime, args: openArray[JsValue]): pointer =
    let p = cast[ptr int64](allocShared0(sizeof(int64)))
    p[] = 41
    cast[pointer](p))

rt.setGlobal("Counter", ctor)
echo rt.eval("const c = new Counter(); c.value() + 1").intVal # 42
```

### Bytecode

```nim
let compiler = newRuntime()
let bc = compiler.compileBytecode("const x = 6 * 7; x;", "answer.js")
compiler.close()

let rt = newRuntime()
echo rt.evalBytecode(bc).intVal # 42
```

### Typed arrays & BigInt

```nim
let rt = newRuntime()
let bytes = rt.jsBytes([72'u8, 105'u8])
rt.setGlobal("payload", bytes)
echo bytes.bytesVal.len
rt.setGlobal("big", rt.jsBigInt(9007199254740993'i64))
echo rt.eval("big === 9007199254740993n").boolVal
```

## CodeMode

`nimojs/codemode` runs one piece of untrusted async JS/TS in a fresh sandbox and
routes every tool call through the host:

```nim
import std/json
import nimojs/codemode

let r = runCodeMode("""
  const sum = await tools.add(2, 3);
  return {sum};
""", [syncTool("add", proc(args: JsonNode): JsonNode =
  %* (args[0].getInt + args[1].getInt))])

if r.ok: echo r.value
else: echo r.errorKind, ": ", r.errorMessage
```

The default `defaultCodeModeOptions()` uses `codeModeOptions()` (32 MiB, 5 s,
frozen intrinsics, dynamic code disabled). Async tools use `asyncTool` with
`ctx.resolve` / `ctx.reject`, or `futureTool` for `Future[JsonNode]`. Logs are
capped, tool calls are counted, and errors keep user-relative stack lines.
Set `abortCheck` to let a host cancel a running script (returns
`eekInterrupted`); the callback is polled on the calling thread.

## Threading & Sandbox Model

- A `Runtime` is used by one thread at a time. `interrupt()` is safe from any
  thread; `EventLoop.post()` queues work for the owning thread. `RuntimePool`
  coordinates reuse across threads under `--mm:yrc`, the thread-safe cycle
  collector (`refc` cannot move Nim refs between threads; ORC's cycle roots are
  thread-local, so keep ORC runtimes on one thread).
- Built-in prototypes are frozen by default. `disableDynamicCode` and
  `maxDynamicSource` gate `eval` / `new Function`; `memoryLimit`, `maxStackBytes`
  and `timeoutMs` bound each runtime.
- `installWebApi` has no network access unless you supply `fetchHandler` or opt
  into `enableDefaultHttp` (pair it with `allowUrl`). `installNode` confines all
  paths to `rootDir`, blocks `..` / symlink escapes (and Windows device names),
  is read-only unless `allowWrite: true`, and inherits no host environment
  variables. The opt-in file loader (`nimojs/loader`) likewise confines module
  resolution to a root directory.

See [docs/api.md](docs/api.md) for every `Options`, `WebApiOptions` and
`NodeOptions` field.

## Running Tests

```sh
nimble test           # yrc + orc
nimble test_refc      # Nim's default refc collector
nimble test_leaks     # QuickJS ENABLE_DUMPS + JS_ABORT_ON_LEAKS
nimble test_python    # build_lib + Python binding tests
nimble test_examples  # compile and run the Nim examples
```

NimoJS supports `refc`, `orc` and `yrc`. The shared library task builds with
`--mm:orc -d:useMalloc`; the flag is required when many foreign threads create
runtimes concurrently. `-d:nimojsDumpLeaks` compiles QuickJS with
`ENABLE_DUMPS`; `tests/check_leaks.nim` then aborts on any object, string,
atom or memory leak when a runtime is closed.

On Windows, `nimble build_lib` produces `nimojs.dll` for the Python/C FFI.
For a MinGW-built DLL, point `NIMOJS_DLL_DIRS` at the MinGW runtime directory
(or put it on `PATH`) before importing `bindings/python/nimojs.py`; alternatively
build with `NIMOJS_CC=vcc nimble build_lib`. Under MSVC use `nimble test_orc`,
`nimble test_refc` and `nimble test_leaks_orc`: Nim 2.4.2's yrc runtime does not
compile with MSVC, so yrc is covered by the MinGW job. CI runs both toolchains.

## Documentation & Examples

- [Developer Guide](docs/guide.md) — architecture, modules, pools, host classes, bytecode, sandboxing, WebAPIs, Node.js FS, and FFI
- [API Reference](docs/api.md) — complete public API summary
- [Embedding Guide](docs/embedding.md) — C ABI rules, C/Python examples, Go/Rust snippets, Python migration
- [Ecosystem Survey](docs/ecosystem.md) — QuickJS-NG bindings in Rust/Go/Python/Ruby/OCaml/etc., feature matrix and roadmap
- [Examples index](examples/README.md) — all runnable examples with run commands

Highlights:

- [examples/basic_eval.nim](examples/basic_eval.nim) — JS evaluation, host functions, JSON interop
- [examples/ts_plugin_pool.nim](examples/ts_plugin_pool.nim) — TypeScript `compileTS`, `Hook`, `RuntimePool`, `unmarshal`, timeout `interrupt`
- [examples/modules_and_node_fs.nim](examples/modules_and_node_fs.nim) — ES module linking + sandboxed `node:fs` / `node:buffer` / `node:path`
- [examples/webapi_and_eventloop.nim](examples/webapi_and_eventloop.nim) — `EventLoop`, `console`, `URL`, `fetch` policy
- [examples/pi_plugin_demo.nim](examples/pi_plugin_demo.nim) — Pi-style TypeScript extension (`registerTool`, sandboxed `node:fs` & `node:process`)
- [examples/codemode.nim](examples/codemode.nim) — CodeMode with sync, async and Future tools
- [examples/host_classes.nim](examples/host_classes.nim) — native host classes, constructors, methods and finalizers
- [examples/bytecode.nim](examples/bytecode.nim) — script/module bytecode compiled once and run in fresh runtimes
- [examples/typed_arrays_bigint.nim](examples/typed_arrays_bigint.nim) — binary data, BigInt, Symbol, descriptors and prototypes
- [examples/async_promises.nim](examples/async_promises.nim) — promises, host-settled promises, timers, rejection tracking
- [examples/file_modules.nim](examples/file_modules.nim) — sandboxed file loader for JS/TS modules
- [examples/errors_and_stats.nim](examples/errors_and_stats.nim) — structured errors, thrown values, limits and memory introspection
- [examples/python_demo.py](examples/python_demo.py) — calling NimoJS from Python via `ctypes`
- [examples/python_quickjs_compat.py](examples/python_quickjs_compat.py) — Python quickjs-ng-style workflow
- [examples/embed_c.c](examples/embed_c.c) — embedding the shared library from C

## Using from Python / C (Shared Library FFI)

NimoJS compiles to a native shared library (`libnimojs.dylib` / `libnimojs.so` / `nimojs.dll`) and can be called from Python, C, Rust, Go, etc.

```sh
nimble build_lib
python3 examples/python_demo.py
python3 examples/python_quickjs_compat.py
```

```python
from nimojs import Runtime

with Runtime(memory_limit=8 * 1024 * 1024, timeout_ms=2000, webapi=True) as rt:
    print(rt.eval("1 + 2 * 3"))
    rt.add_callable("py_add", lambda a, b: a + b)
    print(rt.eval("py_add(20, 22)"))
    with rt.compile("mod.ts", "export const add = (a: number, b: number) => a + b;",
                    typescript=True) as m:
        rt.load(m)
        print(rt.call("add", 10, 32))  # 42
```

See [include/nimojs.h](include/nimojs.h), [bindings/python/nimojs.py](bindings/python/nimojs.py) and [docs/embedding.md](docs/embedding.md).

## Contributing

Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md),
[CHANGELOG.md](CHANGELOG.md) and the [ecosystem survey](docs/ecosystem.md) for
areas where help is appreciated (bindings, examples, docs, tests).

## License

Apache License 2.0. Vendored QuickJS-NG is MIT licensed
([src/nimojs/qjs/quickjs-ng/LICENSE](src/nimojs/qjs/quickjs-ng/LICENSE)).
