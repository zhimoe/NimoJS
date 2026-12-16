# NimoJS 架构：现状、目标、计划与待修复

目标：为 Nim 编写的 `niya` agent 提供类似 Go `moejs` 的嵌入式 JS 运行时，解决两件事：
1. **CodeMode**：安全执行 LLM 现场生成的 JS，通过受控工具编排并返回结构化结果。
2. **生态插件**：兼容 Pi 风格扩展（`export default (pi) => {...}`）与 moejs 风格 Hook 插件，支持 JS/TS。

基线：v0.2.1（`7175e37`）。以下"现状"来自源码阅读，未运行测试。

---

## 1. 现状架构（已实现）

```text
src/nimojs.nim            公共 API 聚合层: 只 re-export core/*
src/nimojs/
  core/types.nim          核心类型 + JsValue 生命周期(=destroy/追踪/失效化)
  core/value.nim          JsValue 构造、谓词、属性访问
  core/exception.nim      QuickJS 异常到 NimoJS 错误层级的映射
  core/module.nim         compile*/link/导出内省
  core/runtime.nim        Runtime、原生回调、模块加载、eval/load/call、Promise
  core/json.nim           JSON 与宿主转换、setGlobal/unmarshal
  core/pool.nim           RuntimePool
  core/options.nim        codeModeOptions / pluginOptions
  core/js/*.js            内置初始化脚本(staticRead: 冻结、queueMicrotask、dynamic code)
  qjs/quickjs.nim         静态编译 QuickJS-NG + FFI
  qjs/qjs_bridge.c        JSValue 宏封装、中断标志回调、模块加载钩子
  qjs/quickjs-ng/         vendored 于 srcDir 内
  syntax/                 纯 Nim JS/TS lexer+parser (~3300行)
  ts/strip.nim            TS 类型擦除(保留行号)
  engine/errors.nim       错误层级
  eventloop/              setTimeout/Interval/Immediate、线程安全 post
  webapi/                 console/URL/Headers/Request/Response/fetch/Streams/TextEncoder/crypto...
  webapi/bootstrap.js     Web API 初始化脚本(staticRead)
  node/                   node:fs/buffer/path/process，限 rootDir，默认只读
  node/bootstrap.js       node 模块初始化脚本(staticRead)
  codemode.nim            CodeMode: async function 包装 + tools Proxy + ExecResult
  codemode_bootstrap.js   tools Proxy 初始化脚本(staticRead)
  plugin/                 Pi + moejs 插件宿主(PluginHost)
  ffi/capi.nim            C ABI(include/nimojs.h) + Python 绑定
```

依赖方向：`qjs` → `core/*` → `eventloop / webapi / node` → `codemode / plugin / ffi`；`nimojs.nim` 只负责聚合导出。

已有能力：内存上限（可选）、线程安全 `interrupt()`、默认冻结内置原型、`disableDynamicCode`/`maxDynamicSource`、fs 越界与符号链接拦截、`allowUrl`/`fetchHandler`、模块图 `link/Resolver/Importer`、`unmarshal[T]`。

## 2. 目标架构

```mermaid
flowchart TB
  Niya["niya agent"] --> CM["codemode (新)"]
  Niya --> PH["plugin host (Pi/moejs)"]
  CM --> RT["runtime core"]
  PH --> RT
  PH --> Ext["eventloop / webapi / node"]
  CM --> Ext
  RT --> QJS["qjs 绑定 + QuickJS-NG"]
  FFI["ffi / python"] --> RT
```

要点：
- **一个核心，两套策略**：CodeMode 与插件共用 `Runtime`，用两套默认 `Options` 区分信任级别，不另建 `JsSandbox`。

