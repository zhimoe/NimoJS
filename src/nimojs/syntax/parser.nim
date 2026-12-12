## Recursive-descent + Pratt parser for ECMAScript 2024+ with TypeScript type-stripping.

import std/[strutils, parseutils]
import ./token
import ./ast
import ./lexer

type
  StopProc* = proc(): string {.closure.}

  ParseOptions* = object
    typeScript*: bool
    isModule*: bool
    isStrict*: bool
    stop*: StopProc

  Parser* = object
    lexer*: Lexer
    cur*: Token
    peekBuf*: Token
    hasPeek*: bool
    opts*: ParseOptions
    inAsync*: bool
    inGenerator*: bool
    inFunction*: bool
    inLoop*: int
    inSwitch*: int
    strict*: bool
    checkCount*: int
    erasedSpans*: seq[tuple[s, e: int]]
    lastEndOff*: int

proc checkStop(p: var Parser) =
  if p.opts.stop != nil:
    inc p.checkCount
    if (p.checkCount and 1023) == 0:
      let msg = p.opts.stop()
      if msg.len > 0:
        raise newSyntaxError(p.lexer.file, p.cur.pos.line, p.cur.pos.col, msg)

proc initParser*(file, src: string, opts = ParseOptions()): Parser =
  result = Parser(
    lexer: initLexer(file, src, allowHtmlComment = not opts.isModule),
    opts: opts,
    strict: opts.isStrict or opts.isModule or opts.typeScript
  )
  result.cur = result.lexer.nextToken()

proc syntaxErr(p: Parser, msg: string): ref SyntaxError =
  newSyntaxError(p.lexer.file, p.cur.pos.line, p.cur.pos.col, msg)

proc syntaxErrAt(p: Parser, pos: SourcePos, msg: string): ref SyntaxError =
  newSyntaxError(p.lexer.file, pos.line, pos.col, msg)

proc advance(p: var Parser): Token {.discardable.} =
  result = p.cur
  p.lastEndOff = result.endPos.offset
  if p.hasPeek:
    p.cur = p.peekBuf
    p.hasPeek = false
  else:
    p.cur = p.lexer.nextToken()

proc peekToken(p: var Parser): Token =
  if not p.hasPeek:
    p.peekBuf = p.lexer.nextToken()
    p.hasPeek = true
  p.peekBuf

type
  ParserCheckpoint = object
    lexerState: LexerState
    cur: Token
    peekBuf: Token
    hasPeek: bool
    erasedLen: int
    lastEndOff: int

proc save(p: Parser): ParserCheckpoint =
  ParserCheckpoint(
    lexerState: p.lexer.saveState(),
    cur: p.cur,
    peekBuf: p.peekBuf,
    hasPeek: p.hasPeek,
    erasedLen: p.erasedSpans.len,
    lastEndOff: p.lastEndOff
  )

proc restore(p: var Parser, cp: ParserCheckpoint) =
  p.lexer.restoreState(cp.lexerState)
  p.cur = cp.cur
  p.peekBuf = cp.peekBuf
  p.hasPeek = cp.hasPeek
  p.erasedSpans.setLen(cp.erasedLen)
  p.lastEndOff = cp.lastEndOff

proc eraseSpan(p: var Parser, startOff, endOff: int) {.inline.} =
  if p.opts.typeScript and endOff > startOff:
    p.erasedSpans.add((startOff, endOff))

proc expect(p: var Parser, kind: TokenKind): Token {.discardable.} =
  if p.cur.kind != kind:
    raise p.syntaxErr("Unexpected token '" & (if p.cur.raw.len > 0: p.cur.raw else: p.cur.val) & "', expected " & $kind)
  p.advance()

proc match(p: var Parser, kind: TokenKind): bool =
  if p.cur.kind == kind:
    discard p.advance()
    return true
  false

proc isContextual(p: Parser, word: string): bool {.inline.} =
  p.cur.kind == tkIdent and p.cur.val == word and not p.cur.hasEscape

proc matchContextual(p: var Parser, word: string): bool =
  if p.isContextual(word):
    discard p.advance()
    return true
  false

proc consumeSemicolon(p: var Parser) =
  if p.cur.kind == tkSemicolon:
    discard p.advance()
  elif p.cur.kind == tkRBrace or p.cur.kind == tkEof or p.cur.lineBefore:
    # ASI
    discard
  else:
    raise p.syntaxErr("Expected ';' after statement, got '" & (if p.cur.raw.len > 0: p.cur.raw else: p.cur.val) & "'")

proc parseNumberValue(raw: string): float64 =
  if raw.startsWith("0x") or raw.startsWith("0X"):
    var u: uint64
    discard parseHex(raw, u)
    return float64(u)
  elif raw.startsWith("0b") or raw.startsWith("0B"):
    var u: uint64
    discard parseBin(raw, u)
    return float64(u)
  elif raw.startsWith("0o") or raw.startsWith("0O"):
    var u: uint64
    discard parseOct(raw, u)
    return float64(u)
  else:
    try:
      return parseFloat(raw)
    except ValueError:
      return 0.0

# Forward declarations
proc parseStatement(p: var Parser, allowDecl = true): Node
proc parseExpr(p: var Parser, allowIn = true): Node
proc parseAssignExpr(p: var Parser, allowIn = true): Node
proc parseBindingPattern(p: var Parser): Node
proc parseFunctionBody(p: var Parser, isAsync, isGen: bool): Node
proc parseFunctionParams(p: var Parser, isConstructor = false): seq[Node]
proc parseClass(p: var Parser, isDecl: bool): Node
proc parseBlock(p: var Parser): Node
proc skipTsType(p: var Parser, stopAtGt = false)
proc skipTsTypeParams(p: var Parser)
proc trySkipTsTypeArgs(p: var Parser): bool

# ---------------------------------------------------------------------------
# TypeScript type-stripping helpers
# ---------------------------------------------------------------------------

proc skipBalanced(p: var Parser, openTok, closeTok: TokenKind) =
  p.expect(openTok)
  var depth = 1
  while depth > 0 and p.cur.kind != tkEof:
    p.checkStop()
    if p.cur.kind == openTok:
      inc depth
    elif p.cur.kind == closeTok:
      dec depth
    discard p.advance()

proc skipTsAngleBalanced(p: var Parser) =
  ## Skips `< ... >` handling nested `< >`, `( )`, `{ }`, `[ ]` and `>>` / `>>>` tokens.
  p.expect(tkLt)
  var depth = 1
  while depth > 0 and p.cur.kind != tkEof:
    p.checkStop()
    case p.cur.kind
    of tkLt:
      inc depth
      discard p.advance()
    of tkGt:
      dec depth
      discard p.advance()
    of tkShr: # >>
      if depth >= 2:
        depth -= 2
        discard p.advance()
      else:
        # split >> into > and >
        p.cur.kind = tkGt
        p.cur.raw = ">"
        depth -= 1
    of tkUShr: # >>>
      if depth >= 3:
        depth -= 3
        discard p.advance()
      elif depth == 2:
        p.cur.kind = tkGt
        p.cur.raw = ">"
        depth -= 2
      else:
        p.cur.kind = tkShr
        p.cur.raw = ">>"
        depth -= 1
    of tkGe: # >=
      # split >= into > and =
      p.cur.kind = tkAssign
      p.cur.raw = "="
      dec depth
    of tkShrAssign: # >>=
      if depth >= 2:
        p.cur.kind = tkAssign
        p.cur.raw = "="
        depth -= 2
      else:
        p.cur.kind = tkGe
        p.cur.raw = ">="
        dec depth
    of tkLParen:
      p.skipBalanced(tkLParen, tkRParen)
    of tkLBrace:
      p.skipBalanced(tkLBrace, tkRBrace)
    of tkLBracket:
      p.skipBalanced(tkLBracket, tkRBracket)
    else:
      discard p.advance()

proc skipTsTypeParams(p: var Parser) =
  if p.opts.typeScript and p.cur.kind == tkLt:
    let s = p.cur.pos.offset
    p.skipTsAngleBalanced()
    p.eraseSpan(s, p.lastEndOff)

proc trySkipTsTypeArgs(p: var Parser): bool =
  ## Speculatively tries to skip `<Type, ...>` if followed by `(`, `` ` ``, or `(`.
  if not p.opts.typeScript or p.cur.kind != tkLt:
    return false
  let cp = p.save()
  let s = p.cur.pos.offset
  try:
    p.skipTsAngleBalanced()
    if p.cur.kind in {tkLParen, tkTemplateNoSub, tkTemplateHead, tkQuestionDot}:
      p.eraseSpan(s, p.lastEndOff)
      return true
  except SyntaxError:
    discard
  p.restore(cp)
  false

