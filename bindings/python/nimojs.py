"""Pure-Python ctypes wrapper for the NimoJS shared library (libnimojs).

Zero third-party dependencies. Works on Python 3.9+ with the shared library
built by `nimble build_lib`.
"""

from __future__ import annotations

import ctypes
import json
import os
import platform
import queue
import threading
from pathlib import Path
from typing import Any, Callable


class NimoJSError(RuntimeError):
    """Raised when NimoJS compilation or execution fails.

    `name` holds the error kind reported by the library (for example
    "TypeError", "SyntaxError", "InterruptedError" or "MemoryLimitError").
    """

    def __init__(self, message: str = "", name: str = "Error") -> None:
        super().__init__(message)
        self.name = name

    @property
    def error_name(self) -> str:
        return self.name


# os.add_dll_directory returns a handle that must stay alive for the
# directory to remain in the DLL search path.
_dll_directory_handles: list[Any] = []


class _RuntimeOptions(ctypes.Structure):
    _fields_ = [
        ("memory_limit_bytes", ctypes.c_int64),
        ("mutable_intrinsics", ctypes.c_int),
        ("disable_dynamic_code", ctypes.c_int),
        ("timeout_ms", ctypes.c_int64),
        ("max_stack_bytes", ctypes.c_int64),
        ("gc_threshold_bytes", ctypes.c_int64),
    ]


# int (*)(const char* args_json, char** result_json, char** error_message, void* user_data)
_HOST_CALLBACK_TYPE = ctypes.CFUNCTYPE(
    ctypes.c_int,
    ctypes.c_char_p,
    ctypes.POINTER(ctypes.c_void_p),
    ctypes.POINTER(ctypes.c_void_p),
    ctypes.c_void_p,
)


def _default_lib_name() -> str:
    sys_name = platform.system()
    if sys_name == "Darwin":
        return "libnimojs.dylib"
    if sys_name == "Windows":
        return "nimojs.dll"
    return "libnimojs.so"


