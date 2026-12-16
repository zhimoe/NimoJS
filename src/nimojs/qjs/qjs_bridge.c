/* Thin C bridge over QuickJS-NG inline helpers and callback trampolines for Nim FFI. */
#include "quickjs.h"
#include <string.h>
#include <stdlib.h>

/* Native callback trampoline dispatch (set by Nim once at startup). */
typedef JSValue (*NimoDispatchFn)(JSContext *ctx, JSValue this_val, int argc, JSValue *argv, int64_t cb_id, void *user_data);
static NimoDispatchFn g_nimo_dispatch = NULL;

/* Value constructors & tag checks (wrapping static inline functions) */
JSValue nqjs_undefined(void) { return JS_UNDEFINED; }
JSValue nqjs_null(void) { return JS_NULL; }
JSValue nqjs_true(void) { return JS_TRUE; }
JSValue nqjs_false(void) { return JS_FALSE; }
JSValue nqjs_exception(void) { return JS_EXCEPTION; }
JSValue nqjs_uninitialized(void) { return JS_UNINITIALIZED; }

JSValue nqjs_new_bool(JSContext *ctx, int val) { return JS_NewBool(ctx, val); }
JSValue nqjs_new_int32(JSContext *ctx, int32_t val) { return JS_NewInt32(ctx, val); }
JSValue nqjs_new_int64(JSContext *ctx, int64_t val) { return JS_NewInt64(ctx, val); }
JSValue nqjs_new_float64(JSContext *ctx, double val) { return JS_NewFloat64(ctx, val); }
JSValue nqjs_new_string_len(JSContext *ctx, const char *str, size_t len) { return JS_NewStringLen(ctx, str, len); }

int nqjs_is_undefined(JSValue v) { return JS_IsUndefined(v); }
int nqjs_is_null(JSValue v) { return JS_IsNull(v); }
int nqjs_is_bool(JSValue v) { return JS_IsBool(v); }
int nqjs_is_number(JSValue v) { return JS_IsNumber(v); }
int nqjs_is_bigint(JSValue v) { return JS_IsBigInt(v); }
int nqjs_is_string(JSValue v) { return JS_IsString(v); }
int nqjs_is_symbol(JSValue v) { return JS_IsSymbol(v); }
int nqjs_is_object(JSValue v) { return JS_IsObject(v); }
int nqjs_is_exception(JSValue v) { return JS_IsException(v); }
int nqjs_is_error(JSValue v) { return JS_IsError(v); }
int nqjs_is_function(JSContext *ctx, JSValue v) { return JS_IsFunction(ctx, v); }
int nqjs_is_array(JSValue v) { return JS_IsArray(v); }
int nqjs_is_promise(JSValue v) { return JS_IsPromise(v); }
int nqjs_is_array_buffer(JSValue v) { return JS_IsArrayBuffer(v); }
int nqjs_typed_array_type(JSValue v) { return JS_GetTypedArrayType(v); }
int nqjs_is_typed_array(JSValue v) { return JS_GetTypedArrayType(v) >= 0; }

JSValue nqjs_new_bigint64(JSContext *ctx, int64_t v) { return JS_NewBigInt64(ctx, v); }
int nqjs_to_bigint64(JSContext *ctx, int64_t *pres, JSValue v) { return JS_ToBigInt64(ctx, pres, v); }
int nqjs_to_int64_ext(JSContext *ctx, int64_t *pres, JSValue v) { return JS_ToInt64Ext(ctx, pres, v); }
JSValue nqjs_new_symbol(JSContext *ctx, const char *description, int is_global) {
    return JS_NewSymbol(ctx, description, is_global != 0);
}
int nqjs_strict_equal(JSContext *ctx, JSValue a, JSValue b) { return JS_IsStrictEqual(ctx, a, b); }
int nqjs_same_value(JSContext *ctx, JSValue a, JSValue b) { return JS_IsSameValue(ctx, a, b); }
JSValue nqjs_new_date(JSContext *ctx, double epoch_ms) { return JS_NewDate(ctx, epoch_ms); }