| 维度 | CodeMode | Plugin |
| :-- | :-- | :-- |
| 生命周期 | 每次任务新建，用完销毁 | 编译一次，`RuntimePool` 复用 |
| 信任 | 低 | 中 |
| 默认限额 | 16–32 MiB，3–10 s，禁动态代码 | 32–64 MiB，Hook 0.5–2 s |
| 权限 | 仅注入会话授权的 tools | 按插件 capability 开关 webapi/node/fetch |
| 失败 | 结构化错误回传 LLM 重试 | 销毁脏实例、熔断计数、超阈值禁用 |

- **core 内部拆分**：`value / runtime / module / pool / json / options`，`nimojs.nim` 仅 re-export。
- **资源护栏内建于 core**：deadline 超时、可配栈、`CanBlock=false`、内存默认值、日志上限。
- **`codemode` 模块**（新）：
  - `runCodeMode(code, tools, opts): ExecResult`
  - `ExecResult { ok, value: JsonNode, logs, errorKind, errorMessage(含 stack), metrics }`
  - 代码自动包成 async IIFE；注入 `tools` Proxy，宿主按名路由、二次校验参数。
  - 工具支持同步 handler 与异步（Future 或 `EventLoop.post`）并自动 resolve Promise。
- **插件宿主**：保持 Pi 写法为主；可选清单（capabilities/limits/hooks）；每插件独立 runtime 与限额、熔断计数。
- **平台**：Linux / macOS / Windows（MinGW、MSVC）CI。

## 3. 路线图（TODO Plan）

| 阶段 | 内容 | 验收 |
| :-- | :-- | :-- |
| **M1 护栏** | 修复 §4 的 P0 | 死循环/OOM/深递归/日志炸弹测试通过 |
| **M2 重构** | 拆分 `nimojs.nim`；JS 初始化脚本移到 `.js` + `staticRead`；`config.nims` 不再强制 `yrc` | API 不变，现有测试全绿，yrc/orc 双跑 |
| **M3 CodeMode** | `codemode.nim`、`ExecResult`、tools Proxy、async 工具桥 | 用例：顶层 await/return、工具调用、错误堆栈回传、超时 |
| **M4 插件治理** | 插件清单、per-plugin capability/限额、熔断与禁用、池熔断 | 恶意/超时插件被隔离，不影响宿主与其他插件 |
| **M5 平台与质量** | CI 矩阵、泄漏检测、FFI 线程安全、解析器策略 | 三平台 CI 绿；`DUMP_LEAKS` 零泄漏 |
| **M6 文档** | 更新 README / api / guide，写线程模型与权限模型 | 文档与代码一致 |

## 4. 待修复清单（Need Fix）

### P0 安全与正确性
- [x] 无内置超时：只有 `interruptFlag`。在 C 回调加 monotonic deadline，`Options.timeoutMs`，每次 `eval/call` 自动设置与清除。
- [x] `RuntimePool.release` 不区分脏实例：超时/OOM/异常的 runtime 应销毁，并加内存高水位检查。
- [x] 未调用 `JS_SetCanBlock(false)`，`Atomics.wait` 可阻塞宿主。
- [x] 栈上限硬编码 1 MiB：加 `Options.maxStackBytes`。
- [x] `memoryLimit` 默认 0（不限）：给不可信场景提供保守默认或预设（已加 `codeModeOptions()` / `pluginOptions()`）。
- [x] `capi.nim` 的 `gRuntimes/gModules/gNextHandle` 无锁，多线程有数据竞争。
- [x] `console` 无条数/字节上限（`WebApiOptions.maxConsoleEntries/maxConsoleBytes`）。
- [x] `JsValue`（ref）在 `Runtime.close()` 后或跨线程被释放有 use-after-free 风险，需集中追踪/失效化并加压力测试。

