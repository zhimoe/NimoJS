#ifndef NIMOJS_H
#define NIMOJS_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int64_t NimoHandle;

/* Initialize the NimoJS shared library (call once before other functions). */
void nimojs_init(void);

/* Free any string returned by nimojs_* functions. */
void nimojs_free_string(char* s);

/* Return the last error message (caller must free with nimojs_free_string). */
char* nimojs_last_error(void);

/* Create/destroy an isolated JS runtime. */
NimoHandle nimojs_runtime_new(int64_t memory_limit_bytes, int mutable_intrinsics, int disable_dynamic_code);
int nimojs_runtime_install_webapi(NimoHandle rt);
void nimojs_runtime_free(NimoHandle rt);

/* Thread-safe interrupt control. */
void nimojs_runtime_interrupt(NimoHandle rt, const char* reason);
void nimojs_runtime_clear_interrupt(NimoHandle rt);

/* Evaluate classic JS script and return JSON-encoded result (or NULL on error). */
char* nimojs_runtime_eval_json(NimoHandle rt, const char* code, const char* name);

/* Compile JS or TypeScript ES module (is_typescript != 0 for TS). */
NimoHandle nimojs_compile(const char* name, const char* source, int is_typescript);
void nimojs_module_free(NimoHandle mod);

/* Load a compiled module into a runtime (returns 1 on success, 0 on error). */
int nimojs_runtime_load(NimoHandle rt, NimoHandle mod);

/* Call an exported function with a JSON array of arguments; returns JSON result (or NULL on error). */
char* nimojs_runtime_call_json(NimoHandle rt, const char* export_name, const char* args_json_array);

#ifdef __cplusplus
}
#endif

#endif /* NIMOJS_H */