def _load_library(lib_path: str | os.PathLike[str] | None = None) -> ctypes.CDLL:
    if lib_path is None:
        env_path = os.environ.get("NIMOJS_LIB")
        if env_path:
            lib_path = env_path
        else:
            repo_root = Path(__file__).resolve().parents[2]
            candidate = repo_root / _default_lib_name()
            lib_path = str(candidate if candidate.exists() else _default_lib_name())

    if os.name == "nt":
        # Since Python 3.8 the Windows loader ignores PATH for dependent DLLs.
        # Let callers point at the MinGW runtime directory (and include the
        # loaded DLL's own directory).
        search_dirs: list[str] = []
        env_dirs = os.environ.get("NIMOJS_DLL_DIRS", "")
        if env_dirs:
            search_dirs.extend(p for p in env_dirs.split(os.pathsep) if p)
        if hasattr(os, "add_dll_directory"):
            try:
                search_dirs.append(str(Path(lib_path).resolve().parent))
            except OSError:
                pass
            for directory in search_dirs:
                try:
                    _dll_directory_handles.append(os.add_dll_directory(directory))
                except OSError:
                    pass

    lib = ctypes.CDLL(str(lib_path))

    def bind(name: str, argtypes: list[Any], restype: Any) -> None:
        fn = getattr(lib, name)
        fn.argtypes = argtypes
        fn.restype = restype

    bind("nimojs_init", [], None)
    bind("nimojs_version", [], ctypes.c_char_p)
    bind("nimojs_quickjs_version", [], ctypes.c_char_p)
    bind("nimojs_free_string", [ctypes.c_void_p], None)
    bind("nimojs_free_bytes", [ctypes.c_void_p], None)
    bind("nimojs_alloc_string", [ctypes.c_char_p], ctypes.c_void_p)
    bind("nimojs_last_error", [], ctypes.c_void_p)
    bind("nimojs_last_error_name", [], ctypes.c_char_p)

    bind("nimojs_runtime_new", [ctypes.c_int64, ctypes.c_int, ctypes.c_int], ctypes.c_int64)
    bind("nimojs_runtime_new_ex", [ctypes.POINTER(_RuntimeOptions)], ctypes.c_int64)
    bind("nimojs_runtime_install_webapi", [ctypes.c_int64], ctypes.c_int)
    bind("nimojs_runtime_free", [ctypes.c_int64], None)
    bind("nimojs_runtime_set_memory_limit", [ctypes.c_int64, ctypes.c_int64], ctypes.c_int)
    bind("nimojs_runtime_set_timeout_ms", [ctypes.c_int64, ctypes.c_int64], ctypes.c_int)
    bind("nimojs_runtime_set_max_stack_size", [ctypes.c_int64, ctypes.c_int64], ctypes.c_int)
    bind("nimojs_runtime_gc", [ctypes.c_int64], ctypes.c_int)
    bind("nimojs_runtime_stats_json", [ctypes.c_int64], ctypes.c_void_p)
    bind("nimojs_runtime_interrupt", [ctypes.c_int64, ctypes.c_char_p], None)
    bind("nimojs_runtime_clear_interrupt", [ctypes.c_int64], None)

    bind("nimojs_runtime_eval_json", [ctypes.c_int64, ctypes.c_char_p, ctypes.c_char_p], ctypes.c_void_p)
    bind(
        "nimojs_runtime_eval_script_json",
        [ctypes.c_int64, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int, ctypes.c_int],
        ctypes.c_void_p,
    )
    bind(
        "nimojs_compile_bytecode",
        [ctypes.c_int64, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int, ctypes.POINTER(ctypes.c_size_t)],
        ctypes.c_void_p,
    )
    bind(
        "nimojs_runtime_eval_bytecode_json",
        [ctypes.c_int64, ctypes.c_void_p, ctypes.c_size_t],
        ctypes.c_void_p,
    )

    bind("nimojs_compile", [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int], ctypes.c_int64)
    bind("nimojs_module_free", [ctypes.c_int64], None)
    bind("nimojs_module_name", [ctypes.c_int64], ctypes.c_void_p)
    bind("nimojs_module_exports_json", [ctypes.c_int64], ctypes.c_void_p)
    bind("nimojs_runtime_load", [ctypes.c_int64, ctypes.c_int64], ctypes.c_int)
    bind("nimojs_runtime_call_json", [ctypes.c_int64, ctypes.c_char_p, ctypes.c_char_p], ctypes.c_void_p)
    bind(
        "nimojs_runtime_call_export_json",
        [ctypes.c_int64, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p],
        ctypes.c_void_p,
    )
    bind("nimojs_runtime_get_export_json", [ctypes.c_int64, ctypes.c_char_p, ctypes.c_char_p], ctypes.c_void_p)

    bind("nimojs_runtime_get_global_json", [ctypes.c_int64, ctypes.c_char_p], ctypes.c_void_p)
    bind("nimojs_runtime_set_global_json", [ctypes.c_int64, ctypes.c_char_p, ctypes.c_char_p], ctypes.c_int)
    bind("nimojs_runtime_call_global_json", [ctypes.c_int64, ctypes.c_char_p, ctypes.c_char_p], ctypes.c_void_p)
    bind(
        "nimojs_runtime_set_function",
        [ctypes.c_int64, ctypes.c_char_p, _HOST_CALLBACK_TYPE, ctypes.c_void_p, ctypes.c_int],
        ctypes.c_int,
    )

    lib.nimojs_init()
    return lib


def _take_cstring(lib: ctypes.CDLL, ptr: int | None) -> str | None:
    if not ptr:
        return None
    try:
        return ctypes.string_at(ptr).decode("utf-8")
    finally:
        lib.nimojs_free_string(ptr)


