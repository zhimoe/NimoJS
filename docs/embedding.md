# Embedding NimoJS from Other Languages

NimoJS compiles to a native shared library (`libnimojs.dylib` / `libnimojs.so` /
`nimojs.dll`) exposing a stable C ABI ([include/nimojs.h](../include/nimojs.h)).
The bundled Python binding ([bindings/python/nimojs.py](../bindings/python/nimojs.py))
uses only `ctypes`, so it has zero third-party dependencies.

```sh
nimble build_lib
python3 examples/python_demo.py
python3 examples/python_quickjs_compat.py
python3 tests/test_python_binding.py
```

---

## 1. C ABI rules

### 1.1 Handles and ownership

- `NimoHandle` is an `int64_t`; `0` means failure/invalid handle.
- Every string returned by the library is owned by the caller and must be freed
  with `nimojs_free_string` (`nimojs_module_name`, `nimojs_module_exports_json`,
  `nimojs_runtime_eval_json`, `nimojs_last_error`, …).
- `nimojs_compile_bytecode` returns a buffer freed with `nimojs_free_bytes`.
- `nimojs_version` / `nimojs_quickjs_version` / `nimojs_last_error_name` return
  static or thread-local strings: **do not free**. `nimojs_last_error_name` is
  valid until the next ABI call on the same thread.
- Host callbacks receive `args_json` (JSON array of arguments) and return `1`
  with `*result_json` (JSON text, or `NULL` for `undefined`) or `0` with
  `*error_message` (thrown to JS as an `Error`). Both out-strings must be
  allocated with `nimojs_alloc_string`; the library frees them after copying.

### 1.2 Error handling

On failure functions return `NULL`/`0`; retrieve:

```c
char *msg = nimojs_last_error();
const char *kind = nimojs_last_error_name(); /* "TypeError", "SyntaxError",
                                                "InterruptedError",
                                                "MemoryLimitError", ... */
```

Error state is thread-local, matching the thread that made the failing call.

### 1.3 Threading

- A `NimoHandle` runtime is **single-threaded**: create, use and free it from
  one thread at a time.
- `nimojs_runtime_interrupt(rt, reason)` and `nimojs_runtime_clear_interrupt(rt)`
  are safe from any thread; interrupting a freed handle is a no-op.
- Separate runtimes may live on separate threads. `nimble build_lib` compiles
  with `-d:useMalloc` so many foreign threads creating runtimes concurrently do
  not livelock.
- On Windows with a MinGW-built DLL, put the MinGW runtime directory in
  `NIMOJS_DLL_DIRS` (and/or `PATH`) before loading, or build with
  `NIMOJS_CC=vcc nimble build_lib`.

### 1.4 API overview

| Group | Functions |
|---|---|
| Init/info | `nimojs_init`, `nimojs_version`, `nimojs_quickjs_version`, `nimojs_free_string`, `nimojs_free_bytes`, `nimojs_alloc_string`, `nimojs_last_error`, `nimojs_last_error_name` |
| Runtime | `nimojs_runtime_new`, `nimojs_runtime_new_ex`, `nimojs_runtime_free`, `nimojs_runtime_install_webapi`, `nimojs_runtime_set_memory_limit`, `nimojs_runtime_set_timeout_ms`, `nimojs_runtime_set_max_stack_size`, `nimojs_runtime_gc`, `nimojs_runtime_stats_json`, `nimojs_runtime_interrupt`, `nimojs_runtime_clear_interrupt` |
| Scripts/bytecode | `nimojs_runtime_eval_json`, `nimojs_runtime_eval_script_json` (TS + strict), `nimojs_compile_bytecode`, `nimojs_runtime_eval_bytecode_json` |
| Modules | `nimojs_compile` (JS/TS), `nimojs_module_free`, `nimojs_module_name`, `nimojs_module_exports_json`, `nimojs_runtime_load`, `nimojs_runtime_call_json`, `nimojs_runtime_call_export_json`, `nimojs_runtime_get_export_json` |
| Globals/host | `nimojs_runtime_get_global_json`, `nimojs_runtime_set_global_json`, `nimojs_runtime_call_global_json`, `nimojs_runtime_set_function` |

`NimoRuntimeOptions` fields: `memory_limit_bytes`, `mutable_intrinsics`,
`disable_dynamic_code`, `timeout_ms`, `max_stack_bytes`, `gc_threshold_bytes`.

---

## 2. C example

Full runnable source: [examples/embed_c.c](../examples/embed_c.c).

```sh
cc -Iinclude examples/embed_c.c -L. -lnimojs -Wl,-rpath,. -o embed_c   # macOS
./embed_c
# Linux: -Wl,-rpath,'$ORIGIN'
```

```c
nimojs_init();
NimoRuntimeOptions opts = {0};
opts.memory_limit_bytes = 8 * 1024 * 1024;
opts.timeout_ms = 2000;
NimoHandle rt = nimojs_runtime_new_ex(&opts);

char *json = nimojs_runtime_eval_json(rt, "1 + 2 * 3", "demo.js");
if (json) { printf("%s\n", json); nimojs_free_string(json); }

NimoHandle mod = nimojs_compile("calc.ts",
  "export function mul(a: number, b: number): number { return a * b; }", 1);
nimojs_runtime_load(rt, mod);
char *res = nimojs_runtime_call_json(rt, "mul", "[6,7]");

size_t len = 0;
unsigned char *bc = nimojs_compile_bytecode(rt, "bc.js", "21 * 2;", 0, &len);
/* run bc in another runtime, then nimojs_free_bytes(bc) */
```

---

## 3. Python binding

