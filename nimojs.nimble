# Package
version       = "0.1.0"
author        = "zhimoe"
description   = "NimoJS: Pure-Nim JavaScript & TypeScript plugin runtime inspired by MoeForge/moejs"
license       = "Apache-2.0"
srcDir        = "src"

# Dependencies
requires "nim >= 2.4.0"

task test, "Run the full NimoJS test suite":
  exec "nim c -r tests/test_all.nim"