proc skipTsPrimaryType(p: var Parser) =
  p.checkStop()
  # Leading readonly / keyof / unique / typeof / infer / asserts
  while p.cur.kind == tkTypeof or
        (p.cur.kind == tkIdent and p.cur.val in ["readonly", "keyof", "unique", "infer", "asserts"]):
    discard p.advance()
    if p.cur.kind == tkIdent and p.cur.val == "is":
      discard p.advance()

  case p.cur.kind
  of tkLParen:
    p.skipBalanced(tkLParen, tkRParen)
    if p.cur.kind == tkArrow:
      discard p.advance()
      p.skipTsType()
  of tkLBrace:
    p.skipBalanced(tkLBrace, tkRBrace)
  of tkLBracket:
    p.skipBalanced(tkLBracket, tkRBracket)
  of tkLt:
    # Generic function type `<T>(x: T) => T`
    p.skipTsAngleBalanced()
    if p.cur.kind == tkLParen:
      p.skipBalanced(tkLParen, tkRParen)
    if p.cur.kind == tkArrow:
      discard p.advance()
      p.skipTsType()
  of tkNew:
    discard p.advance()
    if p.cur.kind == tkLt:
      p.skipTsAngleBalanced()
    if p.cur.kind == tkLParen:
      p.skipBalanced(tkLParen, tkRParen)
    if p.cur.kind == tkArrow:
      discard p.advance()
      p.skipTsType()
  of tkString, tkNumber, tkBigInt, tkTrue, tkFalse, tkNull, tkVoid, tkThis,
     tkTemplateNoSub, tkTemplateHead:
    if p.cur.kind == tkTemplateHead:
      discard p.advance()
      while p.cur.kind != tkEof:
        p.skipTsType()
        if p.cur.kind == tkRBrace:
          let tail = p.lexer.scanTemplateTail()
          p.cur = tail
          p.hasPeek = false
          if tail.kind == tkTemplateTail:
            discard p.advance()
            break
          else:
            discard p.advance()
        else:
          break
    else:
      discard p.advance()
  of tkMinus, tkPlus:
    discard p.advance()
    if p.cur.kind in {tkNumber, tkBigInt}:
      discard p.advance()
  of tkImport:
    discard p.advance()
    if p.cur.kind == tkLParen:
      p.skipBalanced(tkLParen, tkRParen)
    while p.cur.kind == tkDot:
      discard p.advance()
      if p.cur.kind == tkIdent or isKeywordToken(p.cur.kind):
        discard p.advance()
    if p.cur.kind == tkLt:
      p.skipTsAngleBalanced()
  else:
    if p.cur.kind == tkIdent or isKeywordToken(p.cur.kind):
      discard p.advance()
      while p.cur.kind == tkDot:
        discard p.advance()
        if p.cur.kind == tkIdent or isKeywordToken(p.cur.kind):
          discard p.advance()
      if p.cur.kind == tkLt:
        p.skipTsAngleBalanced()
    else:
      return

  # Postfix array / indexed access types: T[], T[K]
  while p.cur.kind == tkLBracket and not p.cur.lineBefore:
    p.skipBalanced(tkLBracket, tkRBracket)

proc skipTsType(p: var Parser, stopAtGt = false) =
  p.checkStop()
  # Leading | or & in union/intersection
  while p.cur.kind in {tkBitOr, tkBitAnd}:
    discard p.advance()

  p.skipTsPrimaryType()

  # Type predicate `x is T`
  if p.isContextual("is") and not p.cur.lineBefore:
    discard p.advance()
    p.skipTsType(stopAtGt)
    return

  # Union / intersection
  while p.cur.kind in {tkBitOr, tkBitAnd}:
    discard p.advance()
    p.skipTsPrimaryType()

  # Conditional type `T extends U ? X : Y`
  if p.cur.kind == tkExtends and not p.cur.lineBefore:
    discard p.advance()
    p.skipTsType(stopAtGt)
    if p.cur.kind == tkQuestion:
      discard p.advance()
      p.skipTsType(stopAtGt)
      if p.cur.kind == tkColon:
        discard p.advance()
        p.skipTsType(stopAtGt)

proc skipTsTypeAnnotation(p: var Parser) =
  if p.opts.typeScript and p.cur.kind == tkColon:
    let s = p.cur.pos.offset
    discard p.advance()
    p.skipTsType()
    p.eraseSpan(s, p.lastEndOff)

# ---------------------------------------------------------------------------
# Property name & binding patterns
# ---------------------------------------------------------------------------

proc isPropertyNameToken(tok: Token): bool =
  tok.kind in {tkIdent, tkPrivateIdent, tkString, tkNumber, tkBigInt} or isKeywordToken(tok.kind)

proc parsePropertyName(p: var Parser): tuple[key: Node, computed: bool] =
  if p.cur.kind == tkLBracket:
    discard p.advance()
    let expr = p.parseAssignExpr()
    p.expect(tkRBracket)
    return (expr, true)
  let tok = p.advance()
  case tok.kind
  of tkIdent:
    let n = newNode(nkIdent, tok.pos)
    n.name = tok.val
    return (n, false)
  of tkPrivateIdent:
    let n = newNode(nkPrivateIdent, tok.pos)
    n.name = tok.val
    return (n, false)
  of tkString:
    let n = newNode(nkStringLit, tok.pos)
    n.name = tok.val
    return (n, false)
  of tkNumber:
    let n = newNode(nkNumberLit, tok.pos)
    n.numVal = parseNumberValue(tok.val)
    n.raw = tok.raw
    return (n, false)
  of tkBigInt:
    let n = newNode(nkBigIntLit, tok.pos)
    n.name = tok.val
    return (n, false)
  else:
    if isKeywordToken(tok.kind):
      let n = newNode(nkIdent, tok.pos)
      n.name = tok.val
      return (n, false)
    raise p.syntaxErrAt(tok.pos, "Unexpected token in property name")

proc parseBindingIdent(p: var Parser): Node =
  let tok = p.cur
  if tok.kind == tkIdent or (tok.kind == tkYield and not p.inGenerator and not p.strict):
    discard p.advance()
    result = newNode(nkIdent, tok.pos)
    result.name = tok.val
    result.endPos = tok.endPos
  else:
    raise p.syntaxErr("Expected identifier, got '" & (if tok.raw.len > 0: tok.raw else: tok.val) & "'")

proc parseBindingPattern(p: var Parser): Node =
  p.checkStop()
  case p.cur.kind
  of tkLBracket:
    let pos = p.cur.pos
    discard p.advance()
    result = newNode(nkArrayPattern, pos)
    while p.cur.kind != tkRBracket and p.cur.kind != tkEof:
      if p.cur.kind == tkComma:
        result.stmts.add(nil) # hole
        discard p.advance()
        continue
      if p.cur.kind == tkEllipsis:
        let rpos = p.cur.pos
        discard p.advance()
        let rest = newNode(nkRestElement, rpos)
        rest.left = p.parseBindingPattern()
        result.stmts.add(rest)
        if p.cur.kind == tkComma:
          raise p.syntaxErr("Rest element must be last element")
        break
      var elem = p.parseBindingPattern()
      if p.cur.kind == tkAssign:
        let ap = newNode(nkAssignPattern, elem.pos)
        discard p.advance()
        ap.left = elem
        ap.right = p.parseAssignExpr()
        elem = ap
      result.stmts.add(elem)
      if not p.match(tkComma):
        break
    p.expect(tkRBracket)
    result.endPos = p.cur.pos
  of tkLBrace:
    let pos = p.cur.pos
    discard p.advance()
    result = newNode(nkObjectPattern, pos)
    while p.cur.kind != tkRBrace and p.cur.kind != tkEof:
      if p.cur.kind == tkEllipsis:
        let rpos = p.cur.pos
        discard p.advance()
        let rest = newNode(nkRestElement, rpos)
        rest.left = p.parseBindingPattern()
        result.stmts.add(rest)
        if p.cur.kind == tkComma:
          raise p.syntaxErr("Rest element must be last element")
        break
      let ppos = p.cur.pos
      let (key, computed) = p.parsePropertyName()
      let prop = newNode(nkObjectPatternProp, ppos)
      prop.left = key
      prop.isComputed = computed
      if p.match(tkColon):
        var val = p.parseBindingPattern()
        if p.cur.kind == tkAssign:
          let ap = newNode(nkAssignPattern, val.pos)
          discard p.advance()
          ap.left = val
          ap.right = p.parseAssignExpr()
          val = ap
        prop.right = val
      else:
        if computed or key.kind != nkIdent:
          raise p.syntaxErr("Expected ':' after property name in destructuring pattern")
        prop.isShorthand = true
        var val: Node = newNode(nkIdent, key.pos)
        val.name = key.name
        if p.cur.kind == tkAssign:
          let ap = newNode(nkAssignPattern, val.pos)
          discard p.advance()
          ap.left = val
          ap.right = p.parseAssignExpr()
          val = ap
        prop.right = val
      result.stmts.add(prop)
      if not p.match(tkComma):
        break
    p.expect(tkRBrace)
    result.endPos = p.cur.pos
  else:
    result = p.parseBindingIdent()

# ---------------------------------------------------------------------------
# Functions & Arrows
# ---------------------------------------------------------------------------

proc parseFunctionParams(p: var Parser, isConstructor = false): seq[Node] =
  p.expect(tkLParen)
  var first = true
  while p.cur.kind != tkRParen and p.cur.kind != tkEof:
    p.checkStop()
    # TypeScript `this: Type` fake parameter
    if first and p.opts.typeScript and p.cur.kind == tkThis:
      let s = p.cur.pos.offset
      discard p.advance()
      p.skipTsTypeAnnotation()
      first = false
      if p.match(tkComma):
        p.eraseSpan(s, p.lastEndOff)
        continue
      p.eraseSpan(s, p.lastEndOff)
      break
    first = false

    # TypeScript constructor parameter properties are forbidden in CompileTS
    if isConstructor and p.opts.typeScript and p.cur.kind == tkIdent and
       p.cur.val in ["public", "private", "protected", "readonly", "override"]:
      let next = p.peekToken()
      if next.kind == tkIdent:
        raise p.syntaxErr("TypeScript parameter properties are not supported")

    if p.cur.kind == tkEllipsis:
      let rpos = p.cur.pos
      discard p.advance()
      let rest = newNode(nkRestElement, rpos)
      rest.left = p.parseBindingPattern()
      if p.opts.typeScript:
        if p.cur.kind == tkQuestion:
          let qs = p.cur.pos.offset; discard p.advance(); p.eraseSpan(qs, p.lastEndOff)
        p.skipTsTypeAnnotation()
      result.add(rest)
      break

    var pat = p.parseBindingPattern()
    if p.opts.typeScript:
      if p.cur.kind == tkQuestion:
        let qs = p.cur.pos.offset; discard p.advance(); p.eraseSpan(qs, p.lastEndOff)
      p.skipTsTypeAnnotation()
    if p.cur.kind == tkAssign:
      let ap = newNode(nkAssignPattern, pat.pos)
      discard p.advance()
      ap.left = pat
      ap.right = p.parseAssignExpr()
      pat = ap
    result.add(pat)
    if not p.match(tkComma):
      break
  discard p.expect(tkRParen)

