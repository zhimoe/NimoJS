# NimoJS API Reference

## Core Package (`import nimojs`)

### Compilation & Linking
| Proc | Description |
|---|---|
| `compile(name, source): Module` | Compile an ES module (JS). |
| `compileTS(name, source): Module` | Compile a TypeScript ES module with type-stripping. |
| `compileWith(name, source, opts: CompileOptions): Module` | Compile with `typeScript` flag and `stop` cancellation hook. |
| `compileScript(name, source): Script` | Compile a classic JS script. |
| `compileScriptWith(name, source, opts): Script` | Compile a classic JS/TS script with options. |
| `compileFunction(name, params, body, opts): Script` | Compile a dynamic function (`async`/`generator`). |
| `compileFunctionTS(name, params, body, opts): Script` | Compile a TypeScript dynamic function. |
| `link(entry: Module, resolve: Resolver): Module` | Resolve and link a multi-module ES graph. |
| `m.exports(): seq[string]` | Sorted list of exported names. |
| `m.requests(): seq[string]` | Imported module specifiers in source order. |
| `m.hook(exportName, members...): Hook` | Create a reusable handle to an exported function or nested method. |

### Runtime & Execution
| Proc | Description |
|---|---|
| `newRuntime(opts = Options()): Runtime` | Create an isolated JS runtime. |
| `rt.load(m: Module)` | Instantiate and evaluate an ES module (or linked graph). |
| `rt.runScript(s: Script): JsValue` | Run a compiled classic script and return its completion value. |
| `rt.eval(source, name = "<eval>"): JsValue` | Compile and run a script in one step. |
| `rt.call(h: Hook, args...): JsValue` | Call an exported hook and drain microtasks. |
| `rt.callFunction(fn, thisVal, args...): JsValue` | Call any JS function value. |
| `rt.has(h: Hook): bool` | Check if a hook resolves to a callable function. |
| `rt.exportVal(name): JsValue` | Read a live exported value from the loaded module. |
| `rt.setGlobal(name, val / fn / jsonNode)` | Install a global variable or native function (`proc(r: Runtime, this: JsValue, args)`). |
| `rt.registerSyntheticModule(spec, obj)` | Expose a host object as an importable module (e.g. `niya:tools`). |
| `rt.newPromise()` | Create `(promise, resolve, reject)` for host-settled promises. |
| `promiseResult(p)` | Inspect `(state, result, ok)` of a JS Promise. |
| `rt.setPromiseRejectionTracker(cb)` | Track unhandled promise rejections (`prReject` / `prHandle`). |

### Runtime Options
`newRuntime(opts = Options())` accepts these fields (all optional):

| Field | Default | Description |
|---|---|---|
| `mutableIntrinsics` | `false` | Built-in prototypes are frozen. Set `true` to allow monkey-patching `Object.prototype`, etc. |
| `locale` | `""` | Reserved; currently unused. |
| `importer` | `nil` | `Importer(resolve, initMeta)` for dynamic `import()` and `import.meta`. |
| `maxDynamicSource` | `0` | When dynamic code is allowed, cap `eval` / `new Function` source length in UTF-16 code units (`0` = no cap). |
| `disableDynamicCode` | `false` | Replace `eval` and `Function` with throwing stubs. |
| `memoryLimit` | `0` | QuickJS heap limit in bytes (`0` = unlimited). Exceeding it raises `MemoryLimitError`. |
| `maxStackBytes` | `0` | JS stack limit; `0` selects the 1 MiB default. Deep recursion raises `JsException`. |
| `timeoutMs` | `0` | Wall-clock deadline per `eval`, `load` and `call` (`0` = none). Nested calls keep the tighter deadline. |

Presets: `codeModeOptions()` = 32 MiB / 512 KiB stack / 5 s / dynamic code disabled;
`pluginOptions()` = 64 MiB / 2 s. Both freeze intrinsics.

`CompileOptions` carries `typeScript` and `stop`; `FunctionOptions` adds `async`
and `generator`; `DecodeOptions` carries `maxBytes` (`maxDepth` is reserved).

