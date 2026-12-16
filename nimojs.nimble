import std/os

# Package
version       = "0.3.0"
author        = "zhimoe"
description   = "NimoJS: Nim JavaScript & TypeScript plugin runtime (QuickJS-NG static core + moejs/Pi sandbox architecture)"
license       = "Apache-2.0"
srcDir        = "src"

# Dependencies
requires "nim >= 2.4.0"

# CI can select the C backend explicitly, e.g. NIMOJS_CC=vcc nimble test.
let backendCc = getEnv("NIMOJS_CC")
let ccArg = if backendCc.len > 0: " --cc:" & backendCc else: ""

task test, "Run the full NimoJS test suite under yrc and orc":
  exec "nim c" & ccArg & " -r --mm:yrc tests/test_all.nim"
  exec "nim c" & ccArg & " -r --mm:orc tests/test_all.nim"

task test_refc, "Run the full NimoJS test suite under refc (Nim's default)":
  exec "nim c" & ccArg & " -r --mm:refc tests/test_all.nim"

task test_orc, "Run the full test suite under orc only (MSVC has no yrc in Nim 2.4.2)":
  exec "nim c" & ccArg & " -r --mm:orc tests/test_all.nim"

task test_leaks, "Assert no QuickJS object/string/atom/memory leaks (ENABLE_DUMPS)":
  exec "nim c" & ccArg & " -r -d:nimojsDumpLeaks --mm:yrc tests/check_leaks.nim"
  exec "nim c" & ccArg & " -r -d:nimojsDumpLeaks --mm:orc tests/check_leaks.nim"

task test_leaks_orc, "Leak assertion under orc only (for backends without yrc)":
  exec "nim c" & ccArg & " -r -d:nimojsDumpLeaks --mm:orc tests/check_leaks.nim"

task build_lib, "Build C ABI shared library (libnimojs.dylib / .so / .dll) for Python/C/FFI":
  # -d:useMalloc: Nim's thread-local allocator livelocks when many foreign (e.g. Python) threads
  # create runtimes concurrently; the system malloc does not.
  when defined(macosx):
    exec "nim c" & ccArg & " --app:lib --mm:orc --threads:on -d:useMalloc -d:release -o:libnimojs.dylib src/nimojs/ffi/capi.nim"
  elif defined(windows):
    exec "nim c" & ccArg & " --app:lib --mm:orc --threads:on -d:useMalloc -d:release -o:nimojs.dll src/nimojs/ffi/capi.nim"
  else:
    exec "nim c" & ccArg & " --app:lib --mm:orc --threads:on -d:useMalloc -d:release -o:libnimojs.so src/nimojs/ffi/capi.nim"

task test_python, "Build the shared library and run the Python binding tests":
  exec "nimble build_lib"
  exec "python3 tests/test_python_binding.py"

task test_examples, "Compile and run the Nim examples":
  for example in [
    "basic_eval", "ts_plugin_pool", "modules_and_node_fs",
    "webapi_and_eventloop", "pi_plugin_demo", "codemode",
    "host_classes", "bytecode", "typed_arrays_bigint", "async_promises",
    "file_modules", "errors_and_stats"
  ]:
    exec "nim c" & ccArg & " -r -o:" & (getTempDir() / ("nimojs_example_" & example)) &
         " examples/" & example & ".nim"
