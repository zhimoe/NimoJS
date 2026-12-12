## Low-level static C bindings to vendored QuickJS-NG.

import std/os

const
  qjsDir = currentSourcePath().parentDir() / "quickjs-ng"
  bridgePath = currentSourcePath().parentDir() / "qjs_bridge.c"

when defined(vcc):
  {.passC: "/I" & qjsDir.}
  {.passC: "/std:c11".}
  {.passC: "/D_CRT_SECURE_NO_WARNINGS".}
else:
  {.passC: "-I" & qjsDir.}
when defined(macosx) or defined(linux) or defined(bsd):
  {.passC: "-D_GNU_SOURCE".}
when defined(linux):
  {.passL: "-lm -lpthread".}
elif defined(windows):
  # QuickJS uses the Win32 CRT (_beginthread) and kernel32 (GetSystemTime);
  # both are linked by default, kept explicit here for MinGW/MSVC builds.
  when defined(vcc):
    {.passL: "kernel32.lib".}
  else:
    {.passL: "-lkernel32".}

# QuickJS leak/object dumps are compiled out by default. `-d:nimojsDumpLeaks`
# enables them for tests and debugging (JS_DUMP_LEAKS / JS_ABORT_ON_LEAKS).
when defined(nimojsDumpLeaks):
  when defined(vcc):
    {.passC: "/DENABLE_DUMPS".}
  else:
    {.passC: "-DENABLE_DUMPS".}

{.compile: "quickjs-ng/quickjs.c".}
{.compile: "quickjs-ng/dtoa.c".}
{.compile: "quickjs-ng/libregexp.c".}
{.compile: "quickjs-ng/libunicode.c".}
{.compile: "qjs_bridge.c".}

type
  JSRuntimeObj {.importc: "JSRuntime", header: "quickjs.h", incompleteStruct.} = object
  JSContextObj {.importc: "JSContext", header: "quickjs.h", incompleteStruct.} = object
  JSModuleDefObj {.importc: "JSModuleDef", header: "quickjs.h", incompleteStruct.} = object

  JSRuntime* = ptr JSRuntimeObj
  JSContext* = ptr JSContextObj
  JSModuleDef* = ptr JSModuleDefObj

  RawJSValue* {.importc: "JSValue", header: "quickjs.h", bycopy.} = object

  NimoDispatchFn* = proc(ctx: JSContext, thisVal: RawJSValue, argc: cint, argv: ptr UncheckedArray[RawJSValue], cbId: int64, userData: pointer): RawJSValue {.cdecl.}
  JSModuleNormalizeFunc* = proc(ctx: JSContext, baseName, name: cstring, opaque: pointer): cstring {.cdecl.}
  JSModuleLoaderFunc* = proc(ctx: JSContext, moduleName: cstring, opaque: pointer): JSModuleDef {.cdecl.}
  NimoInitModFn* = proc(ctx: JSContext, m: JSModuleDef): cint {.cdecl.}
  JSHostPromiseRejectionTracker* = proc(ctx: JSContext, promise: RawJSValue, reason: RawJSValue, isHandled: bool, opaque: pointer) {.cdecl.}

const
  JS_EVAL_TYPE_GLOBAL* = 0.cint
  JS_EVAL_TYPE_MODULE* = 1.cint
  JS_EVAL_FLAG_STRICT* = (1 shl 3).cint
  JS_EVAL_FLAG_COMPILE_ONLY* = (1 shl 5).cint
  JS_EVAL_FLAG_ASYNC* = (1 shl 7).cint

  JS_PROMISE_PENDING* = 0.cint
  JS_PROMISE_FULFILLED* = 1.cint
  JS_PROMISE_REJECTED* = 2.cint

  JS_DUMP_LEAKS* = 0x4000'u64
  JS_ABORT_ON_LEAKS* = 0x10C000'u64  ## enables leak dumps and aborts on leaks (testing)

  JS_PROP_CONFIGURABLE* = 1.cint
  JS_PROP_WRITABLE* = 2.cint

# Runtime & Context lifecycle
{.push header: "quickjs.h", cdecl.}
proc JS_NewRuntime*(): JSRuntime {.importc.}
proc JS_FreeRuntime*(rt: JSRuntime) {.importc.}
proc JS_SetMemoryLimit*(rt: JSRuntime, limit: csize_t) {.importc.}
proc JS_SetMaxStackSize*(rt: JSRuntime, stackSize: csize_t) {.importc.}
proc JS_UpdateStackTop*(rt: JSRuntime) {.importc.}
proc JS_RunGC*(rt: JSRuntime) {.importc.}
proc JS_SetCanBlock*(rt: JSRuntime, canBlock: bool) {.importc.}
proc JS_NewContext*(rt: JSRuntime): JSContext {.importc.}
proc JS_FreeContext*(ctx: JSContext) {.importc.}
proc JS_GetRuntime*(ctx: JSContext): JSRuntime {.importc.}
proc JS_SetContextOpaque*(ctx: JSContext, opaque: pointer) {.importc.}
proc JS_GetContextOpaque*(ctx: JSContext): pointer {.importc.}
proc JS_SetModuleLoaderFunc*(rt: JSRuntime, norm: JSModuleNormalizeFunc, loader: JSModuleLoaderFunc, opaque: pointer) {.importc.}
proc JS_SetHostPromiseRejectionTracker*(rt: JSRuntime, cb: JSHostPromiseRejectionTracker, opaque: pointer) {.importc.}
proc JS_SetDumpFlags*(rt: JSRuntime, flags: uint64) {.importc.}

