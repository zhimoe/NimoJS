# NimoJS Examples

Run Nim examples from the repository root (default collector, or add
`--mm:orc` / `--mm:yrc`):

```sh
nim c -r examples/basic_eval.nim
```

Python/C examples require the shared library first:

```sh
nimble build_lib
python3 examples/python_demo.py
python3 examples/python_quickjs_compat.py
cc -Iinclude examples/embed_c.c -L. -lnimojs -Wl,-rpath,"$PWD" -o embed_c && ./embed_c
```

| File | What it demonstrates | Mirrors pattern from |
|---|---|---|
| [basic_eval.nim](basic_eval.nim) | Eval, host functions, JSON interop | Common embedding quickstart |
| [ts_plugin_pool.nim](ts_plugin_pool.nim) | `compileTS`, `Hook`, `RuntimePool`, `unmarshal`, timeout `interrupt` | moejs-style plugin runtime |
| [modules_and_node_fs.nim](modules_and_node_fs.nim) | ES module graph + sandboxed `node:fs`/`buffer`/`path` | Node-style sandbox |
| [webapi_and_eventloop.nim](webapi_and_eventloop.nim) | `EventLoop`, `console`, `URL`, `fetch` policy | Web API embeds (txiki.js style) |
| [pi_plugin_demo.nim](pi_plugin_demo.nim) | Pi-style TypeScript extension host | Pi extensions |
| [codemode.nim](codemode.nim) | CodeMode sync/async/Future tools, logs, metrics | LLM tool orchestration |
| [host_classes.nim](host_classes.nim) | Host classes, constructors, methods, finalizers | quickjs-go `ClassBuilder`, rquickjs classes |
| [bytecode.nim](bytecode.nim) | Script + module bytecode across runtimes | quickjs-go/Python/Ruby bytecode |
| [typed_arrays_bigint.nim](typed_arrays_bigint.nim) | Binary data, BigInt, Symbol, descriptors, prototypes | quickjs-go marshaling, quickjs-rusty conversions |
| [async_promises.nim](async_promises.nim) | Promises, host-settled promises, timers, rejection tracking | rquickjs/Go/Python async examples |
| [file_modules.nim](file_modules.nim) | Sandboxed disk module loader (`nimojs/loader`) | quickjs-go `LoadModuleFile`, Python/Ruby module loaders |
| [errors_and_stats.nim](errors_and_stats.nim) | Structured errors, `thrown`, limits, memory usage, GC | Ruby `memory_usage`/`poisoned?` inspection |
| [python_demo.py](python_demo.py) | Python `ctypes` binding: TS modules, interrupts, WebAPI | Python embedding |
| [python_quickjs_compat.py](python_quickjs_compat.py) | `Context`/`get`/`add_callable`/bytecode/`Function` workflow | Python `quickjs-ng` package |
| [embed_c.c](embed_c.c) | C ABI: eval, host callback, TS module, bytecode | C embedding |

See also:

- [docs/guide.md](../docs/guide.md) — narrative developer guide
- [docs/api.md](../docs/api.md) — complete API reference
- [docs/embedding.md](../docs/embedding.md) — C ABI + Python/Go/Rust embedding
- [docs/ecosystem.md](../docs/ecosystem.md) — survey of QuickJS-NG bindings