proc parseFunctionBody(p: var Parser, isAsync, isGen: bool): Node =
  let savedAsync = p.inAsync
  let savedGen = p.inGenerator
  let savedFn = p.inFunction
  let savedLoop = p.inLoop
  let savedSwitch = p.inSwitch
  let savedStrict = p.strict
  p.inAsync = isAsync
  p.inGenerator = isGen
  p.inFunction = true
  p.inLoop = 0
  p.inSwitch = 0
  defer:
    p.inAsync = savedAsync
    p.inGenerator = savedGen
    p.inFunction = savedFn
    p.inLoop = savedLoop
    p.inSwitch = savedSwitch
    p.strict = savedStrict

  let pos = p.cur.pos
  p.expect(tkLBrace)
  result = newNode(nkBlockStmt, pos)
  var checkingDirectives = true
  while p.cur.kind != tkRBrace and p.cur.kind != tkEof:
    p.checkStop()
    let stmt = p.parseStatement()
    if checkingDirectives:
      if stmt.kind == nkExprStmt and stmt.left != nil and stmt.left.kind == nkStringLit:
        if stmt.left.name == "use strict" and not stmt.left.boolVal:
          p.strict = true
          result.isStrict = true
      else:
        checkingDirectives = false
    result.stmts.add(stmt)
  p.expect(tkRBrace)
  result.isStrict = p.strict
  result.endPos = p.cur.pos

proc parseFunction(p: var Parser, isDecl: bool, isAsync = false, startPos = SourcePos()): Node =
  let pos = if startPos.line > 0: startPos else: p.cur.pos
  p.expect(tkFunction)
  let isGen = p.match(tkStar)
  var fnName = ""
  if p.cur.kind == tkIdent or (p.cur.kind == tkYield and not p.strict):
    fnName = p.advance().val
  elif isDecl and not p.opts.isModule:
    raise p.syntaxErr("Function declaration requires a name")
  p.skipTsTypeParams()
  let params = p.parseFunctionParams()
  p.skipTsTypeAnnotation()
  # TypeScript function overload signature (no body, ends with `;` or newline)
  if p.opts.typeScript and isDecl and p.cur.kind != tkLBrace:
    p.consumeSemicolon()
    p.eraseSpan(pos.offset, p.lastEndOff)
    return newNode(nkEmptyStmt, pos)
  let body = p.parseFunctionBody(isAsync, isGen)
  result = newNode(if isDecl: nkFuncDecl else: nkFuncExpr, pos)
  result.name = fnName
  result.isAsync = isAsync
  result.isGenerator = isGen
  result.params = params
  result.body = body
  result.isStrict = body.isStrict
  result.endPos = body.endPos
  let endOff = min(body.endPos.offset, p.lexer.src.len)
  if pos.offset <= endOff:
    result.raw = p.lexer.src[pos.offset ..< endOff]

# ---------------------------------------------------------------------------
# Classes
# ---------------------------------------------------------------------------

proc parseClass(p: var Parser, isDecl: bool): Node =
  let pos = p.cur.pos
  p.expect(tkClass)
  var name = ""
  if p.cur.kind == tkIdent:
    name = p.advance().val
  p.skipTsTypeParams()

  var superClass: Node = nil
  if p.match(tkExtends):
    # Parse LeftHandSideExpression for extends
    let savedStrict = p.strict
    p.strict = true
    superClass = p.parseAssignExpr()
    p.strict = savedStrict
    # Wait: in `class A extends B implements C {`, parseAssignExpr stopped before `{` or `implements`
    discard p.trySkipTsTypeArgs()

  # TypeScript `implements A, B`
  if p.opts.typeScript and p.isContextual("implements"):
    let s = p.cur.pos.offset
    discard p.advance()
    p.skipTsType()
    while p.match(tkComma):
      p.skipTsType()
    p.eraseSpan(s, p.lastEndOff)

  p.expect(tkLBrace)
  let savedStrict = p.strict
  p.strict = true
  defer: p.strict = savedStrict

  var members: seq[Node] = @[]
  while p.cur.kind != tkRBrace and p.cur.kind != tkEof:
    p.checkStop()
    if p.match(tkSemicolon):
      continue
    let mpos = p.cur.pos

    # Skip TS member modifiers (public/private/protected/readonly/override/abstract/declare)
    var isDeclareMember = false
    var isAbstractMember = false
    var isStatic = false
    while true:
      if p.cur.kind == tkIdent and p.cur.val == "static" and
         p.peekToken().kind notin {tkLParen, tkAssign, tkSemicolon, tkColon, tkRBrace}:
        isStatic = true
        discard p.advance()
      elif p.opts.typeScript and p.cur.kind == tkIdent and
           p.cur.val in ["public", "private", "protected", "readonly", "override", "abstract", "declare", "accessor"] and
           p.peekToken().kind notin {tkLParen, tkAssign, tkSemicolon, tkColon, tkRBrace}:
        if p.cur.val == "declare": isDeclareMember = true
        if p.cur.val == "abstract": isAbstractMember = true
        let ms = p.cur.pos.offset
        discard p.advance()
        p.eraseSpan(ms, p.lastEndOff)
      else:
        break

    # Static initialization block `static { ... }`
    if isStatic and p.cur.kind == tkLBrace:
      let sb = newNode(nkStaticBlock, mpos)
      sb.body = p.parseFunctionBody(isAsync = false, isGen = false)
      members.add(sb)
      continue

    # Index signature in TS `[key: string]: any;`
    if p.opts.typeScript and p.cur.kind == tkLBracket:
      let cp = p.save()
      p.skipBalanced(tkLBracket, tkRBracket)
      if p.cur.kind == tkColon:
        p.skipTsTypeAnnotation()
        p.consumeSemicolon()
        p.eraseSpan(mpos.offset, p.lastEndOff)
        continue
      p.restore(cp)

    var isAsync = false
    var isGen = false
    var propKind = pkMethod

    if p.isContextual("async") and not p.peekToken().lineBefore and
       p.peekToken().kind notin {tkLParen, tkAssign, tkSemicolon, tkColon, tkRBrace, tkQuestion, tkBang}:
      isAsync = true
      discard p.advance()

    if p.match(tkStar):
      isGen = true
    elif not isAsync and p.isContextual("get") and
         p.peekToken().kind notin {tkLParen, tkAssign, tkSemicolon, tkColon, tkRBrace, tkQuestion, tkBang, tkLt}:
      propKind = pkGet
      discard p.advance()
    elif not isAsync and p.isContextual("set") and
         p.peekToken().kind notin {tkLParen, tkAssign, tkSemicolon, tkColon, tkRBrace, tkQuestion, tkBang, tkLt}:
      propKind = pkSet
      discard p.advance()

    let (key, computed) = p.parsePropertyName()

    # Optional `?` or definite `!` in TS
    if p.opts.typeScript:
      if p.cur.kind == tkQuestion:
        let qs = p.cur.pos.offset; discard p.advance(); p.eraseSpan(qs, p.lastEndOff)
      if p.cur.kind == tkBang:
        let bs = p.cur.pos.offset; discard p.advance(); p.eraseSpan(bs, p.lastEndOff)

    # Check if method or field
    let hasGeneric = p.opts.typeScript and p.cur.kind == tkLt
    if hasGeneric:
      p.skipTsTypeParams()

    if p.cur.kind == tkLParen:
      let isCtor = not isStatic and not computed and key.kind == nkIdent and key.name == "constructor"
      let params = p.parseFunctionParams(isConstructor = isCtor)
      p.skipTsTypeAnnotation()
      if p.opts.typeScript and p.cur.kind != tkLBrace:
        # Abstract or overload method signature
        p.consumeSemicolon()
        p.eraseSpan(mpos.offset, p.lastEndOff)
        continue
      let body = p.parseFunctionBody(isAsync, isGen)
      let m = newNode(nkMethodDef, mpos)
      m.left = key
      m.isComputed = computed
      m.isStatic = isStatic
      m.isAsync = isAsync
      m.isGenerator = isGen
      m.propKind = propKind
      m.params = params
      m.body = body
      m.endPos = body.endPos
      members.add(m)
    else:
      p.skipTsTypeAnnotation()
      var initExpr: Node = nil
      if p.match(tkAssign):
        initExpr = p.parseAssignExpr()
      p.consumeSemicolon()
      if isDeclareMember or isAbstractMember:
        p.eraseSpan(mpos.offset, p.lastEndOff)
      else:
        let f = newNode(nkFieldDef, mpos)
        f.left = key
        f.isComputed = computed
        f.isStatic = isStatic
        f.init = initExpr
        members.add(f)

  p.expect(tkRBrace)
  result = newNode(if isDecl: nkClassDecl else: nkClassExpr, pos)
  result.name = name
  result.left = superClass
  result.stmts = members
  result.endPos = p.cur.pos

# ---------------------------------------------------------------------------
# Expressions (Pratt + Recursive Descent)
# ---------------------------------------------------------------------------

proc parseTemplateLiteral(p: var Parser): Node =
  let pos = p.cur.pos
  result = newNode(nkTemplateLit, pos)
  if p.cur.kind == tkTemplateNoSub:
    result.quasis.add(p.cur.val)
    result.rawQuasis.add(p.cur.raw)
    result.endPos = p.cur.endPos
    discard p.advance()
    return
  # tkTemplateHead
  result.quasis.add(p.cur.val)
  result.rawQuasis.add(p.cur.raw)
  discard p.advance()
  while true:
    result.args.add(p.parseExpr())
    if p.cur.kind != tkRBrace:
      raise p.syntaxErr("Expected '}' in template literal")
    let tail = p.lexer.scanTemplateTail()
    p.cur = tail
    p.hasPeek = false
    result.quasis.add(tail.val)
    result.rawQuasis.add(tail.raw)
    result.endPos = tail.endPos
    discard p.advance()
    if tail.kind == tkTemplateTail:
      break

