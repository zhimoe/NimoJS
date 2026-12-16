# Contributing to NimoJS

Thanks for helping improve NimoJS! This project aims to be a reliable,
embedding-friendly Nim runtime for QuickJS-NG with strong sandboxing,
resource limits and cross-language interop.

## Getting started

- Nim **2.4.0+** (`nim --version`). No third-party Nim packages are required;
  QuickJS-NG is vendored under `src/nimojs/qjs/quickjs-ng/`.
- Python 3.9+ is only needed for the FFI binding tests (`nimble test_python`).
- A C compiler (`cc`/`clang`/`gcc`/MSVC) is needed for the shared library and C
  example.

```sh
git clone https://github.com/zhimoe/NimoJS
cd NimoJS

nimble test          # full suite under yrc and orc
nimble test_refc     # full suite under refc
nimble test_leaks    # QuickJS ENABLE_DUMPS leak assertion (yrc + orc)
nimble test_python   # build shared library + Python binding tests
nimble test_examples # compile and run the Nim examples
```

## Project layout

```
src/nimojs.nim              public Nim API re-exports + NimoJsVersion
src/nimojs/core/            types, values, runtime, modules, JSON, pool, errors
src/nimojs/qjs/             vendored QuickJS-NG + quickjs.nim FFI + qjs_bridge.c
src/nimojs/syntax/ + ts/    pure-Nim JS/TS parser and type stripper
src/nimojs/eventloop/       timers + thread-safe post()
src/nimojs/webapi/          console, URL, fetch policy, streams, crypto...
src/nimojs/node/            sandboxed node:fs/buffer/path/process
src/nimojs/codemode.nim     sandboxed async tool orchestration
src/nimojs/plugin/          Pi/moejs plugin host
src/nimojs/loader.nim       opt-in sandboxed file module loader
src/nimojs/ffi/capi.nim     C ABI implementation
include/nimojs.h            stable C header
bindings/python/nimojs.py   zero-dependency ctypes Python binding
tests/                      Nim + Python + C ABI regression tests
examples/                   runnable examples (see examples/README.md)
docs/                       guide, API reference, embedding, ecosystem survey
```

## Guidelines

### Adding or changing Nim APIs

- Public procs live in `src/nimojs/core/*` (re-exported by `src/nimojs.nim`)
  or a dedicated optional module (like `nimojs/loader`) when they need OS/FFI
  access. New public symbols should have doc comments.
- Update [docs/api.md](docs/api.md) and, when useful, [docs/guide.md](docs/guide.md)
  and README.
- Add tests under `tests/` and import the file from `tests/test_all.nim`.
- If you bind new raw QuickJS APIs (`RawJSValue`), also extend
  `tests/check_leaks.nim` with a block that closes the runtime with
  `JS_ABORT_ON_LEAKS` so leaks are caught.

### Memory & lifetime rules

- `JsValue` is reference-counted JS value wrapped by a Nim `ref` tracked in a
  per-runtime live list. Never store `JsValue` inside `RuntimeObj` directly
  (use `RawJSValue` and free manually) to avoid `Runtime <-> JsValue` cycles.
- All code paths that consume a raw `JSValue` must follow QuickJS ownership
  rules. `wrapOwned` takes ownership; `wrapDup` duplicates.
- `Runtime.close()` detaches live values and runs `JS_FreeRuntime`. Host-class
  finalizers run during `JS_FreeRuntime`; keep the finalizer table alive until
  after it returns.
- New runtime-level raw resources (module namespaces, synthetic modules) must
  be freed in `close()` before `JS_FreeContext`.
- QuickJS C functions run under `Deadline`/interrupt handling; native callbacks
  must not let Nim exceptions escape the C boundary (the dispatcher maps
  `JsException`/`CatchableError` to JS errors).

### Threading & sandbox invariants

- A `Runtime` is single-threaded. Do not add shared mutable state without locks.
  `interrupt()` and `EventLoop.post()` are the only cross-thread entry points.
- Preserve default sandbox posture: frozen intrinsics, no ambient network
  (`fetch` requires a handler/allowUrl), no ambient filesystem (node/loader
  paths canonicalized inside `rootDir`, symlink/Windows-device checks intact).
- Limits (`memoryLimit`, `maxStackBytes`, `timeoutMs`) must be enforced for all
  entry points that execute JS (`eval`, `load`, `call`, bytecode eval).
- Keep the TS stripper line-preserving; unsupported runtime-affecting TS
  constructs must raise `SyntaxError` with accurate positions.

### C ABI & Python binding

- Header changes in `include/nimojs.h` must stay in sync with `capi.nim`.
  Keep existing function signatures stable; add new functions instead.
- Document ownership for every returned pointer: callers free with
  `nimojs_free_string` / `nimojs_free_bytes`; host callbacks allocate with
  `nimojs_alloc_string`; version/error-name strings are borrowed.
- Keep Python wrapper zero-dependency (`ctypes` only) and update both
  `tests/test_python_binding.py` and `tests/check_ffi_threads.py` when touching
  threading or lifecycle code.
- New C ABI features should be smoke-tested from `examples/embed_c.c` when
  practical.

### Documentation & examples

- Keep `README.md`, `docs/api.md`, `docs/guide.md`, `docs/embedding.md` and
  `examples/README.md` in sync with behavior.
- Examples should be runnable from the repo root and print meaningful output.
- When adding a capability inspired by another binding, note it in
  `docs/ecosystem.md` and, if relevant, add the example mapping.

## Pull request checklist

- [ ] `nimble test`, `nimble test_refc`, `nimble test_leaks` pass.
- [ ] `nimble test_python` passes if the FFI/Python layer changed.
- [ ] New public API covered by tests and docs.
- [ ] No new untracked binaries (build outputs are ignored by `.gitignore`).
- [ ] Commit messages follow conventional prefixes (`feat:`, `fix:`, `docs:`,
      `test:`, `ci:`).

By contributing, you agree that your contributions are licensed under the
Apache License 2.0.
