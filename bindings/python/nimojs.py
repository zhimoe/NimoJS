"""Pure-Python ctypes wrapper for the NimoJS shared library (libnimojs)."""

from __future__ import annotations

import ctypes
import json
import os
import platform
from pathlib import Path
from typing import Any


class NimoJSError(RuntimeError):
    """Raised when NimoJS compilation or execution fails."""


# os.add_dll_directory returns a handle that must stay alive for the
# directory to remain in the DLL search path.
_dll_directory_handles: list[Any] = []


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

    lib.nimojs_init.argtypes = []
    lib.nimojs_init.restype = None

    lib.nimojs_free_string.argtypes = [ctypes.c_void_p]
    lib.nimojs_free_string.restype = None

    lib.nimojs_last_error.argtypes = []
    lib.nimojs_last_error.restype = ctypes.c_void_p

    lib.nimojs_runtime_new.argtypes = [ctypes.c_int64, ctypes.c_int, ctypes.c_int]
    lib.nimojs_runtime_new.restype = ctypes.c_int64

    lib.nimojs_runtime_install_webapi.argtypes = [ctypes.c_int64]
    lib.nimojs_runtime_install_webapi.restype = ctypes.c_int

    lib.nimojs_runtime_free.argtypes = [ctypes.c_int64]
    lib.nimojs_runtime_free.restype = None

    lib.nimojs_runtime_interrupt.argtypes = [ctypes.c_int64, ctypes.c_char_p]
    lib.nimojs_runtime_interrupt.restype = None

    lib.nimojs_runtime_clear_interrupt.argtypes = [ctypes.c_int64]
    lib.nimojs_runtime_clear_interrupt.restype = None

    lib.nimojs_runtime_eval_json.argtypes = [ctypes.c_int64, ctypes.c_char_p, ctypes.c_char_p]
    lib.nimojs_runtime_eval_json.restype = ctypes.c_void_p

    lib.nimojs_compile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int]
    lib.nimojs_compile.restype = ctypes.c_int64

    lib.nimojs_module_free.argtypes = [ctypes.c_int64]
    lib.nimojs_module_free.restype = None

    lib.nimojs_runtime_load.argtypes = [ctypes.c_int64, ctypes.c_int64]
    lib.nimojs_runtime_load.restype = ctypes.c_int

    lib.nimojs_runtime_call_json.argtypes = [ctypes.c_int64, ctypes.c_char_p, ctypes.c_char_p]
    lib.nimojs_runtime_call_json.restype = ctypes.c_void_p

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
    msg = _take_cstring(lib, lib.nimojs_last_error()) or "unknown NimoJS error"
    raise NimoJSError(msg)


class Module:
    """Compiled JavaScript or TypeScript ES module."""

    def __init__(self, lib: ctypes.CDLL, handle: int) -> None:
        self._lib = lib
        self._handle = handle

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
        webapi: bool = False,
        lib_path: str | os.PathLike[str] | None = None,
    ) -> None:
        # Set both before loading so __del__ is safe when _load_library raises.
        self._lib = None
        self._handle = 0
        self._lib = _load_library(lib_path)
        self._handle = self._lib.nimojs_runtime_new(
            int(memory_limit),
            1 if mutable_intrinsics else 0,
            1 if disable_dynamic_code else 0,
        )
        if not self._handle:
            _raise_last_error(self._lib)
        if webapi:
            if not self._lib.nimojs_runtime_install_webapi(self._handle):
                _raise_last_error(self._lib)

    def eval(self, code: str, name: str = "<eval>") -> Any:
        """Evaluate JavaScript code and return the JSON-decoded Python value."""
        ptr = self._lib.nimojs_runtime_eval_json(
            self._handle, code.encode("utf-8"), name.encode("utf-8")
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
        return Module(self._lib, h)

    def load(self, module: Module) -> None:
        """Load a compiled module into this runtime."""
        if not self._lib.nimojs_runtime_load(self._handle, module._handle):
            _raise_last_error(self._lib)

    def call(self, export_name: str, *args: Any) -> Any:
        """Call an exported function with Python arguments (JSON-marshaled)."""
        payload = json.dumps(list(args)).encode("utf-8")
        ptr = self._lib.nimojs_runtime_call_json(
            self._handle, export_name.encode("utf-8"), payload
        )
        if not ptr:
            _raise_last_error(self._lib)
        return json.loads(_take_cstring(self._lib, ptr) or "null")

    def interrupt(self, reason: str = "interrupted") -> None:
        """Thread-safe: interrupt a running script from another Python thread."""
        self._lib.nimojs_runtime_interrupt(self._handle, reason.encode("utf-8"))

    def clear_interrupt(self) -> None:
        self._lib.nimojs_runtime_clear_interrupt(self._handle)

    def close(self) -> None:
        if self._handle:
            self._lib.nimojs_runtime_free(self._handle)
            self._handle = 0

    def __enter__(self) -> "Runtime":
        return self

    def __exit__(self, *_: Any) -> None:
        self.close()

    def __del__(self) -> None:
        self.close()