# Eval, Call, Objects, Exceptions
proc JS_Eval*(ctx: JSContext, input: cstring, inputLen: csize_t, filename: cstring, evalFlags: cint): RawJSValue {.importc.}
proc JS_EvalFunction*(ctx: JSContext, funObj: RawJSValue): RawJSValue {.importc.}
proc JS_Call*(ctx: JSContext, funcObj, thisObj: RawJSValue, argc: cint, argv: ptr RawJSValue): RawJSValue {.importc.}
proc JS_NewObject*(ctx: JSContext): RawJSValue {.importc.}
proc JS_NewArray*(ctx: JSContext): RawJSValue {.importc.}
proc JS_GetGlobalObject*(ctx: JSContext): RawJSValue {.importc.}
proc JS_GetException*(ctx: JSContext): RawJSValue {.importc.}
proc JS_Throw*(ctx: JSContext, obj: RawJSValue): RawJSValue {.importc.}
proc JS_IsJobPending*(rt: JSRuntime): bool {.importc.}
proc js_malloc*(ctx: JSContext, size: csize_t): pointer {.importc.}
{.pop.}

# Bridge helpers (from qjs_bridge.c)
proc nqjs_undefined*(): RawJSValue {.importc, cdecl.}
proc nqjs_null*(): RawJSValue {.importc, cdecl.}
proc nqjs_true*(): RawJSValue {.importc, cdecl.}
proc nqjs_false*(): RawJSValue {.importc, cdecl.}
proc nqjs_exception*(): RawJSValue {.importc, cdecl.}
proc nqjs_uninitialized*(): RawJSValue {.importc, cdecl.}

proc nqjs_new_bool*(ctx: JSContext, val: cint): RawJSValue {.importc, cdecl.}
proc nqjs_new_int32*(ctx: JSContext, val: int32): RawJSValue {.importc, cdecl.}
proc nqjs_new_int64*(ctx: JSContext, val: int64): RawJSValue {.importc, cdecl.}
proc nqjs_new_float64*(ctx: JSContext, val: float64): RawJSValue {.importc, cdecl.}
proc nqjs_new_string_len*(ctx: JSContext, str: cstring, len: csize_t): RawJSValue {.importc, cdecl.}