proc parseArrayLiteral(p: var Parser): Node =
  let pos = p.cur.pos
  p.expect(tkLBracket)
  result = newNode(nkArrayExpr, pos)
  while p.cur.kind != tkRBracket and p.cur.kind != tkEof:
    p.checkStop()
    if p.cur.kind == tkComma:
      result.stmts.add(nil) # elision / hole
      discard p.advance()
      continue
    if p.cur.kind == tkEllipsis:
      let spos = p.cur.pos
      discard p.advance()
      let sp = newNode(nkSpreadElement, spos)
      sp.left = p.parseAssignExpr()
      result.stmts.add(sp)
    else:
      result.stmts.add(p.parseAssignExpr())
    if not p.match(tkComma):
      break
  p.expect(tkRBracket)
  result.endPos = p.cur.pos

proc parseObjectLiteral(p: var Parser): Node =
  let pos = p.cur.pos
  p.expect(tkLBrace)
  result = newNode(nkObjectExpr, pos)
  while p.cur.kind != tkRBrace and p.cur.kind != tkEof:
    p.checkStop()
    if p.cur.kind == tkEllipsis:
      let spos = p.cur.pos
      discard p.advance()
      let sp = newNode(nkSpreadElement, spos)
      sp.left = p.parseAssignExpr()
      result.stmts.add(sp)
      if not p.match(tkComma):
        break
      continue

    let ppos = p.cur.pos
    var isAsync = false
    var isGen = false
    var propKind = pkInit

    if p.isContextual("async") and not p.peekToken().lineBefore and
       p.peekToken().kind notin {tkColon, tkComma, tkRBrace, tkLParen, tkAssign}:
      isAsync = true
      discard p.advance()

    if p.match(tkStar):
      isGen = true
      propKind = pkMethod
    elif not isAsync and p.isContextual("get") and
         p.peekToken().kind notin {tkColon, tkComma, tkRBrace, tkLParen, tkAssign}:
      propKind = pkGet
      discard p.advance()
    elif not isAsync and p.isContextual("set") and
         p.peekToken().kind notin {tkColon, tkComma, tkRBrace, tkLParen, tkAssign}:
      propKind = pkSet
      discard p.advance()

    let (key, computed) = p.parsePropertyName()

    if p.opts.typeScript and p.cur.kind == tkLt:
      p.skipTsTypeParams()

    if p.cur.kind == tkLParen or propKind in {pkGet, pkSet, pkMethod} or isAsync or isGen:
      if propKind == pkInit: propKind = pkMethod
      let params = p.parseFunctionParams()
      p.skipTsTypeAnnotation()
      let body = p.parseFunctionBody(isAsync, isGen)
      let fn = newNode(nkFuncExpr, ppos)
      fn.isAsync = isAsync
      fn.isGenerator = isGen
      fn.params = params
      fn.body = body
      fn.isStrict = body.isStrict
      if not computed and key.kind in {nkIdent, nkStringLit}:
        fn.name = key.name
      let prop = newNode(nkProperty, ppos)
      prop.left = key
      prop.right = fn
      prop.isComputed = computed
      prop.propKind = propKind
      result.stmts.add(prop)
    elif p.match(tkColon):
      let val = p.parseAssignExpr()
      let prop = newNode(nkProperty, ppos)
      prop.left = key
      prop.right = val
      prop.isComputed = computed
      prop.propKind = pkInit
      result.stmts.add(prop)
    else:
      # Shorthand property `{ a }` or cover-initialized `{ a = 1 }` (for destructuring assignment)
      if computed or key.kind != nkIdent:
        raise p.syntaxErr("Expected ':' in object literal")
      let prop = newNode(nkProperty, ppos)
      prop.left = key
      prop.isShorthand = true
      prop.propKind = pkInit
      if p.match(tkAssign):
        let ap = newNode(nkAssignPattern, key.pos)
        let id = newNode(nkIdent, key.pos)
        id.name = key.name
        ap.left = id
        ap.right = p.parseAssignExpr()
        prop.right = ap
      else:
        let id = newNode(nkIdent, key.pos)
        id.name = key.name
        prop.right = id
      result.stmts.add(prop)

    if not p.match(tkComma):
      break
  p.expect(tkRBrace)
  result.endPos = p.cur.pos

proc tryParseArrowFunction(p: var Parser, isAsync: bool, startPos: SourcePos, allowIn: bool): Node =
  ## Speculatively tries to parse `[<T>](params)[: RetType] => body` or `ident => body`.
  let cp = p.save()
  try:
    if p.opts.typeScript and p.cur.kind == tkLt:
      p.skipTsTypeParams()
    var params: seq[Node] = @[]
    if p.cur.kind == tkLParen:
      params = p.parseFunctionParams()
      p.skipTsTypeAnnotation()
    elif p.cur.kind == tkIdent:
      let id = newNode(nkIdent, p.cur.pos)
      id.name = p.advance().val
      params.add(id)
    else:
      p.restore(cp)
      return nil

    if p.cur.kind != tkArrow or p.cur.lineBefore:
      p.restore(cp)
      return nil

    discard p.advance() # consume =>
    var body: Node
    if p.cur.kind == tkLBrace:
      body = p.parseFunctionBody(isAsync, isGen = false)
    else:
      let savedAsync = p.inAsync
      let savedGen = p.inGenerator
      let savedFn = p.inFunction
      p.inAsync = isAsync
      p.inGenerator = false
      p.inFunction = true
      defer:
        p.inAsync = savedAsync
        p.inGenerator = savedGen
        p.inFunction = savedFn
      body = p.parseAssignExpr(allowIn)

    result = newNode(nkArrowFuncExpr, startPos)
    result.isAsync = isAsync
    result.params = params
    result.body = body
    result.isStrict = p.strict or (body.kind == nkBlockStmt and body.isStrict)
    result.endPos = body.endPos
    let endOff = min(body.endPos.offset, p.lexer.src.len)
    if startPos.offset <= endOff:
      result.raw = p.lexer.src[startPos.offset ..< endOff]
    return result
  except SyntaxError:
    p.restore(cp)
    return nil

proc parseCallArgs(p: var Parser): seq[Node] =
  p.expect(tkLParen)
  while p.cur.kind != tkRParen and p.cur.kind != tkEof:
    p.checkStop()
    if p.cur.kind == tkEllipsis:
      let spos = p.cur.pos
      discard p.advance()
      let sp = newNode(nkSpreadElement, spos)
      sp.left = p.parseAssignExpr()
      result.add(sp)
    else:
      result.add(p.parseAssignExpr())
    if not p.match(tkComma):
      break
  discard p.expect(tkRParen)

proc parsePrimaryExpr(p: var Parser): Node =
  p.checkStop()
  let tok = p.cur
  case tok.kind
  of tkThis:
    discard p.advance()
    return newNode(nkThisExpr, tok.pos)
  of tkSuper:
    discard p.advance()
    return newNode(nkSuperExpr, tok.pos)
  of tkNull:
    discard p.advance()
    return newNode(nkNullLit, tok.pos)
  of tkTrue, tkFalse:
    discard p.advance()
    result = newNode(nkBoolLit, tok.pos)
    result.boolVal = (tok.kind == tkTrue)
  of tkNumber:
    discard p.advance()
    result = newNode(nkNumberLit, tok.pos)
    result.numVal = parseNumberValue(tok.val)
    result.raw = tok.raw
  of tkBigInt:
    discard p.advance()
    result = newNode(nkBigIntLit, tok.pos)
    result.name = tok.val
    result.raw = tok.raw
  of tkString:
    discard p.advance()
    result = newNode(nkStringLit, tok.pos)
    result.name = tok.val
    result.raw = tok.raw
    result.boolVal = tok.hasEscape
  of tkTemplateNoSub, tkTemplateHead:
    return p.parseTemplateLiteral()
  of tkSlash, tkSlashAssign:
    let rtok = p.lexer.scanRegex(tok)
    p.cur = p.lexer.nextToken()
    p.hasPeek = false
    result = newNode(nkRegexLit, rtok.pos)
    result.name = rtok.val
    result.flags = rtok.flags
    result.raw = rtok.raw
  of tkLBracket:
    return p.parseArrayLiteral()
  of tkLBrace:
    return p.parseObjectLiteral()
  of tkFunction:
    return p.parseFunction(isDecl = false)
  of tkClass:
    return p.parseClass(isDecl = false)
  of tkLParen:
    discard p.advance()
    result = p.parseExpr()
    p.expect(tkRParen)
  of tkImport:
    let pos = tok.pos
    discard p.advance()
    if p.match(tkDot):
      let prop = p.advance()
      if prop.kind != tkIdent or prop.val != "meta":
        raise p.syntaxErr("Expected 'meta' after 'import.'")
      result = newNode(nkMetaProperty, pos)
      result.name = "import.meta"
    elif p.cur.kind == tkLParen:
      discard p.advance()
      let spec = p.parseAssignExpr()
      if p.match(tkComma) and p.cur.kind != tkRParen:
        discard p.parseAssignExpr() # optional import options
      p.expect(tkRParen)
      result = newNode(nkImportExpr, pos)
      result.left = spec
    else:
      raise p.syntaxErr("Unexpected 'import'")
  of tkPrivateIdent:
    discard p.advance()
    result = newNode(nkPrivateIdent, tok.pos)
    result.name = tok.val
  of tkIdent:
    if tok.val == "async" and not tok.hasEscape:
      let next = p.peekToken()
      if not next.lineBefore and next.kind == tkFunction:
        discard p.advance()
        return p.parseFunction(isDecl = false, isAsync = true, startPos = tok.pos)
    discard p.advance()
    result = newNode(nkIdent, tok.pos)
    result.name = tok.val
    result.endPos = tok.endPos
  else:
    if tok.kind == tkYield and not p.inGenerator and not p.strict:
      discard p.advance()
      result = newNode(nkIdent, tok.pos)
      result.name = "yield"
      return result
    raise p.syntaxErr("Unexpected token '" & (if tok.raw.len > 0: tok.raw else: tok.val) & "'")