### P1 结构
- [x] `nimojs.nim` 859 行单文件，需拆分（已拆到 `core/{types,value,exception,module,runtime,json,pool,options}.nim`，顶层仅 re-export）。
- [x] 嵌入的 JS 字符串（冻结、queueMicrotask、dynamic code、webapi/node）散在 Nim 源码里（已移到 `.js` 并用 `staticRead` 加载）。
- [x] 纯 Nim 解析器 ~3300 行仅用于依赖/导出提取与 TS 擦除：评估结论是保留（TS 擦除必须用它；静态 import/export 元数据要在求值前交给 `link`/`Resolver`，QuickJS 模块 API 做不到保留行列的擦除）。已把 `test_syntax.nim` 扩成表驱动元数据/语法用例 + 确定性 fuzz（所有前缀 + 3000 次字节变异，带 stop 预算），并修复 fuzz 暴露的非法 UTF-8 越界、`export function` 重载签名残留 `export`、`export default interface`/`export default abstract class` 解析这三个问题。
- [x] `config.nims` 全局 `mm:yrc` 影响下游，应只对 tests 生效，并声明支持矩阵（已移除全局 yrc；`nimble test` 跑 yrc+orc，`test_refc` 覆盖 refc，README 声明三者均支持）。
- [x] `bindings/python/__pycache__` 不应入库（当前无跟踪文件，`.gitignore` 已覆盖）。

### P2 平台与测试
- [x] CI 仅 ubuntu：补 macOS、Windows（`ci.yml` 使用 ubuntu/macos/windows 矩阵，跑 yrc+orc、refc、泄漏断言和 FFI 构建；Unix 与 Windows MinGW 运行线程 FFI 检查。另加 `windows-latest (MSVC)` job，用 `NIMOJS_CC=vcc` 跑 orc+refc、DLL 构建和 FFI 检查；Nim 2.4.2 的 yrc 运行时（`system/seqs_v2.nim`）在 `someVcc` 分支缺 `atomicFetchAdd`，MSVC 下不编译 yrc，yrc 由 MinGW job 覆盖）。
- [x] `qjs/quickjs.nim` 无 MSVC/MinGW 编译与链接分支（MSVC 用 `/I`、`/std:c11`、`/D_CRT_SECURE_NO_WARNINGS` 与 `kernel32.lib`；MinGW 用 `-I`、`-lkernel32`。CI 的 Windows job 使用 MinGW，另加 `windows-latest (MSVC)` job 通过 `NIMOJS_CC=vcc` 跑同一套任务；两者均待首次实跑确认）。
- [x] 启用 `JS_SetDumpFlags(JS_DUMP_LEAKS)` 做泄漏断言（`-d:nimojsDumpLeaks` 打开 `ENABLE_DUMPS`；`nimble test_leaks` 在关闭每个 runtime 前设置 `JS_ABORT_ON_LEAKS`，泄漏即 abort；已用故意泄漏的 raw JSValue 做阳性对照）。
- [x] 缺测试：超时、OOM、深递归、池污染、并发池、FFI 多线程（已补 OOM 与池污染；并发池在 yrc 下跑 4 线程 acquire/release；FFI 多线程由 `tests/check_ffi_threads.py` 覆盖）。
- [x] README/api 补 `Options` 全字段、线程模型（Runtime 非线程安全；仅 `interrupt()` 与 `EventLoop.post` 可跨线程）、node/fetch 权限模型（`docs/api.md` 增加 Runtime Options / Threading Model / Sandbox & Permission Model，README 增加摘要）。

### P3 功能缺口
- [x] CodeMode（见 §2）：已实现 `nimojs/codemode` 的 `runCodeMode`、`ExecResult`、`logs/metrics`、`tools` Proxy、同步/异步/Future 工具、顶层 `await`/`return`、总超时/工具超时/OOM、错误栈回映射；测试覆盖 `tests/test_codemode.nim`。
- [x] 插件清单与 per-plugin capability：`PluginManifest` 声明 webapi/node/event-loop、hook 白名单、内存/栈/超时限额与熔断；refc/orc/yrc 下每个插件独立 runtime，工具/命令/事件按 owner 路由，超时/OOM 只禁用违规插件。
- [ ] 异步工具桥（CodeMode 已提供 `asyncTool`/`futureTool`；PluginHost 的插件工具仍需手工 `newPromise` + `post`）。