### Threading Model
- A `Runtime` must be used by one thread at a time. `rt.interrupt(reason)` is
  safe from any thread, but moving the Nim `Runtime` ref itself to another
  thread requires `--mm:yrc`; with refc/orc pass its address/pointer instead.
  Call `rt.clearInterrupt()` from the owning thread before reuse.
- `RuntimePool.acquire` / `release` are lock-protected. Cross-thread pool use
  requires `--mm:yrc`, the thread-safe cycle collector. `refc` cannot move a
  Nim ref between threads. Under ORC the cycle-root list is a thread-local
  (`threadvar`), so a cyclic `Runtime` registered on one thread and released on
  another indexes the wrong roots list and crashes in `unregisterCycle`; a
  minimal reproduction is recorded in `docs/architecture.md`. A runtime is
  never used by two threads simultaneously either way.
- `EventLoop.post(cb)` is thread-safe and queues a host callback for `tick` /
  `run` on the owning thread.
- The C ABI locks its handle tables, so separate runtimes can be created and
  freed from many foreign threads. Each runtime remains single-threaded.
  Interrupting an already-freed handle is a no-op. Build the shared library with
  `-d:useMalloc` (as `nimble build_lib` does) when many host threads create
  runtimes concurrently.

### Sandbox & Permission Model
- **Dynamic code**: allowed by default; use `disableDynamicCode` or
  `maxDynamicSource` for untrusted input.
- **Built-ins**: prototypes are frozen unless `mutableIntrinsics: true`.
- **Web APIs** (`installWebApi`): `fetch` is disabled unless a `fetchHandler` is
  provided or `enableDefaultHttp: true` is set. Always combine default HTTP with
  `allowUrl` for untrusted code. `maxResponseBytes`, `maxConsoleEntries` and
  `maxConsoleBytes` bound responses and host console forwarding.
- **Node modules** (`installNode`): every path is canonicalized inside `rootDir`;
  `..` and symlink escapes fail with `EACCES`. On Windows, reparse points are
  resolved with `GetFinalPathNameByHandleW`, and reserved device names (`CON`,
  `NUL`, `COM1`..`COM9`, `LPT1`..`LPT9`, including superscript variants) and
  paths containing `:` are rejected. Writes fail with `EROFS` unless
  `allowWrite: true`; `allowHook` can veto individual operations. Host
  environment variables are not inherited — pass an explicit `env` table.
- **Plugins** (`newPluginHost`): `PluginHostOptions` supplies host-wide defaults.
  `loadExtensionWithManifest` gives each plugin its own runtime with explicit
  webapi / node / event-loop capabilities, a hook allowlist, memory / stack /
  time limits and a consecutive-failure circuit breaker. This isolation works
  under `refc`, `orc` and `yrc`; each plugin runtime is single-threaded. Use
  `yrc` if runtimes must be moved between threads.

### Data Conversion & Pool
| Proc | Description |
|---|---|
| `rt.parseJSON(text): JsValue` / `rt.parseJSONString(text)` | Parse JSON text into a JS value. |
| `rt.appendJSON(val): string` | Serialize a JS value to JSON text. |
| `rt.fromJson(jn: JsonNode): JsValue` / `rt.toJson(val): JsonNode` | Convert between `std/json` and `JsValue`. |
| `rt.unmarshal(val, T, opts = DecodeOptions()): T` | Decode a JS value directly into a Nim type `T`. |
| `newRuntimePool(m, maxSize, opts, setupFn)` | Pool of pre-loaded runtimes (`acquire` / `release`). Cross-thread reuse requires `--mm:yrc`; `refc` cannot move Nim refs between threads, and ORC's cycle-root list is thread-local (see Threading Model). |

