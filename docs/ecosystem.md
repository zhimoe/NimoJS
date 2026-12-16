# QuickJS-NG Bindings & Applications Ecosystem Survey

Research snapshot: **2026-12-15**, against the vendored **QuickJS-NG 0.18.0**
(`src/nimojs/qjs/quickjs-ng/`) and the public project directories of the
major bindings. This document records what other languages expose around
QuickJS-NG, which API patterns are worth porting, and how NimoJS now maps to
them.

Primary directories consulted:

- QuickJS-NG "Projects using NG" — <https://quickjs-ng.github.io/quickjs/projects/>
- QuickJS-NG repository — <https://github.com/quickjs-ng/quickjs>
- rquickjs — <https://github.com/DelSkayn/rquickjs>
- quickjs-go — <https://github.com/buke/quickjs-go>
- Python quickjs-ng — <https://github.com/genotrance/quickjs-ng>
- quickjs-rusty — <https://github.com/Icemic/quickjs-rusty>
- quickjs.ml — <https://github.com/ml-in-barcelona/quickjs.ml>
- quickjs.rb — <https://github.com/hmsk/quickjs.rb>

---

## 1. Ecosystem map

### 1.1 Language bindings / embedding APIs

| Language | Project | Model | Notable API surface |
|---|---|---|---|
| Rust | [rquickjs](https://github.com/DelSkayn/rquickjs) | High-level safe RAII wrapper (`Runtime` + `Context`) | Modules with custom resolvers, Rust async futures ↔ JS promises, `#[rquickjs::class]`/module macros, userdata with `Trace` GC integration, custom allocators, `embed!` bytecode macro |
| Rust | [quickjs-rusty](https://github.com/Icemic/quickjs-rusty) | Embedding-focused wrapper (`Context`, `JsValue`) | Serde `from_js`/`to_js`, chrono date conversion, num-bigint, typed `eval_as::<T>()`, `add_callback` |
| Rust | [quickjs_es_runtime](https://github.com/HiRoFa/quickjs_es_runtime) | Runtime wrapper | TypeScript, modules, promises, async/await |
| Rust | [RongJS](https://github.com/LingXia-Dev/Rong) | Multi-engine runtime | First-class QuickJS-NG backend |
| Go | [quickjs-go](https://github.com/buke/quickjs-go) | cgo bindings (`Runtime` + `Context`) | Owner-goroutine checks, bytecode compile/eval, module builder, `ClassBuilder` + struct `BindClass`, promises with `Schedule`/`Await`, typed arrays + JSON marshal/unmarshal, memory/stack/GC thresholds, execute timeouts |
| Go | [go-quickjs-wasi-reactor](https://github.com/aperturerobotics/go-quickjs-wasi-reactor) | WASI reactor via wazero | Re-entrant C API calls, event loop control, REPL, no cgo |
| Python | [quickjs-ng](https://github.com/genotrance/quickjs-ng) | ctypes/cffi wrapper, `quickjs`-compatible | `Context`, `eval`, `get` callables, `add_callable`, script bytecode `compile`/`eval_bytecode`, memory/time/stack limits, thread-safe `Function` worker helper |
| Python | [Px](https://github.com/genotrance/px) | Application | Proxy auto-config (PAC) evaluation |
| OCaml | [quickjs.ml](https://github.com/ml-in-barcelona/quickjs.ml) | Low-level + high-level | JS-compatible RegExp/String/Number/Unicode APIs, UTF-16 indexing, regex timeout, OCaml `result`/`option` idioms |
| Ruby | [quickjs.rb](https://github.com/hmsk/quickjs.rb) | VM + one-shot API | `VM`, `compile`/`compile_module` bytecode, `define_function`/`define_const`, `on_log`, `drain_jobs!`, `memory_usage`, `gc!`, `poisoned?`, module loader/import maps, polyfill registry, per-VM thread guard, CRuby timers |
| C++ | [quickjs-cpp](https://github.com/qr243vbi/quickjs-cpp) | Header-only modern C++ (archived) | RAII value/context wrappers |
| C++ | [QuickJSEngine](https://github.com/sergey-kuzminov/QuickJSEngine) | Qt integration | QJSEngine-style API for Qt apps |
| Lua | [jsregexp](https://github.com/kmarius/jsregexp) | Library binding | JavaScript regular expressions in Lua |
| Elixir | [QuickBEAM](https://github.com/elixir-volt/quickbeam) | BEAM runtime | OTP-backed Web APIs, native DOM, TypeScript toolchain |
| WASM | [quickjs-wasi](https://github.com/vercel-labs/quickjs-wasi) | Snapshotable WASI runtime | Captures/restores VM state including pending promises |
| Nim | **NimoJS** | Static embedded engine + sandbox/plugin runtime | `Runtime`, modules/TS stripping, host classes, bytecode, Web APIs, sandboxed `node:*`, CodeMode, plugins, C ABI, Python binding |

### 1.2 JavaScript/TypeScript runtimes and embedders using QuickJS-NG

| Project | Role |
|---|---|
| [txiki.js](https://github.com/saghul/txiki.js) | Tiny standalone JS runtime (Web APIs + event loop) |
| [llrt](https://github.com/awslabs/llrt) | AWS low-latency serverless runtime |
| [nx.js](https://github.com/TooTallNate/nx.js) | JS runtime for Nintendo Switch homebrew |
| [GodotJS](https://github.com/godotjs/GodotJS) | TypeScript/JavaScript for Godot 4.x |
| [react-native-quickjs](https://github.com/react-native-quickjs/quickjs) | JSI runtime for React Native |
| [scriptc](https://github.com/vercel-labs/scriptc) | TypeScript-to-native compiler |
| [Qbs](https://github.com/qbs/qbs) | Build system using QuickJS-NG for project files |
| [radare2](https://github.com/radareorg/radare2) | Reverse-engineering framework |
| [CSPro](https://github.com/csprousers/cspro) | Logic scripting alongside CSPro Logic |
| [DuckDB QuickJS extension](https://query.farm/products/extensions/quickjs/) | JavaScript as SQL scalar/table functions |
| [Vayu](https://github.com/athrvk/vayu) | API client with `pm.*` script API |
| [std::slop](https://github.com/hsaliak/std_slop) | Coding agent exposing QuickJS control plane to an LLM |
| [Edbrowse](https://edbrowse.org/) | Text browser/editor with JS engine |

---

## 2. What the major bindings teach

### 2.1 rquickjs (Rust)

- Splits `Runtime` (shared engine state) from `Context` (realm/globals). NimoJS
  currently fuses one context per runtime; the multi-realm split remains on the
  roadmap.
- Safe userdata uses type traits so the GC can trace references. Our host
  classes support opaque native data + finalizers; tracing JS values stored in
  native data is intentionally not exposed yet (documented limitation).
- Async integration turns JS promises into host futures and back. NimoJS
  exposes `newPromise`, `newSettledPromise`, `promiseResult`, a thread-safe
  `EventLoop.post` and Future-based CodeMode tools.
- Custom allocators are a Rust-first requirement; NimoJS relies on QuickJS's
  allocator and exposes memory limits, GC threshold and detailed memory usage.

### 2.2 quickjs-go (Go)

- **Bytecode** (`Compile` → `EvalBytecode`) is treated as a first-class feature,
  as are **typed arrays / JSON marshaling**, **class builders**, **promises**,
  and **module builders**. All of these now have NimoJS counterparts (see §3).
- It enforces an owner-goroutine check because QuickJS is single-threaded.
  NimoJS documents the single-thread rule, keeps `interrupt()` thread-safe and
  provides `RuntimePool` under `--mm:yrc`.
- `WithModuleImport`/`LoadModuleFile` show the practical importance of an
  opt-in file loader; NimoJS added `nimojs/loader`.

### 2.3 Python quickjs-ng

- Minimal `Context` UX (`eval`, `get`, `add_callable`), **script bytecode**, and
  a **thread-safe `Function` wrapper** that owns a dedicated worker thread.
- The NimoJS Python binding now mirrors this subset (including `Context` alias
  and `Function`) while adding TypeScript, ES modules, multi-module namespaces,
  structured error names and host callbacks with JSON marshaling.

### 2.4 Ruby quickjs.rb

- Excellent lifecycle/introspection surface: `memory_usage`, `gc!`,
  `poisoned?`, `drain_jobs!`, `on_log`, explicit module loader/import maps,
  disposable VM and concurrent-access guards.
- NimoJS equivalents: `memoryUsage()`, `runGC()`, `rt.tainted`, `drainMicrotasks`,
  `WebApiOptions.onConsole`, `Importer` / `link` / `nimojs/loader`, and
  `RuntimePool`.

### 2.5 quickjs-rusty, quickjs.ml, quickjs.rb

- Strong typed conversions (serde, chrono, num-bigint) → NimoJS has JSON
  `marshal`/`unmarshal`, `BigInt`, `Date`, `Symbol` and binary array helpers.
- Language-idiomatic error mapping → NimoJS maps to typed Nim exceptions with
  `errName`, `errMessage`, `jsStack` and the thrown `JsValue`.
- Explicit limits are universal: memory, stack, wall-clock timeout and
  interruption from another thread appear in every mature binding.

---

## 3. Feature matrix (after NimoJS 0.3.0)

Legend: ✅ first-class API, ◐ possible via lower-level API/manual work, — absent.

| Capability | rquickjs | quickjs-go | Python qjs-ng | Ruby qjs.rb | NimoJS 0.3.0 |
|---|---|---|---|---|---|
| Eval JS / typed results | ✅ | ✅ | ✅ | ✅ | ✅ `eval`, `evalWith`, JSON/`unmarshal`, `marshal` |
| TypeScript | — (external) | — (external) | — | — | ✅ built-in line-preserving type stripping |
| ES modules + custom resolver | ✅ | ✅ | ◐ | ✅ | ✅ `compile`, `link`, `Importer`, `evalModule` |
| Module bytecode | ◐/✅ micro | ✅ script | ✅ script | ✅ script+module | ✅ script + module |
| Multi-module per runtime | ✅ | ✅ | ◐ | ✅ | ✅ namespaces + `Hook.module` routing |
| Host functions | ✅ | ✅ | ✅ | ✅ | ✅ `NativeFunc`, C callback, Python callable |
| Host classes / userdata | ✅ | ✅ | ◐ | ◐ | ✅ `defineHostClass`, `newHostConstructor`, finalizers |
| BigInt / Symbol | ✅ | ◐/✅ | ◐ | ✅ | ✅ native helpers |
| TypedArrays / ArrayBuffer | ✅ | ✅ | ◐ | ◐ | ✅ `jsBytes`, `jsArrayBuffer`, `bytesVal`, `typedArrayType` |
| Property descriptors / prototypes | ✅ | ✅ | ◐ | ◐ | ✅ `defineProperty`, `defineAccessor`, freeze, prototype ops |
| Promises / async | ✅ futures | ✅ | ✅ | ✅ auto-await | ✅ promises, settled promise, rejection tracker, EventLoop |
| Memory / stack / time limits | ✅ | ✅ | ✅ | ✅ | ✅ options + in-place setters |
| Interrupt from another thread | ✅ | ✅ | ✅ | ✅ guard+timeout | ✅ thread-safe `interrupt` + reason |
| Memory stats / GC | ◐ | ✅ | ◐ | ✅ | ✅ `memoryUsage`, `stats`, `gcThreshold`, `runGC` |
| File module loader | ✅ user | ✅ | ✅ | ✅ | ✅ `nimojs/loader` (sandboxed rootDir) |
| Web APIs / timers | — (community) | — | — | polyfills | ✅ EventLoop + WebAPI |
| Sandboxed `node:*` | — | — | — | — | ✅ `node:fs`/`buffer`/`path`/`process` confined to root |
| LLM CodeMode / plugin host | — | — | — | — | ✅ first-class |
| Cross-language C ABI | ◐ C API | — | ctypes | — | ✅ stable C header + Python binding |
| Deterministic tests + leak check | ✅ | ✅ | ✅ | ✅ | ✅ yrc/orc/refc + `ENABLE_DUMPS` leak assertions |

---

## 4. What was ported into NimoJS 0.3.0

### 4.1 New core API (Nim)

| Area | Additions |
|---|---|
| Values | `jsBigInt`, `bigIntVal`, `int64ExtVal`, `jsSymbol`, `jsDate`, `jsBytes`, `jsArrayBuffer`, `bytesVal`, `isBigInt`, `isSymbol`, `isError`, `isArrayBuffer`, `isTypedArray`, `typedArrayType` |
| Objects | `newJsObject(rt, proto/fields)`, `newJsArray(rt, items)`, `keys`, `ownKeys`, `getOwnPropertyNames`, `arrayValues`, `defineProperty`, `defineAccessor`, `freeze`, `getPrototype`, `setPrototype`, `instanceOf`, `strictEqual`, `sameValue`, `callMethod` |
| Runtime | `evalWith(strict/async)`, `evalModule`, multi-module `load`, `moduleNamespace`, `exportVal(module, name)`, `setMemoryLimit`, `setTimeoutMs`, `setMaxStackBytes`, `gcThreshold`/`setGCThreshold`, `memoryUsage`, `runGC`, `quickjsVersion`, `NimoJsVersion` |
| Bytecode | `compileBytecode`, `evalBytecode`, `compileModuleBytecode`, `loadModuleBytecode` |
| Host classes | `defineHostClass`, `newHostObject`, `hostData`, `newHostConstructor`, finalizer dispatch |
| Promises | `newSettledPromise`, `markPromiseHandled` |
| JSON | `appendJSON(indent)`, `toJson(indent)`, `marshal`, `unmarshal` `maxDepth`, primitive `setGlobal`/`getGlobal` |
| Errors | `JsException.thrown` exposes the thrown JS value |
| Loader | new module `nimojs/loader`: `compileFile`, `fileResolver`, `loadModuleFile`, `evalFile` with root confinement |
| Scripts | `CompileOptions.strict`, `Script.strict`, `Options.gcThreshold` |

### 4.2 C ABI & Python binding

- Header additions: `nimojs_runtime_new_ex`, runtime setters/GC/stats,
  `nimojs_runtime_eval_script_json`, script bytecode compile/eval, module
  metadata/exports, module-specific calls, global get/set/call, host functions
  with JSON callbacks, version strings and structured error names.
- Python binding additions: `Context` alias, `eval_script`/TS, `get`,
  `add_callable`, `call_global`, globals, bytecode, `stats`, `gc`, limit
  setters, `Module.name`/`exports`/`call`, error `.name`, and a thread-safe
  `Function` worker helper.

### 4.3 Ported examples and tests

| Source binding pattern | NimoJS example | Tests |
|---|---|---|
| quickjs-go ClassBuilder / rquickjs classes | `examples/host_classes.nim` | `tests/test_interop.nim` (host classes) |
| Go/Python/Ruby bytecode | `examples/bytecode.nim` | `tests/test_interop.nim`, `tests/test_python_binding.py` |
| Go typed arrays / Rust conversions | `examples/typed_arrays_bigint.nim` | `tests/test_interop.nim` |
| rquickjs/Go/Python async promises | `examples/async_promises.nim` | `tests/test_interop.nim` |
| Go `LoadModuleFile` / Python module load | `examples/file_modules.nim` | `tests/test_loader.nim` |
| Ruby memory/GC/poisoned inspection | `examples/errors_and_stats.nim` | `tests/test_interop.nim` |
| Python quickjs-ng usage | `examples/python_quickjs_compat.py` | `tests/test_python_binding.py` |
| C embedding | `examples/embed_c.c` | CI smoke build/run |

---

## 5. Remaining roadmap (deliberately deferred)

1. **Multiple contexts per runtime** (rquickjs model) — share interned strings and
   atoms across isolated globals. Current NimoJS has one context per runtime;
   isolation is achieved with one runtime per plugin/CodeMode call.
2. **Custom allocator / deterministic random source** (`JS_NewRuntime3`) —
   exposed in C API but not yet in Nim `Options`.
3. **GC tracing for native host objects** holding JS references (`JSClassGCMark`) —
   native opaque data is supported; keeping `JsValue` fields inside host objects
   in cycles needs an explicit mark hook.
4. **Promise instrumentation hook** (`JS_SetPromiseHook`) and deeper async
   scheduling integration (host `Future` adapters for promises).
5. **TSX/JSX and decorators** — current TS support is type-stripping for
   erasable TypeScript syntax (matching Node's type stripping and `moejs`).
6. **Source maps** for stripped TypeScript (line numbers are preserved today).
7. **WASM / snapshotting** (quickjs-wasi direction) — out of scope for the
   native embedding runtime.
8. **PluginHost async tool bridge polish** — CodeMode already supports
   `asyncTool`/`futureTool`; plugin tools still use `newPromise` + `EventLoop.post`.

---

## 6. References

- QuickJS-NG — <https://github.com/quickjs-ng/quickjs> · <https://quickjs-ng.github.io/quickjs/>
- QuickJS-NG projects page — <https://quickjs-ng.github.io/quickjs/projects/>
- rquickjs — <https://github.com/DelSkayn/rquickjs>
- quickjs-rusty — <https://github.com/Icemic/quickjs-rusty>
- quickjs_es_runtime — <https://github.com/HiRoFa/quickjs_es_runtime>
- quickjs-go — <https://github.com/buke/quickjs-go>
- go-quickjs-wasi-reactor — <https://github.com/aperturerobotics/go-quickjs-wasi-reactor>
- Python quickjs-ng — <https://github.com/genotrance/quickjs-ng>
- quickjs.ml — <https://github.com/ml-in-barcelona/quickjs.ml>
- quickjs.rb — <https://github.com/hmsk/quickjs.rb>
- quickjs-cpp — <https://github.com/qr243vbi/quickjs-cpp>
- txiki.js — <https://github.com/saghul/txiki.js>
- llrt — <https://github.com/awslabs/llrt>
- quickjs-wasi — <https://github.com/vercel-labs/quickjs-wasi>
