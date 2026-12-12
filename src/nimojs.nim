## Public embedding API for NimoJS (QuickJS-NG static core + moejs/Pi plugin architecture).
##
## The implementation lives under `nimojs/core/`; this module only re-exports it.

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
       quickjs.JS_DUMP_LEAKS, quickjs.JS_ABORT_ON_LEAKS