proc parseMemberAndCall(p: var Parser, allowCall: bool): Node =
  var expr: Node
  if p.cur.kind == tkNew:
    let pos = p.cur.pos
    discard p.advance()
    if p.match(tkDot):
      let prop = p.advance()
      if prop.kind != tkIdent or prop.val != "target":
        raise p.syntaxErr("Expected 'target' after 'new.'")
      expr = newNode(nkMetaProperty, pos)
      expr.name = "new.target"
    else:
      let callee = p.parseMemberAndCall(allowCall = false)
      var args: seq[Node] = @[]
      if p.cur.kind == tkLParen:
        args = p.parseCallArgs()
      expr = newNode(nkNewExpr, pos)
      expr.callee = callee
      expr.args = args
      expr.endPos = p.cur.pos
  else:
    expr = p.parsePrimaryExpr()

  var hasOptionalChain = false
  while true:
    p.checkStop()
    if p.cur.kind == tkDot:
      let pos = p.cur.pos
      discard p.advance()
      let propTok = p.cur
      if not (propTok.kind in {tkIdent, tkPrivateIdent} or isKeywordToken(propTok.kind)):
        raise p.syntaxErr("Expected property name after '.'")
      discard p.advance()
      let m = newNode(nkMemberExpr, pos)
      m.left = expr
      let r = newNode(if propTok.kind == tkPrivateIdent: nkPrivateIdent else: nkIdent, propTok.pos)
      r.name = propTok.val
      m.right = r
      m.isComputed = false
      m.endPos = propTok.endPos
      expr = m
    elif p.cur.kind == tkQuestionDot:
      hasOptionalChain = true
      let pos = p.cur.pos
      discard p.advance()
      if p.cur.kind == tkLBracket:
        discard p.advance()
        let prop = p.parseExpr()
        p.expect(tkRBracket)
        let m = newNode(nkMemberExpr, pos)
        m.left = expr
        m.right = prop
        m.isComputed = true
        m.isOptional = true
        m.endPos = p.cur.pos
        expr = m
      elif p.cur.kind == tkLParen and allowCall:
        let args = p.parseCallArgs()
        let c = newNode(nkCallExpr, pos)
        c.callee = expr
        c.args = args
        c.isOptional = true
        c.endPos = p.cur.pos
        expr = c
      else:
        let propTok = p.cur
        if not (propTok.kind in {tkIdent, tkPrivateIdent} or isKeywordToken(propTok.kind)):
          raise p.syntaxErr("Expected property name after '?.'")
        discard p.advance()
        let m = newNode(nkMemberExpr, pos)
        m.left = expr
        let r = newNode(if propTok.kind == tkPrivateIdent: nkPrivateIdent else: nkIdent, propTok.pos)
        r.name = propTok.val
        m.right = r
        m.isComputed = false
        m.isOptional = true
        m.endPos = propTok.endPos
        expr = m
    elif p.cur.kind == tkLBracket:
      let pos = p.cur.pos
      discard p.advance()
      let prop = p.parseExpr()
      p.expect(tkRBracket)
      let m = newNode(nkMemberExpr, pos)
      m.left = expr
      m.right = prop
      m.isComputed = true
      m.endPos = p.cur.pos
      expr = m
    elif allowCall and p.opts.typeScript and p.cur.kind == tkLt and p.trySkipTsTypeArgs():
      # Skipped TS generic call arguments; loop continues to parse `(...)` or template
      continue
    elif allowCall and p.cur.kind == tkLParen:
      let pos = p.cur.pos
      let args = p.parseCallArgs()
      let c = newNode(nkCallExpr, pos)
      c.callee = expr
      c.args = args
      c.endPos = p.cur.pos
      expr = c
    elif p.cur.kind in {tkTemplateNoSub, tkTemplateHead}:
      let pos = p.cur.pos
      let tpl = p.parseTemplateLiteral()
      let t = newNode(nkTaggedTemplateExpr, pos)
      t.callee = expr
      t.right = tpl
      t.endPos = tpl.endPos
      expr = t
    elif p.opts.typeScript and p.cur.kind == tkBang and not p.cur.lineBefore:
      # Non-null assertion `x!`
      let bs = p.cur.pos.offset
      discard p.advance()
      p.eraseSpan(bs, p.lastEndOff)
    else:
      break

  if hasOptionalChain:
    let chain = newNode(nkChainExpr, expr.pos)
    chain.left = expr
    chain.endPos = expr.endPos
    return chain
  expr

proc parseUpdateExpr(p: var Parser): Node =
  if p.cur.kind in {tkPlusPlus, tkMinusMinus}:
    let tok = p.advance()
    result = newNode(nkUpdateExpr, tok.pos)
    result.op = tok.kind
    result.isPrefix = true
    result.left = p.parseUpdateExpr()
    result.endPos = result.left.endPos
    return
  result = p.parseMemberAndCall(allowCall = true)
  if p.cur.kind in {tkPlusPlus, tkMinusMinus} and not p.cur.lineBefore:
    let tok = p.advance()
    let u = newNode(nkUpdateExpr, result.pos)
    u.op = tok.kind
    u.isPrefix = false
    u.left = result
    u.endPos = tok.endPos
    return u

proc parseUnaryExpr(p: var Parser): Node =
  p.checkStop()
  if p.cur.kind in {tkDelete, tkVoid, tkTypeof, tkPlus, tkMinus, tkBitNot, tkBang}:
    let tok = p.advance()
    result = newNode(nkUnaryExpr, tok.pos)
    result.op = tok.kind
    result.left = p.parseUnaryExpr()
    result.endPos = result.left.endPos
    return
  if (p.inAsync or p.opts.isModule) and p.isContextual("await"):
    let tok = p.advance()
    result = newNode(nkAwaitExpr, tok.pos)
    result.left = p.parseUnaryExpr()
    result.endPos = result.left.endPos
    return
  result = p.parseUpdateExpr()
  # Exponentiation `**` is right-associative
  if p.cur.kind == tkStarStar:
    let tok = p.advance()
    let bin = newNode(nkBinaryExpr, result.pos)
    bin.op = tok.kind
    bin.left = result
    bin.right = p.parseUnaryExpr()
    bin.endPos = bin.right.endPos
    return bin

proc binaryPrec(k: TokenKind, allowIn: bool): int =
  case k
  of tkStar, tkSlash, tkPercent: 11
  of tkPlus, tkMinus: 10
  of tkShl, tkShr, tkUShr: 9
  of tkLt, tkGt, tkLe, tkGe, tkInstanceof: 8
  of tkIn: (if allowIn: 8 else: 0)
  of tkEqEq, tkBangEq, tkEqEqEq, tkBangEqEq: 7
  of tkBitAnd: 6
  of tkBitXor: 5
  of tkBitOr: 4
  of tkAndAnd: 3
  of tkOrOr: 2
  of tkNullish: 2
  else: 0

proc parseBinaryExpr(p: var Parser, minPrec: int, allowIn: bool): Node =
  var left = p.parseUnaryExpr()
  while true:
    p.checkStop()
    # TypeScript `x as Type` / `x satisfies Type`
    if p.opts.typeScript and not p.cur.lineBefore and
       (p.isContextual("as") or p.isContextual("satisfies")):
      let s = p.cur.pos.offset
      discard p.advance()
      if p.cur.kind == tkConst:
        discard p.advance()
      else:
        p.skipTsType()
      p.eraseSpan(s, p.lastEndOff)
      continue

    let prec = binaryPrec(p.cur.kind, allowIn)
    if prec == 0 or prec < minPrec:
      break
    let opTok = p.advance()
    let right = p.parseBinaryExpr(prec + 1, allowIn)
    let isLogical = opTok.kind in {tkAndAnd, tkOrOr, tkNullish}
    let bin = newNode(if isLogical: nkLogicalExpr else: nkBinaryExpr, left.pos)
    bin.op = opTok.kind
    bin.left = left
    bin.right = right
    bin.endPos = right.endPos
    left = bin
  left

proc parseConditionalExpr(p: var Parser, allowIn: bool): Node =
  let test = p.parseBinaryExpr(1, allowIn)
  if p.match(tkQuestion):
    let cons = p.parseAssignExpr(allowIn = true)
    p.expect(tkColon)
    let alt = p.parseAssignExpr(allowIn)
    result = newNode(nkConditionalExpr, test.pos)
    result.test = test
    result.consequent = cons
    result.alternate = alt
    result.endPos = alt.endPos
    return result
  test

proc exprToAssignPattern(p: Parser, n: Node): Node =
  ## Converts an ArrayExpr/ObjectExpr on the LHS of `=` into a destructuring pattern.
  if n == nil: return nil
  case n.kind
  of nkIdent, nkMemberExpr, nkArrayPattern, nkObjectPattern, nkAssignPattern, nkRestElement:
    return n
  of nkArrayExpr:
    result = newNode(nkArrayPattern, n.pos)
    result.endPos = n.endPos
    for el in n.stmts:
      if el == nil:
        result.stmts.add(nil)
      elif el.kind == nkSpreadElement:
        let rest = newNode(nkRestElement, el.pos)
        rest.left = p.exprToAssignPattern(el.left)
        result.stmts.add(rest)
      elif el.kind == nkAssignExpr and el.op == tkAssign:
        let ap = newNode(nkAssignPattern, el.pos)
        ap.left = p.exprToAssignPattern(el.left)
        ap.right = el.right
        result.stmts.add(ap)
      else:
        result.stmts.add(p.exprToAssignPattern(el))
  of nkObjectExpr:
    result = newNode(nkObjectPattern, n.pos)
    result.endPos = n.endPos
    for el in n.stmts:
      if el.kind == nkSpreadElement:
        let rest = newNode(nkRestElement, el.pos)
        rest.left = p.exprToAssignPattern(el.left)
        result.stmts.add(rest)
      elif el.kind == nkProperty:
        let prop = newNode(nkObjectPatternProp, el.pos)
        prop.left = el.left
        prop.isComputed = el.isComputed
        prop.isShorthand = el.isShorthand
        if el.right.kind == nkAssignExpr and el.right.op == tkAssign:
          let ap = newNode(nkAssignPattern, el.right.pos)
          ap.left = p.exprToAssignPattern(el.right.left)
          ap.right = el.right.right
          prop.right = ap
        else:
          prop.right = p.exprToAssignPattern(el.right)
        result.stmts.add(prop)
      else:
        raise p.syntaxErrAt(el.pos, "Invalid destructuring assignment target")
  else:
    raise p.syntaxErrAt(n.pos, "Invalid left-hand side in assignment")

