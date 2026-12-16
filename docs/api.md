# NimoJS API Reference

`NimoJsVersion` is exported from `nimojs` (`"0.3.0"`); `quickjsVersion()` reports
the embedded QuickJS-NG version (`"0.18.0"`).

## Core Package (`import nimojs`)

### Compilation & Linking
| Proc | Description |
|---|---|
| `compile(name, source): Module` | Compile an ES module (JS). |
| `compileTS(name, source): Module` | Compile a TypeScript ES module with type-stripping. |
| `compileWith(name, source, opts: CompileOptions): Module` | Compile with `typeScript` flag and `stop` cancellation hook. |
| `compileScript(name, source): Script` | Compile a classic JS script. |
| `compileScriptWith(name, source, opts): Script` | Compile a classic JS/TS script with options (`typeScript`, `strict`, `stop`). |
| `compileFunction(name, params, body, opts): Script` | Compile a dynamic function (`async`/`generator`). |
| `compileFunctionTS(name, params, body, opts): Script` | Compile a TypeScript dynamic function. |
| `link(entry: Module, resolve: Resolver): Module` | Resolve and link a multi-module ES graph. |
| `m.name` / `m.exports()` / `m.requests()` | Module name, sorted exported names, imported specifiers. |
| `m.hook(exportName, members...): Hook` | Reusable handle to an exported function or nested method. Hooks remember their module name for multi-module runtimes. |
| `nimojs/loader` | Opt-in file loader: `compileFile(path)`, `fileResolver(rootDir)`, `loadModuleFile(rt, path, rootDir = "")`, `evalFile(rt, path)`. File resolution is confined to `rootDir` (blocks `..` and symlink escapes). |

`CompileOptions` carries `typeScript`, `strict` and `stop`; `FunctionOptions`
adds `async` and `generator`; `DecodeOptions` carries `maxBytes` and `maxDepth`
(both enforced).

### Runtime & Execution
| Proc | Description |
|---|---|
| `newRuntime(opts = Options()): Runtime` | Create an isolated JS runtime. |
| `rt.load(m: Module)` | Instantiate and evaluate an ES module (or linked graph). Multiple modules may be loaded into one runtime. |
| `rt.runScript(s: Script): JsValue` | Run a compiled classic script (honors `Script.strict`) and return its completion value. |
| `rt.eval(source, name = "<eval>"): JsValue` | Compile and run a classic script in one step. |
| `rt.evalWith(source, name = "<eval>", strict = false, async = false): JsValue` | Classic eval with strict-mode and top-level-`await` flags. With `async = true` the result is a Promise fulfilled with `{value: completionValue}` (QuickJS-NG convention). |
| `rt.evalModule(name, source, isTypeScript = false): JsValue` | Compile, load and return an inline module's namespace object. |
| `rt.call(h: Hook, args...): JsValue` | Call an exported hook (module-routed when available) and drain microtasks. |
| `rt.callFunction(fn, thisVal, args...): JsValue` | Call any JS function value. |
| `obj.callMethod(name, args...): JsValue` | Call `obj[name](args...)` with `this = obj`. |
| `rt.has(h: Hook): bool` | Check if a hook resolves to a callable function. |
| `rt.exportVal(name): JsValue` | Read a live export from the latest loaded module. |
| `rt.exportVal(moduleName, name): JsValue` | Read an export from a specific loaded module. |
| `rt.moduleNamespace(moduleName): JsValue` | Namespace object of a loaded module (undefined if absent). |
| `rt.setGlobal(name, val / string / bool / int64 / float64 / fn / jsonNode)` | Install a global value or native function (`proc(r: Runtime, this: JsValue, args)`). |
| `rt.getGlobal(name): JsValue` | Read a global value. |
| `rt.registerSyntheticModule(spec, obj)` | Expose a host object as an importable module (e.g. `niya:tools`). |
| `rt.newPromise()` | Create `(promise, resolve, reject)` for host-settled promises. |
| `rt.newSettledPromise(isReject, value)` | Create an already fulfilled/rejected Promise. |
| `promiseResult(p)` | Inspect `(state, result, ok)` of a JS Promise. |
| `p.markPromiseHandled()` | Mark a rejected Promise as handled. |
| `rt.setPromiseRejectionTracker(cb)` | Track unhandled promise rejections (`prReject` / `prHandle`). |

