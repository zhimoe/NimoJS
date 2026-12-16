## Loading JS/TS modules from disk with the opt-in file loader, confined to a root directory.
## Mirrors quickjs-go EvalFile/LoadModuleFile and Python/Ruby module loader examples.
## Run: nim c -r examples/file_modules.nim

import std/os
import nimojs
import nimojs/loader

proc main() =
  let root = getTempDir() / "nimojs_file_modules_example"
  if dirExists(root): removeDir(root)
  createDir(root / "lib")
  defer:
    if dirExists(root): removeDir(root)

  writeFile(root / "lib" / "math.ts", """
  export function add(a: number, b: number): number { return a + b; }
  export const double = (x: number): number => x * 2;
  """)
  writeFile(root / "entry.ts", """
  import { add, double } from "./lib/math.ts";
  export function compute(n: number): number { return double(add(n, 1)); }
  export const label: string = "from-disk";
  """)
  writeFile(root / "script.ts", """
  const xs: number[] = [1, 2, 3, 4];
  xs.reduce((a, b) => a + b, 0);
  """)

  let rt = newRuntime()

  let entry = rt.loadModuleFile(root / "entry.ts")
  echo "module label = ", rt.exportVal(entry.name, "label").strVal
  echo "compute(20) = ", rt.call(entry.hook("compute"), jsInt(rt, 20)).intVal

  echo "evalFile = ", rt.evalFile(root / "script.ts").intVal

  # Path traversal and symlink escapes are rejected by the resolver.
  let resolver = fileResolver(root)
  try:
    discard resolver(root / "entry.ts", "../../etc/passwd")
    echo "unexpected: escape allowed"
  except ResolveError as e:
    echo "escape blocked: ", e.msg

main()