proc parseAssignExpr(p: var Parser, allowIn = true): Node =
  p.checkStop()
  # yield expression
  if p.inGenerator and p.cur.kind == tkYield:
    let pos = p.cur.pos
    discard p.advance()
    result = newNode(nkYieldExpr, pos)
    if not p.cur.lineBefore:
      if p.match(tkStar):
        result.isDelegate = true
        result.left = p.parseAssignExpr(allowIn)
      elif p.cur.kind notin {tkSemicolon, tkRBrace, tkRParen, tkRBracket, tkComma, tkColon, tkEof}:
        result.left = p.parseAssignExpr(allowIn)
    result.endPos = p.cur.pos
    return result

  # Check for arrow functions:
  # 1) `async (...) => ...` or `async x => ...` or `async <T>(...) => ...`
  if p.isContextual("async"):
    let next = p.peekToken()
    if not next.lineBefore and next.kind in {tkLParen, tkIdent, tkLt}:
      let startPos = p.cur.pos
      let cp = p.save()
      discard p.advance()
      let arrow = p.tryParseArrowFunction(isAsync = true, startPos = startPos, allowIn = allowIn)
      if arrow != nil:
        return arrow
      p.restore(cp)

  # 2) `(...) => ...`, `x => ...`, `<T>(...) => ...`
  if p.cur.kind in {tkLParen, tkIdent} or (p.opts.typeScript and p.cur.kind == tkLt):
    let arrow = p.tryParseArrowFunction(isAsync = false, startPos = p.cur.pos, allowIn = allowIn)
    if arrow != nil:
      return arrow

  let left = p.parseConditionalExpr(allowIn)
  if isAssignmentOp(p.cur.kind):
    let opTok = p.advance()
    let right = p.parseAssignExpr(allowIn)
    result = newNode(nkAssignExpr, left.pos)
    result.op = opTok.kind
    result.left = if opTok.kind == tkAssign: p.exprToAssignPattern(left) else: left
    result.right = right
    result.endPos = right.endPos
    return result
  left

proc parseExpr(p: var Parser, allowIn = true): Node =
  let first = p.parseAssignExpr(allowIn)
  if p.cur.kind != tkComma:
    return first
  result = newNode(nkSequenceExpr, first.pos)
  result.stmts.add(first)
  while p.match(tkComma):
    result.stmts.add(p.parseAssignExpr(allowIn))
  result.endPos = result.stmts[^1].endPos

# ---------------------------------------------------------------------------
# Statements & Declarations
# ---------------------------------------------------------------------------

proc parseVarDecl(p: var Parser, varKind: VarKind, allowIn = true, consumeSemi = true): Node =
  let pos = p.cur.pos
  discard p.advance() # var / let / const
  result = newNode(nkVarDecl, pos)
  result.varKind = varKind
  while true:
    p.checkStop()
    let dpos = p.cur.pos
    let id = p.parseBindingPattern()
    if p.opts.typeScript:
      if p.cur.kind == tkBang:
        let bs = p.cur.pos.offset; discard p.advance(); p.eraseSpan(bs, p.lastEndOff)
      p.skipTsTypeAnnotation()
    var initExpr: Node = nil
    if p.match(tkAssign):
      initExpr = p.parseAssignExpr(allowIn)
    let decl = newNode(nkVarDeclarator, dpos)
    decl.left = id
    decl.right = initExpr
    result.stmts.add(decl)
    if not p.match(tkComma):
      break
  if consumeSemi:
    p.consumeSemicolon()
  result.endPos = p.cur.pos

proc parseBlock(p: var Parser): Node =
  let pos = p.cur.pos
  p.expect(tkLBrace)
  result = newNode(nkBlockStmt, pos)
  while p.cur.kind != tkRBrace and p.cur.kind != tkEof:
    p.checkStop()
    result.stmts.add(p.parseStatement())
  p.expect(tkRBrace)
  result.endPos = p.cur.pos

proc parseIfStmt(p: var Parser): Node =
  let pos = p.cur.pos
  p.expect(tkIf)
  p.expect(tkLParen)
  let test = p.parseExpr()
  p.expect(tkRParen)
  let cons = p.parseStatement(allowDecl = false)
  var alt: Node = nil
  if p.match(tkElse):
    alt = p.parseStatement(allowDecl = false)
  result = newNode(nkIfStmt, pos)
  result.test = test
  result.consequent = cons
  result.alternate = alt

proc parseWhileStmt(p: var Parser): Node =
  let pos = p.cur.pos
  p.expect(tkWhile)
  p.expect(tkLParen)
  let test = p.parseExpr()
  p.expect(tkRParen)
  inc p.inLoop
  let body = p.parseStatement(allowDecl = false)
  dec p.inLoop
  result = newNode(nkWhileStmt, pos)
  result.test = test
  result.body = body

proc parseDoWhileStmt(p: var Parser): Node =
  let pos = p.cur.pos
  p.expect(tkDo)
  inc p.inLoop
  let body = p.parseStatement(allowDecl = false)
  dec p.inLoop
  p.expect(tkWhile)
  p.expect(tkLParen)
  let test = p.parseExpr()
  p.expect(tkRParen)
  discard p.match(tkSemicolon)
  result = newNode(nkDoWhileStmt, pos)
  result.body = body
  result.test = test

proc parseForStmt(p: var Parser): Node =
  let pos = p.cur.pos
  p.expect(tkFor)
  var isForAwait = false
  if (p.inAsync or p.opts.isModule) and p.matchContextual("await"):
    isForAwait = true
  p.expect(tkLParen)

  var init: Node = nil
  if p.cur.kind != tkSemicolon:
    if p.cur.kind == tkVar:
      init = p.parseVarDecl(vkVar, allowIn = false, consumeSemi = false)
    elif p.cur.kind == tkConst:
      init = p.parseVarDecl(vkConst, allowIn = false, consumeSemi = false)
    elif p.isContextual("let") and p.peekToken().kind in {tkIdent, tkLBracket, tkLBrace}:
      init = p.parseVarDecl(vkLet, allowIn = false, consumeSemi = false)
    else:
      init = p.parseExpr(allowIn = false)

    if p.cur.kind == tkIn:
      discard p.advance()
      let right = p.parseExpr()
      p.expect(tkRParen)
      inc p.inLoop
      let body = p.parseStatement(allowDecl = false)
      dec p.inLoop
      result = newNode(nkForInStmt, pos)
      result.left = if init.kind == nkVarDecl: init else: p.exprToAssignPattern(init)
      result.right = right
      result.body = body
      return result
    elif p.matchContextual("of"):
      let right = p.parseAssignExpr()
      p.expect(tkRParen)
      inc p.inLoop
      let body = p.parseStatement(allowDecl = false)
      dec p.inLoop
      result = newNode(nkForOfStmt, pos)
      result.isForAwait = isForAwait
      result.left = if init.kind == nkVarDecl: init else: p.exprToAssignPattern(init)
      result.right = right
      result.body = body
      return result

  p.expect(tkSemicolon)
  var test: Node = nil
  if p.cur.kind != tkSemicolon:
    test = p.parseExpr()
  p.expect(tkSemicolon)
  var update: Node = nil
  if p.cur.kind != tkRParen:
    update = p.parseExpr()
  p.expect(tkRParen)
  inc p.inLoop
  let body = p.parseStatement(allowDecl = false)
  dec p.inLoop
  result = newNode(nkForStmt, pos)
  result.init = init
  result.test = test
  result.update = update
  result.body = body

proc parseSwitchStmt(p: var Parser): Node =
  let pos = p.cur.pos
  p.expect(tkSwitch)
  p.expect(tkLParen)
  let disc = p.parseExpr()
  p.expect(tkRParen)
  p.expect(tkLBrace)
  inc p.inSwitch
  result = newNode(nkSwitchStmt, pos)
  result.test = disc
  while p.cur.kind != tkRBrace and p.cur.kind != tkEof:
    p.checkStop()
    let cpos = p.cur.pos
    let c = newNode(nkSwitchCase, cpos)
    if p.match(tkCase):
      c.test = p.parseExpr()
      p.expect(tkColon)
    elif p.match(tkDefault):
      c.test = nil
      p.expect(tkColon)
    else:
      raise p.syntaxErr("Expected 'case' or 'default' in switch")
    while p.cur.kind notin {tkCase, tkDefault, tkRBrace, tkEof}:
      c.stmts.add(p.parseStatement())
    result.stmts.add(c)
  dec p.inSwitch
  p.expect(tkRBrace)

proc parseTryStmt(p: var Parser): Node =
  let pos = p.cur.pos
  p.expect(tkTry)
  let body = p.parseBlock()
  var handler: Node = nil
  if p.cur.kind == tkCatch:
    let cpos = p.cur.pos
    discard p.advance()
    handler = newNode(nkCatchClause, cpos)
    if p.match(tkLParen):
      handler.left = p.parseBindingPattern()
      p.skipTsTypeAnnotation()
      p.expect(tkRParen)
    handler.body = p.parseBlock()
  var finalizer: Node = nil
  if p.match(tkFinally):
    finalizer = p.parseBlock()
  if handler == nil and finalizer == nil:
    raise p.syntaxErr("Missing catch or finally after try")
  result = newNode(nkTryStmt, pos)
  result.body = body
  result.handler = handler
  result.finalizer = finalizer

# ---------------------------------------------------------------------------
# Module Import / Export
# ---------------------------------------------------------------------------

