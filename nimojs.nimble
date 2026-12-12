# Package
version       = "0.2.1"
author        = "zhimoe"
description   = "NimoJS: Nim JavaScript & TypeScript plugin runtime (QuickJS-NG static core + moejs/Pi sandbox architecture)"
license       = "Apache-2.0"
srcDir        = "src"

# Dependencies
requires "nim >= 2.4.0"

task test, "Run the full NimoJS test suite":
  exec "nim c -r tests/test_all.nim"

task build_lib, "Build C ABI shared library (libnimojs.dylib / .so / .dll) for Python/C/FFI":
  when defined(macosx):
    exec "nim c --app:lib --mm:orc --threads:on -d:release -o:libnimojs.dylib src/nimojs/ffi/capi.nim"
  elif defined(windows):
    exec "nim c --app:lib --mm:orc --threads:on -d:release -o:nimojs.dll src/nimojs/ffi/capi.nim"
  else:
    exec "nim c --app:lib --mm:orc --threads:on -d:release -o:libnimojs.so src/nimojs/ffi/capi.nim"
