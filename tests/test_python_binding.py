"""Tests for the Python ctypes binding (run after `nimble build_lib`).

Usage: python3 tests/test_python_binding.py
"""

from __future__ import annotations

import json
import sys
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "bindings" / "python"))

import nimojs  # noqa: E402


class PythonBindingTests(unittest.TestCase):
    def test_versions(self) -> None:
        self.assertEqual(nimojs.library_version(), "0.3.0")
        self.assertEqual(nimojs.quickjs_version(), "0.18.0")

    def test_eval_script_typescript_and_strict(self) -> None:
        with nimojs.Runtime() as rt:
            self.assertEqual(rt.eval("1 + 2 * 3"), 7)
            self.assertEqual(rt.eval("({a: [1, 2]})"), {"a": [1, 2]})
            self.assertEqual(
                rt.eval("const x: number = 21; x * 2", typescript=True), 42
            )
            self.assertEqual(rt.eval_script("let s: string = 'hi'; s + '!'", typescript=True), "hi!")
            with self.assertRaises(nimojs.NimoJSError) as ctx:
                rt.eval("undeclared_global_py = 1", strict=True)
            self.assertEqual(ctx.exception.name, "ReferenceError")
            rt.eval_script("undeclared_ok_py = 5")
            self.assertEqual(rt.eval("undeclared_ok_py"), 5)

    def test_modules_multi_load_and_metadata(self) -> None:
        with nimojs.Runtime() as rt:
            with rt.compile(
                "a.ts",
                "export const v: number = 1; export function who(): string { return 'a'; }",
                typescript=True,
            ) as ma, rt.compile(
                "b.js", "export const v = 2; export function who(){ return 'b'; }"
            ) as mb:
                self.assertEqual(ma.name, "a.ts")
                self.assertEqual(ma.exports, ["v", "who"])
                rt.load(ma)
                rt.load(mb)
                self.assertEqual(rt.call("who"), "b")
                self.assertEqual(rt.call("who", module_name="a.ts"), "a")
                self.assertEqual(ma.call("who"), "a")
                self.assertEqual(mb.call("who"), "b")
                self.assertEqual(rt.get_export("v", "a.ts"), 1)
                self.assertEqual(rt.get_export("v"), 2)
                self.assertEqual(rt.call("who", module_name="missing.js"), "b")  # fallback latest
                with self.assertRaises(nimojs.NimoJSError):
                    ma.call("nope")

    def test_globals_and_dotted_calls(self) -> None:
        with nimojs.Runtime() as rt:
            rt.set_global("payload", {"n": 3, "name": "nimo"})
            self.assertEqual(rt.get_global("payload"), {"n": 3, "name": "nimo"})
            self.assertEqual(rt.eval("payload.n * 2"), 6)
            rt.eval("function add(a, b) { return a + b; }")
            self.assertEqual(rt.get("add")(20, 22), 42)
            rt.eval("globalThis.tools = { mul: (a, b) => a * b, obj: { id: (x) => x } };")
            self.assertEqual(rt.call_global("tools.mul", 6, 7), 42)
            self.assertEqual(rt.get("tools.obj.id")(9), 9)
            with self.assertRaises(nimojs.NimoJSError) as ctx:
                rt.call_global("tools.nope")
            self.assertEqual(ctx.exception.name, "HookNotFoundError")

    def test_host_callable(self) -> None:
        with nimojs.Runtime() as rt:
            rt.add_callable("py_add", lambda a, b: a + b, length=2)
            self.assertEqual(rt.eval("py_add(2, 3)"), 5)
            rt.add_callable("py_obj", lambda x: {"doubled": x * 2, "xs": [x]})
            self.assertEqual(rt.eval("py_obj(4).doubled"), 8)
            self.assertEqual(rt.eval("py_obj(4).xs"), [4])

            def boom():
                raise ValueError("bad input")

            rt.add_callable("py_boom", boom)
            self.assertEqual(
                rt.eval("(() => { try { py_boom(); } catch (e) { return e.message; } })()"),
                "bad input",
            )
            self.assertEqual(rt.eval("typeof py_add"), "function")

    def test_bytecode_across_runtimes(self) -> None:
        with nimojs.Runtime() as rt1:
            source = "const xs = [1, 2, 3, 4]; xs.reduce((a, b) => a + b, 1);"
            bc = rt1.compile_bytecode(source, "sum.js")
            self.assertGreater(len(bc), 0)
            self.assertEqual(rt1.eval_bytecode(bc), 11)
            ts_bc = rt1.compile_bytecode("const n: number = 7; n * 6;", "ts.ts", typescript=True)
        with nimojs.Runtime() as rt2:
            self.assertEqual(rt2.eval_bytecode(bc), 11)
            self.assertEqual(rt2.eval_bytecode(ts_bc), 42)
            with self.assertRaises(nimojs.NimoJSError):
                rt2.eval_bytecode(b"")

    def test_limits_stats_and_errors(self) -> None:
        with nimojs.Runtime(timeout_ms=100, memory_limit=8 * 1024 * 1024) as rt:
            with self.assertRaises(nimojs.NimoJSError) as ctx:
                rt.eval("while (true) {}")
            self.assertEqual(ctx.exception.name, "InterruptedError")
            self.assertIn("interrupted", str(ctx.exception))
            rt.clear_interrupt()

        rt = nimojs.Runtime()
        try:
            rt.set_time_limit(0.05)
            with self.assertRaises(nimojs.NimoJSError) as ctx:
                rt.eval("for (;;) {}")
            self.assertEqual(ctx.exception.name, "InterruptedError")
        finally:
            rt.close()

        rt = nimojs.Runtime(memory_limit=1024 * 1024, timeout_ms=3000)
        try:
            with self.assertRaises(nimojs.NimoJSError) as ctx:
                rt.eval("let a = []; for (;;) a.push('x'.repeat(4096));")
            self.assertEqual(ctx.exception.name, "MemoryLimitError")
        finally:
            rt.close()

        rt = nimojs.Runtime()
        try:
            with self.assertRaises(nimojs.NimoJSError) as ctx:
                rt.compile("bad.js", "export const = ;")
            self.assertEqual(ctx.exception.name, "SyntaxError")
            with self.assertRaises(nimojs.NimoJSError) as ctx:
                rt.eval("throw new TypeError('bad')")
            self.assertEqual(ctx.exception.name, "TypeError")
            stats = rt.stats()
            self.assertGreater(stats["allocBytes"], 0)
            self.assertIn("memoryUsage", stats)
            rt.gc()
            rt.set_memory_limit(4 * 1024 * 1024)
            rt.set_max_stack_size(256 * 1024)
            self.assertEqual(rt.eval("1 + 1"), 2)
        finally:
            rt.close()

    def test_interrupt_from_thread_preserves_reason(self) -> None:
        rt = nimojs.Runtime()
        try:
            threading.Timer(0.05, lambda: rt.interrupt("python timeout")).start()
            with self.assertRaises(nimojs.NimoJSError) as ctx:
                rt.eval("while (true) {}")
            self.assertEqual(ctx.exception.name, "InterruptedError")
            self.assertIn("python timeout", str(ctx.exception))
            rt.clear_interrupt()
            self.assertEqual(rt.eval("2 + 2"), 4)
        finally:
            rt.close()

    def test_function_worker_and_context_alias(self) -> None:
        self.assertIs(nimojs.Context, nimojs.Runtime)
        with nimojs.Function("mul", "function mul(a, b) { return a * b; }") as fn:
            self.assertEqual(fn(6, 7), 42)
            results: list[int] = []

            def worker(n: int) -> None:
                results.append(fn(n, 2))

            threads = [threading.Thread(target=worker, args=(i,)) for i in range(6)]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            self.assertEqual(sorted(results), [0, 2, 4, 6, 8, 10])
        with self.assertRaises(RuntimeError):
            fn(1, 2)  # closed

        with self.assertRaises(nimojs.NimoJSError):
            nimojs.Function("missing", "function other() {}")

    def test_context_manager_and_double_close(self) -> None:
        rt = nimojs.Runtime()
        rt.close()
        rt.close()
        rt.interrupt()  # interrupting a freed handle must be a no-op


if __name__ == "__main__":
    unittest.main(verbosity=2)
