# Changelog

All notable changes to NimoJS are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

## [0.3.0] - 2026-12-15

### Added

- **Host classes / native objects**: `defineHostClass`, `newHostObject`,
  `hostData`, `newHostConstructor` with opaque native pointers, constructible
  JS functions, `instanceof` wiring and finalizers.
- **Bytecode**: `compileBytecode`, `evalBytecode`, `compileModuleBytecode`,
  `loadModuleBytecode` for scripts and JS/TS modules, reusable across runtimes.
- **Multi-module runtimes**: `load()` accepts multiple modules; per-module
  namespaces via `moduleNamespace`, `exportVal(module, name)`; `Hook` remembers
  its module name; `evalModule` helper.
- **Sandboxed file loader** (`nimojs/loader`): `compileFile`, `fileResolver`,
  `loadModuleFile`, `evalFile` with root confinement against `..` and symlink
  escapes.
- **Value interop**: `jsBigInt`/`bigIntVal`/`int64ExtVal`, `jsSymbol`,
  `jsDate`, `jsBytes`/`jsArrayBuffer`/`bytesVal`, `typedArrayType`,
  `isBigInt`/`isSymbol`/`isError`/`isArrayBuffer`/`isTypedArray`,
  `newJsObject(proto/fields)`, `newJsArray(items)`, `keys`, `ownKeys`,
  `getOwnPropertyNames`, `arrayValues`, `defineProperty`, `defineAccessor`,
  `freeze`, `getPrototype`, `setPrototype`, `instanceOf`, `strictEqual`,
  `sameValue`, `callMethod`.
- **Runtime controls & introspection**: `evalWith(strict/async)`,
  `Options.gcThreshold`, `setMemoryLimit`, `setTimeoutMs`, `setMaxStackBytes`,
  `gcThreshold`/`setGCThreshold`, `memoryUsage`, `runGC`, `quickjsVersion`,
  `NimoJsVersion`.
- **Promises**: `newSettledPromise`, `markPromiseHandled`.
- **Errors & JSON**: `JsException.thrown`, pretty `appendJSON`/`toJson`
  (`indent`), `marshal` via `std/jsonutils`, `unmarshal` enforces `maxDepth`,
  primitive `setGlobal` overloads and `getGlobal`.
- **C ABI**: `nimojs_runtime_new_ex`, in-place limit setters, GC/stats JSON,
  TS/strict script eval, script bytecode compile/eval, module name/exports,
  module-specific call/export APIs, global get/set/call (dotted paths),
  JSON host callbacks, version strings, structured error names.
- **Python binding**: `Context` alias, `get` callable proxy, `add_callable`,
  bytecode, TS/strict eval, multi-module calls, globals, limit setters, `gc`,
  `stats`, `NimoJSError.name`, and a thread-safe `Function` worker helper.
- **Examples & tests**: host classes, bytecode, typed arrays/BigInt, async
  promises, file loader, errors/stats, Python quickjs-ng compatibility, C
  embedding; new Nim interop/loader tests and Python binding test suite.
- **Docs**: `docs/ecosystem.md` (QuickJS-NG bindings survey and feature
  matrix), `docs/embedding.md` (C ABI, Python, Go/Rust), `examples/README.md`,
  `CONTRIBUTING.md`, `SECURITY.md`, `CHANGELOG.md`.
- CI now runs the Python binding tests and the C embedding example.

### Changed

- `Runtime.load()` may be called multiple times on the same runtime.
- `nimojs_runtime_interrupt` now preserves the supplied interrupt reason.
- `JsException` grew a `thrown` field; `docs/api.md` corrected accordingly.
- Version bumped to 0.3.0; requires Nim >= 2.4.0.

### Fixed

- `DecodeOptions.maxDepth` is now enforced (previously reserved).
- Interrupt reasons passed through the C ABI are visible in
  `InterruptedError.reason` / Python error messages.

## [0.2.1] - 2026-12-12

- Baseline release: QuickJS-NG static core, TypeScript stripping, plugin host,
  CodeMode, Web APIs, sandboxed `node:*`, RuntimePool, leak assertions and
  Windows build/FFI support.