def _raise_last_error(lib: ctypes.CDLL) -> None:
    raw_name = lib.nimojs_last_error_name()
    name = raw_name.decode("utf-8", "replace") if raw_name else "Error"
    msg = _take_cstring(lib, lib.nimojs_last_error()) or "unknown NimoJS error"
    raise NimoJSError(msg, name)


def library_version(lib_path: str | os.PathLike[str] | None = None) -> str:
    """Return the NimoJS shared-library version string."""
    lib = _load_library(lib_path)
    return (lib.nimojs_version() or b"").decode("utf-8")


def quickjs_version(lib_path: str | os.PathLike[str] | None = None) -> str:
    """Return the embedded QuickJS-NG version string."""
    lib = _load_library(lib_path)
    return (lib.nimojs_quickjs_version() or b"").decode("utf-8")


class Module:
    """Compiled JavaScript or TypeScript ES module."""

    def __init__(self, lib: ctypes.CDLL, handle: int) -> None:
        self._lib = lib
        self._handle = handle
        self._rt_handle = 0

    @property
    def name(self) -> str:
        if not self._handle:
            return ""
        return _take_cstring(self._lib, self._lib.nimojs_module_name(self._handle)) or ""

    @property
    def exports(self) -> list[str]:
        if not self._handle:
            return []
        raw = _take_cstring(self._lib, self._lib.nimojs_module_exports_json(self._handle))
        return json.loads(raw or "[]")

    def call(self, export_name: str, *args: Any) -> Any:
        """Call an export from this module with JSON-marshaled arguments."""
        if not self._handle:
            raise NimoJSError("module is closed")
        if not self._rt_handle:
            raise NimoJSError("module is not loaded in a runtime")
        payload = json.dumps(list(args)).encode("utf-8")
        ptr = self._lib.nimojs_runtime_call_export_json(
            self._rt_handle, self.name.encode("utf-8"), export_name.encode("utf-8"), payload
        )
        if not ptr:
            _raise_last_error(self._lib)
        return json.loads(_take_cstring(self._lib, ptr) or "null")

    def close(self) -> None:
        if self._handle:
            self._lib.nimojs_module_free(self._handle)
            self._handle = 0

    def __enter__(self) -> "Module":
        return self

    def __exit__(self, *_: Any) -> None:
        self.close()

    def __del__(self) -> None:
        self.close()


