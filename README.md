# NimoJS

**NimoJS** is a pure-Nim JavaScript & TypeScript runtime designed for embedding sandboxed JS/TS plugins inside Nim applications (such as `niya`), inspired by the architecture and API of [MoeForge/moejs](https://github.com/MoeForge/moejs).

## Features

- **Pure Nim (Zero C / CGO dependencies)**: Works with Nim 2.4+ (`--mm:yrc` and `--mm:orc`, `--threads:on`).
- **Modern ECMAScript**:
  - ES Modules: `import`, `export`, re-exports, `export *`, live bindings, circular dependencies, `import.meta`, dynamic `import()`, top-level `await`.
  - Classes: `extends`, `super()`, `super.prop`, public & static fields, private fields/methods `#x`, `#x in obj`, getters/setters, `static {}` blocks.
  - Language: destructuring, spread/rest, optional chaining `?.`, nullish coalescing `??`, logical assignment (`&&=`, `||=`, `??=`), generators (`function*`, `yield`, `yield*`), `async`/`await`, `for-await-of`, `Proxy`, `Reflect`, `BigInt`, `Symbol`, V8-style error stack traces.
  - Standard Library: `Object` (incl. `groupBy`, `hasOwn`, `fromEntries`), `Array` (incl. `toSorted`, `toReversed`, `toSpliced`, `with`, `at`, `findLast`, `flat`, `flatMap`, `fromAsync`), `String`, `Number`, `Math` (incl. `sumPrecise`), `RegExp` (flags `g/i/m/s/u/y/d`, named captures, lookahead/lookbehind, backreferences), `Map`, `Set` (incl. ES2025 `union`/`intersection`/`difference`/`symmetricDifference`/`isSubsetOf`/`isSupersetOf`/`isDisjointFrom`), `WeakMap`, `WeakSet`, `WeakRef`, `JSON` (reviver, replacer, cycle & depth checks), `ArrayBuffer` (resizable & `transfer`), `DataView`, TypedArrays (incl. `Float16Array`, `BigInt64Array`, `toBase64`/`fromBase64`/`toHex`/`fromHex`), `TextEncoder`/`TextDecoder`, `Date`, `Intl`, `structuredClone`, `atob`/`btoa`, `Error.isError`, `AggregateError`.
- **TypeScript Type-Stripping (`compileTS` / `compileFunctionTS`)**:
  - Erases type annotations, `interface`, `type` aliases, generics, `as`, `satisfies`, `import type`, `export type` directly in the parser.
  - Rejects runtime-affecting TypeScript (`enum`, constructor parameter properties, `namespace`, `import =`, `export =`) with `SyntaxError`.
- **Plugin Isolation & Resource Controls**:
  - Frozen intrinsics by default (opt-in `mutableIntrinsics: true`).
  - Thread-safe `interrupt(reason)` to stop infinite loops from another thread.
  - `Options.memoryLimit` accounting and runtime `Stats`.
  - `Options.disableDynamicCode` & `Options.maxDynamicSource` for `eval` / `new Function`.
  - `RuntimePool` for concurrent plugin execution.
  - `parseJSON` / `parseJSONString` / `appendJSON` / `unmarshal(val, MyStruct, DecodeOptions)` host interop.
- **Event Loop (`nimojs/eventloop/eventloop`)**: `setTimeout`, `setInterval`, `setImmediate`, `clear*`, and thread-safe `post()` for settling host promises from worker threads.
- **Web APIs (`nimojs/webapi/webapi`)**: `console` (host sink), `URL`, `URLSearchParams`, `Headers`, `Request`, `Response`, `fetch` (host `fetchHandler` + `allowUrl` policy + abort + memory accounting), `AbortController`/`AbortSignal`, `ReadableStream`/`WritableStream`/`TransformStream`, `performance`, `crypto`.
- **Sandboxed Node.js Modules (`nimojs/node/node`)**: `node:fs`, `node:fs/promises`, `node:buffer`, `node:path` strictly confined to `rootDir` (blocks `..` and symlink escapes), read-only by default (`EROFS`), host `allowHook`, memory accounting, and Node-compatible error codes (`ENOENT`, `EACCES`, `EEXIST`, `EISDIR`, `ENOTDIR`, `EROFS`).

## Installation (Nimble)

Add NimoJS to your `.nimble` file:

```nim
requires "https://github.com/zhimoe/NimoJS >= 0.1.0"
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

## Running Tests

```sh
nimble test
```

## Documentation & Examples

- [Developer Guide](docs/guide.md) — architecture, modules, pools, sandboxing, WebAPIs, Node.js FS, and FFI
- [API Reference](docs/api.md) — complete public API summary
- Examples:
  - [examples/basic_eval.nim](examples/basic_eval.nim) — JS evaluation, host functions, JSON interop
  - [examples/ts_plugin_pool.nim](examples/ts_plugin_pool.nim) — TypeScript `compileTS`, `Hook`, `RuntimePool`, `unmarshal`, timeout `interrupt`
  - [examples/modules_and_node_fs.nim](examples/modules_and_node_fs.nim) — ES module linking + sandboxed `node:fs` / `node:buffer` / `node:path`
  - [examples/webapi_and_eventloop.nim](examples/webapi_and_eventloop.nim) — `EventLoop`, `console`, `URL`, `fetch` policy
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