### Bytecode
| Proc | Description |
|---|---|
| `rt.compileBytecode(source, name = "<bytecode>", strict = false): seq[byte]` | Compile a classic script to QuickJS bytecode. |
| `rt.evalBytecode(bytecode): JsValue` | Evaluate script bytecode (in the same or another runtime of the same build). |
| `rt.compileModuleBytecode(name, source, isTypeScript = false): seq[byte]` | Compile an ES module (JS or TS) to bytecode. |
| `rt.loadModuleBytecode(bytecode, name = ""): JsValue` | Load module bytecode, returning its namespace. The module name is taken from the bytecode when `name` is empty. |

Bytecode is tied to the QuickJS-NG build/version/architecture and must only be
loaded from trusted input. Module compilation resolves static imports through
the compiling runtime's loader (register synthetic modules or configure
`Options.importer` first); loading resolves them again through the target
runtime's loader.

### Host Classes & Native Objects
| Proc | Description |
|---|---|
| `rt.defineHostClass(name, finalizer = nil): HostClass` | Register a QuickJS custom class with an optional `proc(p: pointer)` finalizer. `cls.proto` is the class prototype; attach methods/accessors with `cls.proto.defineMethod` / `defineAccessor`. |
| `rt.newHostObject(cls, data: pointer): JsValue` | Create an instance wrapping opaque native data (ownership moves to JS; finalizer releases it). |
| `obj.hostData(cls): pointer` | Retrieve the opaque pointer (nil if `obj` is not an instance of `cls`). |
| `rt.newHostConstructor(cls, name, length, ctor): JsValue` | Create a constructible JS function whose `ctor(rt, args)` returns the native pointer for the new host object. `.prototype` is wired so `instanceof` and `constructor` work. |

Host objects support opaque native data and finalization. Storing JS values inside
native data does not participate in QuickJS cycle tracing (`JSClassGCMark`); keep
native payloads free of JS references or use runtime-held `JsValue`s carefully.

### Values & Property Helpers
| Proc | Description |
|---|---|
| `jsUndef`, `jsNull`, `jsBool`, `jsNum`, `jsInt`, `jsBigInt`, `jsStr`, `jsSymbol`, `jsDate` | Constructors (`jsSymbol(rt, desc, isGlobal)` behaves like `Symbol`/`Symbol.for`; `jsDate` takes epoch ms). |
| `jsBytes(rt, openArray[byte])` / `jsArrayBuffer(rt, openArray[byte])` | Create a `Uint8Array` or `ArrayBuffer` copy. |
| `bytesVal(v): seq[byte]` | Copy bytes from an `ArrayBuffer` or any `TypedArray` (respecting view offset/length). |
| `newJsObject(rt)` / `newJsObject(rt, proto)` / `newJsObject(rt, fields)` | Plain object constructors. |
| `newJsArray(rt)` / `newJsArray(rt, items)` | Array constructors. |
| `isUndefined`, `isNull`, `isNullish`, `isBool`, `isNumber`, `isString`, `isBigInt`, `isSymbol`, `isObject`, `isArray`, `isPromise`, `isError`, `isArrayBuffer`, `isTypedArray`, `isCallable` | Type predicates. |
| `typedArrayType(v): int` | `JS_TYPED_ARRAY_*` kind or `-1`. |
| `boolVal`, `numVal`, `intVal`, `int64ExtVal` (accepts BigInt), `bigIntVal`, `strVal` | Scalar conversions. |
| `getProp` / `setProp` / `hasProp` / `delProp` / `getIndex` / `setIndex` / `arrayLen` / `arrayValues` | Property and array access. |
| `keys(obj): seq[string]` | Own enumerable string keys (`Object.keys` order). |
| `ownKeys(obj, includeSymbols = false): seq[JsValue]` | All own property keys as JS values. |
| `getOwnPropertyNames(obj): seq[string]` | All own string property names (including non-enumerable). |
| `defineProperty(obj, key, val, enumerable, writable, configurable)` | Define an own data property with attributes. |
| `defineAccessor(obj, key, getter, setter = nil, enumerable = true, configurable = true)` | Define a getter/setter property. |
| `freeze(obj)` / `getPrototype(obj)` / `setPrototype(obj, proto)` / `instanceOf(val, ctor)` | Object integrity, prototype chain and `instanceof`. |
| `strictEqual(a, b)` / `sameValue(a, b)` | `===` and `Object.is` semantics. |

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
| `gcThreshold` | `0` | QuickJS GC threshold in bytes (`0` = QuickJS default). |

