import std/[unittest, os]
import nimojs
import nimojs/loader

suite "NimoJS file loader (modules & scripts from disk)":
  test "loadModuleFile resolves relative JS and TS imports inside rootDir":
    let root = getTempDir() / ("nimojs_loader_test_" & $getCurrentProcessId())
    if dirExists(root): removeDir(root)
    createDir(root / "lib")
    writeFile(root / "entry.ts", """
      import { add, double } from "./lib/math.ts";
      import { label } from "./lib/util";
      export const result: number = double(add(20, 1));
      export function describe(): string { return label + ":" + result; }
    """)
    writeFile(root / "lib" / "math.ts", """
      export function add(a: number, b: number): number { return a + b; }
      export const double = (x: number): number => x * 2;
    """)
    writeFile(root / "lib" / "util.ts", """export const label: string = "answer";""")
    defer:
      if dirExists(root): removeDir(root)

    let rt = newRuntime()
    defer: rt.close()
    let entryMod = rt.loadModuleFile(root / "entry.ts")
    check rt.exportVal(entryMod.name, "result").intVal == 42
    check rt.call(entryMod.hook("describe")).strVal == "answer:42"
    check entryMod.exports() == @["describe", "result"]

  test "fileResolver blocks path traversal and symlink escapes":
    let root = getTempDir() / ("nimojs_loader_sandbox_" & $getCurrentProcessId())
    let outside = getTempDir() / ("nimojs_loader_outside_" & $getCurrentProcessId())
    if dirExists(root): removeDir(root)
    if dirExists(outside): removeDir(outside)
    createDir(root)
    createDir(outside)
    writeFile(outside / "secret.ts", "export const secret = 'leak';")
    writeFile(root / "entry.ts", "export const s = 1;")
    let outsideName = extractFilename(outside)
    writeFile(root / "inline.ts",
      "import { secret } from \"../" & outsideName & "/secret.ts\";\nexport const leaked = secret;\n")
    defer:
      if dirExists(root): removeDir(root)
      if dirExists(outside): removeDir(outside)

    let rt = newRuntime()
    defer: rt.close()
    expect ResolveError:
      discard rt.loadModuleFile(root / "inline.ts")

    let res = fileResolver(root)
    expect ResolveError:
      discard res(root / "entry.ts", "../../etc/passwd")

    # Bare specifiers are not loaded from disk.
    check res(root / "entry.ts", "some-package") == nil

  when not defined(windows):
    test "fileResolver rejects symlink escapes":
      let root = getTempDir() / ("nimojs_loader_symlink_" & $getCurrentProcessId())
      let outside = getTempDir() / ("nimojs_loader_symlink_out_" & $getCurrentProcessId())
      if dirExists(root): removeDir(root)
      if dirExists(outside): removeDir(outside)
      createDir(root)
      createDir(outside)
      writeFile(outside / "secret.ts", "export const secret = 'leak';")
      createSymlink(outside, root / "link")
      writeFile(root / "entry.ts",
        "import { secret } from \"./link/secret.ts\";\nexport const leaked = secret;\n")
      defer:
        if dirExists(root): removeDir(root)
        if dirExists(outside): removeDir(outside)
      let rt = newRuntime()
      defer: rt.close()
      expect ResolveError:
        discard rt.loadModuleFile(root / "entry.ts")

  test "evalFile runs classic JS and stripped TypeScript scripts":
    let root = getTempDir() / ("nimojs_evalfile_" & $getCurrentProcessId())
    if dirExists(root): removeDir(root)
    createDir(root)
    writeFile(root / "calc.ts", """
      const xs: number[] = [1, 2, 3, 4];
      function sum(a: number[]): number { return a.reduce((x, y) => x + y, 0); }
      sum(xs);
    """)
    defer:
      if dirExists(root): removeDir(root)
    let rt = newRuntime()
    defer: rt.close()
    check rt.evalFile(root / "calc.ts").intVal == 10