## 5. 设计决策记录
- 以当前代码为基础演进，不按早期 GPT 设计稿重写：现有 Pi 兼容、TS、模块图、node/webapi 已满足"生态插件"目标。
- 旧稿中保留采纳的思想：资源护栏、池熔断、`ExecResult` 结构化反馈、tools 桥、async IIFE 包装。
- 放弃的旧稿设计：`JsSandbox` 专用类型、强制 `plugin.json`、强制 `--mm:orc`、chronos 依赖、`vendor/` 目录布局。
- 内存管理：库支持 `refc` / `orc` / `yrc`；`nimble test` 固定跑 yrc+orc，`test_refc` 覆盖默认收集器。FFI 共享库单独使用 `--mm:orc -d:useMalloc`，以避开 Nim 线程本地分配器在多外语线程下的活锁。
- 保留纯 Nim 解析器做 TS 擦除与模块元数据提取：QuickJS 模块 API 只能在校验/链接时报告依赖，无法做保留行列的类型擦除；静态 import/export 列表需要在求值前提供给 `link`/`Resolver`。解析器按“合法输入必须接受、非法输入只抛 `SyntaxError`、绝不越界”约束，`tests/test_syntax.nim` 用前缀/字节变异 fuzz 守住这条线。
- 并发模型：`Runtime` 本身单线程；`RuntimePool` 的跨线程复用只用 yrc（线程安全的循环回收）。refc 不能跨线程移动 Nim ref；orc 的循环根 `roots` 是 `threadvar`，但 `rootIdx` 存在对象上，若一个 cyclic ref 在线程 A 注册、在线程 B 释放最后一个引用，`unregisterCycle` 会拿 B 的 roots 去索引 A 写入的 `rootIdx`，读写越界并 SIGSEGV。最小复现：主线程把同一 cyclic 对象放进 Table 后 `clear()`（非最后引用，注册到主线程 roots），工作线程对持有最后引用的 seq `setLen(0)`（在 worker 的 roots 上 unregister）→ 崩溃；该线程模型用 yrc 不会崩。池把 runtime 交给另一个线程复用前调用 `JS_UpdateStackTop`，否则 QuickJS 会拿创建线程的栈顶做溢出检查并误报 `RangeError`。
- 泄漏诊断默认编译掉；`-d:nimojsDumpLeaks` 打开 QuickJS `ENABLE_DUMPS`，`JS_ABORT_ON_LEAKS` 让 CI 在对象/字符串/atom/内存泄漏时直接失败。
- CodeMode：用 `compileFunction(async: true)` 包装用户代码（等价 async IIFE），前置 `"use strict";`；包装前缀占 3 行，语法/运行时栈把 `<codemode>:N` 回映射到用户行，并过滤 `<init>` / `<codemode-init>` / native 帧。
- CodeMode 工具面：`tools` Proxy 只枚举已知名字；宿主按名路由并复核 JSON 参数大小、JSON 可序列化与结果大小。同步 handler 返回 `JsonNode`；async handler 通过 `ToolContext.resolve/reject` 从任意线程经 `EventLoop.post` 回投；Future adapter 处理已完成 Future，并为 pending Future 挂回调。
- CodeMode 每次调用新建 runtime，默认使用 `codeModeOptions()`；`execTimeoutMs` 会收紧 `runtime.timeoutMs`，工具超时、总超时、无进展分别返回结构化错误。
- 宿主错误名：冻结 `Error.prototype` 后 `name` 不可写，`JS_SetPropertyStr` 会静默失败；改用 `JS_DefinePropertyValueStr` 定义自有属性，`ToolError` / `RangeError` 等名称在 JS 侧可见。
- JsValue 生命周期：每个 runtime 用一块手工分配的 sentinel + 双向链表记录存活值；析构器只操作链表节点和节点内的 `JSRuntime` 指针，不读取可能已被 yrc 同批回收的 `RuntimeObj`。`detachLiveValues` 在锁内不做 Nim 分配或 ref 赋值（refc 会同步回收，析构器可能重入同一把锁）。
- Runtime 不再以 `JsValue` 持有模块命名空间和合成模块（改为 `RawJSValue` 并手动释放），避免 `Runtime ↔ JsValue` 环让 yrc 把二者放进同一批无序销毁。
- 三种模式下 `JsValueObj.=destroy` 统一释放 `rt`，不存在按 mm 分支的生命周期策略；唯一需要区分 mm 的是跨线程所有权：ORC 的循环根记账是线程局部的，跨线程释放 cyclic ref 会崩，因此并发池只用 yrc（见并发模型）。
- 选项对象：内联 `NodeOptions(env: toTable())` 经多层值对象传递时可能被 blit 进临时对象，临时对象销毁后留下别名；`installNode` 逐字段复制并深拷贝字符串与 env，避免 NodeContext 指向已释放的缓冲区。

