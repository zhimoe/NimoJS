#!/usr/bin/env python3
"""Example: Calling NimoJS from Python via ctypes (zero pip dependencies).

First build the shared library from the repo root:
    nimble build_lib
Then run:
    python3 examples/python_demo.py
"""

import sys
import threading
import time
from pathlib import Path

# Add bindings/python to sys.path
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bindings" / "python"))

from nimojs import NimoJSError, Runtime


def main() -> None:
    with Runtime(memory_limit=8 * 1024 * 1024, webapi=True) as rt:
        # 1. Evaluate plain JavaScript
        print("1) JS eval:", rt.eval("const xs = [1, 2, 3, 4]; xs.map(x => x * 10)"))

        # 2. Compile & run a TypeScript module with type-stripping
        ts_source = """
        export interface Item { name: string; price: number; }
        export function totalWithTax(items: Item[], rate: number = 0.1): { subtotal: number; total: number } {
          const subtotal = items.reduce((acc, it) => acc + it.price, 0);
          return { subtotal, total: Math.round(subtotal * (1 + rate) * 100) / 100 };
        }
        export function spin(): void { for (;;) {} }
        """
        with rt.compile("pricing.ts", ts_source, typescript=True) as mod:
            rt.load(mod)
            res = rt.call(
                "totalWithTax",
                [{"name": "Book", "price": 20}, {"name": "Pen", "price": 5}],
                0.08,
            )
            print("2) TS module call:", res)

            # 3. Interrupt an infinite loop from another Python thread
            def killer() -> None:
                time.sleep(0.03)
                rt.interrupt("python timeout")

            t = threading.Thread(target=killer)
            t.start()
            try:
                rt.call("spin")
            except NimoJSError as e:
                print("3) Interrupted safely:", e)
            finally:
                t.join()
                rt.clear_interrupt()

        # 4. WebAPI URL & crypto available out of the box
        print("4) WebAPI UUID:", rt.eval("crypto.randomUUID()"))


if __name__ == "__main__":
    main()