int nqjs_to_bool(JSContext *ctx, JSValue v) { return JS_ToBool(ctx, v); }
int nqjs_to_float64(JSContext *ctx, double *pres, JSValue v) { return JS_ToFloat64(ctx, pres, v); }
int nqjs_to_int32(JSContext *ctx, int32_t *pres, JSValue v) { return JS_ToInt32(ctx, pres, v); }
int nqjs_to_int64(JSContext *ctx, int64_t *pres, JSValue v) { return JS_ToInt64(ctx, pres, v); }
const char *nqjs_to_cstring_len(JSContext *ctx, size_t *plen, JSValue v) { return JS_ToCStringLen(ctx, plen, v); }
void nqjs_free_cstring(JSContext *ctx, const char *ptr) { JS_FreeCString(ctx, ptr); }

JSValue nqjs_dup_value(JSContext *ctx, JSValue v) { return JS_DupValue(ctx, v); }
void nqjs_free_value(JSContext *ctx, JSValue v) { JS_FreeValue(ctx, v); }
void nqjs_free_value_rt(JSRuntime *rt, JSValue v) { JS_FreeValueRT(rt, v); }

/* Properties & Objects */
JSValue nqjs_get_prop_str(JSContext *ctx, JSValue this_obj, const char *prop) {
    return JS_GetPropertyStr(ctx, this_obj, prop);
}
int nqjs_set_prop_str(JSContext *ctx, JSValue this_obj, const char *prop, JSValue val) {
    return JS_SetPropertyStr(ctx, this_obj, prop, val);
}
/* Define an own property even when a frozen prototype has a non-writable
 * data property with the same name (notably Error.prototype.name). */
int nqjs_define_prop_str(JSContext *ctx, JSValue this_obj, const char *prop, JSValue val, int flags) {
    return JS_DefinePropertyValueStr(ctx, this_obj, prop, val, flags);
}
int nqjs_set_prop_uint32(JSContext *ctx, JSValue this_obj, uint32_t idx, JSValue val) {
    return JS_SetPropertyUint32(ctx, this_obj, idx, val);
}
JSValue nqjs_get_prop_uint32(JSContext *ctx, JSValue this_obj, uint32_t idx) {
    return JS_GetPropertyUint32(ctx, this_obj, idx);
}
int nqjs_has_prop_str(JSContext *ctx, JSValue this_obj, const char *prop) {
    JSAtom atom = JS_NewAtom(ctx, prop);
    int r = JS_HasProperty(ctx, this_obj, atom);
    JS_FreeAtom(ctx, atom);
    return r;
}
int nqjs_del_prop_str(JSContext *ctx, JSValue this_obj, const char *prop) {
    JSAtom atom = JS_NewAtom(ctx, prop);
    int r = JS_DeleteProperty(ctx, this_obj, atom, 0);
    JS_FreeAtom(ctx, atom);
    return r;
}

/* Define a getter/setter pair; the bridge duplicates getter/setter so callers keep ownership. */
int nqjs_define_getset_str(JSContext *ctx, JSValue this_obj, const char *prop,
                           JSValue getter, JSValue setter, int flags) {
    JSAtom atom = JS_NewAtom(ctx, prop);
    if (atom == JS_ATOM_NULL) return -1;
    int r = JS_DefinePropertyGetSet(ctx, this_obj, atom,
                                    JS_DupValue(ctx, getter),
                                    JS_DupValue(ctx, setter), flags);
    JS_FreeAtom(ctx, atom);
    return r;
}

JSValue nqjs_new_object_proto(JSContext *ctx, JSValue proto) {
    return JS_NewObjectProto(ctx, proto);
}
JSValue nqjs_new_object_class(JSContext *ctx, uint32_t class_id) {
    return JS_NewObjectClass(ctx, class_id);
}
JSValue nqjs_get_prototype(JSContext *ctx, JSValue obj) {
    return JS_GetPrototype(ctx, obj);
}
int nqjs_set_prototype(JSContext *ctx, JSValue obj, JSValue proto) {
    return JS_SetPrototype(ctx, obj, proto);
}
int nqjs_freeze_object(JSContext *ctx, JSValue obj) {
    return JS_FreezeObject(ctx, obj);
}
int nqjs_is_instance_of(JSContext *ctx, JSValue val, JSValue obj) {
    return JS_IsInstanceOf(ctx, val, obj);
}
int nqjs_set_constructor_bit(JSContext *ctx, JSValue fn, int val) {
    return JS_SetConstructorBit(ctx, fn, val != 0) ? 0 : -1;
}