Presets: `codeModeOptions()` = 32 MiB / 512 KiB stack / 5 s / dynamic code disabled;
`pluginOptions()` = 64 MiB / 2 s. Both freeze intrinsics.

### Limits, Introspection & GC
| Proc | Description |
|---|---|
| `rt.setMemoryLimit(bytes)` / `rt.setTimeoutMs(ms)` / `rt.setMaxStackBytes(bytes)` | Update limits in place. |
| `rt.gcThreshold()` / `rt.setGCThreshold(bytes)` | Read/update the GC trigger threshold. |
| `rt.memoryUsage(): MemoryUsage` | Detailed heap accounting (`mallocSize`, `mallocCount`, `atomCount`, `strCount`, `objCount`, `propCount`, `shapeCount`, `jsFunc*`, `arrayCount`, `fastArray*`, `binaryObject*`). |
| `rt.stats(): Stats` | Allocation bytes, peak bytes, call count, memory-limit hits. |
| `rt.runGC()` / `rt.resetAllocation()` / `rt.releaseCallData()` | Run QuickJS GC / release request data. |
| `rt.tainted` | Set after timeout/interrupt/OOM; such a runtime must not be reused. |
| `quickjsVersion()` | Embedded QuickJS-NG version string. |

### Data Conversion & Pool
| Proc | Description |
|---|---|
| `rt.parseJSON(text): JsValue` / `rt.parseJSONString(text)` | Parse JSON text into a JS value. |
| `rt.appendJSON(val, indent = 0): string` | Serialize a JS value to JSON text (`indent` 1–10 produces pretty JSON). |
| `rt.fromJson(jn: JsonNode): JsValue` / `rt.toJson(val, indent = 0): JsonNode` | Convert between `std/json` and `JsValue`. |
| `rt.marshal[T](value: T): JsValue` | Serialize a Nim value via `std/jsonutils` into a JS value. |
| `rt.unmarshal[T](val, opts = DecodeOptions()): T` | Decode a JS value directly into a Nim type `T`; enforces `maxBytes` and `maxDepth` (`TooLargeError` / `TooDeepError`). |
| `newRuntimePool(m, maxSize, opts, setupFn, maxRetainedBytes)` | Pool of pre-loaded runtimes (`acquire` / `release`). Cross-thread reuse requires `--mm:yrc`; see Threading Model. |

### Errors
| Type | Fields / meaning |
|---|---|
| `SyntaxError` (exported from `nimojs`) | Parse, early-error, or unsupported TypeScript construct error. |
| `JsException` | Thrown JavaScript error: `errName`, `errMessage`, `jsStack`, `thrown: JsValue` (the original thrown value; detached after runtime close). |
| `InterruptedError` / `MemoryLimitError` | `reason`, `jsStack`; memory error adds `limitBytes` / `usedBytes`. |
| `ResolveError` | Module import resolution failure (`file`, `line`, `col`, `specifier`). |
| `HookNotFoundError`, `NotCallableError`, `ForeignObjectError`, `ModulePendingError`, `TooDeepError`, `TooLargeError`, `InternalError` | Host API contract errors. |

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
- **File loader** (`nimojs/loader`): relative/absolute module specifiers resolve
  inside `rootDir`; lexical `..` and symlink escapes raise `ResolveError`. Bare
  specifiers return `nil` and must be handled by the host.