### Resource Controls & Errors
| Proc / Type | Description |
|---|---|
| `rt.interrupt(reason)` / `rt.clearInterrupt()` | Thread-safe execution interruption. |
| `rt.stats(): Stats` | Allocation bytes, peak bytes, call count, memory-limit hits. |
| `rt.resetAllocation()` / `rt.releaseCallData()` | Run GC between requests / after a call. |
| `rt.setDumpFlags(flags)` | Enable QuickJS dumps such as `JS_DUMP_LEAKS` / `JS_ABORT_ON_LEAKS`; requires building with `-d:nimojsDumpLeaks`. |
| `SyntaxError` | Parse, early-error, or unsupported TypeScript construct error. |
| `JsException` | Thrown JavaScript value (`thrown`, `errName`, `errMessage`, `jsStack`). |
| `InterruptedError` / `MemoryLimitError` | Execution interrupted by host or memory limit exceeded. |
| `ResolveError` | Module import resolution failure (`file`, `line`, `col`, `specifier`). |
| `HookNotFoundError` / `NotCallableError` / `ForeignObjectError` / `TooLargeError` | Host API contract errors. |

## CodeMode (`import nimojs/codemode`)

| Proc | Description |
|---|---|
| `runCodeMode(code, tools, opts = defaultCodeModeOptions()): ExecResult` | Compile and invoke `code` as a fresh async sandbox. Top-level `await` and `return` work. |
| `syncTool(name, handler, description = "")` | `handler(args: JsonNode): JsonNode`; `args` is the JSON array of call arguments. |
| `asyncTool(name, handler, description = "")` | `handler(args, ctx: ToolContext)`; call `ctx.resolve(value)` / `ctx.reject(message)` from any thread. |
| `futureTool(name, handler, description = "")` | `handler(args): Future[JsonNode]`; pending futures need an asyncdispatch dispatcher. |
| `defaultCodeModeOptions(): CodeModeOptions` | Strict defaults: `codeModeOptions()` plus a 5 s overall deadline, 1 MiB tool args, 4 MiB tool results/output, and log caps. |

`ExecResult` fields: `ok`, `value: JsonNode`, `logs: seq[string]`,
`errorKind`, `errorMessage` (includes the JS stack when available), and
`metrics`. `ExecMetrics` reports `durationMs`, `toolCalls`, `logCount`,
`allocBytes` and `peakBytes`. `ExecErrorKind` is one of `eekNone`, `eekSyntax`,
`eekRuntime`, `eekTool`, `eekTimeout`, `eekMemoryLimit`, `eekInterrupted`,
`eekConfig`, `eekInternal`.

`CodeModeOptions` fields: `runtime: Options` (start from
`defaultCodeModeOptions()`), `typeScript`, `execTimeoutMs` (0 = none),
`toolTimeoutMs` (0 = rely on the overall deadline), `abortCheck: proc(): bool`
(polled between event-loop ticks on the calling thread; returning true cancels
with `eekInterrupted`; a tight CPU loop is still bounded by `execTimeoutMs`),
`maxToolArgBytes`, `maxToolResultBytes`, `maxOutputBytes`, `maxLogs`,
`maxLogBytes`.

With the defaults, user code runs in strict mode with `eval`/`Function`
disabled and frozen intrinsics; `require`/`process` are absent and `fetch`
rejects unless the host opts into a handler. `tools` is a Proxy over the
authorized names only: unknown tools raise `ToolError`, and reserved names
(`then`, `toJSON`, `inspect`, `constructor`, `prototype`, `__proto__`) are
rejected during setup. Each call creates and closes its own runtime.

## Extension Packages
- `nimojs/eventloop/eventloop`: `newEventLoop(rt)`, `el.post(cb)`, `el.tick()`, `el.run(timeoutMs)`, `el.hasPending()`.
- `nimojs/webapi/webapi`: `installWebApi(rt, WebApiOptions)`.
- `nimojs/node/node`: `installNode(rt, NodeOptions): Resolver`.
- `nimojs/codemode`: `runCodeMode`, `syncTool`, `asyncTool`, `futureTool`.
- `nimojs/ffi/capi`: C ABI shared library (`include/nimojs.h`, `bindings/python/nimojs.py`).

- `nimojs/plugin/plugin`: `newPluginHost`, `loadExtension`, `loadExtensionFile`, `callTool`, `callCommand`, `emitEvent` (Pi-style extensions).