/* Return an array of own property keys (strings and optionally symbols). */
JSValue nqjs_own_keys(JSContext *ctx, JSValue obj, int enum_only, int include_symbols) {
    JSPropertyEnum *tab = NULL;
    uint32_t len = 0;
    int flags = JS_GPN_STRING_MASK;
    if (include_symbols) flags |= JS_GPN_SYMBOL_MASK;
    if (enum_only) flags |= JS_GPN_ENUM_ONLY;
    if (JS_GetOwnPropertyNames(ctx, &tab, &len, obj, flags) < 0)
        return JS_EXCEPTION;
    JSValue arr = JS_NewArray(ctx);
    if (JS_IsException(arr)) {
        JS_FreePropertyEnum(ctx, tab, len);
        return arr;
    }
    for (uint32_t i = 0; i < len; i++) {
        JSValue key = JS_AtomToValue(ctx, tab[i].atom);
        if (JS_IsException(key)) {
            JS_FreePropertyEnum(ctx, tab, len);
            JS_FreeValue(ctx, arr);
            return JS_EXCEPTION;
        }
        if (JS_SetPropertyUint32(ctx, arr, i, key) < 0) {
            JS_FreePropertyEnum(ctx, tab, len);
            JS_FreeValue(ctx, arr);
            return JS_EXCEPTION;
        }
    }
    JS_FreePropertyEnum(ctx, tab, len);
    return arr;
}

/* JSON */
JSValue nqjs_parse_json(JSContext *ctx, const char *buf, size_t buf_len, const char *filename) {
    return JS_ParseJSON(ctx, buf, buf_len, filename);
}
JSValue nqjs_json_stringify(JSContext *ctx, JSValue obj) {
    return JS_JSONStringify(ctx, obj, JS_UNDEFINED, JS_UNDEFINED);
}
JSValue nqjs_json_stringify_ex(JSContext *ctx, JSValue obj, JSValue space) {
    return JS_JSONStringify(ctx, obj, JS_UNDEFINED, space);
}

/* Promises */
JSValue nqjs_new_promise_capability(JSContext *ctx, JSValue *resolving_funcs) {
    return JS_NewPromiseCapability(ctx, resolving_funcs);
}
int nqjs_promise_state(JSContext *ctx, JSValue p) {
    return (int)JS_PromiseState(ctx, p);
}
JSValue nqjs_promise_result(JSContext *ctx, JSValue p) {
    return JS_PromiseResult(ctx, p);
}

/* ArrayBuffer / Uint8Array */
JSValue nqjs_new_array_buffer_copy(JSContext *ctx, const uint8_t *buf, size_t len) {
    return JS_NewArrayBufferCopy(ctx, buf, len);
}
uint8_t *nqjs_get_array_buffer(JSContext *ctx, size_t *psize, JSValue obj) {
    return JS_GetArrayBuffer(ctx, psize, obj);
}
uint8_t *nqjs_get_uint8_array(JSContext *ctx, size_t *psize, JSValue obj) {
    return JS_GetUint8Array(ctx, psize, obj);
}
JSValue nqjs_new_uint8_array_copy(JSContext *ctx, const uint8_t *buf, size_t len) {
    return JS_NewUint8ArrayCopy(ctx, buf, len);
}
/* Byte view of any TypedArray (respects its byteOffset and byteLength). */
uint8_t *nqjs_get_typed_array_bytes(JSContext *ctx, JSValue obj, size_t *plen) {
    size_t offset = 0, length = 0, bpe = 0;
    JSValue buf = JS_GetTypedArrayBuffer(ctx, obj, &offset, &length, &bpe);
    if (JS_IsException(buf)) {
        *plen = 0;
        return NULL;
    }
    size_t ab_size = 0;
    uint8_t *p = JS_GetArrayBuffer(ctx, &ab_size, buf);
    JS_FreeValue(ctx, buf);
    if (!p) {
        *plen = 0;
        return NULL;
    }
    *plen = length;
    return p + offset;
}

