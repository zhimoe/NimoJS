## Host-side file loader helpers: compile `.js`/`.ts` files, resolve relative
## imports inside a root directory, and evaluate script files.
##
## NimoJS never reads the filesystem implicitly; these helpers are opt-in and
## keep resolved paths confined to `rootDir` (blocking `..` and symlink escapes).

import std/[os, strutils]
import ./core/[types, module, runtime]
import ./engine/errors

proc isTypeScriptPath(path: string): bool =
  let ext = path.splitFile.ext.toLowerAscii()
  ext in [".ts", ".mts", ".cts", ".tsx"]

proc compileFile*(path: string): Module =
  ## Compiles a `.js`/`.mjs` or `.ts`/`.mts`/`.cts` module from disk. The module
  ## name is the resolved canonical path so relative imports can be resolved.
  let abs = absolutePath(path)
  let resolved = if fileExists(abs): expandFilename(abs) else: abs
  let src = readFile(resolved)
  if isTypeScriptPath(resolved): compileTS(resolved, src)
  else: compile(resolved, src)

proc rootRealPath(rootDir: string): string =
  let root = absolutePath(rootDir)
  if dirExists(root): expandFilename(root) else: normalizedPath(root)

proc ensureInside(rootReal, path: string): string =
  let candidate = if path.isAbsolute(): path else: rootReal / path
  let norm = normalizedPath(candidate)
  if norm != rootReal and not norm.startsWith(rootReal & $DirSep):
    raise newResolveError(rootReal, 1, 1, path, "path escapes rootDir")
  norm

proc canonicalInside(rootDir, path: string): string =
  let rootReal = rootRealPath(rootDir)
  let norm = ensureInside(rootReal, path)
  if fileExists(norm) or dirExists(norm):
    let real = expandFilename(norm)
    let inside = real == rootReal or real.startsWith(rootReal & $DirSep)
    if not inside:
      raise newResolveError(rootReal, 1, 1, path, "symlink escapes rootDir")
    return real
  norm

proc findModuleFile(base, specifier: string): string =
  let candidate = if specifier.isAbsolute(): specifier else: base / specifier
  if fileExists(candidate): return candidate
  for ext in [".js", ".mjs", ".cjs", ".ts", ".mts", ".cts"]:
    if fileExists(candidate & ext): return candidate & ext
  if dirExists(candidate):
    for name in ["index.js", "index.mjs", "index.ts", "index.mts"]:
      let idx = candidate / name
      if fileExists(idx): return idx
  ""

proc fileResolver*(rootDir: string): Resolver =
  ## Returns a `Resolver` that loads relative (`./`, `../`, absolute) specifiers
  ## from disk as JS/TS modules, confined to `rootDir`. Bare specifiers return nil.
  let rootReal = rootRealPath(rootDir)
  result = proc(referrer, specifier: string): Module =
    if specifier.len == 0: return nil
    if not (specifier.startsWith(".") or specifier.startsWith("/") or specifier.isAbsolute()):
      return nil
    let base =
      if referrer.len > 0 and not referrer.startsWith("<") and referrer.parentDir().len > 0:
        referrer.parentDir()
      else:
        rootReal
    let target = if specifier.isAbsolute(): specifier else: base / specifier
    # Reject lexical escapes before touching the filesystem.
    discard ensureInside(rootReal, target)
    let found = findModuleFile(base, specifier)
    if found.len == 0: return nil
    let safePath = canonicalInside(rootReal, found)
    compileFile(safePath)

proc loadModuleFile*(rt: Runtime, path: string, rootDir = ""): Module =
  ## Compiles and links an ES module from a file, using `rootDir` (default: the
  ## entry file's directory) to confine relative imports. Returns the linked
  ## entry module; use `mod.hook(...)` or `rt.exportVal(mod.name, name)`.
  let entry = compileFile(path)
  let root = if rootDir.len > 0: rootDir else: entry.name.parentDir()
  let linked = link(entry, fileResolver(root))
  rt.load(linked)
  linked

proc evalFile*(rt: Runtime, path: string): JsValue =
  ## Compiles and runs a classic script file (TypeScript is stripped for `.ts`).
  ## The result is the script completion value. Use `loadModuleFile` for ES modules.
  let resolved = absolutePath(path)
  let src = readFile(resolved)
  let script = compileScriptWith(resolved, src, CompileOptions(typeScript: isTypeScriptPath(resolved)))
  rt.runScript(script)
