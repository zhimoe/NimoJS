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

### Data Conversion & Pool
| Proc | Description |
|---|---|
| `rt.parseJSON(text): JsValue` / `rt.parseJSONString(text)` | Parse JSON text into a JS value. |
| `rt.appendJSON(val): string` | Serialize a JS value to JSON text. |
| `rt.fromJson(jn: JsonNode): JsValue` / `rt.toJson(val): JsonNode` | Convert between `std/json` and `JsValue`. |
| `rt.unmarshal(val, T, opts = DecodeOptions()): T` | Decode a JS value directly into a Nim type `T`. |
| `newRuntimePool(m, maxSize, opts, setupFn)` | Thread-safe pool of pre-loaded runtimes (`acquire` / `release`). |

### Resource Controls & Errors
| Proc / Type | Description |
|---|---|
| `rt.interrupt(reason)` / `rt.clearInterrupt()` | Thread-safe execution interruption. |
| `rt.stats(): Stats` | Allocation bytes, peak bytes, instruction count, call count, memory limit hits. |
| `rt.resetAllocation()` / `rt.releaseCallData()` | Reset per-request allocation budget. |
| `SyntaxError` | Parse, early-error, or unsupported TypeScript construct error. |
| `JsException` | Thrown JavaScript value (`thrown`, `errName`, `errMessage`, `jsStack`). |
| `InterruptedError` / `MemoryLimitError` | Execution interrupted by host or memory limit exceeded. |
| `ResolveError` | Module import resolution failure (`file`, `line`, `col`, `specifier`). |
| `HookNotFoundError` / `NotCallableError` / `ForeignObjectError` / `TooLargeError` | Host API contract errors. |

## Extension Packages
- `nimojs/eventloop/eventloop`: `newEventLoop(rt)`, `el.post(cb)`, `el.tick()`, `el.run(timeoutMs)`, `el.hasPending()`.
- `nimojs/webapi/webapi`: `installWebApi(rt, WebApiOptions)`.
- `nimojs/node/node`: `installNode(rt, NodeOptions): Resolver`.
- `nimojs/ffi/capi`: C ABI shared library (`include/nimojs.h`, `bindings/python/nimojs.py`).

- `nimojs/plugin/plugin`: `newPluginHost`, `loadExtension`, `loadExtensionFile`, `callTool`, `callCommand`, `emitEvent` (Pi-style extensions).
