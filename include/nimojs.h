#ifndef NIMOJS_H
#define NIMOJS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int64_t NimoHandle;

/* ------------------------------------------------------------------------- */
/* Library info & memory                                                     */
/* ------------------------------------------------------------------------- */

/* Initialize the NimoJS shared library (call once before other functions). */
void nimojs_init(void);

/* Version strings (static storage, do not free). */
const char* nimojs_version(void);
const char* nimojs_quickjs_version(void);

/* Free any string returned by nimojs_* functions. */
void nimojs_free_string(char* s);

/* Free a buffer returned by nimojs_compile_bytecode. */
void nimojs_free_bytes(void* ptr);

/* Allocate a copy of s with the library allocator (free with nimojs_free_string).
 * Host callbacks use this for result_json / error_message. */
char* nimojs_alloc_string(const char* s);

/* Return the last error message (caller must free with nimojs_free_string). */
char* nimojs_last_error(void);

/* Return the last error kind name, e.g. "TypeError", "SyntaxError",
 * "InterruptedError" or "MemoryLimitError". Thread-local; valid until the next
 * API call on this thread. Do not free. */
const char* nimojs_last_error_name(void);

/* ------------------------------------------------------------------------- */
/* Runtime lifecycle & options                                               */
/* ------------------------------------------------------------------------- */

typedef struct NimoRuntimeOptions {
  int64_t memory_limit_bytes;  /* 0 = unlimited */
  int mutable_intrinsics;      /* non-zero allows patching built-in prototypes */
  int disable_dynamic_code;    /* non-zero blocks eval / new Function */
  int64_t timeout_ms;          /* per eval/load/call deadline; 0 = none */
  int64_t max_stack_bytes;     /* 0 = 1 MiB default */
  int64_t gc_threshold_bytes;  /* 0 = QuickJS default */
} NimoRuntimeOptions;

/* Create/destroy an isolated JS runtime. */
NimoHandle nimojs_runtime_new(int64_t memory_limit_bytes, int mutable_intrinsics,
                              int disable_dynamic_code);
NimoHandle nimojs_runtime_new_ex(const NimoRuntimeOptions* opts);
int nimojs_runtime_install_webapi(NimoHandle rt);
void nimojs_runtime_free(NimoHandle rt);

/* Runtime tuning after creation (return 1 on success, 0 on invalid handle). */
int nimojs_runtime_set_memory_limit(NimoHandle rt, int64_t bytes);
int nimojs_runtime_set_timeout_ms(NimoHandle rt, int64_t ms);
int nimojs_runtime_set_max_stack_size(NimoHandle rt, int64_t bytes);
int nimojs_runtime_gc(NimoHandle rt);

/* JSON object with stats + detailed memory usage. Caller frees. */
char* nimojs_runtime_stats_json(NimoHandle rt);

/* Thread-safe interrupt control. */
void nimojs_runtime_interrupt(NimoHandle rt, const char* reason);
void nimojs_runtime_clear_interrupt(NimoHandle rt);

/* ------------------------------------------------------------------------- */
/* Script / bytecode evaluation                                              */
/* ------------------------------------------------------------------------- */

/* Evaluate classic JS script and return JSON-encoded result (or NULL on error). */
char* nimojs_runtime_eval_json(NimoHandle rt, const char* code, const char* name);

/* Evaluate a classic script; is_typescript != 0 strips TypeScript types,
 * strict != 0 forces strict mode. Returns JSON-encoded result or NULL. */
char* nimojs_runtime_eval_script_json(NimoHandle rt, const char* code,
                                      const char* name, int is_typescript, int strict);

/* Compile a classic script to bytecode (trusted input only). Returns a buffer
 * freed with nimojs_free_bytes, or NULL on error; *out_len receives its size. */
unsigned char* nimojs_compile_bytecode(NimoHandle rt, const char* name,
                                       const char* source, int is_typescript,
                                       size_t* out_len);
char* nimojs_runtime_eval_bytecode_json(NimoHandle rt, const unsigned char* data,
                                        size_t len);

/* ------------------------------------------------------------------------- */
/* Modules                                                                   */
/* ------------------------------------------------------------------------- */

/* Compile JS or TypeScript ES module (is_typescript != 0 for TS). */
NimoHandle nimojs_compile(const char* name, const char* source, int is_typescript);
void nimojs_module_free(NimoHandle mod);

/* Module metadata: caller frees the returned string / JSON array string. */
char* nimojs_module_name(NimoHandle mod);
char* nimojs_module_exports_json(NimoHandle mod);

/* Load a compiled module into a runtime (returns 1 on success, 0 on error).
 * Multiple modules may be loaded into one runtime. */
int nimojs_runtime_load(NimoHandle rt, NimoHandle mod);

/* Call an exported function with a JSON array of arguments; returns JSON result (or NULL on error). */
char* nimojs_runtime_call_json(NimoHandle rt, const char* export_name, const char* args_json_array);

/* Call an export from a specific loaded module (module_name NULL/"" = latest). */
char* nimojs_runtime_call_export_json(NimoHandle rt, const char* module_name,
                                      const char* export_name,
                                      const char* args_json_array);

/* Read an exported value from a module namespace (module_name NULL/"" = latest
 * loaded module). Returns JSON text (caller frees) or NULL on error. */
char* nimojs_runtime_get_export_json(NimoHandle rt, const char* module_name,
                                     const char* export_name);

/* ------------------------------------------------------------------------- */
/* Globals & host functions                                                  */
/* ------------------------------------------------------------------------- */

/* Read/write a global as JSON. get returns NULL on error; JSON null for undefined. */
char* nimojs_runtime_get_global_json(NimoHandle rt, const char* name);
int nimojs_runtime_set_global_json(NimoHandle rt, const char* name, const char* json);

/* Call a global function (dotted paths like "obj.method" are supported) with a
 * JSON array of arguments. Returns JSON result (caller frees) or NULL. */
char* nimojs_runtime_call_global_json(NimoHandle rt, const char* path,
                                      const char* args_json_array);

/* Result strings must be allocated with nimojs_alloc_string; the library frees
 * them. Return 1 on success (*result_json may be NULL for undefined) or 0 on
 * error with *error_message set (thrown to JS as an Error). */
typedef int (*NimoJsHostCallback)(const char* args_json,
                                  char** result_json,
                                  char** error_message,
                                  void* user_data);

int nimojs_runtime_set_function(NimoHandle rt, const char* name,
                                NimoJsHostCallback cb, void* user_data, int length);

#ifdef __cplusplus
}
#endif

#endif /* NIMOJS_H */
