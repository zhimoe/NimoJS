"""FFI regression: concurrent create/free/interrupt from many threads, interrupt of a spinning script.

The Python wrapper looks for libnimojs.dylib / libnimojs.so / nimojs.dll in the
repository root, or at NIMOJS_LIB. On Windows, set NIMOJS_DLL_DIRS to the MinGW
runtime directory (libgcc_s_seh-1.dll, libwinpthread-1.dll), or build the DLL
with MSVC.

Usage: NIMOJS_LIB=/path/to/libnimojs.<ext> python tests/check_ffi_threads.py
"""
import sys, threading, time
sys.path.insert(0, "bindings/python")
import nimojs

def churn():
    for _ in range(30):
        with nimojs.Runtime() as rt:
            assert rt.eval("1+1") == 2
            rt.interrupt(); rt.clear_interrupt()

ts = [threading.Thread(target=churn) for _ in range(8)]
[t.start() for t in ts]; [t.join() for t in ts]

rt = nimojs.Runtime()
threading.Timer(0.2, rt.interrupt).start()
t0 = time.time()
try:
    rt.eval("while(true){}")
    raise SystemExit("expected interruption")
except nimojs.NimoJSError:
    pass
assert time.time() - t0 < 3
rt.clear_interrupt()
assert rt.eval("2+2") == 4
rt.close()
rt.interrupt()  # interrupting a freed handle must be a no-op
print("ffi threads ok")