proc nqjs_is_undefined*(v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_is_null*(v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_is_bool*(v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_is_number*(v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_is_bigint*(v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_is_string*(v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_is_symbol*(v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_is_object*(v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_is_exception*(v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_is_error*(v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_is_function*(ctx: JSContext, v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_is_array*(v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_is_promise*(v: RawJSValue): cint {.importc, cdecl.}

proc nqjs_to_bool*(ctx: JSContext, v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_to_float64*(ctx: JSContext, pres: ptr float64, v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_to_int32*(ctx: JSContext, pres: ptr int32, v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_to_int64*(ctx: JSContext, pres: ptr int64, v: RawJSValue): cint {.importc, cdecl.}
proc nqjs_to_cstring_len*(ctx: JSContext, plen: ptr csize_t, v: RawJSValue): cstring {.importc, cdecl.}
proc nqjs_free_cstring*(ctx: JSContext, ptrStr: cstring) {.importc, cdecl.}

proc nqjs_dup_value*(ctx: JSContext, v: RawJSValue): RawJSValue {.importc, cdecl.}
proc nqjs_free_value*(ctx: JSContext, v: RawJSValue) {.importc, cdecl.}
proc nqjs_free_value_rt*(rt: JSRuntime, v: RawJSValue) {.importc, cdecl.}

proc nqjs_get_prop_str*(ctx: JSContext, thisObj: RawJSValue, prop: cstring): RawJSValue {.importc, cdecl.}
proc nqjs_set_prop_str*(ctx: JSContext, thisObj: RawJSValue, prop: cstring, val: RawJSValue): cint {.importc, cdecl.}
proc nqjs_define_prop_str*(ctx: JSContext, thisObj: RawJSValue, prop: cstring, val: RawJSValue, flags: cint): cint {.importc, cdecl.}
proc nqjs_set_prop_uint32*(ctx: JSContext, thisObj: RawJSValue, idx: uint32, val: RawJSValue): cint {.importc, cdecl.}
proc nqjs_get_prop_uint32*(ctx: JSContext, thisObj: RawJSValue, idx: uint32): RawJSValue {.importc, cdecl.}
proc nqjs_has_prop_str*(ctx: JSContext, thisObj: RawJSValue, prop: cstring): cint {.importc, cdecl.}
proc nqjs_del_prop_str*(ctx: JSContext, thisObj: RawJSValue, prop: cstring): cint {.importc, cdecl.}

proc nqjs_parse_json*(ctx: JSContext, buf: cstring, bufLen: csize_t, filename: cstring): RawJSValue {.importc, cdecl.}
proc nqjs_json_stringify*(ctx: JSContext, obj: RawJSValue): RawJSValue {.importc, cdecl.}

proc nqjs_new_promise_capability*(ctx: JSContext, resolvingFuncs: ptr RawJSValue): RawJSValue {.importc, cdecl.}
proc nqjs_promise_state*(ctx: JSContext, p: RawJSValue): cint {.importc, cdecl.}
proc nqjs_promise_result*(ctx: JSContext, p: RawJSValue): RawJSValue {.importc, cdecl.}

proc nqjs_new_array_buffer_copy*(ctx: JSContext, buf: ptr uint8, len: csize_t): RawJSValue {.importc, cdecl.}
proc nqjs_get_array_buffer*(ctx: JSContext, psize: ptr csize_t, obj: RawJSValue): ptr uint8 {.importc, cdecl.}
proc nqjs_get_uint8_array*(ctx: JSContext, psize: ptr csize_t, obj: RawJSValue): ptr uint8 {.importc, cdecl.}
proc nqjs_new_uint8_array_copy*(ctx: JSContext, buf: ptr uint8, len: csize_t): RawJSValue {.importc, cdecl.}

proc nqjs_throw_type_error*(ctx: JSContext, msg: cstring): RawJSValue {.importc, cdecl.}
proc nqjs_throw_range_error*(ctx: JSContext, msg: cstring): RawJSValue {.importc, cdecl.}
proc nqjs_throw_syntax_error*(ctx: JSContext, msg: cstring): RawJSValue {.importc, cdecl.}
proc nqjs_throw_reference_error*(ctx: JSContext, msg: cstring): RawJSValue {.importc, cdecl.}
proc nqjs_throw_internal_error*(ctx: JSContext, msg: cstring): RawJSValue {.importc, cdecl.}
proc nqjs_new_error*(ctx: JSContext, msg: cstring): RawJSValue {.importc, cdecl.}

proc nqjs_set_dispatch*(fn: NimoDispatchFn) {.importc, cdecl.}
proc nqjs_new_host_func*(ctx: JSContext, name: cstring, length: cint, cbId: int64): RawJSValue {.importc, cdecl.}
proc nqjs_new_limits*(): ptr cint {.importc, cdecl.}
proc nqjs_free_limits*(limits: ptr cint) {.importc, cdecl.}
proc nqjs_install_interrupt_flag*(rt: JSRuntime, limits: ptr cint) {.importc, cdecl.}
proc nqjs_push_deadline*(limits: ptr cint, timeoutMs: int64): int64 {.importc, cdecl.}
proc nqjs_restore_deadline*(limits: ptr cint, prev: int64) {.importc, cdecl.}
proc nqjs_take_expired*(limits: ptr cint): cint {.importc, cdecl.}

proc nqjs_eval_module*(ctx: JSContext, src: cstring, len: csize_t, filename: cstring): RawJSValue {.importc, cdecl.}
proc nqjs_val_to_module_def*(v: RawJSValue): JSModuleDef {.importc, cdecl.}
proc nqjs_get_module_namespace*(ctx: JSContext, m: JSModuleDef): RawJSValue {.importc, cdecl.}
proc nqjs_get_import_meta*(ctx: JSContext, m: JSModuleDef): RawJSValue {.importc, cdecl.}

proc nqjs_new_c_module*(ctx: JSContext, name: cstring, initFn: NimoInitModFn): JSModuleDef {.importc, cdecl.}
proc nqjs_add_module_export*(ctx: JSContext, m: JSModuleDef, exportName: cstring): cint {.importc, cdecl.}
proc nqjs_set_module_export*(ctx: JSContext, m: JSModuleDef, exportName: cstring, val: RawJSValue): cint {.importc, cdecl.}
proc nqjs_get_module_name_cstr*(ctx: JSContext, m: JSModuleDef): cstring {.importc, cdecl.}

proc nqjs_memory_used*(rt: JSRuntime): int64 {.importc, cdecl.}
proc nqjs_execute_pending_job*(rt: JSRuntime): cint {.importc, cdecl.}
proc nqjs_set_module_loader*(rt: JSRuntime, norm, loader, opaque: pointer) {.importc, cdecl.}

# Nim convenience helpers
proc toNimString*(ctx: JSContext, v: RawJSValue): string =
  var ln: csize_t = 0
  let p = nqjs_to_cstring_len(ctx, addr ln, v)
  if p == nil: return ""
  result = newString(int(ln))
  if ln > 0:
    copyMem(addr result[0], p, int(ln))
  nqjs_free_cstring(ctx, p)

proc toJsString*(ctx: JSContext, s: string): RawJSValue {.inline.} =
  nqjs_new_string_len(ctx, s.cstring, csize_t(s.len))