/* Bytecode (precompiled script/module) helpers. The returned buffer is freed with nqjs_free_bytes. */
JSValue nqjs_eval_flags(JSContext *ctx, const char *src, size_t len,
                        const char *filename, int flags) {
    return JS_Eval(ctx, src, len, filename, flags);
}
uint8_t *nqjs_write_object(JSContext *ctx, size_t *plen, JSValue obj, int flags) {
    return JS_WriteObject(ctx, plen, obj, flags);
}
void nqjs_free_bytes(JSContext *ctx, uint8_t *ptr) {
    if (ptr) js_free(ctx, ptr);
}
JSValue nqjs_read_object(JSContext *ctx, const uint8_t *buf, size_t len, int flags) {
    return JS_ReadObject(ctx, buf, len, flags);
}
int nqjs_resolve_module(JSContext *ctx, JSValue obj) {
    return JS_ResolveModule(ctx, obj);
}

/* Settled promises (QuickJS-NG 0.18+) */
JSValue nqjs_new_settled_promise(JSContext *ctx, int is_reject, JSValue value) {
    return JS_NewSettledPromise(ctx, is_reject != 0, value);
}
void nqjs_promise_mark_as_handled(JSContext *ctx, JSValue promise) {
    JS_PromiseMarkAsHandled(ctx, promise);
}

/* Host classes */
typedef void (*NimoClassFinalizerDispatch)(void *runtime_opaque, uint32_t class_id, void *opaque);
static NimoClassFinalizerDispatch g_nimo_class_finalizer = NULL;

void nqjs_set_class_finalizer_dispatch(NimoClassFinalizerDispatch fn) {
    g_nimo_class_finalizer = fn;
}

static void nqjs_class_finalizer(JSRuntime *rt, JSValueConst val) {
    if (!g_nimo_class_finalizer) return;
    JSClassID cid = JS_GetClassID(val);
    void *opaque = JS_GetOpaque(val, cid);
    if (opaque)
        g_nimo_class_finalizer(JS_GetRuntimeOpaque(rt), (uint32_t)cid, opaque);
}

int nqjs_new_class(JSRuntime *rt, const char *name, uint32_t *pclass_id) {
    JSClassID id = 0;
    JSClassDef def;
    memset(&def, 0, sizeof(def));
    def.class_name = name;
    def.finalizer = nqjs_class_finalizer;
    JS_NewClassID(rt, &id);
    if (JS_NewClass(rt, id, &def) < 0)
        return -1;
    *pclass_id = (uint32_t)id;
    return 0;
}
/* Takes ownership of proto (caller transfers one reference). */
void nqjs_set_class_proto(JSContext *ctx, uint32_t class_id, JSValue proto) {
    JS_SetClassProto(ctx, class_id, proto);
}
JSValue nqjs_get_class_proto(JSContext *ctx, uint32_t class_id) {
    return JS_GetClassProto(ctx, class_id);
}
int nqjs_set_opaque(JSValue obj, void *opaque) {
    return JS_SetOpaque(obj, opaque);
}
void *nqjs_get_opaque(JSValue obj, uint32_t class_id) {
    return JS_GetOpaque(obj, class_id);
}
uint32_t nqjs_get_class_id(JSValue obj) {
    return (uint32_t)JS_GetClassID(obj);
}

/* Constructor function whose trampoline dispatches to the Nim callback table. */
static JSValue nqjs_ctor_trampoline(JSContext *ctx, JSValueConst new_target,
                                    int argc, JSValueConst *argv, int magic) {
    if (!g_nimo_dispatch) return JS_UNDEFINED;
    void *user_data = JS_GetContextOpaque(ctx);
    return g_nimo_dispatch(ctx, new_target, argc, (JSValue *)argv,
                           (int64_t)magic, user_data);
}

JSValue nqjs_new_host_constructor(JSContext *ctx, const char *name, int length,
                                  int cb_id, JSValue proto) {
    JSValue fn = JS_NewCFunctionMagic(ctx, (JSCFunctionMagic *)nqjs_ctor_trampoline,
                                      name, length, JS_CFUNC_constructor_or_func_magic,
                                      cb_id);
    if (JS_IsException(fn)) return fn;
    JS_SetConstructorBit(ctx, fn, true);
    if (!JS_IsUndefined(proto)) {
        if (JS_SetConstructor(ctx, fn, proto) < 0) {
            JS_FreeValue(ctx, fn);
            return JS_EXCEPTION;
        }
    }
    return fn;
}

