## Line-preserving TypeScript type stripper & ES module metadata extractor for QuickJS-NG.

import std/[sets, algorithm]
import ../syntax/[token, ast, parser]

type
  StripResult* = object
    jsCode*: string
    requests*: seq[string]
    exports*: seq[string]
    starExports*: seq[string]

proc blankSpans(src: string, spans: seq[tuple[s, e: int]]): string =
  result = src
  for sp in spans:
    let lo = max(0, sp.s)
    let hi = min(result.len, sp.e)
    for i in lo ..< hi:
      if result[i] != '\n' and result[i] != '\r':
        result[i] = ' '

proc collectPatternNames(pat: Node, names: var seq[string]) =
  if pat == nil: return
  case pat.kind
  of nkIdent: names.add(pat.name)
  of nkAssignPattern, nkRestElement: collectPatternNames(pat.left, names)
  of nkArrayPattern:
    for el in pat.stmts: collectPatternNames(el, names)
  of nkObjectPattern:
    for el in pat.stmts:
      if el.kind == nkRestElement: collectPatternNames(el.left, names)
      else: collectPatternNames(el.right, names)
  else: discard

proc extractModuleMeta(prog: Node): tuple[requests, exports, starExports: seq[string]] =
  var reqSeen = initHashSet[string]()
  var expSeen = initHashSet[string]()
  for s in prog.stmts:
    case s.kind
    of nkImportDecl:
      if s.source.len > 0 and s.source notin reqSeen:
        reqSeen.incl(s.source)
        result.requests.add(s.source)
    of nkExportDefaultDecl:
      if "default" notin expSeen:
        expSeen.incl("default")
        result.exports.add("default")
    of nkExportAllDecl:
      if s.source.len > 0 and s.source notin reqSeen:
        reqSeen.incl(s.source)
        result.requests.add(s.source)
      if s.name.len > 0:
        if s.name notin expSeen:
          expSeen.incl(s.name)
          result.exports.add(s.name)
      elif s.source.len > 0:
        result.starExports.add(s.source)
    of nkExportNamedDecl:
      if s.source.len > 0 and s.source notin reqSeen:
        reqSeen.incl(s.source)
        result.requests.add(s.source)
      if s.left != nil:
        case s.left.kind
        of nkVarDecl:
          for d in s.left.stmts:
            var names: seq[string] = @[]
            collectPatternNames(d.left, names)
            for nm in names:
              if nm notin expSeen:
                expSeen.incl(nm)
                result.exports.add(nm)
        of nkFuncDecl, nkClassDecl:
          if s.left.name.len > 0 and s.left.name notin expSeen:
            expSeen.incl(s.left.name)
            result.exports.add(s.left.name)
        else: discard
      else:
        for sp in s.specifiers:
          if sp.name.len > 0 and sp.name notin expSeen:
            expSeen.incl(sp.name)
            result.exports.add(sp.name)
    else: discard
  result.exports.sort()

proc stripAndAnalyze*(file, src: string, isModule, isTypeScript: bool, stop: StopProc = nil): StripResult =
  let opts = ParseOptions(
    typeScript: isTypeScript,
    isModule: isModule,
    isStrict: isModule or isTypeScript,
    stop: stop
  )
  let (prog, erased) = parseProgramWithSpans(file, src, opts)
  result.jsCode = if isTypeScript: blankSpans(src, erased) else: src
  if isModule:
    let meta = extractModuleMeta(prog)
    result.requests = meta.requests
    result.exports = meta.exports
    result.starExports = meta.starExports

proc stripFunctionSource*(file, params, body: string, isGenerator, isAsync, isTypeScript: bool, stop: StopProc = nil): string =
  let prefix =
    (if isAsync: "async " else: "") &
    "function" &
    (if isGenerator: "*" else: "") &
    " anonymous("
  let fullSrc = "(" & prefix & params & "\n) {\n" & body & "\n})"
  if not isTypeScript:
    return fullSrc
  let (_, erased) = parseProgramWithSpans(file, fullSrc, ParseOptions(typeScript: true, isModule: false, isStrict: true, stop: stop))
  blankSpans(fullSrc, erased)