proc parseImportDecl(p: var Parser): Node =
  let pos = p.cur.pos
  p.expect(tkImport)
  result = newNode(nkImportDecl, pos)

  # TypeScript `import type ...`
  var isTypeOnly = false
  if p.opts.typeScript and p.isContextual("type"):
    let next = p.peekToken()
    if next.kind in {tkIdent, tkLBrace, tkStar}:
      isTypeOnly = true
      discard p.advance()

  # Side-effect import `import "mod"`
  if p.cur.kind == tkString:
    result.source = p.advance().val
    p.consumeSemicolon()
    if isTypeOnly: return newNode(nkEmptyStmt, pos)
    return result

  # TypeScript `import x = require("...")` -> SyntaxError (runtime TS)
  if p.opts.typeScript and p.cur.kind == tkIdent and p.peekToken().kind == tkAssign:
    raise p.syntaxErr("TypeScript 'import =' is not supported")

  # Default import
  if p.cur.kind == tkIdent:
    let sp = newNode(nkImportSpec, p.cur.pos)
    sp.importKind = iskDefault
    sp.name = p.advance().val
    result.specifiers.add(sp)
    discard p.match(tkComma)

  # Namespace import `* as ns`
  var hadSpecClause = false
  if p.match(tkStar):
    hadSpecClause = true
    if not p.matchContextual("as"):
      raise p.syntaxErr("Expected 'as' after '*'")
    let sp = newNode(nkImportSpec, p.cur.pos)
    sp.importKind = iskNamespace
    sp.name = p.parseBindingIdent().name
    result.specifiers.add(sp)
  elif p.match(tkLBrace):
    hadSpecClause = true
    while p.cur.kind != tkRBrace and p.cur.kind != tkEof:
      let spos = p.cur.pos
      var specIsType = false
      if p.opts.typeScript and p.isContextual("type") and
         p.peekToken().kind notin {tkComma, tkRBrace}:
        let next = p.peekToken()
        if not (next.kind == tkIdent and next.val == "as"):
          specIsType = true
          discard p.advance()
      var importedName: string
      if p.cur.kind == tkString:
        importedName = p.advance().val
      elif p.cur.kind == tkIdent or isKeywordToken(p.cur.kind):
        importedName = p.advance().val
      else:
        raise p.syntaxErr("Expected import specifier")
      var localName = importedName
      if p.matchContextual("as"):
        localName = p.parseBindingIdent().name
      if specIsType:
        if p.cur.kind == tkComma: discard p.advance()
        p.eraseSpan(spos.offset, p.lastEndOff)
        continue
      else:
        let sp = newNode(nkImportSpec, spos)
        sp.importKind = iskNamed
        sp.raw = importedName
        sp.name = localName
        result.specifiers.add(sp)
      if not p.match(tkComma):
        break
    p.expect(tkRBrace)

  if not p.matchContextual("from"):
    raise p.syntaxErr("Expected 'from' in import declaration")
  if p.cur.kind != tkString:
    raise p.syntaxErr("Expected module specifier string")
  result.source = p.advance().val
  p.consumeSemicolon()

  if isTypeOnly or (p.opts.typeScript and hadSpecClause and result.specifiers.len == 0):
    p.eraseSpan(pos.offset, p.lastEndOff)
    return newNode(nkEmptyStmt, pos)

proc parseExportDecl(p: var Parser): Node =
  let pos = p.cur.pos
  p.expect(tkExport)

  # TypeScript `export = ...` -> SyntaxError
  if p.opts.typeScript and p.cur.kind == tkAssign:
    raise p.syntaxErr("TypeScript 'export =' is not supported")

  # TypeScript `export type ...`
  if p.opts.typeScript and p.isContextual("type"):
    let next = p.peekToken()
    if next.kind in {tkIdent, tkLBrace, tkStar}:
      discard p.advance()
      if p.cur.kind == tkLBrace:
        p.skipBalanced(tkLBrace, tkRBrace)
        if p.matchContextual("from"):
          discard p.expect(tkString)
        p.consumeSemicolon()
        p.eraseSpan(pos.offset, p.lastEndOff)
        return newNode(nkEmptyStmt, pos)
      elif p.cur.kind == tkStar:
        discard p.advance()
        if p.matchContextual("as"):
          discard p.advance()
        if p.matchContextual("from"):
          discard p.expect(tkString)
        p.consumeSemicolon()
        p.eraseSpan(pos.offset, p.lastEndOff)
        return newNode(nkEmptyStmt, pos)
      else:
        # `export type Foo = ...`
        discard p.advance()
        p.skipTsTypeParams()
        if p.match(tkAssign):
          p.skipTsType()
        p.consumeSemicolon()
        p.eraseSpan(pos.offset, p.lastEndOff)
        return newNode(nkEmptyStmt, pos)

  # TypeScript `export interface ...` / `export declare ...`
  if p.opts.typeScript and p.isContextual("interface"):
    discard p.parseStatement()
    p.eraseSpan(pos.offset, p.lastEndOff)
    return newNode(nkEmptyStmt, pos)
  if p.opts.typeScript and p.isContextual("declare"):
    discard p.parseStatement()
    p.eraseSpan(pos.offset, p.lastEndOff)
    return newNode(nkEmptyStmt, pos)

  # `export default ...`
  if p.match(tkDefault):
    # TypeScript `export default interface ...` is type-only; emit nothing.
    if p.opts.typeScript and p.isContextual("interface") and
       not p.peekToken().lineBefore and p.peekToken().kind == tkIdent:
      discard p.parseStatement()
      p.eraseSpan(pos.offset, p.lastEndOff)
      return newNode(nkEmptyStmt, pos)
    # TypeScript `export default abstract class ...`; erase the `abstract` modifier.
    if p.opts.typeScript and p.isContextual("abstract") and p.peekToken().kind == tkClass:
      let apos = p.cur.pos
      discard p.advance()
      p.eraseSpan(apos.offset, p.lastEndOff)
      result = newNode(nkExportDefaultDecl, pos)
      result.left = p.parseClass(isDecl = false)
      return result
    result = newNode(nkExportDefaultDecl, pos)
    if p.cur.kind == tkFunction:
      result.left = p.parseFunction(isDecl = false)
    elif p.isContextual("async") and not p.peekToken().lineBefore and p.peekToken().kind == tkFunction:
      let fpos = p.cur.pos
      discard p.advance()
      result.left = p.parseFunction(isDecl = false, isAsync = true, startPos = fpos)
    elif p.cur.kind == tkClass:
      result.left = p.parseClass(isDecl = false)
    else:
      result.left = p.parseAssignExpr()
      p.consumeSemicolon()
    return result

  # `export * [as ns] from "mod"`
  if p.match(tkStar):
    result = newNode(nkExportAllDecl, pos)
    if p.matchContextual("as"):
      if p.cur.kind == tkString:
        result.name = p.advance().val
      elif p.cur.kind == tkIdent or isKeywordToken(p.cur.kind):
        result.name = p.advance().val
      else:
        raise p.syntaxErr("Expected export namespace name")
    if not p.matchContextual("from"):
      raise p.syntaxErr("Expected 'from' in export *")
    if p.cur.kind != tkString:
      raise p.syntaxErr("Expected module specifier string")
    result.source = p.advance().val
    p.consumeSemicolon()
    return result

  # `export { a, b as c } [from "mod"]`
  if p.match(tkLBrace):
    result = newNode(nkExportNamedDecl, pos)
    while p.cur.kind != tkRBrace and p.cur.kind != tkEof:
      let spos = p.cur.pos
      var specIsType = false
      if p.opts.typeScript and p.isContextual("type") and
         p.peekToken().kind notin {tkComma, tkRBrace}:
        let next = p.peekToken()
        if not (next.kind == tkIdent and next.val == "as"):
          specIsType = true
          discard p.advance()
      var localName: string
      if p.cur.kind == tkString:
        localName = p.advance().val
      elif p.cur.kind == tkIdent or isKeywordToken(p.cur.kind):
        localName = p.advance().val
      else:
        raise p.syntaxErr("Expected export specifier")
      var exportedName = localName
      if p.matchContextual("as"):
        if p.cur.kind == tkString:
          exportedName = p.advance().val
        elif p.cur.kind == tkIdent or isKeywordToken(p.cur.kind):
          exportedName = p.advance().val
        else:
          raise p.syntaxErr("Expected exported name after 'as'")
      if specIsType:
        if p.cur.kind == tkComma: discard p.advance()
        p.eraseSpan(spos.offset, p.lastEndOff)
        continue
      else:
        let sp = newNode(nkExportSpec, spos)
        sp.raw = localName
        sp.name = exportedName
        result.specifiers.add(sp)
      if not p.match(tkComma):
        break
    p.expect(tkRBrace)
    if p.matchContextual("from"):
      if p.cur.kind != tkString:
        raise p.syntaxErr("Expected module specifier string")
      result.source = p.advance().val
    p.consumeSemicolon()
    if p.opts.typeScript and result.specifiers.len == 0:
      p.eraseSpan(pos.offset, p.lastEndOff)
      return newNode(nkEmptyStmt, pos)
    return result

  # `export var/let/const/function/class ...`
  result = newNode(nkExportNamedDecl, pos)
  result.left = p.parseStatement()
  if p.opts.typeScript and result.left != nil and result.left.kind == nkEmptyStmt:
    # The declaration was type-only (e.g. an overload signature with no body).
    # parseStatement erased its own span, so extend the erasure over `export`.
    p.eraseSpan(pos.offset, p.lastEndOff)
    return newNode(nkEmptyStmt, pos)

# ---------------------------------------------------------------------------
# Statements dispatcher
# ---------------------------------------------------------------------------

