## Public embedding API for NimoJS (QuickJS-NG static core + moejs/Pi plugin architecture).
##
## The implementation lives under `nimojs/core/`; this module only re-exports it.

const NimoJsVersion* = "0.3.0"

import ./nimojs/core/[types, options, module, value, exception, runtime, json, pool]
import ./nimojs/syntax/[token, parser]
import ./nimojs/qjs/quickjs
import ./nimojs/engine/errors

export types, options, module, value, exception, runtime, json, pool
export token.SyntaxError
export parser.StopProc
export errors.NimoJsError, errors.InterruptedError, errors.MemoryLimitError,
       errors.ResolveError, errors.HookNotFoundError, errors.NotCallableError,
       errors.ForeignObjectError, errors.ModulePendingError, errors.TooDeepError,
       errors.TooLargeError, errors.InternalError
export quickjs.RawJSValue, quickjs.JSContext, quickjs.JSRuntime, quickjs.JSModuleDef,
       quickjs.JS_DUMP_LEAKS, quickjs.JS_ABORT_ON_LEAKS,
       quickjs.JS_TYPED_ARRAY_UINT8C, quickjs.JS_TYPED_ARRAY_INT8,
       quickjs.JS_TYPED_ARRAY_UINT8, quickjs.JS_TYPED_ARRAY_INT16,
       quickjs.JS_TYPED_ARRAY_UINT16, quickjs.JS_TYPED_ARRAY_INT32,
       quickjs.JS_TYPED_ARRAY_UINT32, quickjs.JS_TYPED_ARRAY_BIG_INT64,
       quickjs.JS_TYPED_ARRAY_BIG_UINT64, quickjs.JS_TYPED_ARRAY_FLOAT16,
       quickjs.JS_TYPED_ARRAY_FLOAT32, quickjs.JS_TYPED_ARRAY_FLOAT64