```python
from nimojs import Runtime, NimoJSError

with Runtime(memory_limit=8 * 1024 * 1024, timeout_ms=2000, webapi=True) as rt:
    print(rt.eval("1 + 2 * 3"))                       # 7
    print(rt.eval("const x: number = 21; x * 2", typescript=True))  # 42

    rt.add_callable("py_add", lambda a, b: a + b)
    print(rt.eval("py_add(20, 22)"))                  # 42

    rt.eval("function add(a, b) { return a + b; }")
    add = rt.get("add")                               # callable proxy
    print(add(3, 4))                                  # 7

    with rt.compile("m.ts",
        "export function mul(a: number, b: number): number { return a * b; }",
        typescript=True) as mod:
        rt.load(mod)
        print(mod.name, mod.exports, rt.call("mul", 6, 7), mod.call("mul", 2, 3))

    bc = rt.compile_bytecode("function f(){ return 7; } f()")
    with Runtime() as rt2:
        print(rt2.eval_bytecode(bc))                  # 7

    rt.set_memory_limit(4 * 1024 * 1024)
    rt.set_time_limit(2)          # seconds -> timeout_ms
    rt.set_max_stack_size(512 * 1024)
    print(rt.stats()["allocBytes"])

# Thread-safe function wrapper (worker thread owns the runtime)
from nimojs import Function
with Function("mul", "function mul(a, b) { return a * b; }") as f:
    print(f(6, 7))                                    # 42
```

Key behaviors:

- Results cross the boundary as JSON (`None` ↔ `null`, `list`/`dict` ↔
  arrays/objects). Non-JSON values (functions, `undefined`, `BigInt`) become
  `None` when converted, matching `JSON.stringify`.
- `NimoJSError.name` contains the structured error kind (`TypeError`,
  `SyntaxError`, `InterruptedError`, `MemoryLimitError`, …).
- `rt.interrupt(reason)` is safe from any Python thread; `rt.clear_interrupt()`
  resets the flag before reuse.
- `Runtime.compile_bytecode(source, name=..., typescript=...)` accepts classic
  scripts and type-stripped TypeScript; bytecode is bound to the QuickJS-NG
  build/architecture and must only come from trusted input.
- Multiple modules may be loaded; pass `module_name=` to `call()`/`get_export()`
  or use `Module.call()`.

### 3.1 Coming from the `quickjs` / `quickjs-ng` Python package

| `quickjs` package | NimoJS binding |
|---|---|
| `quickjs.Context()` | `nimojs.Context()` (alias of `Runtime`) |
| `ctx.eval(code)` | `ctx.eval(code)` (JSON-decoded Python values) |
| `ctx.get("add")` | `ctx.get("add")` (callable proxy; dotted paths work) |
| `ctx.add_callable("name", fn)` | `ctx.add_callable("name", fn, length=...)` |
| `ctx.compile(code)` / `eval_bytecode` | `compile_bytecode(source, name="<bytecode>")` / `eval_bytecode(data)` |
| `ctx.set_memory_limit(n)` | `set_memory_limit(n)` |
| `ctx.set_time_limit(seconds)` | `set_time_limit(seconds)` |
| `ctx.set_max_stack_size(n)` | `set_max_stack_size(n)` |
| `quickjs.Function(name, code)` | `nimojs.Function(name, code)` |
| — | Extras: TypeScript, ES modules, `stats()`, structured `.name`, C-parity `eval_script` |

Differences: JS objects are returned as Python dicts/lists, not live proxy
objects; use `Runtime` for module APIs rather than `get()` on arbitrary objects.

---

## 4. Other FFI hosts

### Go (cgo)

```go
/*
#cgo CFLAGS: -Iinclude
#cgo LDFLAGS: -L. -lnimojs
#include <stdlib.h>
#include "nimojs.h"
*/
import "C"

rt := C.nimojs_runtime_new(8*1024*1024, 0, 0)
defer C.nimojs_runtime_free(rt)
code := C.CString("1 + 2 * 3")
defer C.free(unsafe.Pointer(code))
res := C.nimojs_runtime_eval_json(rt, code, nil)
// copy C.GoString(res) into Go memory, then C.nimojs_free_string(res)
```

Keep the Go goroutine that owns a runtime pinned (`runtime.LockOSThread`) if you
rely on thread affinity; `nimojs_runtime_interrupt` is callable from any
goroutine. Set `CGO_LDFLAGS`/`LD_LIBRARY_PATH` (or an rpath) for the shared
library.

### Rust (FFI)

```rust
#[repr(C)]
struct NimoRuntimeOptions {
    memory_limit_bytes: i64,
    mutable_intrinsics: i32,
    disable_dynamic_code: i32,
    timeout_ms: i64,
    max_stack_bytes: i64,
    gc_threshold_bytes: i64,
}
#[link(name = "nimojs")]
extern "C" {
    fn nimojs_init();
    fn nimojs_runtime_new_ex(opts: *const NimoRuntimeOptions) -> i64;
    fn nimojs_runtime_eval_json(rt: i64, code: *const i8, name: *const i8) -> *mut i8;
    fn nimojs_free_string(s: *mut i8);
    fn nimojs_runtime_free(rt: i64);
}
```

Link with `-L. -lnimojs` (and `-Wl,-rpath,.` for local runs). A higher-level
crate can wrap the JSON-oriented ABI similarly to `rquickjs`, or bind directly
to the Nim API for compile-time embedding.

### C++ / other languages

The header is C99 and `extern "C"` guarded, so C++, Zig, D, and any language
with C FFI can call it directly. Ownership rules are identical: free returned
strings with `nimojs_free_string`, one thread per runtime, callbacks allocate
strings with `nimojs_alloc_string`.