class Runtime:
    """Isolated NimoJS JavaScript/TypeScript execution sandbox."""

    def __init__(
        self,
        *,
        memory_limit: int = 0,
        mutable_intrinsics: bool = False,
        disable_dynamic_code: bool = False,
        timeout_ms: int = 0,
        max_stack_bytes: int = 0,
        gc_threshold: int = 0,
        webapi: bool = False,
        lib_path: str | os.PathLike[str] | None = None,
    ) -> None:
        # Set both before loading so __del__ is safe when _load_library raises.
        self._lib: Any = None
        self._handle = 0
        self._callbacks: list[Any] = []
        self._lib = _load_library(lib_path)
        opts = _RuntimeOptions(
            memory_limit_bytes=int(memory_limit),
            mutable_intrinsics=1 if mutable_intrinsics else 0,
            disable_dynamic_code=1 if disable_dynamic_code else 0,
            timeout_ms=int(timeout_ms),
            max_stack_bytes=int(max_stack_bytes),
            gc_threshold_bytes=int(gc_threshold),
        )
        self._handle = self._lib.nimojs_runtime_new_ex(ctypes.byref(opts))
        if not self._handle:
            _raise_last_error(self._lib)
        if webapi:
            if not self._lib.nimojs_runtime_install_webapi(self._handle):
                _raise_last_error(self._lib)

    # -- evaluation -------------------------------------------------------

    def eval(
        self,
        code: str,
        name: str = "<eval>",
        *,
        typescript: bool = False,
        strict: bool = False,
    ) -> Any:
        """Evaluate JavaScript (or TypeScript with `typescript=True`) and decode JSON."""
        if typescript or strict:
            return self.eval_script(code, name, typescript=typescript, strict=strict)
        ptr = self._lib.nimojs_runtime_eval_json(
            self._handle, code.encode("utf-8"), name.encode("utf-8")
        )
        if not ptr:
            _raise_last_error(self._lib)
        return json.loads(_take_cstring(self._lib, ptr) or "null")

    def eval_script(
        self,
        code: str,
        name: str = "<script>",
        *,
        typescript: bool = False,
        strict: bool = False,
    ) -> Any:
        """Evaluate a classic script (JS or type-stripped TS)."""
        ptr = self._lib.nimojs_runtime_eval_script_json(
            self._handle,
            code.encode("utf-8"),
            name.encode("utf-8"),
            1 if typescript else 0,
            1 if strict else 0,
        )
        if not ptr:
            _raise_last_error(self._lib)
        return json.loads(_take_cstring(self._lib, ptr) or "null")

    def compile(self, name: str, source: str, *, typescript: bool = False) -> Module:
        """Compile a JS or TypeScript ES module."""
        h = self._lib.nimojs_compile(
            name.encode("utf-8"), source.encode("utf-8"), 1 if typescript else 0
        )
        if not h:
            _raise_last_error(self._lib)
        mod = Module(self._lib, h)
        mod._rt_handle = self._handle
        return mod

    def load(self, module: Module) -> None:
        """Load a compiled module into this runtime (multiple modules allowed)."""
        if not self._lib.nimojs_runtime_load(self._handle, module._handle):
            _raise_last_error(self._lib)
        module._rt_handle = self._handle

    def call(self, export_name: str, *args: Any, module_name: str | None = None) -> Any:
        """Call an exported function with Python arguments (JSON-marshaled)."""
        payload = json.dumps(list(args)).encode("utf-8")
        if module_name:
            ptr = self._lib.nimojs_runtime_call_export_json(
                self._handle,
                module_name.encode("utf-8"),
                export_name.encode("utf-8"),
                payload,
            )
        else:
            ptr = self._lib.nimojs_runtime_call_json(
                self._handle, export_name.encode("utf-8"), payload
            )
        if not ptr:
            _raise_last_error(self._lib)
        return json.loads(_take_cstring(self._lib, ptr) or "null")

    def get_export(self, export_name: str, module_name: str | None = None) -> Any:
        """Read an exported value (JSON-decoded) from the latest or named module."""
        ptr = self._lib.nimojs_runtime_get_export_json(
            self._handle,
            module_name.encode("utf-8") if module_name else None,
            export_name.encode("utf-8"),
        )
        if not ptr:
            _raise_last_error(self._lib)
        return json.loads(_take_cstring(self._lib, ptr) or "null")

    # -- bytecode ---------------------------------------------------------

    def compile_bytecode(
        self, source: str, name: str = "<bytecode>", *, typescript: bool = False
    ) -> bytes:
        """Compile a classic script to QuickJS bytecode (trusted input only)."""
        out_len = ctypes.c_size_t(0)
        ptr = self._lib.nimojs_compile_bytecode(
            self._handle,
            name.encode("utf-8"),
            source.encode("utf-8"),
            1 if typescript else 0,
            ctypes.byref(out_len),
        )
        if not ptr:
            _raise_last_error(self._lib)
        try:
            return ctypes.string_at(ptr, out_len.value)
        finally:
            self._lib.nimojs_free_bytes(ptr)

    def eval_bytecode(self, data: bytes) -> Any:
        """Evaluate bytecode produced by `compile_bytecode`."""
        if not data:
            raise NimoJSError("empty bytecode", "TypeError")
        buf = (ctypes.c_ubyte * len(data)).from_buffer_copy(data)
        ptr = self._lib.nimojs_runtime_eval_bytecode_json(
            self._handle, ctypes.cast(buf, ctypes.c_void_p), len(data)
        )
        if not ptr:
            _raise_last_error(self._lib)
        return json.loads(_take_cstring(self._lib, ptr) or "null")

    # -- globals, host functions and calls --------------------------------

    def get_global(self, name: str) -> Any:
        ptr = self._lib.nimojs_runtime_get_global_json(self._handle, name.encode("utf-8"))
        if not ptr:
            _raise_last_error(self._lib)
        return json.loads(_take_cstring(self._lib, ptr) or "null")

    def set_global(self, name: str, value: Any) -> None:
        payload = json.dumps(value).encode("utf-8")
        if not self._lib.nimojs_runtime_set_global_json(
            self._handle, name.encode("utf-8"), payload
        ):
            _raise_last_error(self._lib)

    def call_global(self, path: str, *args: Any) -> Any:
        """Call a global function (dotted paths like "obj.method" work)."""
        payload = json.dumps(list(args)).encode("utf-8")
        ptr = self._lib.nimojs_runtime_call_global_json(
            self._handle, path.encode("utf-8"), payload
        )
        if not ptr:
            _raise_last_error(self._lib)
        return json.loads(_take_cstring(self._lib, ptr) or "null")

    def get(self, name: str) -> "_JsFunction":
        """Return a callable proxy for a global function path (quickjs-style)."""
        return _JsFunction(self, name)

    def add_callable(self, name: str, fn: Callable[..., Any], *, length: int = 0) -> None:
        """Expose a Python callable as a global JS function.

        Arguments arrive as decoded JSON values; the return value is encoded as
        JSON. Python exceptions become catchable JS `Error`s.
        """
        lib = self._lib
        rt_handle = self._handle

        def _bridge(args_json: bytes | None, result_out: Any, error_out: Any, _user_data: Any) -> int:
            try:
                raw = args_json.decode("utf-8") if args_json else "[]"
                args = json.loads(raw)
                if not isinstance(args, list):
                    args = [args]
                value = fn(*args)
                payload = json.dumps(value, ensure_ascii=False).encode("utf-8")
                result_out[0] = lib.nimojs_alloc_string(payload)
                return 1
            except BaseException as exc:  # noqa: BLE001 - propagate to JS
                payload = str(exc).encode("utf-8", "replace")
                error_out[0] = lib.nimojs_alloc_string(payload)
                return 0

        cb = _HOST_CALLBACK_TYPE(_bridge)
        self._callbacks.append(cb)
        if not lib.nimojs_runtime_set_function(
            rt_handle, name.encode("utf-8"), cb, None, int(length)
        ):
            _raise_last_error(lib)

    # -- limits, introspection, lifecycle ---------------------------------

    def set_memory_limit(self, bytes_limit: int) -> None:
        if not self._lib.nimojs_runtime_set_memory_limit(self._handle, int(bytes_limit)):
            _raise_last_error(self._lib)

    def set_time_limit(self, seconds: float) -> None:
        """Set the per-call execution deadline in seconds (0 disables)."""
        if not self._lib.nimojs_runtime_set_timeout_ms(self._handle, int(seconds * 1000)):
            _raise_last_error(self._lib)

    def set_max_stack_size(self, bytes_limit: int) -> None:
        if not self._lib.nimojs_runtime_set_max_stack_size(self._handle, int(bytes_limit)):
            _raise_last_error(self._lib)

    def gc(self) -> None:
        if not self._lib.nimojs_runtime_gc(self._handle):
            _raise_last_error(self._lib)

    def stats(self) -> dict[str, Any]:
        raw = _take_cstring(self._lib, self._lib.nimojs_runtime_stats_json(self._handle))
        if raw is None:
            _raise_last_error(self._lib)
        return json.loads(raw)

    def interrupt(self, reason: str = "interrupted") -> None:
        """Thread-safe: interrupt a running script from another Python thread."""
        self._lib.nimojs_runtime_interrupt(self._handle, reason.encode("utf-8"))

    def clear_interrupt(self) -> None:
        self._lib.nimojs_runtime_clear_interrupt(self._handle)

    def close(self) -> None:
        if self._handle:
            self._lib.nimojs_runtime_free(self._handle)
            self._handle = 0
            self._callbacks = []

    def __enter__(self) -> "Runtime":
        return self

    def __exit__(self, *_: Any) -> None:
        self.close()

    def __del__(self) -> None:
        self.close()