## 6. 0.3.0 绑定补全（已实现并测试）

对照 rquickjs / quickjs-go / Python quickjs-ng / quickjs.rb / quickjs-rusty 等绑定（调研见 `docs/ecosystem.md`），0.3.0 补齐了以下能力：

- **核心绑定补全**：BigInt / Symbol / Date、TypedArray 与 ArrayBuffer 字节互转、属性描述符 / 访问器 / 原型链 / `freeze` / 相等比较、对象与数组枚举、`callMethod`、JSON 缩进与 `marshal`/`unmarshal(maxDepth)`。
- **Host class**：`defineHostClass` / `newHostObject` / `hostData` / `newHostConstructor`（opaque 原生指针、构造函数、方法、`instanceof`、finalizer；通过 runtime opaque 回调 Nim finalizer 表）。
- **字节码**：`compileBytecode` / `evalBytecode` / `compileModuleBytecode` / `loadModuleBytecode`。
- **多模块与文件加载**：`load` 支持同一 runtime 加载多个模块并按模块名保存 namespace，`Hook.module` 路由；新增 `nimojs/loader`（`compileFile` / `fileResolver` / `loadModuleFile` / `evalFile`），相对路径解析限制在 `rootDir` 内，拦截 `..` 与符号链接逃逸。
- **运行时控制与诊断**：`evalWith(strict/async)`、`setMemoryLimit` / `setTimeoutMs` / `setMaxStackBytes`、`gcThreshold` / `setGCThreshold`、`memoryUsage`、`runGC`、`quickjsVersion`、`JsException.thrown`、`newSettledPromise` / `markPromiseHandled`。
- **跨语言 FFI**：C ABI 扩展（扩展选项、限值设置、统计、TS/strict eval、字节码、模块导出/调用、全局访问、JSON host callback、结构化错误名）；Python 绑定补齐 `Context` 别名、`get`/`add_callable`、字节码、模块调用、限值、统计、`Function` 线程安全包装。
- **测试与文档**：新增 `tests/test_interop.nim`、`tests/test_loader.nim`、`tests/test_python_binding.py` 与扩展后的 `tests/check_leaks.nim`；新增示例（host_classes / bytecode / typed_arrays_bigint / async_promises / file_modules / errors_and_stats / python_quickjs_compat / embed_c）；新增 `docs/ecosystem.md`、`docs/embedding.md`、`examples/README.md`、`CONTRIBUTING.md`、`CHANGELOG.md`、`SECURITY.md`。

验证入口：`nimble test`（yrc+orc）、`nimble test_refc`、`nimble test_leaks`、`nimble test_python`、`nimble test_examples`；CI 增加 Python 绑定测试、C 示例与示例冒烟。