/* Throwing errors */
JSValue nqjs_throw_type_error(JSContext *ctx, const char *msg) {
    return JS_ThrowTypeError(ctx, "%s", msg);
}
JSValue nqjs_throw_range_error(JSContext *ctx, const char *msg) {
    return JS_ThrowRangeError(ctx, "%s", msg);
}
JSValue nqjs_throw_syntax_error(JSContext *ctx, const char *msg) {
    return JS_ThrowSyntaxError(ctx, "%s", msg);
}
JSValue nqjs_throw_reference_error(JSContext *ctx, const char *msg) {
    return JS_ThrowReferenceError(ctx, "%s", msg);
}
JSValue nqjs_throw_internal_error(JSContext *ctx, const char *msg) {
    return JS_ThrowInternalError(ctx, "%s", msg);
}
JSValue nqjs_new_error(JSContext *ctx, const char *msg) {
    JSValue err = JS_NewError(ctx);
    JS_DefinePropertyValueStr(ctx, err, "message", JS_NewString(ctx, msg), JS_PROP_WRITABLE | JS_PROP_CONFIGURABLE);
    return err;
}

/* Native callback trampoline */
void nqjs_set_dispatch(NimoDispatchFn fn) {
    g_nimo_dispatch = fn;
}

static JSValue nqjs_trampoline(JSContext *ctx, JSValue this_val, int argc, JSValue *argv, int magic, JSValue *func_data) {
    if (!g_nimo_dispatch) return JS_UNDEFINED;
    int64_t cb_id = 0;
    JS_ToInt64(ctx, &cb_id, func_data[0]);
    void *user_data = JS_GetContextOpaque(ctx);
    return g_nimo_dispatch(ctx, this_val, argc, argv, cb_id, user_data);
}

JSValue nqjs_new_host_func(JSContext *ctx, const char *name, int length, int64_t cb_id) {
    JSValue data = JS_NewInt64(ctx, cb_id);
    JSValue fn = JS_NewCFunctionData(ctx, nqjs_trampoline, length, 0, 1, &data);
    JS_FreeValue(ctx, data);
    if (name && name[0]) {
        JS_DefinePropertyValueStr(ctx, fn, "name", JS_NewString(ctx, name), JS_PROP_CONFIGURABLE);
    }
    return fn;
}

/* Interrupt state shared with foreign threads. `flag` MUST stay the first member:
 * Nim code treats a NimoLimits* as `ptr cint` to the manual-interrupt flag. */
typedef struct {
    volatile int flag;          /* manual interrupt (any thread) */
    volatile int expired;       /* set by the handler when the deadline passes */
    volatile int64_t deadline_ms; /* monotonic deadline; 0 = none */
} NimoLimits;

#if defined(_WIN32)
#include <windows.h>
static int64_t nqjs_now_ms(void) { return (int64_t)GetTickCount64(); }
#else
#include <time.h>
static int64_t nqjs_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
#endif

static int nqjs_interrupt_cb(JSContext *ctx, void *opaque) {
    (void)ctx;
    NimoLimits *l = (NimoLimits *)opaque;
    if (!l) return 0;
    if (l->flag != 0) return 1;
    if (l->deadline_ms != 0 && nqjs_now_ms() >= l->deadline_ms) {
        l->expired = 1;
        return 1;
    }
    return 0;
}

int *nqjs_new_limits(void) { return (int *)calloc(1, sizeof(NimoLimits)); }
void nqjs_free_limits(int *l) { free(l); }

void nqjs_install_interrupt_flag(JSRuntime *rt, int *limits) {
    JS_SetInterruptHandler(rt, nqjs_interrupt_cb, (void *)limits);
}

/* Sets an absolute deadline `timeout_ms` from now (0 clears). Returns the previous
 * absolute deadline so nested calls can restore it. */
