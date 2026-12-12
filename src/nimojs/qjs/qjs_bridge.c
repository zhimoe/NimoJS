/* Thin C bridge over QuickJS-NG inline helpers and callback trampolines for Nim FFI. */
#include "quickjs.h"
#include <string.h>
#include <stdlib.h>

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

/* JSON */
JSValue nqjs_parse_json(JSContext *ctx, const char *buf, size_t buf_len, const char *filename) {
    return JS_ParseJSON(ctx, buf, buf_len, filename);
}
JSValue nqjs_json_stringify(JSContext *ctx, JSValue obj) {
    return JS_JSONStringify(ctx, obj, JS_UNDEFINED, JS_UNDEFINED);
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
typedef JSValue (*NimoDispatchFn)(JSContext *ctx, JSValue this_val, int argc, JSValue *argv, int64_t cb_id, void *user_data);

static NimoDispatchFn g_nimo_dispatch = NULL;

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

/* Pending job execution */
int nqjs_execute_pending_job(JSRuntime *rt) {
    JSContext *pctx = NULL;
    return JS_ExecutePendingJob(rt, &pctx);
}

/* Module loader wrapper (avoids const char* vs char* callback mismatch in Nim C codegen) */
void nqjs_set_module_loader(JSRuntime *rt, void *norm, void *loader, void *opaque) {
    JS_SetModuleLoaderFunc(rt, (JSModuleNormalizeFunc *)norm, (JSModuleLoaderFunc *)loader, opaque);
}
