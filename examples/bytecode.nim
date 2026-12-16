## Bytecode: compile once, evaluate in fresh runtimes (scripts and TS modules).
## Mirrors quickjs-go Compile/EvalBytecode, Python compile/eval_bytecode and Ruby compile.
## Run: nim c -r examples/bytecode.nim

import nimojs

let compiler = newRuntime()

# Classic script bytecode.
let scriptBc = compiler.compileBytecode("""
  const xs = [1, 2, 3, 4, 5];
  function sum(a) { return xs.reduce((x, y) => x + y, a); }
  sum(10);
""", "squares.js")

# TypeScript module bytecode.
let moduleBc = compiler.compileModuleBytecode("math.ts", """
  export interface Pair { a: number; b: number; }
  export function multiply(p: Pair): number { return p.a * p.b; }
  export const label: string = "math";
""", isTypeScript = true)

compiler.close()

let rt = newRuntime()
echo "script result = ", rt.evalBytecode(scriptBc).intVal

discard rt.loadModuleBytecode(moduleBc)
echo "module label = ", rt.exportVal("math.ts", "label").strVal
let res = rt.call(Hook(exportName: "multiply", module: "math.ts"),
                  rt.parseJSON("""{"a": 6, "b": 7}"""))
echo "module call = ", res.intVal

# The same bytecode works in another independent runtime.
let rt2 = newRuntime()
echo "second runtime = ", rt2.evalBytecode(scriptBc).intVal
echo "quickjs version = ", quickjsVersion()