class _JsFunction:
    """Callable proxy for a global JS function path bound to a Runtime."""

    def __init__(self, runtime: Runtime, path: str) -> None:
        self._runtime = runtime
        self._path = path

    def __call__(self, *args: Any) -> Any:
        return self._runtime.call_global(self._path, *args)


# Migration alias for users coming from the `quickjs` / `quickjs-ng` Python package.
Context = Runtime


class Function:
    """Thread-safe JS function wrapper owning a Runtime on a worker thread.

    Mirrors the `quickjs.Function` helper from the Python quickjs-ng binding:

        f = Function("add", "function add(a, b) { return a + b; }")
        f(2, 3)  # 5

    Calls from any thread are serialized on the owning worker thread.
    """

    def __init__(
        self,
        name: str,
        code: str,
        *,
        memory_limit: int = 0,
        timeout_ms: int = 0,
        stack_size: int = 0,
        typescript: bool = False,
        lib_path: str | os.PathLike[str] | None = None,
    ) -> None:
        if not name.isidentifier():
            raise ValueError(f"invalid function name: {name!r}")
        self._name = name
        self._queue: "queue.Queue[Any]" = queue.Queue()
        self._ready = threading.Event()
        self._closed = False
        self._init_error: BaseException | None = None
        self._thread = threading.Thread(
            target=self._worker,
            args=(code, memory_limit, timeout_ms, stack_size, typescript, lib_path),
            daemon=True,
        )
        self._thread.start()
        self._ready.wait()
        if self._init_error is not None:
            raise self._init_error

    def _worker(
        self,
        code: str,
        memory_limit: int,
        timeout_ms: int,
        stack_size: int,
        typescript: bool,
        lib_path: str | os.PathLike[str] | None,
    ) -> None:
        try:
            rt = Runtime(
                memory_limit=memory_limit,
                timeout_ms=timeout_ms,
                max_stack_bytes=stack_size,
                lib_path=lib_path,
            )
            try:
                rt.eval_script(code, name="<function>", typescript=typescript)
                kind = rt.eval(f"typeof {self._name}")
                if kind != "function":
                    raise NimoJSError(f"{self._name} is not a function", "TypeError")
            except BaseException:
                rt.close()
                raise
        except BaseException as exc:  # noqa: BLE001
            self._init_error = exc
            self._ready.set()
            return
        self._ready.set()
        try:
            while True:
                item = self._queue.get()
                if item is None:
                    break
                args, done, result = item
                try:
                    result["value"] = rt.call_global(self._name, *args)
                except BaseException as exc:  # noqa: BLE001
                    result["error"] = exc
                finally:
                    done.set()
        finally:
            rt.close()

    def __call__(self, *args: Any) -> Any:
        if self._closed:
            raise RuntimeError("Function is closed")
        done = threading.Event()
        result: dict[str, Any] = {}
        self._queue.put((args, done, result))
        done.wait()
        if "error" in result:
            raise result["error"]
        return result.get("value")

    def close(self) -> None:
        if not self._closed:
            self._closed = True
            self._queue.put(None)
            if self._thread.is_alive() and threading.current_thread() is not self._thread:
                self._thread.join(timeout=5)

    def __enter__(self) -> "Function":
        return self

    def __exit__(self, *_: Any) -> None:
        self.close()

    def __del__(self) -> None:
        try:
            self.close()
        except Exception:
            pass
