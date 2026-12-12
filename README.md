# NimoJS

**NimoJS** is a Nim JavaScript & TypeScript plugin runtime combining a **statically embedded QuickJS-NG engine** (full ES2023/ES2024 test262 conformance, single binary, zero external DLLs) with **MoeForge/moejs's sandbox & host architecture** and **Pi-compatible extension support** for `niya` and custom Nim agents.

## Architecture

- **Engine Core**: Vendored [QuickJS-NG](https://github.com/quickjs-ng/quickjs) (MIT, C99) statically compiled via Nim `{.compile.}` — zero external runtime dependencies, native `JS_SetMemoryLimit`, native thread-safe `JS_SetInterruptHandler`, full ES2024+ standard library.
- **TypeScript Type-Stripping (`compileTS` / `compileFunctionTS`)**: Pure-Nim line-preserving TS parser & span stripper so QuickJS-NG runs TypeScript directly with accurate line numbers in stack traces.
- **Plugin Ecosystems Supported**:
  - **Pi-style Agent Extensions (`nimojs/plugin/plugin`)**: `export default function (pi) { pi.registerTool(...); pi.registerCommand(...); pi.on(...); }`. Each plugin runs in its own runtime under a `PluginManifest` (capabilities, limits, hook allowlist) under `refc`, `orc` and `yrc`.
  - **moejs-style Hook Plugins**: `compile` / `compileTS` / `link` / `hook` / `RuntimePool` / `unmarshal`
- **Built-in Sandbox Extensions**:
  - `nimojs/eventloop/eventloop`: `setTimeout`, `setInterval`, `setImmediate`, `clear*`, thread-safe `post()`.
  - `nimojs/webapi/webapi`: `console`, `URL`, `URLSearchParams`, `Headers`, `Request`, `Response`, `fetch` (with `allowUrl` policy & `AbortSignal`), `ReadableStream`/`WritableStream`/`TransformStream`, `TextEncoder`/`TextDecoder`, `structuredClone`, `atob`/`btoa`, `performance`, `crypto`.
  - `nimojs/node/node`: Sandboxed `node:fs`, `node:fs/promises`, `node:buffer`, `node:path`, `node:process` confined strictly to `rootDir` (blocks `..` & symlink escapes with `EACCES`, read-only `EROFS` by default, `allowHook`).
- **CodeMode (`nimojs/codemode`)**: Run untrusted, LLM-generated async JS/TS with a host-routed `tools` Proxy, captured console logs, per-run timeout/memory limits, and a structured `ExecResult` (value, logs, error kind/message/stack, metrics). Supports sync, callback-async and `Future` tools plus top-level `await`/`return`.
- **Cross-Language FFI**: Compiles to `libnimojs.dylib`/`.so`/`.dll` ([include/nimojs.h](include/nimojs.h), [bindings/python/nimojs.py](bindings/python/nimojs.py)).

## Installation (Nimble)

Add NimoJS to your `.nimble` file:

```nim
requires "https://github.com/zhimoe/NimoJS >= 0.2.0"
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

## CodeMode

`nimojs/codemode` runs one piece of untrusted async JS/TS in a fresh sandbox and
routs every tool call through the host:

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
  variables.

See [docs/api.md](docs/api.md) for every `Options`, `WebApiOptions` and
`NodeOptions` field.

## Running Tests

```sh
nimble test        # yrc + orc
nimble test_refc   # Nim's default refc collector
nimble test_leaks  # QuickJS ENABLE_DUMPS + JS_ABORT_ON_LEAKS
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

- [Developer Guide](docs/guide.md) — architecture, modules, pools, sandboxing, WebAPIs, Node.js FS, and FFI
- [API Reference](docs/api.md) — complete public API summary
- Examples:
  - [examples/basic_eval.nim](examples/basic_eval.nim) — JS evaluation, host functions, JSON interop
  - [examples/ts_plugin_pool.nim](examples/ts_plugin_pool.nim) — TypeScript `compileTS`, `Hook`, `RuntimePool`, `unmarshal`, timeout `interrupt`
  - [examples/modules_and_node_fs.nim](examples/modules_and_node_fs.nim) — ES module linking + sandboxed `node:fs` / `node:buffer` / `node:path`
  - [examples/webapi_and_eventloop.nim](examples/webapi_and_eventloop.nim) — `EventLoop`, `console`, `URL`, `fetch` policy
  - [examples/pi_plugin_demo.nim](examples/pi_plugin_demo.nim) — Pi-style TypeScript extension (`registerTool`, sandboxed `node:fs` & `node:process`)
  - [examples/codemode.nim](examples/codemode.nim) — CodeMode with sync, async and Future tools
  - [examples/python_demo.py](examples/python_demo.py) — calling NimoJS from Python via `ctypes`

## Using from Python / C (Shared Library FFI)

NimoJS can be compiled to a native shared library (`libnimojs.dylib` / `libnimojs.so` / `nimojs.dll`) and called from Python, C, Rust, Go, etc.

```sh
nimble build_lib
python3 examples/python_demo.py
```

See [include/nimojs.h](include/nimojs.h) and [bindings/python/nimojs.py](bindings/python/nimojs.py).

## License

Apache License 2.0.