- **Plugins** (`newPluginHost`): `PluginHostOptions` supplies host-wide defaults.
  `loadExtensionWithManifest` gives each plugin its own runtime with explicit
  webapi / node / event-loop capabilities, a hook allowlist, memory / stack /
  time limits and a consecutive-failure circuit breaker. This isolation works
  under `refc`, `orc` and `yrc`; each plugin runtime is single-threaded. Use
  `yrc` if runtimes must be moved between threads.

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
- `nimojs/loader`: `compileFile`, `fileResolver`, `loadModuleFile`, `evalFile`.
- `nimojs/plugin/plugin`: `newPluginHost`, `loadExtension`, `loadExtensionFile`, `callTool`, `callCommand`, `emitEvent` (Pi-style extensions).
- `nimojs/ffi/capi`: C ABI shared library (`include/nimojs.h`, `bindings/python/nimojs.py`).

## C ABI & Python Binding

`nimble build_lib` builds `libnimojs.dylib` / `libnimojs.so` / `nimojs.dll`.
See [docs/embedding.md](embedding.md) for the full ABI rules and examples.

C ABI highlights (full list in `include/nimojs.h`):
- Runtime: `nimojs_runtime_new_ex` (`memory_limit_bytes`, `mutable_intrinsics`,
  `disable_dynamic_code`, `timeout_ms`, `max_stack_bytes`, `gc_threshold_bytes`),
  `nimojs_runtime_set_memory_limit`, `nimojs_runtime_set_timeout_ms`,
  `nimojs_runtime_set_max_stack_size`, `nimojs_runtime_gc`,
  `nimojs_runtime_stats_json`, `nimojs_runtime_interrupt` /
  `nimojs_runtime_clear_interrupt`, `nimojs_runtime_install_webapi`.
- Eval/bytecode: `nimojs_runtime_eval_json`, `nimojs_runtime_eval_script_json`
  (TS + strict), `nimojs_compile_bytecode`, `nimojs_runtime_eval_bytecode_json`.
- Modules: `nimojs_compile`, `nimojs_module_name`, `nimojs_module_exports_json`,
  `nimojs_runtime_load`, `nimojs_runtime_call_json`,
  `nimojs_runtime_call_export_json`, `nimojs_runtime_get_export_json`.
- Globals/host: `nimojs_runtime_get_global_json`,
  `nimojs_runtime_set_global_json`, `nimojs_runtime_call_global_json` (dotted
  paths supported), `nimojs_runtime_set_function` (JSON host callback).
- Info/errors: `nimojs_version`, `nimojs_quickjs_version`, `nimojs_last_error`,
  `nimojs_last_error_name`, `nimojs_alloc_string`.

Python binding ([bindings/python/nimojs.py](../bindings/python/nimojs.py)):
- `Runtime` / `Context` alias: `eval` (JS/TS/strict), `eval_script`,
  `compile` + `load` + `call` (multi-module, `module_name=`), `get_export`,
  `get_global`/`set_global`, `call_global`, `get` (callable global proxy),
  `add_callable`, `compile_bytecode`/`eval_bytecode`, `stats`, `gc`,
  `set_memory_limit`, `set_time_limit`, `set_max_stack_size`, `interrupt`,
  `clear_interrupt`, context manager.
- `Module`: `name`, `exports`, `call`, context manager.
- `Function`: thread-safe wrapper owning a runtime on a worker thread.
- `NimoJSError.name` carries the structured error kind.
