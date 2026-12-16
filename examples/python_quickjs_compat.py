#!/usr/bin/env python3
"""Migration example: using NimoJS from Python with a quickjs-ng-like API.

Build first:  nimble build_lib
Then run:     python3 examples/python_quickjs_compat.py

The binding exposes Context (alias of Runtime), eval/get/add_callable,
compile_bytecode/eval_bytecode, limit setters and the thread-safe Function helper.
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bindings" / "python"))

import nimojs as quickjs


def main() -> None:
    ctx = quickjs.Context()
    print("1 + 2 =", ctx.eval("1 + 2"))

    ctx.eval("function add(a, b) { return a + b; }")
    add = ctx.get("add")
    print("add(3, 4) =", add(3, 4))

    ctx.add_callable("py_add", lambda a, b: a + b)
    print("py_add(3, 4) =", ctx.eval("py_add(3, 4)"))

    code = ctx.compile_bytecode("function add(a, b) { return a + b; }")
    other = quickjs.Context()
    other.eval_bytecode(code)
    print("bytecode ok, size =", len(code))

    ctx.set_memory_limit(1024 * 1024)
    ctx.set_time_limit(5)
    ctx.set_max_stack_size(512 * 1024)

    with quickjs.Function("f", "function f(x) { return x * 2; }") as f:
        print("Function f(21) =", f(21))

    ctx.close()
    other.close()


if __name__ == "__main__":
    main()