int64_t nqjs_push_deadline(int *limits, int64_t timeout_ms) {
    NimoLimits *l = (NimoLimits *)limits;
    int64_t prev = l->deadline_ms;
    if (timeout_ms > 0) {
        int64_t d = nqjs_now_ms() + timeout_ms;
        if (prev == 0 || d < prev) l->deadline_ms = d;
    }
    return prev;
}
void nqjs_restore_deadline(int *limits, int64_t prev) {
    ((NimoLimits *)limits)->deadline_ms = prev;
}
int nqjs_take_expired(int *limits) {
    NimoLimits *l = (NimoLimits *)limits;
    int e = l->expired;
    l->expired = 0;
    return e;
}

/* Module evaluation & namespace helpers */
JSValue nqjs_eval_module(JSContext *ctx, const char *src, size_t len, const char *filename) {
    return JS_Eval(ctx, src, len, filename, JS_EVAL_TYPE_MODULE | JS_EVAL_FLAG_COMPILE_ONLY);
}

JSModuleDef *nqjs_val_to_module_def(JSValue v) {
    return (JSModuleDef *)JS_VALUE_GET_PTR(v);
}

JSValue nqjs_get_module_namespace(JSContext *ctx, JSModuleDef *m) {
    return JS_GetModuleNamespace(ctx, m);
}

JSValue nqjs_get_import_meta(JSContext *ctx, JSModuleDef *m) {
    return JS_GetImportMeta(ctx, m);
}

/* Synthetic C module helper (for node:fs, node:buffer, node:path, etc.) */
typedef int (*NimoInitModFn)(JSContext *ctx, JSModuleDef *m);

JSModuleDef *nqjs_new_c_module(JSContext *ctx, const char *name, NimoInitModFn init_fn) {
    return JS_NewCModule(ctx, name, init_fn);
}

int nqjs_add_module_export(JSContext *ctx, JSModuleDef *m, const char *export_name) {
    return JS_AddModuleExport(ctx, m, export_name);
}

int nqjs_set_module_export(JSContext *ctx, JSModuleDef *m, const char *export_name, JSValue val) {
    return JS_SetModuleExport(ctx, m, export_name, val);
}

const char *nqjs_get_module_name_cstr(JSContext *ctx, JSModuleDef *m) {
    JSAtom atom = JS_GetModuleName(ctx, m);
    const char *s = JS_AtomToCString(ctx, atom);
    JS_FreeAtom(ctx, atom);
    return s;
}

/* Memory usage query */
int64_t nqjs_memory_used(JSRuntime *rt) {
    JSMemoryUsage s;
    JS_ComputeMemoryUsage(rt, &s);
    return s.malloc_size;
}

void nqjs_memory_usage(JSRuntime *rt, int64_t *out) {
    JSMemoryUsage s;
    memset(&s, 0, sizeof(s));
    JS_ComputeMemoryUsage(rt, &s);
    out[0] = s.malloc_size;
    out[1] = s.malloc_limit;
    out[2] = s.memory_used_size;
    out[3] = s.malloc_count;
    out[4] = s.memory_used_count;
    out[5] = s.atom_count;
    out[6] = s.atom_size;
    out[7] = s.str_count;
    out[8] = s.str_size;
    out[9] = s.obj_count;
    out[10] = s.obj_size;
    out[11] = s.prop_count;
    out[12] = s.prop_size;
    out[13] = s.shape_count;
    out[14] = s.shape_size;
    out[15] = s.js_func_count;
    out[16] = s.js_func_size;
    out[17] = s.js_func_code_size;
    out[18] = s.js_func_pc2line_count;
    out[19] = s.js_func_pc2line_size;
    out[20] = s.c_func_count;
    out[21] = s.array_count;
    out[22] = s.fast_array_count;
    out[23] = s.fast_array_elements;
    out[24] = s.binary_object_count;
    out[25] = s.binary_object_size;
}

const char *nqjs_version(void) {
    return JS_GetVersion();
}

/* Pending job execution */
int nqjs_execute_pending_job(JSRuntime *rt) {
    JSContext *pctx = NULL;
    return JS_ExecutePendingJob(rt, &pctx);
}

/* Module loader wrapper (avoids const char* vs char* callback mismatch in Nim C codegen) */
void nqjs_set_module_loader(JSRuntime *rt, void *norm, void *loader, void *opaque) {
    JS_SetModuleLoaderFunc(rt, (JSModuleNormalizeFunc *)norm, (JSModuleLoaderFunc *)loader, opaque);
}