proc parseStatement(p: var Parser, allowDecl = true): Node =
  p.checkStop()
  let pos = p.cur.pos

  # TypeScript declarations to strip or reject
  if p.opts.typeScript:
    if p.cur.kind == tkEnum:
      raise p.syntaxErr("TypeScript 'enum' is not supported")
    if p.isContextual("const") or p.cur.kind == tkConst:
      if p.peekToken().kind == tkEnum:
        raise p.syntaxErr("TypeScript 'const enum' is not supported")
    if p.isContextual("namespace") and not p.peekToken().lineBefore and p.peekToken().kind == tkIdent:
      raise p.syntaxErr("TypeScript 'namespace' is not supported")
    if p.isContextual("interface") and not p.peekToken().lineBefore and p.peekToken().kind == tkIdent:
      discard p.advance() # interface
      discard p.advance() # name
      p.skipTsTypeParams()
      if p.match(tkExtends):
        p.skipTsType()
        while p.match(tkComma):
          p.skipTsType()
      p.skipBalanced(tkLBrace, tkRBrace)
      p.eraseSpan(pos.offset, p.lastEndOff)
      return newNode(nkEmptyStmt, pos)
    if p.isContextual("type") and not p.peekToken().lineBefore and p.peekToken().kind == tkIdent:
      let cp = p.save()
      discard p.advance() # type
      discard p.advance() # name
      p.skipTsTypeParams()
      if p.match(tkAssign):
        p.skipTsType()
        p.consumeSemicolon()
        p.eraseSpan(pos.offset, p.lastEndOff)
        return newNode(nkEmptyStmt, pos)
      p.restore(cp)
    if p.isContextual("declare") and not p.peekToken().lineBefore and
       p.peekToken().kind in {tkVar, tkConst, tkFunction, tkClass, tkEnum, tkIdent}:
      discard p.advance() # declare
      if p.cur.kind in {tkVar, tkConst} or p.isContextual("let"):
        discard p.advance()
        while true:
          discard p.parseBindingPattern()
          p.skipTsTypeAnnotation()
          if not p.match(tkComma): break
        p.consumeSemicolon()
        p.eraseSpan(pos.offset, p.lastEndOff)
        return newNode(nkEmptyStmt, pos)
      elif p.cur.kind == tkFunction:
        discard p.advance()
        if p.cur.kind == tkIdent: discard p.advance()
        p.skipTsTypeParams()
        discard p.parseFunctionParams()
        p.skipTsTypeAnnotation()
        p.consumeSemicolon()
        p.eraseSpan(pos.offset, p.lastEndOff)
        return newNode(nkEmptyStmt, pos)
      elif p.cur.kind == tkClass:
        discard p.advance()
        if p.cur.kind == tkIdent: discard p.advance()
        p.skipTsTypeParams()
        if p.match(tkExtends): p.skipTsType()
        if p.matchContextual("implements"):
          p.skipTsType()
          while p.match(tkComma): p.skipTsType()
        p.skipBalanced(tkLBrace, tkRBrace)
        p.eraseSpan(pos.offset, p.lastEndOff)
        return newNode(nkEmptyStmt, pos)
      elif p.isContextual("type") or p.isContextual("interface"):
        let r = p.parseStatement(allowDecl)
        p.eraseSpan(pos.offset, p.lastEndOff)
        return r
      elif p.isContextual("module") or p.isContextual("namespace") or p.isContextual("global"):
        discard p.advance()
        while p.cur.kind notin {tkLBrace, tkSemicolon, tkEof}:
          discard p.advance()
        if p.cur.kind == tkLBrace:
          p.skipBalanced(tkLBrace, tkRBrace)
        else:
          p.consumeSemicolon()
        p.eraseSpan(pos.offset, p.lastEndOff)
        return newNode(nkEmptyStmt, pos)
    if p.isContextual("abstract") and not p.peekToken().lineBefore and p.peekToken().kind == tkClass:
      let s = p.cur.pos.offset
      discard p.advance()
      p.eraseSpan(s, p.lastEndOff)
      return p.parseClass(isDecl = true)

  case p.cur.kind
  of tkLBrace:
    return p.parseBlock()
  of tkSemicolon:
    discard p.advance()
    return newNode(nkEmptyStmt, pos)
  of tkVar:
    return p.parseVarDecl(vkVar)
  of tkConst:
    if not allowDecl:
      raise p.syntaxErr("Lexical declaration cannot appear in a single-statement context")
    return p.parseVarDecl(vkConst)
  of tkFunction:
    return p.parseFunction(isDecl = true)
  of tkClass:
    if not allowDecl:
      raise p.syntaxErr("Class declaration cannot appear in a single-statement context")
    return p.parseClass(isDecl = true)
  of tkIf:
    return p.parseIfStmt()
  of tkWhile:
    return p.parseWhileStmt()
  of tkDo:
    return p.parseDoWhileStmt()
  of tkFor:
    return p.parseForStmt()
  of tkSwitch:
    return p.parseSwitchStmt()
  of tkTry:
    return p.parseTryStmt()
  of tkWith:
    if p.strict:
      raise p.syntaxErr("Strict mode code may not include a with statement")
    discard p.advance()
    p.expect(tkLParen)
    let obj = p.parseExpr()
    p.expect(tkRParen)
    let body = p.parseStatement(allowDecl = false)
    result = newNode(nkWithStmt, pos)
    result.left = obj
    result.body = body
  of tkReturn:
    if not p.inFunction:
      raise p.syntaxErr("Illegal return statement")
    discard p.advance()
    result = newNode(nkReturnStmt, pos)
    if not p.cur.lineBefore and p.cur.kind notin {tkSemicolon, tkRBrace, tkEof}:
      result.left = p.parseExpr()
    p.consumeSemicolon()
  of tkThrow:
    discard p.advance()
    if p.cur.lineBefore:
      raise p.syntaxErr("Illegal newline after throw")
    result = newNode(nkThrowStmt, pos)
    result.left = p.parseExpr()
    p.consumeSemicolon()
  of tkBreak:
    discard p.advance()
    result = newNode(nkBreakStmt, pos)
    if not p.cur.lineBefore and p.cur.kind == tkIdent:
      result.name = p.advance().val
    elif p.inLoop == 0 and p.inSwitch == 0:
      raise p.syntaxErr("Illegal break statement")
    p.consumeSemicolon()
  of tkContinue:
    discard p.advance()
    result = newNode(nkContinueStmt, pos)
    if not p.cur.lineBefore and p.cur.kind == tkIdent:
      result.name = p.advance().val
    elif p.inLoop == 0:
      raise p.syntaxErr("Illegal continue statement")
    p.consumeSemicolon()
  of tkDebugger:
    discard p.advance()
    p.consumeSemicolon()
    return newNode(nkDebuggerStmt, pos)
  of tkImport:
    if p.peekToken().kind in {tkDot, tkLParen}:
      # import.meta or import(...) expression statement
      let expr = p.parseExpr()
      p.consumeSemicolon()
      result = newNode(nkExprStmt, pos)
      result.left = expr
      return result
    if not p.opts.isModule:
      raise p.syntaxErr("Cannot use import statement outside a module")
    return p.parseImportDecl()
  of tkExport:
    if not p.opts.isModule:
      raise p.syntaxErr("Cannot use export statement outside a module")
    return p.parseExportDecl()
  else:
    # `let` declaration
    if p.isContextual("let"):
      let next = p.peekToken()
      if next.kind in {tkIdent, tkLBracket, tkLBrace} and (not next.lineBefore or next.kind != tkLBracket):
        if not allowDecl:
          raise p.syntaxErr("Lexical declaration cannot appear in a single-statement context")
        return p.parseVarDecl(vkLet)

    # `async function` declaration
    if p.isContextual("async") and not p.peekToken().lineBefore and p.peekToken().kind == tkFunction:
      let fpos = p.cur.pos
      discard p.advance()
      return p.parseFunction(isDecl = true, isAsync = true, startPos = fpos)

    # Labeled statement `label: stmt`
    if p.cur.kind == tkIdent and p.peekToken().kind == tkColon:
      let lbl = p.advance().val
      discard p.advance() # ':'
      result = newNode(nkLabeledStmt, pos)
      result.name = lbl
      result.body = p.parseStatement(allowDecl = false)
      return result

    let expr = p.parseExpr()
    p.consumeSemicolon()
    result = newNode(nkExprStmt, pos)
    result.left = expr

proc parseProgramWithSpans*(file, src: string, opts = ParseOptions()): tuple[prog: Node, erased: seq[tuple[s, e: int]]] =
  var p = initParser(file, src, opts)
  let prog = newNode(nkProgram, SourcePos(offset: 0, line: 1, col: 1))
  prog.fileName = file
  prog.sourceText = src
  prog.isModule = opts.isModule
  var checkingDirectives = not opts.isModule
  while p.cur.kind != tkEof:
    p.checkStop()
    let stmt = p.parseStatement()
    if checkingDirectives:
      if stmt.kind == nkExprStmt and stmt.left != nil and stmt.left.kind == nkStringLit:
        if stmt.left.name == "use strict" and not stmt.left.boolVal:
          p.strict = true
          prog.isStrict = true
      else:
        checkingDirectives = false
    prog.stmts.add(stmt)
  prog.isStrict = p.strict
  (prog, p.erasedSpans)

proc parseProgram*(file, src: string, opts = ParseOptions()): Node =
  parseProgramWithSpans(file, src, opts).prog

proc parseScript*(file, src: string, opts = ParseOptions()): Node =
  var o = opts
  o.isModule = false
  parseProgram(file, src, o)

proc parseModule*(file, src: string, opts = ParseOptions()): Node =
  var o = opts
  o.isModule = true
  o.isStrict = true
  parseProgram(file, src, o)

proc parseFunctionSource*(file, params, body: string, isGenerator, isAsync, isTypeScript: bool, stop: StopProc = nil): Node =
  let prefix =
    (if isAsync: "async " else: "") &
    "function" &
    (if isGenerator: "*" else: "") &
    " anonymous("
  let fullSrc = prefix & params & "\n) {\n" & body & "\n}"
  var opts = ParseOptions(typeScript: isTypeScript, isModule: false, isStrict: isTypeScript, stop: stop)
  let prog = parseProgram(file, fullSrc, opts)
  if prog.stmts.len != 1 or prog.stmts[0].kind != nkFuncDecl:
    raise newSyntaxError(file, 1, 1, "Invalid function source")
  prog.stmts[0].kind = nkFuncExpr
  let es = newNode(nkExprStmt, prog.stmts[0].pos)
  es.left = prog.stmts[0]
  prog.stmts[0] = es
  prog
