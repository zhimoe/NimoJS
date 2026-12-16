## Module/Script compilation, linking and export introspection.

import std/[tables, sets, algorithm]
import ../syntax/parser
import ../ts/strip
import ../engine/errors
import ./types

type
  CompileOptions* = object
    typeScript*: bool
    strict*: bool
    stop*: StopProc

  FunctionOptions* = object
    async*: bool
    generator*: bool
    stop*: StopProc

# ---------------------------------------------------------------------------
# Compilation & Linking
# ---------------------------------------------------------------------------

proc compileWith*(name, source: string, opts = CompileOptions()): Module =
  let sr = stripAndAnalyze(name, source, isModule = true, isTypeScript = opts.typeScript, stop = opts.stop)
  Module(
    nameStr: name,
    jsSource: sr.jsCode,
    ts: opts.typeScript,
    reqList: sr.requests,
    expList: sr.exports,
    starExpList: sr.starExports
  )

proc compile*(name, source: string): Module =
  compileWith(name, source, CompileOptions())

proc compileTS*(name, source: string): Module =
  compileWith(name, source, CompileOptions(typeScript: true))

proc compileScriptWith*(name, source: string, opts = CompileOptions()): Script =
  let sr = stripAndAnalyze(name, source, isModule = false, isTypeScript = opts.typeScript, stop = opts.stop)
  Script(name: name, jsSource: sr.jsCode, strict: opts.strict)

proc compileScript*(name, source: string): Script =
  compileScriptWith(name, source, CompileOptions())

proc compileFunction*(name, params, body: string, opts = FunctionOptions()): Script =
  let js = stripFunctionSource(name, params, body, opts.generator, opts.async, isTypeScript = false, stop = opts.stop)
  Script(name: name, jsSource: js)

proc compileFunctionTS*(name, params, body: string, opts = FunctionOptions()): Script =
  let js = stripFunctionSource(name, params, body, opts.generator, opts.async, isTypeScript = true, stop = opts.stop)
  Script(name: name, jsSource: js)

proc name*(m: Module): string =
  if m != nil: m.nameStr else: ""

proc requests*(m: Module): seq[string] =
  if m != nil: m.reqList else: @[]

proc exports*(m: Module): seq[string] =
  if m == nil: return @[]
  var seen = initHashSet[string]()
  for e in m.expList:
    if e notin seen: seen.incl(e); result.add(e)
  if m.isLinked:
    for spec in m.starExpList:
      if spec in m.linkedDeps:
        for k in m.linkedDeps[spec].exports():
          if k != "default" and k notin seen:
            seen.incl(k); result.add(k)
  result.sort()

proc link*(entry: Module, resolve: Resolver): Module =
  if entry == nil:
    raise newException(NimoJsError, "nimojs: Link of a nil Module")
  var visited = initTable[string, Module]()
  proc linkRec(m: Module): Module =
    if m.nameStr in visited: return visited[m.nameStr]
    let cp = Module(
      nameStr: m.nameStr,
      jsSource: m.jsSource,
      ts: m.ts,
      reqList: m.reqList,
      expList: m.expList,
      starExpList: m.starExpList,
      isLinked: true,
      resolver: resolve
    )
    visited[m.nameStr] = cp
    for spec in m.reqList:
      if resolve == nil:
        raise newResolveError(m.nameStr, 1, 1, spec, "no resolver")
      let dep = resolve(m.nameStr, spec)
      if dep == nil:
        raise newResolveError(m.nameStr, 1, 1, spec, "module not found")
      cp.linkedDeps[spec] = linkRec(dep)
    cp
  linkRec(entry)

proc hook*(m: Module, exportName: string, members: varargs[string]): Hook =
  if m == nil:
    raise newException(HookNotFoundError, "nimojs: hook not found")
  if exportName notin m.exports():
    raise newException(HookNotFoundError, "nimojs: hook not found: " & exportName)
  Hook(exportName: exportName, members: @members, module: m.nameStr)
