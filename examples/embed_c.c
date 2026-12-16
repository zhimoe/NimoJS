/* Example: embedding NimoJS from C via the shared library (include/nimojs.h).
 *
 * Build the library first:  nimble build_lib
 * Then (macOS):  cc -Iinclude examples/embed_c.c -L. -lnimojs -Wl,-rpath,. -o embed_c && ./embed_c
 *     (Linux):  cc -Iinclude examples/embed_c.c -L. -lnimojs -Wl,-rpath,'$ORIGIN' -o embed_c && ./embed_c
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "nimojs.h"

static int host_add(const char *args_json, char **result_json,
                    char **error_message, void *user_data) {
  (void)user_data;
  /* Args arrive as a JSON array: "[20,22]". This demo parses two integers. */
  int a = 0, b = 0;
  if (sscanf(args_json, "[%d ,%d]", &a, &b) != 2) {
    *error_message = nimojs_alloc_string("expected two integers");
    return 0;
  }
  char buf[64];
  snprintf(buf, sizeof(buf), "%d", a + b);
  *result_json = nimojs_alloc_string(buf);
  return 1;
}

static void print_result(NimoHandle rt, char *json) {
  if (!json) {
    char *err = nimojs_last_error();
    fprintf(stderr, "error (%s): %s\n", nimojs_last_error_name(), err ? err : "unknown");
    nimojs_free_string(err);
    return;
  }
  printf("%s\n", json);
  nimojs_free_string(json);
}

int main(void) {
  nimojs_init();
  printf("NimoJS %s (QuickJS-NG %s)\n", nimojs_version(), nimojs_quickjs_version());

  NimoRuntimeOptions opts = {0};
  opts.memory_limit_bytes = 8 * 1024 * 1024;
  opts.timeout_ms = 2000;
  NimoHandle rt = nimojs_runtime_new_ex(&opts);
  if (!rt) {
    fprintf(stderr, "failed to create runtime\n");
    return 1;
  }

  /* 1. Evaluate JS */
  print_result(rt, nimojs_runtime_eval_json(rt, "Array.from({length: 5}, (_, i) => i * i).join(',')", "demo.js"));

  /* 2. Expose a C function to JS */
  if (!nimojs_runtime_set_function(rt, "c_add", host_add, NULL, 2)) {
    fprintf(stderr, "set_function failed\n");
  }
  print_result(rt, nimojs_runtime_eval_json(rt, "c_add(40, 2)", "demo.js"));

  /* 3. Compile a TypeScript module, load it and call an export */
  const char *ts = "export interface P { a: number; b: number; }\n"
                   "export function mul(p: P): number { return p.a * p.b; }\n";
  NimoHandle mod = nimojs_compile("calc.ts", ts, 1);
  if (!mod) {
    char *err = nimojs_last_error();
    fprintf(stderr, "compile failed: %s\n", err ? err : "unknown");
    return 1;
  }
  if (!nimojs_runtime_load(rt, mod)) {
    char *err = nimojs_last_error();
    fprintf(stderr, "load failed: %s\n", err ? err : "unknown");
  }
  print_result(rt, nimojs_runtime_call_json(rt, "mul", "[{\"a\":6,\"b\":7}]"));

  /* 4. Bytecode compile in one runtime and evaluate in another */
  size_t bc_len = 0;
  unsigned char *bc = nimojs_compile_bytecode(rt, "bc.js", "21 * 2;", 0, &bc_len);
  if (bc) {
    NimoHandle rt2 = nimojs_runtime_new(0, 0, 0);
    print_result(rt2, nimojs_runtime_eval_bytecode_json(rt2, bc, bc_len));
    nimojs_runtime_free(rt2);
    nimojs_free_bytes(bc);
  }

  nimojs_module_free(mod);
  nimojs_runtime_free(rt);
  return 0;
}
