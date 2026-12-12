## AST-to-register-bytecode compiler for NimoJS.

import std/[tables, math]
import ../syntax/[token, ast, parser]
import ../bytecode/opcodes

type
  LocalVar = object
    name: string
    reg: int32
    depth: int
    isConst: bool
    isVar: bool
    isCaptured: bool
    isInitialized: bool
    exportSlot: int32  # >= 0 if this local is also exported by the module

  LoopContext = object
    label: string
    continueTarget: int32      # -1 if forward-patched
    continueJumps: seq[int32]
    breakJumps: seq[int32]
    scopeDepth: int
    isSwitch: bool
    iterReg: int32             # >= 0 for for-of loops that need iterator close on break/return

  CompilerState = ref object
    parent: CompilerState
    fn: FunctionTemplate
    locals: seq[LocalVar]
    scopeDepth: int
    nextReg: int32
    maxRegs: int32
    loops: seq[LoopContext]
    isModuleTop: bool
    isScriptTop: bool
    stop: StopProc
    checkCount: int
    # Module import binding lookup: localName -> import slot
    importSlots: Table[string, int32]
    # Module namespace import lookup: localName -> requestIdx
    importNsSlots: Table[string, int32]
    # Module export slot lookup: localName -> exportSlot
    exportSlots: Table[string, int32]
    # Completion value register for scripts (eval / RunScript)
    completionReg: int32

proc checkStop(c: CompilerState, pos: SourcePos) =
  if c.stop != nil:
    inc c.checkCount
    if (c.checkCount and 1023) == 0:
      let msg = c.stop()
      if msg.len > 0:
        raise newSyntaxError(c.fn.file, pos.line, pos.col, msg)

proc allocReg(c: CompilerState): int32 =
  result = c.nextReg
  inc c.nextReg
  if c.nextReg > c.maxRegs:
    c.maxRegs = c.nextReg

proc allocRegs(c: CompilerState, count: int32): int32 =
  result = c.nextReg
  c.nextReg += count
  if c.nextReg > c.maxRegs:
    c.maxRegs = c.nextReg

proc freeRegTo(c: CompilerState, top: int32) =
  if top < c.nextReg:
    c.nextReg = top

proc beginScope(c: CompilerState) =
  inc c.scopeDepth

proc endScope(c: CompilerState, line: int32 = 1) =
  var lowestCaptured: int32 = -1
  while c.locals.len > 0 and c.locals[^1].depth == c.scopeDepth:
    let loc = c.locals.pop()
    if loc.isCaptured:
      if lowestCaptured < 0 or loc.reg < lowestCaptured:
        lowestCaptured = loc.reg
  if lowestCaptured >= 0:
    c.fn.emit(opCloseUpvals, lowestCaptured, 0, 0, line)
  dec c.scopeDepth
  # Reclaim register slots above remaining locals
  var minTop: int32 = 0
  for loc in c.locals:
    if loc.reg + 1 > minTop:
      minTop = loc.reg + 1
  if c.completionReg >= 0 and c.completionReg + 1 > minTop:
    minTop = c.completionReg + 1
  c.nextReg = minTop

proc findLocal(c: CompilerState, name: string): int =
  for i in countdown(c.locals.high, 0):
    if c.locals[i].name == name:
      return i
  -1

proc addLocal(c: CompilerState, name: string, isConst, isVar: bool, pos: SourcePos): int32 =
  # Check duplicate lexical declaration in same scope
  if not isVar:
    for i in countdown(c.locals.high, 0):
      if c.locals[i].depth < c.scopeDepth:
        break
      if c.locals[i].name == name:
        raise newSyntaxError(c.fn.file, pos.line, pos.col, "Identifier '" & name & "' has already been declared")
  let reg = c.allocReg()
  var expSlot: int32 = -1
  if c.isModuleTop and c.scopeDepth == 0 and name in c.exportSlots:
    expSlot = c.exportSlots[name]
  c.locals.add(LocalVar(
    name: name,
    reg: reg,
    depth: c.scopeDepth,
    isConst: isConst,
    isVar: isVar,
    isCaptured: false,
    isInitialized: isVar,
    exportSlot: expSlot
  ))
  reg

proc addUpvalue(c: CompilerState, isLocal: bool, index: int32, name: string, isConst: bool, exportSlot: int32 = -1): int32 =
  for i, uv in c.fn.upvalues:
    if uv.isLocal == isLocal and uv.index == index:
      return int32(i)
  result = int32(c.fn.upvalues.len)
  c.fn.upvalues.add(UpvalueDesc(isLocal: isLocal, index: index, name: name, isConst: isConst, exportSlot: exportSlot))

proc resolveUpvalue(c: CompilerState, name: string): tuple[idx: int32, isConst: bool] =
  if c.parent == nil:
    return (-1'i32, false)
  let localIdx = c.parent.findLocal(name)
  if localIdx >= 0:
    c.parent.locals[localIdx].isCaptured = true
    let uv = c.addUpvalue(true, c.parent.locals[localIdx].reg, name, c.parent.locals[localIdx].isConst, c.parent.locals[localIdx].exportSlot)
    return (uv, c.parent.locals[localIdx].isConst)
  let (parentUv, isConst) = c.parent.resolveUpvalue(name)
  if parentUv >= 0:
    let uv = c.addUpvalue(false, parentUv, name, isConst, c.parent.fn.upvalues[parentUv].exportSlot)
    return (uv, isConst)
  (-1'i32, false)

# Forward declarations
proc compileExpr(c: CompilerState, n: Node, dst: int32)
proc compileStmt(c: CompilerState, n: Node, wantCompletion = false)
proc compilePatternAssign(c: CompilerState, pat: Node, valReg: int32, isDecl: bool, varKind: VarKind)
proc compileFunctionNode(parent: CompilerState, n: Node, isArrow = false, isMethod = false, isDerivedCtor = false): FunctionTemplate

proc emitSyncExport(c: CompilerState, localIdx: int, line: int32) =
  let loc = c.locals[localIdx]
  if loc.exportSlot >= 0:
    c.fn.emit(opSetModuleExport, loc.exportSlot, loc.reg, 0, line)

proc compileAssignToTarget(c: CompilerState, target: Node, valReg: int32, isDecl: bool, varKind: VarKind) =
  let line = int32(target.pos.line)
  case target.kind
  of nkIdent:
    let name = target.name
    if isDecl and c.isScriptTop and c.scopeDepth == 0:
      let nameConst = c.fn.addStringConst(name)
      if varKind == vkVar:
        c.fn.emit(opSetGlobal, valReg, nameConst, 0, line)
      else:
        c.fn.emit(opInitGlobalLex, nameConst, valReg, 0, line)
      return

    let locIdx = c.findLocal(name)
    if locIdx >= 0:
      if not isDecl and c.locals[locIdx].isConst:
        # Runtime TypeError for assignment to const: emit throw via helper? Better: compile-time or runtime check.
        # In JS, assignment to const is a runtime TypeError. Let's handle via a helper global or op?
        # Even simpler: emit opSetUpval-like or throw TypeError. For now let's emit opThrow of TypeError via opSetGlobal?
        # Let's check: we can load TypeError and throw!
        let tmp = c.allocReg()
        let teName = c.fn.addStringConst("TypeError")
        let msgConst = c.fn.addStringConst("Assignment to constant variable.")
        c.fn.emit(opGetGlobal, tmp, teName, 0, line)
        let argReg = c.allocReg()
        c.fn.emit(opLoadConst, argReg, msgConst, 0, line)
        c.fn.emit(opNew, tmp, tmp, 1, line)
        c.fn.emit(opThrow, tmp, 0, 0, line)
        c.freeRegTo(tmp)
        return
      if not isDecl and not c.locals[locIdx].isInitialized:
        c.fn.emit(opCheckTdz, c.locals[locIdx].reg, 0, 0, line)
      c.fn.emit(opMove, c.locals[locIdx].reg, valReg, 0, line)
      c.locals[locIdx].isInitialized = true
      c.emitSyncExport(locIdx, line)
      return

    let (uvIdx, uvConst) = c.resolveUpvalue(name)
    if uvIdx >= 0:
      if isDecl:
        c.fn.emit(opInitUpval, valReg, uvIdx, 0, line)
      else:
        if uvConst:
          let tmp = c.allocReg()
          let teName = c.fn.addStringConst("TypeError")
          let msgConst = c.fn.addStringConst("Assignment to constant variable.")
          c.fn.emit(opGetGlobal, tmp, teName, 0, line)
          let argReg = c.allocReg()
          c.fn.emit(opLoadConst, argReg, msgConst, 0, line)
          c.fn.emit(opNew, tmp, tmp, 1, line)
          c.fn.emit(opThrow, tmp, 0, 0, line)
          c.freeRegTo(tmp)
          return
        c.fn.emit(opSetUpval, valReg, uvIdx, 0, line)
      return

    # Module import bindings are read-only
    if c.isModuleTop and (name in c.importSlots or name in c.importNsSlots):
      let tmp = c.allocReg()
      let teName = c.fn.addStringConst("TypeError")
      let msgConst = c.fn.addStringConst("Assignment to constant variable.")
      c.fn.emit(opGetGlobal, tmp, teName, 0, line)
      let argReg = c.allocReg()
      c.fn.emit(opLoadConst, argReg, msgConst, 0, line)
      c.fn.emit(opNew, tmp, tmp, 1, line)
      c.fn.emit(opThrow, tmp, 0, 0, line)
      c.freeRegTo(tmp)
      return

    let nameConst = c.fn.addStringConst(name)
    c.fn.emit(opSetGlobal, valReg, nameConst, 0, line)

  of nkMemberExpr:
    let saved = c.nextReg
    let objReg = c.allocReg()
    if target.left.kind == nkSuperExpr:
      let keyReg = c.allocReg()
      if target.isComputed:
        c.compileExpr(target.right, keyReg)
      else:
        let kc = c.fn.addStringConst(target.right.name)
        c.fn.emit(opLoadConst, keyReg, kc, 0, line)
      c.fn.emit(opSetSuperProp, keyReg, valReg, 0, line)
      c.freeRegTo(saved)
      return
    c.compileExpr(target.left, objReg)
    if target.right.kind == nkPrivateIdent:
      let kc = c.fn.addStringConst(target.right.name)
      c.fn.emit(opSetPrivate, objReg, kc, valReg, line)
    elif not target.isComputed:
      let kc = c.fn.addStringConst(target.right.name)
      c.fn.emit(opSetPropName, objReg, kc, valReg, line)
    else:
      let keyReg = c.allocReg()
      c.compileExpr(target.right, keyReg)
      c.fn.emit(opSetProp, objReg, keyReg, valReg, line)
    c.freeRegTo(saved)

  of nkArrayPattern, nkObjectPattern, nkAssignPattern:
    c.compilePatternAssign(target, valReg, isDecl, varKind)

  else:
    raise newSyntaxError(c.fn.file, target.pos.line, target.pos.col, "Invalid assignment target")

proc compilePatternAssign(c: CompilerState, pat: Node, valReg: int32, isDecl: bool, varKind: VarKind) =
  let line = int32(pat.pos.line)
  case pat.kind
  of nkIdent, nkMemberExpr:
    c.compileAssignToTarget(pat, valReg, isDecl, varKind)

  of nkAssignPattern:
    let saved = c.nextReg
    let tmp = c.allocReg()
    c.fn.emit(opMove, tmp, valReg, 0, line)
    let jSkip = c.fn.emit(opJumpIfUndef, tmp, 0, 0, line)
    let jDone = c.fn.emit(opJump, 0, 0, 0, line)
    c.fn.patchJump(jSkip)
    c.compileExpr(pat.right, tmp)
    c.fn.patchJump(jDone)
    c.compilePatternAssign(pat.left, tmp, isDecl, varKind)
    c.freeRegTo(saved)

  of nkArrayPattern:
    let saved = c.nextReg
    let iterReg = c.allocReg()
    let elemReg = c.allocReg()
    let doneReg = c.allocReg()
    c.fn.emit(opGetIter, iterReg, valReg, 0, line)
    for elem in pat.stmts:
      if elem == nil:
        c.fn.emit(opIterNext, elemReg, iterReg, doneReg, line)
      elif elem.kind == nkRestElement:
        let restReg = c.allocReg()
        c.fn.emit(opArrayRest, restReg, iterReg, 0, line)
        c.compilePatternAssign(elem.left, restReg, isDecl, varKind)
      else:
        c.fn.emit(opIterNext, elemReg, iterReg, doneReg, line)
        c.compilePatternAssign(elem, elemReg, isDecl, varKind)
    c.fn.emit(opIterClose, iterReg, 0, 0, line)
    c.freeRegTo(saved)

  of nkObjectPattern:
    let saved = c.nextReg
    var hasRest = false
    for el in pat.stmts:
      if el.kind == nkRestElement:
        hasRest = true
        break
    var exclArrReg: int32 = -1
    if hasRest:
      exclArrReg = c.allocReg()
      c.fn.emit(opNewArray, exclArrReg, 0, 0, line)

    let propValReg = c.allocReg()
    let keyReg = c.allocReg()
    for el in pat.stmts:
      if el.kind == nkRestElement:
        let restReg = c.allocReg()
        c.fn.emit(opObjectRest, restReg, valReg, exclArrReg, line)
        c.compilePatternAssign(el.left, restReg, isDecl, varKind)
      else:
        if el.isComputed:
          c.compileExpr(el.left, keyReg)
          c.fn.emit(opGetProp, propValReg, valReg, keyReg, line)
          if exclArrReg >= 0:
            c.fn.emit(opArrayPush, exclArrReg, keyReg, 0, line)
        else:
          let keyStr =
            if el.left.kind == nkNumberLit: el.left.raw
            else: el.left.name
          let kc = c.fn.addStringConst(keyStr)
          c.fn.emit(opGetPropName, propValReg, valReg, kc, line)
          if exclArrReg >= 0:
            c.fn.emit(opLoadConst, keyReg, kc, 0, line)
            c.fn.emit(opArrayPush, exclArrReg, keyReg, 0, line)
        c.compilePatternAssign(el.right, propValReg, isDecl, varKind)
    c.freeRegTo(saved)

  else:
    raise newSyntaxError(c.fn.file, pat.pos.line, pat.pos.col, "Unsupported destructuring pattern")

proc collectPatternNames(pat: Node, names: var seq[string]) =
  if pat == nil: return
  case pat.kind
  of nkIdent:
    names.add(pat.name)
  of nkAssignPattern:
    collectPatternNames(pat.left, names)
  of nkRestElement:
    collectPatternNames(pat.left, names)
  of nkArrayPattern:
    for el in pat.stmts:
      collectPatternNames(el, names)
  of nkObjectPattern:
    for el in pat.stmts:
      if el.kind == nkRestElement:
        collectPatternNames(el.left, names)
      else:
        collectPatternNames(el.right, names)
  else:
    discard

proc collectHoistedVars(n: Node, varNames: var seq[string], fnDecls: var seq[Node], isTop: bool) =
  if n == nil: return
  case n.kind
  of nkFuncDecl:
    if isTop and n.name.len > 0:
      fnDecls.add(n)
  of nkVarDecl:
    if n.varKind == vkVar:
      for decl in n.stmts:
        collectPatternNames(decl.left, varNames)
  of nkBlockStmt:
    for s in n.stmts:
      collectHoistedVars(s, varNames, fnDecls, isTop = false)
  of nkIfStmt:
    collectHoistedVars(n.consequent, varNames, fnDecls, false)
    collectHoistedVars(n.alternate, varNames, fnDecls, false)
  of nkWhileStmt, nkDoWhileStmt, nkWithStmt, nkLabeledStmt:
    collectHoistedVars(n.body, varNames, fnDecls, false)
  of nkForStmt:
    collectHoistedVars(n.init, varNames, fnDecls, false)
    collectHoistedVars(n.body, varNames, fnDecls, false)
  of nkForInStmt, nkForOfStmt:
    collectHoistedVars(n.left, varNames, fnDecls, false)
    collectHoistedVars(n.body, varNames, fnDecls, false)
  of nkSwitchStmt:
    for cs in n.stmts:
      for s in cs.stmts:
        collectHoistedVars(s, varNames, fnDecls, false)
  of nkTryStmt:
    collectHoistedVars(n.body, varNames, fnDecls, false)
    if n.handler != nil:
      collectHoistedVars(n.handler.body, varNames, fnDecls, false)
    collectHoistedVars(n.finalizer, varNames, fnDecls, false)
  of nkExportNamedDecl:
    if n.left != nil:
      collectHoistedVars(n.left, varNames, fnDecls, isTop)
  else:
    discard

proc compileReadIdent(c: CompilerState, name: string, dst: int32, line: int32, forTypeof = false) =
  let locIdx = c.findLocal(name)
  if locIdx >= 0:
    if not c.locals[locIdx].isInitialized:
      c.fn.emit(opCheckTdz, c.locals[locIdx].reg, 0, 0, line)
    c.fn.emit(opMove, dst, c.locals[locIdx].reg, 0, line)
    return
  let (uvIdx, _) = c.resolveUpvalue(name)
  if uvIdx >= 0:
    c.fn.emit(opGetUpval, dst, uvIdx, 0, line)
    return
  var root = c
  while root.parent != nil:
    root = root.parent
  if root.isModuleTop:
    if name in root.importSlots:
      c.fn.emit(opGetModuleImport, dst, root.importSlots[name], 0, line)
      return
    if name in root.importNsSlots:
      c.fn.emit(opGetModuleNs, dst, root.importNsSlots[name], 0, line)
      return
  let nameConst = c.fn.addStringConst(name)
  if forTypeof:
    c.fn.emit(opTypeofGlobal, dst, nameConst, 0, line)
  else:
    c.fn.emit(opGetGlobal, dst, nameConst, 0, line)

proc compileOptionalChain(c: CompilerState, n: Node, dst: int32, nilJumps: var seq[int32]) =
  let line = int32(n.pos.line)
  case n.kind
  of nkMemberExpr:
    let saved = c.nextReg
    let objReg = c.allocReg()
    if n.left.kind in {nkMemberExpr, nkCallExpr} and (n.left.isOptional or true):
      c.compileOptionalChain(n.left, objReg, nilJumps)
    else:
      c.compileExpr(n.left, objReg)
    if n.isOptional:
      nilJumps.add(c.fn.emit(opJumpIfNullish, objReg, 0, 0, line))
    if n.right.kind == nkPrivateIdent:
      let kc = c.fn.addStringConst(n.right.name)
      c.fn.emit(opGetPrivate, dst, objReg, kc, line)
    elif not n.isComputed:
      let kc = c.fn.addStringConst(n.right.name)
      c.fn.emit(opGetPropName, dst, objReg, kc, line)
    else:
      let keyReg = c.allocReg()
      c.compileExpr(n.right, keyReg)
      c.fn.emit(opGetProp, dst, objReg, keyReg, line)
    c.freeRegTo(saved)
  of nkCallExpr:
    let saved = c.nextReg
    var hasSpread = false
    for a in n.args:
      if a.kind == nkSpreadElement:
        hasSpread = true
        break
    if n.callee.kind == nkMemberExpr:
      let objReg = c.allocReg()
      let fnReg = c.allocReg()
      c.compileOptionalChain(n.callee.left, objReg, nilJumps)
      if n.callee.isOptional:
        nilJumps.add(c.fn.emit(opJumpIfNullish, objReg, 0, 0, line))
      if n.callee.right.kind == nkPrivateIdent:
        let kc = c.fn.addStringConst(n.callee.right.name)
        c.fn.emit(opGetPrivate, fnReg, objReg, kc, line)
      elif not n.callee.isComputed:
        let kc = c.fn.addStringConst(n.callee.right.name)
        c.fn.emit(opGetPropName, fnReg, objReg, kc, line)
      else:
        let keyReg = c.allocReg()
        c.compileExpr(n.callee.right, keyReg)
        c.fn.emit(opGetProp, fnReg, objReg, keyReg, line)
      if n.isOptional:
        nilJumps.add(c.fn.emit(opJumpIfNullish, fnReg, 0, 0, line))
      if hasSpread:
        let arrReg = c.allocReg()
        c.fn.emit(opNewArray, arrReg, 0, 0, line)
        let tmp = c.allocReg()
        for a in n.args:
          if a.kind == nkSpreadElement:
            c.compileExpr(a.left, tmp)
            c.fn.emit(opArrayPushSpread, arrReg, tmp, 0, line)
          else:
            c.compileExpr(a, tmp)
            c.fn.emit(opArrayPush, arrReg, tmp, 0, line)
        c.fn.emit(opMove, dst, arrReg, 0, line)
        c.fn.emit(opCallSpread, dst, fnReg, objReg, line)
      else:
        let argBase = c.allocRegs(int32(n.args.len))
        for i, a in n.args:
          c.compileExpr(a, argBase + int32(i))
        c.fn.emit(opCallMethod, dst, objReg, int32(n.args.len), line)
    else:
      let fnReg = c.allocReg()
      c.compileOptionalChain(n.callee, fnReg, nilJumps)
      if n.isOptional:
        nilJumps.add(c.fn.emit(opJumpIfNullish, fnReg, 0, 0, line))
      if hasSpread:
        let thisReg = c.allocReg()
        c.fn.emit(opLoadUndef, thisReg, 0, 0, line)
        let arrReg = c.allocReg()
        c.fn.emit(opNewArray, arrReg, 0, 0, line)
        let tmp = c.allocReg()
        for a in n.args:
          if a.kind == nkSpreadElement:
            c.compileExpr(a.left, tmp)
            c.fn.emit(opArrayPushSpread, arrReg, tmp, 0, line)
          else:
            c.compileExpr(a, tmp)
            c.fn.emit(opArrayPush, arrReg, tmp, 0, line)
        c.fn.emit(opMove, dst, arrReg, 0, line)
        c.fn.emit(opCallSpread, dst, fnReg, thisReg, line)
      else:
        let argBase = c.allocRegs(int32(n.args.len))
        for i, a in n.args:
          c.compileExpr(a, argBase + int32(i))
        c.fn.emit(opCall, dst, fnReg, int32(n.args.len), line)
    c.freeRegTo(saved)
  else:
    c.compileExpr(n, dst)

proc compileClassExpr(c: CompilerState, n: Node, dst: int32, bindClassName = false) =
  let line = int32(n.pos.line)
  let saved = c.nextReg

  let superReg = c.allocReg()
  if n.left != nil:
    c.compileExpr(n.left, superReg)
  else:
    c.fn.emit(opLoadUndef, superReg, 0, 0, line)

  # Find constructor method (or synthesize default constructor)
  var ctorNode: Node = nil
  var instFields: seq[Node] = @[]
  var staticFields: seq[Node] = @[]
  var staticBlocks: seq[Node] = @[]
  var methods: seq[Node] = @[]

  for m in n.stmts:
    case m.kind
    of nkMethodDef:
      if not m.isStatic and not m.isComputed and m.left.kind == nkIdent and m.left.name == "constructor":
        ctorNode = m
      else:
        methods.add(m)
    of nkFieldDef:
      if m.isStatic: staticFields.add(m)
      else: instFields.add(m)
    of nkStaticBlock:
      staticBlocks.add(m)
    else:
      discard

  let hasSuper = n.left != nil
  if ctorNode == nil:
    # Synthesize default constructor
    ctorNode = newNode(nkFuncExpr, n.pos)
    ctorNode.name = n.name
    ctorNode.isStrict = true
    let body = newNode(nkBlockStmt, n.pos)
    body.isStrict = true
    if hasSuper:
      let rest = newNode(nkRestElement, n.pos)
      let argsId = newNode(nkIdent, n.pos)
      argsId.name = "__args"
      rest.left = argsId
      ctorNode.params.add(rest)
      let call = newNode(nkCallExpr, n.pos)
      call.callee = newNode(nkSuperExpr, n.pos)
      let sp = newNode(nkSpreadElement, n.pos)
      let argsRef = newNode(nkIdent, n.pos)
      argsRef.name = "__args"
      sp.left = argsRef
      call.args.add(sp)
      let es = newNode(nkExprStmt, n.pos)
      es.left = call
      body.stmts.add(es)
    ctorNode.body = body

  # Compile instance field initializer function if there are instance fields
  var fieldInitFn: FunctionTemplate = nil
  if instFields.len > 0:
    let initNode = newNode(nkFuncExpr, n.pos)
    initNode.name = "__initFields"
    initNode.isStrict = true
    let initBody = newNode(nkBlockStmt, n.pos)
    initBody.isStrict = true
    initNode.body = initBody
    # Build a small compiler for field initializers
    let fc = CompilerState(
      parent: c,
      fn: FunctionTemplate(
        name: "__initFields",
        file: c.fn.file,
        isStrict: true,
        isMethod: true
      ),
      completionReg: -1,
      stop: c.stop
    )
    let thisR = fc.allocReg()
    fc.fn.emit(opLoadThis, thisR, 0, 0, line)
    let valR = fc.allocReg()
    let keyR = fc.allocReg()
    for f in instFields:
      let fline = int32(f.pos.line)
      if f.init != nil:
        fc.compileExpr(f.init, valR)
      else:
        fc.fn.emit(opLoadUndef, valR, 0, 0, fline)
      if f.left.kind == nkPrivateIdent:
        let kc = fc.fn.addStringConst(f.left.name)
        fc.fn.emit(opInitPrivateField, thisR, kc, valR, fline)
      elif f.isComputed:
        fc.compileExpr(f.left, keyR)
        fc.fn.emit(opInitField, thisR, keyR, valR, fline)
      else:
        let kc = fc.fn.addStringConst(f.left.name)
        fc.fn.emit(opLoadConst, keyR, kc, 0, fline)
        fc.fn.emit(opInitField, thisR, keyR, valR, fline)
    let retR = fc.allocReg()
    fc.fn.emit(opLoadUndef, retR, 0, 0, line)
    fc.fn.emit(opReturn, retR, 0, 0, line)
    fc.fn.numRegs = fc.maxRegs
    fieldInitFn = fc.fn

  # Compile constructor
  let ctorTmpl = compileFunctionNode(c, ctorNode, isArrow = false, isMethod = true, isDerivedCtor = hasSuper)
  if n.name.len > 0:
    ctorTmpl.name = n.name

  let ctorConst = c.fn.addFuncConst(ctorTmpl)
  c.fn.emit(opClosure, dst, ctorConst, 0, line)
  let nameConst = c.fn.addStringConst(n.name)
  c.fn.emit(opMakeClass, dst, superReg, nameConst, line)

  if bindClassName and n.name.len > 0:
    if c.isScriptTop and c.scopeDepth == 0:
      c.fn.emit(opInitGlobalLex, nameConst, dst, 0, line)
    else:
      let locIdx = c.findLocal(n.name)
      if locIdx >= 0:
        c.locals[locIdx].isInitialized = true
        c.emitSyncExport(locIdx, line)

  # Attach instance field initializer if any
  if fieldInitFn != nil:
    let fiReg = c.allocReg()
    let fiConst = c.fn.addFuncConst(fieldInitFn)
    c.fn.emit(opClosure, fiReg, fiConst, 0, line)
    let hiddenKey = c.fn.addStringConst("__nimojs_initFields__")
    c.fn.emit(opDefinePropName, dst, hiddenKey, fiReg, line)

  # Get prototype object: protoReg = dst.prototype
  let protoReg = c.allocReg()
  let protoKey = c.fn.addStringConst("prototype")
  c.fn.emit(opGetPropName, protoReg, dst, protoKey, line)

  # Define methods
  let keyReg = c.allocReg()
  let fnReg = c.allocReg()
  for m in methods:
    let mline = int32(m.pos.line)
    let mFn = compileFunctionNode(c, m, isArrow = false, isMethod = true)
    if not m.isComputed and m.left.kind in {nkIdent, nkPrivateIdent, nkStringLit}:
      mFn.name = m.left.name
    let mConst = c.fn.addFuncConst(mFn)
    c.fn.emit(opClosure, fnReg, mConst, 0, mline)
    let targetReg = if m.isStatic: dst else: protoReg
    if m.left.kind == nkPrivateIdent:
      let kc = c.fn.addStringConst(m.left.name)
      c.fn.emit(opInitPrivateField, targetReg, kc, fnReg, mline)
    else:
      if m.isComputed:
        c.compileExpr(m.left, keyReg)
      else:
        let kstr = if m.left.kind == nkNumberLit: m.left.raw else: m.left.name
        let kc = c.fn.addStringConst(kstr)
        c.fn.emit(opLoadConst, keyReg, kc, 0, mline)
      case m.propKind
      of pkGet: c.fn.emit(opDefineClassGetter, targetReg, keyReg, fnReg, mline)
      of pkSet: c.fn.emit(opDefineClassSetter, targetReg, keyReg, fnReg, mline)
      else: c.fn.emit(opDefineClassMethod, targetReg, keyReg, fnReg, mline)

  # Initialize static fields
  let valReg = c.allocReg()
  for f in staticFields:
    let fline = int32(f.pos.line)
    if f.init != nil:
      c.compileExpr(f.init, valReg)
    else:
      c.fn.emit(opLoadUndef, valReg, 0, 0, fline)
    if f.left.kind == nkPrivateIdent:
      let kc = c.fn.addStringConst(f.left.name)
      c.fn.emit(opInitPrivateField, dst, kc, valReg, fline)
    elif f.isComputed:
      c.compileExpr(f.left, keyReg)
      c.fn.emit(opInitField, dst, keyReg, valReg, fline)
    else:
      let kc = c.fn.addStringConst(f.left.name)
      c.fn.emit(opLoadConst, keyReg, kc, 0, fline)
      c.fn.emit(opInitField, dst, keyReg, valReg, fline)

  # Run static blocks with `this = class`
  for sb in staticBlocks:
    let sbNode = newNode(nkFuncExpr, sb.pos)
    sbNode.name = "static"
    sbNode.isStrict = true
    sbNode.body = sb.body
    let sbTmpl = compileFunctionNode(c, sbNode, isArrow = false, isMethod = true)
    let sbConst = c.fn.addFuncConst(sbTmpl)
    let callObj = c.allocReg()
    let callFn = c.allocReg()
    c.fn.emit(opMove, callObj, dst, 0, int32(sb.pos.line))
    c.fn.emit(opClosure, callFn, sbConst, 0, int32(sb.pos.line))
    c.fn.emit(opCallMethod, valReg, callObj, 0, int32(sb.pos.line))

  c.freeRegTo(saved)

proc compileExpr(c: CompilerState, n: Node, dst: int32) =
  c.checkStop(n.pos)
  let line = int32(n.pos.line)
  case n.kind
  of nkNullLit:
    c.fn.emit(opLoadNull, dst, 0, 0, line)
  of nkBoolLit:
    c.fn.emit(if n.boolVal: opLoadTrue else: opLoadFalse, dst, 0, 0, line)
  of nkNumberLit:
    if n.numVal == floor(n.numVal) and n.numVal >= -2147483648.0 and n.numVal <= 2147483647.0 and
       (n.numVal != 0.0 or (1.0 / n.numVal > 0.0)):
      c.fn.emit(opLoadInt, dst, int32(n.numVal), 0, line)
    else:
      let kc = c.fn.addNumberConst(n.numVal)
      c.fn.emit(opLoadConst, dst, kc, 0, line)
  of nkBigIntLit:
    let kc = c.fn.addConst(ConstVal(kind: ckBigInt, bigIntStr: n.name))
    c.fn.emit(opLoadConst, dst, kc, 0, line)
  of nkStringLit:
    let kc = c.fn.addStringConst(n.name)
    c.fn.emit(opLoadConst, dst, kc, 0, line)
  of nkRegexLit:
    let kc = c.fn.addConst(ConstVal(kind: ckRegex, pattern: n.name, flags: n.flags))
    c.fn.emit(opNewRegExp, dst, kc, 0, line)
  of nkThisExpr:
    c.fn.emit(opLoadThis, dst, 0, 0, line)
  of nkMetaProperty:
    if n.name == "new.target":
      c.fn.emit(opLoadNewTarget, dst, 0, 0, line)
    else:
      if c.fn.moduleInfo != nil:
        c.fn.moduleInfo.usesImportMeta = true
      c.fn.emit(opLoadImportMeta, dst, 0, 0, line)
  of nkImportExpr:
    if c.fn.moduleInfo != nil:
      c.fn.moduleInfo.usesDynamicImport = true
    let saved = c.nextReg
    let specReg = c.allocReg()
    c.compileExpr(n.left, specReg)
    c.fn.emit(opImportDyn, dst, specReg, 0, line)
    c.freeRegTo(saved)
  of nkIdent:
    if n.name == "undefined" and c.findLocal("undefined") < 0:
      c.fn.emit(opLoadUndef, dst, 0, 0, line)
    elif n.name == "arguments" and not c.fn.isArrow and not c.isModuleTop and not c.isScriptTop and c.findLocal("arguments") < 0:
      c.fn.emit(opLoadArguments, dst, 0, 0, line)
    else:
      c.compileReadIdent(n.name, dst, line)
  of nkTemplateLit:
    let saved = c.nextReg
    let firstConst = c.fn.addStringConst(n.quasis[0])
    c.fn.emit(opLoadConst, dst, firstConst, 0, line)
    let tmp = c.allocReg()
    for i in 0..<n.args.len:
      c.compileExpr(n.args[i], tmp)
      c.fn.emit(opAdd, dst, dst, tmp, line)
      if n.quasis[i + 1].len > 0:
        let qc = c.fn.addStringConst(n.quasis[i + 1])
        c.fn.emit(opLoadConst, tmp, qc, 0, line)
        c.fn.emit(opAdd, dst, dst, tmp, line)
    c.freeRegTo(saved)
  of nkTaggedTemplateExpr:
    let saved = c.nextReg
    let tpl = n.right
    # Build template array with .raw property
    let arrReg = c.allocReg()
    let rawArrReg = c.allocReg()
    c.fn.emit(opNewArray, arrReg, int32(tpl.quasis.len), 0, line)
    c.fn.emit(opNewArray, rawArrReg, int32(tpl.rawQuasis.len), 0, line)
    let tmp = c.allocReg()
    for q in tpl.quasis:
      let kc = c.fn.addStringConst(q)
      c.fn.emit(opLoadConst, tmp, kc, 0, line)
      c.fn.emit(opArrayPush, arrReg, tmp, 0, line)
    for rq in tpl.rawQuasis:
      let kc = c.fn.addStringConst(rq)
      c.fn.emit(opLoadConst, tmp, kc, 0, line)
      c.fn.emit(opArrayPush, rawArrReg, tmp, 0, line)
    let rawKey = c.fn.addStringConst("raw")
    c.fn.emit(opDefinePropName, arrReg, rawKey, rawArrReg, line)

    let fnReg = c.allocReg()
    if n.callee.kind == nkMemberExpr:
      let objReg = fnReg
      let methReg = c.allocReg()
      c.compileExpr(n.callee.left, objReg)
      if n.callee.isComputed:
        let kReg = c.allocReg()
        c.compileExpr(n.callee.right, kReg)
        c.fn.emit(opGetProp, methReg, objReg, kReg, line)
      else:
        let kc = c.fn.addStringConst(n.callee.right.name)
        c.fn.emit(opGetPropName, methReg, objReg, kc, line)
      let argBase = c.allocRegs(int32(1 + tpl.args.len))
      c.fn.emit(opMove, argBase, arrReg, 0, line)
      for i, a in tpl.args:
        c.compileExpr(a, argBase + int32(1 + i))
      c.fn.emit(opCallMethod, dst, objReg, int32(1 + tpl.args.len), line)
    else:
      c.compileExpr(n.callee, fnReg)
      let argBase = c.allocRegs(int32(1 + tpl.args.len))
      c.fn.emit(opMove, argBase, arrReg, 0, line)
      for i, a in tpl.args:
        c.compileExpr(a, argBase + int32(1 + i))
      c.fn.emit(opCall, dst, fnReg, int32(1 + tpl.args.len), line)
    c.freeRegTo(saved)
  of nkArrayExpr:
    let saved = c.nextReg
    c.fn.emit(opNewArray, dst, 0, 0, line)
    let tmp = c.allocReg()
    for el in n.stmts:
      if el == nil:
        c.fn.emit(opArrayHole, dst, 0, 0, line)
      elif el.kind == nkSpreadElement:
        c.compileExpr(el.left, tmp)
        c.fn.emit(opArrayPushSpread, dst, tmp, 0, line)
      else:
        c.compileExpr(el, tmp)
        c.fn.emit(opArrayPush, dst, tmp, 0, line)
    c.freeRegTo(saved)
  of nkObjectExpr:
    let saved = c.nextReg
    c.fn.emit(opNewObject, dst, 0, 0, line)
    let keyReg = c.allocReg()
    let valReg = c.allocReg()
    for el in n.stmts:
      if el.kind == nkSpreadElement:
        c.compileExpr(el.left, valReg)
        c.fn.emit(opSpreadObject, dst, valReg, 0, line)
      else:
        c.compileExpr(el.right, valReg)
        if el.propKind == pkGet:
          if el.isComputed: c.compileExpr(el.left, keyReg)
          else:
            let ks = if el.left.kind == nkNumberLit: el.left.raw else: el.left.name
            c.fn.emit(opLoadConst, keyReg, c.fn.addStringConst(ks), 0, line)
          c.fn.emit(opDefineGetter, dst, keyReg, valReg, line)
        elif el.propKind == pkSet:
          if el.isComputed: c.compileExpr(el.left, keyReg)
          else:
            let ks = if el.left.kind == nkNumberLit: el.left.raw else: el.left.name
            c.fn.emit(opLoadConst, keyReg, c.fn.addStringConst(ks), 0, line)
          c.fn.emit(opDefineSetter, dst, keyReg, valReg, line)
        elif el.isComputed:
          c.compileExpr(el.left, keyReg)
          c.fn.emit(opDefineProp, dst, keyReg, valReg, line)
        else:
          let ks = if el.left.kind == nkNumberLit: el.left.raw else: el.left.name
          let kc = c.fn.addStringConst(ks)
          c.fn.emit(opDefinePropName, dst, kc, valReg, line)
    c.freeRegTo(saved)
  of nkFuncExpr:
    let tmpl = compileFunctionNode(c, n, isArrow = false)
    let kc = c.fn.addFuncConst(tmpl)
    c.fn.emit(opClosure, dst, kc, 0, line)
  of nkArrowFuncExpr:
    let tmpl = compileFunctionNode(c, n, isArrow = true)
    let kc = c.fn.addFuncConst(tmpl)
    c.fn.emit(opClosure, dst, kc, 0, line)
  of nkClassExpr:
    c.compileClassExpr(n, dst)
  of nkChainExpr:
    var nilJumps: seq[int32] = @[]
    c.compileOptionalChain(n.left, dst, nilJumps)
    if nilJumps.len > 0:
      let jEnd = c.fn.emit(opJump, 0, 0, 0, line)
      for j in nilJumps:
        c.fn.patchJump(j)
      c.fn.emit(opLoadUndef, dst, 0, 0, line)
      c.fn.patchJump(jEnd)
  of nkMemberExpr:
    let saved = c.nextReg
    if n.left.kind == nkSuperExpr:
      let keyReg = c.allocReg()
      if n.isComputed:
        c.compileExpr(n.right, keyReg)
      else:
        let kc = c.fn.addStringConst(n.right.name)
        c.fn.emit(opLoadConst, keyReg, kc, 0, line)
      c.fn.emit(opGetSuperProp, dst, keyReg, 0, line)
      c.freeRegTo(saved)
      return
    let objReg = c.allocReg()
    c.compileExpr(n.left, objReg)
    if n.right.kind == nkPrivateIdent:
      let kc = c.fn.addStringConst(n.right.name)
      c.fn.emit(opGetPrivate, dst, objReg, kc, line)
    elif not n.isComputed:
      let kc = c.fn.addStringConst(n.right.name)
      c.fn.emit(opGetPropName, dst, objReg, kc, line)
    else:
      let keyReg = c.allocReg()
      c.compileExpr(n.right, keyReg)
      c.fn.emit(opGetProp, dst, objReg, keyReg, line)
    c.freeRegTo(saved)
  of nkCallExpr:
    let saved = c.nextReg
    var hasSpread = false
    for a in n.args:
      if a.kind == nkSpreadElement:
        hasSpread = true
        break
    # `super(...)` call
    if n.callee.kind == nkSuperExpr:
      if hasSpread:
        let arrReg = c.allocReg()
        c.fn.emit(opNewArray, arrReg, 0, 0, line)
        let tmp = c.allocReg()
        for a in n.args:
          if a.kind == nkSpreadElement:
            c.compileExpr(a.left, tmp)
            c.fn.emit(opArrayPushSpread, arrReg, tmp, 0, line)
          else:
            c.compileExpr(a, tmp)
            c.fn.emit(opArrayPush, arrReg, tmp, 0, line)
        c.fn.emit(opSuperCallSpread, dst, arrReg, 0, line)
      else:
        let argBase = c.allocRegs(int32(n.args.len))
        for i, a in n.args:
          c.compileExpr(a, argBase + int32(i))
        c.fn.emit(opSuperCall, dst, argBase, int32(n.args.len), line)
      c.freeRegTo(saved)
      return

    # Direct `eval(...)`
    if n.callee.kind == nkIdent and n.callee.name == "eval" and not hasSpread and
       c.findLocal("eval") < 0 and n.args.len > 0:
      let argReg = c.allocReg()
      c.compileExpr(n.args[0], argReg)
      c.fn.emit(opDirectEval, dst, argReg, 0, line)
      c.freeRegTo(saved)
      return

    if n.callee.kind == nkMemberExpr:
      let objReg = c.allocReg()
      let fnReg = c.allocReg()
      if n.callee.left.kind == nkSuperExpr:
        c.fn.emit(opLoadThis, objReg, 0, 0, line)
        let kReg = c.allocReg()
        if n.callee.isComputed: c.compileExpr(n.callee.right, kReg)
        else: c.fn.emit(opLoadConst, kReg, c.fn.addStringConst(n.callee.right.name), 0, line)
        c.fn.emit(opGetSuperProp, fnReg, kReg, 0, line)
        c.freeRegTo(fnReg + 1)
      else:
        c.compileExpr(n.callee.left, objReg)
        if n.callee.right.kind == nkPrivateIdent:
          let kc = c.fn.addStringConst(n.callee.right.name)
          c.fn.emit(opGetPrivate, fnReg, objReg, kc, line)
        elif not n.callee.isComputed:
          let kc = c.fn.addStringConst(n.callee.right.name)
          c.fn.emit(opGetPropName, fnReg, objReg, kc, line)
        else:
          let kReg = c.allocReg()
          c.compileExpr(n.callee.right, kReg)
          c.fn.emit(opGetProp, fnReg, objReg, kReg, line)
          c.freeRegTo(fnReg + 1)
      if hasSpread:
        let arrReg = c.allocReg()
        c.fn.emit(opNewArray, arrReg, 0, 0, line)
        let tmp = c.allocReg()
        for a in n.args:
          if a.kind == nkSpreadElement:
            c.compileExpr(a.left, tmp)
            c.fn.emit(opArrayPushSpread, arrReg, tmp, 0, line)
          else:
            c.compileExpr(a, tmp)
            c.fn.emit(opArrayPush, arrReg, tmp, 0, line)
        c.fn.emit(opMove, dst, arrReg, 0, line)
        c.fn.emit(opCallSpread, dst, fnReg, objReg, line)
      else:
        let argBase = c.allocRegs(int32(n.args.len))
        for i, a in n.args:
          c.compileExpr(a, argBase + int32(i))
        c.fn.emit(opCallMethod, dst, objReg, int32(n.args.len), line)
    else:
      let fnReg = c.allocReg()
      c.compileExpr(n.callee, fnReg)
      if hasSpread:
        let thisReg = c.allocReg()
        c.fn.emit(opLoadUndef, thisReg, 0, 0, line)
        let arrReg = c.allocReg()
        c.fn.emit(opNewArray, arrReg, 0, 0, line)
        let tmp = c.allocReg()
        for a in n.args:
          if a.kind == nkSpreadElement:
            c.compileExpr(a.left, tmp)
            c.fn.emit(opArrayPushSpread, arrReg, tmp, 0, line)
          else:
            c.compileExpr(a, tmp)
            c.fn.emit(opArrayPush, arrReg, tmp, 0, line)
        c.fn.emit(opMove, dst, arrReg, 0, line)
        c.fn.emit(opCallSpread, dst, fnReg, thisReg, line)
      else:
        let argBase = c.allocRegs(int32(n.args.len))
        for i, a in n.args:
          c.compileExpr(a, argBase + int32(i))
        c.fn.emit(opCall, dst, fnReg, int32(n.args.len), line)
    c.freeRegTo(saved)
  of nkNewExpr:
    let saved = c.nextReg
    var hasSpread = false
    for a in n.args:
      if a.kind == nkSpreadElement:
        hasSpread = true
        break
    let fnReg = c.allocReg()
    c.compileExpr(n.callee, fnReg)
    if hasSpread:
      let arrReg = c.allocReg()
      c.fn.emit(opNewArray, arrReg, 0, 0, line)
      let tmp = c.allocReg()
      for a in n.args:
        if a.kind == nkSpreadElement:
          c.compileExpr(a.left, tmp)
          c.fn.emit(opArrayPushSpread, arrReg, tmp, 0, line)
        else:
          c.compileExpr(a, tmp)
          c.fn.emit(opArrayPush, arrReg, tmp, 0, line)
      c.fn.emit(opNewSpread, dst, fnReg, arrReg, line)
    else:
      let argBase = c.allocRegs(int32(n.args.len))
      for i, a in n.args:
        c.compileExpr(a, argBase + int32(i))
      c.fn.emit(opNew, dst, fnReg, int32(n.args.len), line)
    c.freeRegTo(saved)
  of nkUnaryExpr:
    case n.op
    of tkVoid:
      c.compileExpr(n.left, dst)
      c.fn.emit(opLoadUndef, dst, 0, 0, line)
    of tkTypeof:
      if n.left.kind == nkIdent and c.findLocal(n.left.name) < 0 and c.resolveUpvalue(n.left.name).idx < 0:
        c.compileReadIdent(n.left.name, dst, line, forTypeof = true)
      else:
        c.compileExpr(n.left, dst)
        c.fn.emit(opTypeof, dst, dst, 0, line)
    of tkDelete:
      if n.left.kind == nkMemberExpr:
        let saved = c.nextReg
        let objReg = c.allocReg()
        let keyReg = c.allocReg()
        c.compileExpr(n.left.left, objReg)
        if n.left.isComputed:
          c.compileExpr(n.left.right, keyReg)
        else:
          let kc = c.fn.addStringConst(n.left.right.name)
          c.fn.emit(opLoadConst, keyReg, kc, 0, line)
        c.fn.emit(opDelProp, dst, objReg, keyReg, line)
        c.freeRegTo(saved)
      elif n.left.kind == nkIdent:
        if c.findLocal(n.left.name) >= 0 or c.resolveUpvalue(n.left.name).idx >= 0:
          c.fn.emit(opLoadFalse, dst, 0, 0, line)
        else:
          let kc = c.fn.addStringConst(n.left.name)
          c.fn.emit(opDeleteGlobal, dst, kc, 0, line)
      else:
        c.compileExpr(n.left, dst)
        c.fn.emit(opLoadTrue, dst, 0, 0, line)
    of tkMinus:
      c.compileExpr(n.left, dst)
      c.fn.emit(opNeg, dst, dst, 0, line)
    of tkPlus:
      c.compileExpr(n.left, dst)
      c.fn.emit(opPos, dst, dst, 0, line)
    of tkBitNot:
      c.compileExpr(n.left, dst)
      c.fn.emit(opBitNot, dst, dst, 0, line)
    of tkBang:
      c.compileExpr(n.left, dst)
      c.fn.emit(opNot, dst, dst, 0, line)
    else:
      discard
  of nkUpdateExpr:
    let saved = c.nextReg
    let oldReg = c.allocReg()
    let newReg = c.allocReg()
    let op = if n.op == tkPlusPlus: opInc else: opDec
    if n.left.kind == nkMemberExpr:
      let objReg = c.allocReg()
      let keyReg = c.allocReg()
      c.compileExpr(n.left.left, objReg)
      if n.left.right.kind == nkPrivateIdent:
        let kc = c.fn.addStringConst(n.left.right.name)
        c.fn.emit(opGetPrivate, oldReg, objReg, kc, line)
        c.fn.emit(opToNumber, oldReg, oldReg, 0, line)
        c.fn.emit(op, newReg, oldReg, 0, line)
        c.fn.emit(opSetPrivate, objReg, kc, newReg, line)
      elif not n.left.isComputed:
        let kc = c.fn.addStringConst(n.left.right.name)
        c.fn.emit(opGetPropName, oldReg, objReg, kc, line)
        c.fn.emit(opToNumber, oldReg, oldReg, 0, line)
        c.fn.emit(op, newReg, oldReg, 0, line)
        c.fn.emit(opSetPropName, objReg, kc, newReg, line)
      else:
        c.compileExpr(n.left.right, keyReg)
        c.fn.emit(opGetProp, oldReg, objReg, keyReg, line)
        c.fn.emit(opToNumber, oldReg, oldReg, 0, line)
        c.fn.emit(op, newReg, oldReg, 0, line)
        c.fn.emit(opSetProp, objReg, keyReg, newReg, line)
    else:
      c.compileExpr(n.left, oldReg)
      c.fn.emit(opToNumber, oldReg, oldReg, 0, line)
      c.fn.emit(op, newReg, oldReg, 0, line)
      c.compileAssignToTarget(n.left, newReg, isDecl = false, vkVar)
    c.fn.emit(opMove, dst, if n.isPrefix: newReg else: oldReg, 0, line)
    c.freeRegTo(saved)
  of nkBinaryExpr:
    # Private field `in` check: `#x in obj`
    if n.op == tkIn and n.left.kind == nkPrivateIdent:
      let saved = c.nextReg
      let objReg = c.allocReg()
      c.compileExpr(n.right, objReg)
      let kc = c.fn.addStringConst(n.left.name)
      c.fn.emit(opHasPrivate, dst, objReg, kc, line)
      c.freeRegTo(saved)
      return
    let saved = c.nextReg
    let lReg = c.allocReg()
    let rReg = c.allocReg()
    c.compileExpr(n.left, lReg)
    c.compileExpr(n.right, rReg)
    let op = case n.op
      of tkPlus: opAdd
      of tkMinus: opSub
      of tkStar: opMul
      of tkSlash: opDiv
      of tkPercent: opMod
      of tkStarStar: opPow
      of tkBitAnd: opBitAnd
      of tkBitOr: opBitOr
      of tkBitXor: opBitXor
      of tkShl: opShl
      of tkShr: opShr
      of tkUShr: opUShr
      of tkEqEq: opEq
      of tkBangEq: opNeq
      of tkEqEqEq: opStrictEq
      of tkBangEqEq: opStrictNeq
      of tkLt: opLt
      of tkLe: opLe
      of tkGt: opGt
      of tkGe: opGe
      of tkIn: opIn
      of tkInstanceof: opInstanceof
      else: opAdd
    c.fn.emit(op, dst, lReg, rReg, line)
    c.freeRegTo(saved)
  of nkLogicalExpr:
    c.compileExpr(n.left, dst)
    let jmp = case n.op
      of tkAndAnd: c.fn.emit(opJumpIfFalse, dst, 0, 0, line)
      of tkOrOr: c.fn.emit(opJumpIfTrue, dst, 0, 0, line)
      of tkNullish: c.fn.emit(opJumpIfNotNullish, dst, 0, 0, line)
      else: 0'i32
    c.compileExpr(n.right, dst)
    c.fn.patchJump(jmp)
  of nkConditionalExpr:
    let saved = c.nextReg
    let testReg = c.allocReg()
    c.compileExpr(n.test, testReg)
    let jElse = c.fn.emit(opJumpIfFalse, testReg, 0, 0, line)
    c.compileExpr(n.consequent, dst)
    let jEnd = c.fn.emit(opJump, 0, 0, 0, line)
    c.fn.patchJump(jElse)
    c.compileExpr(n.alternate, dst)
    c.fn.patchJump(jEnd)
    c.freeRegTo(saved)
  of nkAssignExpr:
    let saved = c.nextReg
    if n.op == tkAssign:
      c.compileExpr(n.right, dst)
      c.compileAssignToTarget(n.left, dst, isDecl = false, vkVar)
    elif n.op in {tkAndAndAssign, tkOrOrAssign, tkNullishAssign}:
      c.compileExpr(n.left, dst)
      let jmp = case n.op
        of tkAndAndAssign: c.fn.emit(opJumpIfFalse, dst, 0, 0, line)
        of tkOrOrAssign: c.fn.emit(opJumpIfTrue, dst, 0, 0, line)
        of tkNullishAssign: c.fn.emit(opJumpIfNotNullish, dst, 0, 0, line)
        else: 0'i32
      c.compileExpr(n.right, dst)
      c.compileAssignToTarget(n.left, dst, isDecl = false, vkVar)
      c.fn.patchJump(jmp)
    else:
      let lReg = c.allocReg()
      let rReg = c.allocReg()
      let binOp = case n.op
        of tkPlusAssign: opAdd
        of tkMinusAssign: opSub
        of tkStarAssign: opMul
        of tkSlashAssign: opDiv
        of tkPercentAssign: opMod
        of tkStarStarAssign: opPow
        of tkShlAssign: opShl
        of tkShrAssign: opShr
        of tkUShrAssign: opUShr
        of tkBitAndAssign: opBitAnd
        of tkBitOrAssign: opBitOr
        of tkBitXorAssign: opBitXor
        else: opAdd
      if n.left.kind == nkMemberExpr:
        let objReg = c.allocReg()
        c.compileExpr(n.left.left, objReg)
        if n.left.right.kind == nkPrivateIdent:
          let kc = c.fn.addStringConst(n.left.right.name)
          c.fn.emit(opGetPrivate, lReg, objReg, kc, line)
          c.compileExpr(n.right, rReg)
          c.fn.emit(binOp, dst, lReg, rReg, line)
          c.fn.emit(opSetPrivate, objReg, kc, dst, line)
        elif not n.left.isComputed:
          let kc = c.fn.addStringConst(n.left.right.name)
          c.fn.emit(opGetPropName, lReg, objReg, kc, line)
          c.compileExpr(n.right, rReg)
          c.fn.emit(binOp, dst, lReg, rReg, line)
          c.fn.emit(opSetPropName, objReg, kc, dst, line)
        else:
          let keyReg = c.allocReg()
          c.compileExpr(n.left.right, keyReg)
          c.fn.emit(opGetProp, lReg, objReg, keyReg, line)
          c.compileExpr(n.right, rReg)
          c.fn.emit(binOp, dst, lReg, rReg, line)
          c.fn.emit(opSetProp, objReg, keyReg, dst, line)
      else:
        c.compileExpr(n.left, lReg)
        c.compileExpr(n.right, rReg)
        c.fn.emit(binOp, dst, lReg, rReg, line)
        c.compileAssignToTarget(n.left, dst, isDecl = false, vkVar)
    c.freeRegTo(saved)
  of nkSequenceExpr:
    for el in n.stmts:
      c.compileExpr(el, dst)
  of nkYieldExpr:
    let saved = c.nextReg
    let valReg = c.allocReg()
    if n.left != nil:
      c.compileExpr(n.left, valReg)
    else:
      c.fn.emit(opLoadUndef, valReg, 0, 0, line)
    if n.isDelegate:
      c.fn.emit(opYieldStar, dst, valReg, 0, line)
    else:
      c.fn.emit(opYield, dst, valReg, 0, line)
    c.freeRegTo(saved)
  of nkAwaitExpr:
    if c.isModuleTop and c.fn.moduleInfo != nil:
      c.fn.moduleInfo.hasTopLevelAwait = true
    let saved = c.nextReg
    let valReg = c.allocReg()
    c.compileExpr(n.left, valReg)
    c.fn.emit(opAwait, dst, valReg, 0, line)
    c.freeRegTo(saved)
  else:
    c.fn.emit(opLoadUndef, dst, 0, 0, line)

proc compileStmt(c: CompilerState, n: Node, wantCompletion = false) =
  if n == nil: return
  c.checkStop(n.pos)
  let line = int32(n.pos.line)
  case n.kind
  of nkEmptyStmt, nkDebuggerStmt:
    if n.kind == nkDebuggerStmt:
      c.fn.emit(opDebugger, 0, 0, 0, line)
  of nkExprStmt:
    let saved = c.nextReg
    let dst = if wantCompletion and c.completionReg >= 0: c.completionReg else: c.allocReg()
    c.compileExpr(n.left, dst)
    c.freeRegTo(saved)
  of nkBlockStmt:
    c.beginScope()
    # Hoist block-level function declarations
    for s in n.stmts:
      if s.kind == nkFuncDecl and s.name.len > 0:
        let reg = c.addLocal(s.name, isConst = false, isVar = false, s.pos)
        let tmpl = compileFunctionNode(c, s)
        let kc = c.fn.addFuncConst(tmpl)
        c.fn.emit(opClosure, reg, kc, 0, int32(s.pos.line))
        c.locals[^1].isInitialized = true
    for s in n.stmts:
      if s.kind == nkFuncDecl and s.name.len > 0:
        continue
      c.compileStmt(s, wantCompletion)
    c.endScope(line)
  of nkVarDecl:
    let saved = c.nextReg
    # First declare lexical bindings
    if n.varKind in {vkLet, vkConst}:
      for decl in n.stmts:
        var names: seq[string] = @[]
        collectPatternNames(decl.left, names)
        for nm in names:
          if c.isScriptTop and c.scopeDepth == 0:
            let kc = c.fn.addStringConst(nm)
            c.fn.emit(opDeclGlobalLex, kc, if n.varKind == vkConst: 1 else: 0, 0, line)
          else:
            let existingIdx = c.findLocal(nm)
            if existingIdx >= 0 and c.locals[existingIdx].depth == c.scopeDepth and c.isModuleTop and c.scopeDepth == 0:
              c.fn.emit(opLoadUndef, c.locals[existingIdx].reg, 0, 0, line)
            else:
              let reg = c.addLocal(nm, isConst = (n.varKind == vkConst), isVar = false, decl.pos)
              c.fn.emit(opLoadUndef, reg, 0, 0, line)
    for decl in n.stmts:
      let tmp = c.allocReg()
      if decl.right != nil:
        c.compileExpr(decl.right, tmp)
        c.compilePatternAssign(decl.left, tmp, isDecl = true, n.varKind)
      elif n.varKind in {vkLet, vkConst}:
        c.fn.emit(opLoadUndef, tmp, 0, 0, line)
        c.compilePatternAssign(decl.left, tmp, isDecl = true, n.varKind)
      c.freeRegTo(tmp)
    discard saved
  of nkFuncDecl:
    # Already hoisted at top of function/block
    discard
  of nkClassDecl:
    let saved = c.nextReg
    let clsReg =
      if c.isScriptTop and c.scopeDepth == 0:
        let kc = c.fn.addStringConst(n.name)
        c.fn.emit(opDeclGlobalLex, kc, 0, 0, line)
        c.allocReg()
      elif n.name.len > 0:
        let existingIdx = c.findLocal(n.name)
        if existingIdx >= 0 and c.locals[existingIdx].depth == c.scopeDepth and c.isModuleTop and c.scopeDepth == 0:
          c.locals[existingIdx].reg
        else:
          c.addLocal(n.name, isConst = false, isVar = false, n.pos)
      else:
        c.allocReg()
    c.compileClassExpr(n, clsReg, bindClassName = true)
    if c.isScriptTop and c.scopeDepth == 0 and n.name.len > 0:
      c.freeRegTo(saved)
  of nkIfStmt:
    let saved = c.nextReg
    let testReg = c.allocReg()
    c.compileExpr(n.test, testReg)
    let jElse = c.fn.emit(opJumpIfFalse, testReg, 0, 0, line)
    c.freeRegTo(saved)
    c.compileStmt(n.consequent, wantCompletion)
    if n.alternate != nil:
      let jEnd = c.fn.emit(opJump, 0, 0, 0, line)
      c.fn.patchJump(jElse)
      c.compileStmt(n.alternate, wantCompletion)
      c.fn.patchJump(jEnd)
    else:
      c.fn.patchJump(jElse)
  of nkWhileStmt:
    let loopStart = int32(c.fn.code.len)
    c.loops.add(LoopContext(continueTarget: loopStart, scopeDepth: c.scopeDepth, iterReg: -1))
    let saved = c.nextReg
    let testReg = c.allocReg()
    c.compileExpr(n.test, testReg)
    let jExit = c.fn.emit(opJumpIfFalse, testReg, 0, 0, line)
    c.freeRegTo(saved)
    c.compileStmt(n.body, wantCompletion)
    c.fn.emit(opJump, loopStart, 0, 0, line)
    c.fn.patchJump(jExit)
    let lc = c.loops.pop()
    for bj in lc.breakJumps:
      c.fn.patchJump(bj)
  of nkDoWhileStmt:
    let loopStart = int32(c.fn.code.len)
    c.loops.add(LoopContext(continueTarget: -1, scopeDepth: c.scopeDepth, iterReg: -1))
    c.compileStmt(n.body, wantCompletion)
    let condPos = int32(c.fn.code.len)
    for cj in c.loops[^1].continueJumps:
      c.fn.patchJump(cj, condPos)
    let saved = c.nextReg
    let testReg = c.allocReg()
    c.compileExpr(n.test, testReg)
    c.fn.emit(opJumpIfTrue, testReg, loopStart, 0, line)
    c.freeRegTo(saved)
    let lc = c.loops.pop()
    for bj in lc.breakJumps:
      c.fn.patchJump(bj)
  of nkForStmt:
    c.beginScope()
    var hasLetLoopVars = false
    var letRegs: seq[int32] = @[]
    if n.init != nil:
      if n.init.kind == nkVarDecl:
        c.compileStmt(n.init)
        if n.init.varKind in {vkLet, vkConst}:
          hasLetLoopVars = true
          for loc in c.locals:
            if loc.depth == c.scopeDepth:
              letRegs.add(loc.reg)
      else:
        let saved = c.nextReg
        let tmp = c.allocReg()
        c.compileExpr(n.init, tmp)
        c.freeRegTo(saved)
    let loopStart = int32(c.fn.code.len)
    c.loops.add(LoopContext(continueTarget: -1, scopeDepth: c.scopeDepth, iterReg: -1))
    var jExit: int32 = -1
    if n.test != nil:
      let saved = c.nextReg
      let testReg = c.allocReg()
      c.compileExpr(n.test, testReg)
      jExit = c.fn.emit(opJumpIfFalse, testReg, 0, 0, line)
      c.freeRegTo(saved)
    c.compileStmt(n.body, wantCompletion)
    let contPos = int32(c.fn.code.len)
    for cj in c.loops[^1].continueJumps:
      c.fn.patchJump(cj, contPos)
    # Close per-iteration captured let/const upvalues before update
    if hasLetLoopVars and letRegs.len > 0:
      c.fn.emit(opCloseUpvals, letRegs[0], 0, 0, line)
    if n.update != nil:
      let saved = c.nextReg
      let tmp = c.allocReg()
      c.compileExpr(n.update, tmp)
      c.freeRegTo(saved)
    c.fn.emit(opJump, loopStart, 0, 0, line)
    if jExit >= 0:
      c.fn.patchJump(jExit)
    let lc = c.loops.pop()
    for bj in lc.breakJumps:
      c.fn.patchJump(bj)
    c.endScope(line)
  of nkForInStmt:
    c.beginScope()
    let objReg = c.allocReg()
    let keysReg = c.allocReg()
    let idxReg = c.allocReg()
    let lenReg = c.allocReg()
    let condReg = c.allocReg()
    let curKeyReg = c.allocReg()
    c.compileExpr(n.right, objReg)
    c.fn.emit(opForInKeys, keysReg, objReg, 0, line)
    c.fn.emit(opLoadInt, idxReg, 0, 0, line)
    let lenKey = c.fn.addStringConst("length")
    c.fn.emit(opGetPropName, lenReg, keysReg, lenKey, line)
    let loopStart = int32(c.fn.code.len)
    c.loops.add(LoopContext(continueTarget: -1, scopeDepth: c.scopeDepth, iterReg: -1))
    c.fn.emit(opLt, condReg, idxReg, lenReg, line)
    let jExit = c.fn.emit(opJumpIfFalse, condReg, 0, 0, line)
    c.fn.emit(opGetProp, curKeyReg, keysReg, idxReg, line)

    c.beginScope()
    if n.left.kind == nkVarDecl:
      let pat = n.left.stmts[0].left
      if n.left.varKind in {vkLet, vkConst}:
        var names: seq[string] = @[]
        collectPatternNames(pat, names)
        for nm in names:
          discard c.addLocal(nm, isConst = (n.left.varKind == vkConst), isVar = false, pat.pos)
      c.compilePatternAssign(pat, curKeyReg, isDecl = true, n.left.varKind)
    else:
      c.compilePatternAssign(n.left, curKeyReg, isDecl = false, vkVar)
    c.compileStmt(n.body, wantCompletion)
    c.endScope(line)

    let contPos = int32(c.fn.code.len)
    for cj in c.loops[^1].continueJumps:
      c.fn.patchJump(cj, contPos)
    c.fn.emit(opInc, idxReg, idxReg, 0, line)
    c.fn.emit(opJump, loopStart, 0, 0, line)
    c.fn.patchJump(jExit)
    let lc = c.loops.pop()
    for bj in lc.breakJumps:
      c.fn.patchJump(bj)
    c.endScope(line)
  of nkForOfStmt:
    c.beginScope()
    let iterableReg = c.allocReg()
    let iterReg = c.allocReg()
    let valReg = c.allocReg()
    let doneReg = c.allocReg()
    c.compileExpr(n.right, iterableReg)
    if n.isForAwait:
      c.fn.emit(opGetAsyncIter, iterReg, iterableReg, 0, line)
    else:
      c.fn.emit(opGetIter, iterReg, iterableReg, 0, line)
    let loopStart = int32(c.fn.code.len)
    c.loops.add(LoopContext(continueTarget: loopStart, scopeDepth: c.scopeDepth, iterReg: iterReg))
    if n.isForAwait:
      # For-await: call iter.next(), await result, extract .done and .value
      let nextKey = c.fn.addStringConst("next")
      let callObj = c.allocReg()
      let callFn = c.allocReg()
      let resReg = c.allocReg()
      c.fn.emit(opMove, callObj, iterReg, 0, line)
      c.fn.emit(opGetPropName, callFn, iterReg, nextKey, line)
      c.fn.emit(opCallMethod, resReg, callObj, 0, line)
      c.fn.emit(opAwait, resReg, resReg, 0, line)
      let doneKey = c.fn.addStringConst("done")
      let valKey = c.fn.addStringConst("value")
      c.fn.emit(opGetPropName, doneReg, resReg, doneKey, line)
      c.fn.emit(opGetPropName, valReg, resReg, valKey, line)
      c.freeRegTo(callObj)
    else:
      c.fn.emit(opIterNext, valReg, iterReg, doneReg, line)
    let jExit = c.fn.emit(opJumpIfTrue, doneReg, 0, 0, line)

    c.beginScope()
    if n.left.kind == nkVarDecl:
      let pat = n.left.stmts[0].left
      if n.left.varKind in {vkLet, vkConst}:
        var names: seq[string] = @[]
        collectPatternNames(pat, names)
        for nm in names:
          discard c.addLocal(nm, isConst = (n.left.varKind == vkConst), isVar = false, pat.pos)
      c.compilePatternAssign(pat, valReg, isDecl = true, n.left.varKind)
    else:
      c.compilePatternAssign(n.left, valReg, isDecl = false, vkVar)
    c.compileStmt(n.body, wantCompletion)
    c.endScope(line)

    c.fn.emit(opJump, loopStart, 0, 0, line)
    c.fn.patchJump(jExit)
    let lc = c.loops.pop()
    for bj in lc.breakJumps:
      c.fn.patchJump(bj)
    c.fn.emit(opIterClose, iterReg, 0, 0, line)
    c.endScope(line)
  of nkSwitchStmt:
    c.beginScope()
    let discReg = c.allocReg()
    let testReg = c.allocReg()
    let cmpReg = c.allocReg()
    c.compileExpr(n.test, discReg)
    c.loops.add(LoopContext(continueTarget: -1, scopeDepth: c.scopeDepth, isSwitch: true, iterReg: -1))
    var caseJumps: seq[int32] = newSeq[int32](n.stmts.len)
    var defaultIdx = -1
    for i, cs in n.stmts:
      if cs.test == nil:
        defaultIdx = i
      else:
        c.compileExpr(cs.test, testReg)
        c.fn.emit(opStrictEq, cmpReg, discReg, testReg, int32(cs.pos.line))
        caseJumps[i] = c.fn.emit(opJumpIfTrue, cmpReg, 0, 0, int32(cs.pos.line))
    let jDefault = c.fn.emit(opJump, 0, 0, 0, line)
    for i, cs in n.stmts:
      if cs.test == nil:
        c.fn.patchJump(jDefault)
      else:
        c.fn.patchJump(caseJumps[i])
      for s in cs.stmts:
        c.compileStmt(s, wantCompletion)
    if defaultIdx < 0:
      c.fn.patchJump(jDefault)
    let lc = c.loops.pop()
    for bj in lc.breakJumps:
      c.fn.patchJump(bj)
    c.endScope(line)
  of nkLabeledStmt:
    if n.body.kind in {nkWhileStmt, nkDoWhileStmt, nkForStmt, nkForInStmt, nkForOfStmt, nkSwitchStmt}:
      let prevLen = c.loops.len
      # Pre-tag label by hooking into compileStmt
      # Simplest: wrap in a labeled loop context for non-loop or tag loop
      c.loops.add(LoopContext(label: n.name, continueTarget: -1, scopeDepth: c.scopeDepth, isSwitch: true, iterReg: -1))
      c.compileStmt(n.body, wantCompletion)
      let lc = c.loops.pop()
      for bj in lc.breakJumps:
        c.fn.patchJump(bj)
      discard prevLen
    else:
      c.loops.add(LoopContext(label: n.name, continueTarget: -1, scopeDepth: c.scopeDepth, isSwitch: true, iterReg: -1))
      c.compileStmt(n.body, wantCompletion)
      let lc = c.loops.pop()
      for bj in lc.breakJumps:
        c.fn.patchJump(bj)
  of nkBreakStmt:
    var targetIdx = -1
    for i in countdown(c.loops.high, 0):
      if n.name.len == 0 or c.loops[i].label == n.name:
        targetIdx = i
        break
    if targetIdx < 0:
      raise newSyntaxError(c.fn.file, n.pos.line, n.pos.col, "Illegal break statement")
    if c.loops[targetIdx].iterReg >= 0:
      c.fn.emit(opIterClose, c.loops[targetIdx].iterReg, 0, 0, line)
    let j = c.fn.emit(opJump, 0, 0, 0, line)
    c.loops[targetIdx].breakJumps.add(j)
  of nkContinueStmt:
    var targetIdx = -1
    for i in countdown(c.loops.high, 0):
      if c.loops[i].isSwitch: continue
      if n.name.len == 0 or c.loops[i].label == n.name:
        targetIdx = i
        break
    if targetIdx < 0:
      raise newSyntaxError(c.fn.file, n.pos.line, n.pos.col, "Illegal continue statement")
    if c.loops[targetIdx].continueTarget >= 0:
      c.fn.emit(opJump, c.loops[targetIdx].continueTarget, 0, 0, line)
    else:
      let j = c.fn.emit(opJump, 0, 0, 0, line)
      c.loops[targetIdx].continueJumps.add(j)
  of nkReturnStmt:
    let saved = c.nextReg
    let retReg = c.allocReg()
    if n.left != nil:
      c.compileExpr(n.left, retReg)
    else:
      c.fn.emit(opLoadUndef, retReg, 0, 0, line)
    c.fn.emit(opReturn, retReg, 0, 0, line)
    c.freeRegTo(saved)
  of nkThrowStmt:
    let saved = c.nextReg
    let errReg = c.allocReg()
    c.compileExpr(n.left, errReg)
    c.fn.emit(opThrow, errReg, 0, 0, line)
    c.freeRegTo(saved)
  of nkTryStmt:
    let handlerIdx = int32(c.fn.handlers.len)
    c.fn.handlers.add(ExceptionHandler(
      tryStart: int32(c.fn.code.len),
      tryEnd: 0,
      catchPC: -1,
      catchReg: 0,
      finallyPC: -1
    ))
    c.fn.emit(opEnterTry, handlerIdx, 0, 0, line)
    c.compileStmt(n.body, wantCompletion)
    c.fn.emit(opLeaveTry, 0, 0, 0, line)
    c.fn.handlers[handlerIdx].tryEnd = int32(c.fn.code.len)
    let jAfterTry = c.fn.emit(opJump, 0, 0, 0, line)

    var jAfterCatch: int32 = -1
    if n.handler != nil:
      c.fn.handlers[handlerIdx].catchPC = int32(c.fn.code.len)
      c.beginScope()
      let excReg = c.allocReg()
      c.fn.handlers[handlerIdx].catchReg = excReg
      if n.handler.left != nil:
        var names: seq[string] = @[]
        collectPatternNames(n.handler.left, names)
        for nm in names:
          discard c.addLocal(nm, isConst = false, isVar = false, n.handler.left.pos)
        c.compilePatternAssign(n.handler.left, excReg, isDecl = true, vkLet)
      c.compileStmt(n.handler.body, wantCompletion)
      c.endScope(line)
      jAfterCatch = c.fn.emit(opJump, 0, 0, 0, line)

    if n.finalizer != nil:
      c.fn.handlers[handlerIdx].finallyPC = int32(c.fn.code.len)
      c.fn.patchJump(jAfterTry)
      if jAfterCatch >= 0: c.fn.patchJump(jAfterCatch)
      c.compileStmt(n.finalizer, wantCompletion = false)
      c.fn.emit(opEndFinally, 0, 0, 0, line)
    else:
      c.fn.patchJump(jAfterTry)
      if jAfterCatch >= 0: c.fn.patchJump(jAfterCatch)
  of nkWithStmt:
    let saved = c.nextReg
    let objReg = c.allocReg()
    c.compileExpr(n.left, objReg)
    c.fn.emit(opPushWith, objReg, 0, 0, line)
    c.compileStmt(n.body, wantCompletion)
    c.fn.emit(opPopWith, 0, 0, 0, line)
    c.freeRegTo(saved)
  of nkImportDecl:
    # Handled during module linking / pre-pass
    discard
  of nkExportNamedDecl:
    if n.left != nil:
      c.compileStmt(n.left, wantCompletion = false)
  of nkExportDefaultDecl:
    let saved = c.nextReg
    let valReg = c.allocReg()
    c.compileExpr(n.left, valReg)
    if "default" in c.exportSlots:
      c.fn.emit(opSetModuleExport, c.exportSlots["default"], valReg, 0, line)
    c.freeRegTo(saved)
  of nkExportAllDecl:
    discard
  else:
    discard

proc compileFunctionNode(parent: CompilerState, n: Node, isArrow = false, isMethod = false, isDerivedCtor = false): FunctionTemplate =
  let c = CompilerState(
    parent: parent,
    fn: FunctionTemplate(
      name: n.name,
      file: if parent != nil: parent.fn.file else: n.fileName,
      sourceText: n.raw,
      isStrict: n.isStrict or (parent != nil and parent.fn.isStrict),
      isAsync: n.isAsync,
      isGenerator: n.isGenerator,
      isArrow: isArrow,
      isMethod: isMethod,
      isDerivedCtor: isDerivedCtor,
      restParamReg: -1
    ),
    completionReg: -1,
    stop: if parent != nil: parent.stop else: nil
  )

  # Reserve parameter registers first (VM copies args into R[0..paramCount-1])
  var paramCount: int32 = 0
  var complexParams: seq[tuple[reg: int32, pat: Node]] = @[]
  var restParam: tuple[reg: int32, pat: Node] = (-1'i32, nil)
  for p in n.params:
    if p.kind == nkRestElement:
      let r = c.allocReg()
      restParam = (r, p.left)
      break
    elif p.kind == nkIdent:
      discard c.addLocal(p.name, isConst = false, isVar = true, p.pos)
      inc paramCount
    else:
      let r = c.allocReg()
      complexParams.add((r, p))
      if p.kind != nkAssignPattern:
        inc paramCount
  c.fn.paramCount = paramCount

  # Bind named function expression inside its own scope (if not shadowing a param)
  if n.kind == nkFuncExpr and n.name.len > 0 and c.findLocal(n.name) < 0:
    discard # Could bind callee; skip if not needed or handle via closure

  # Destructure complex / default parameters
  for cp in complexParams:
    var names: seq[string] = @[]
    collectPatternNames(cp.pat, names)
    for nm in names:
      if c.findLocal(nm) < 0:
        discard c.addLocal(nm, isConst = false, isVar = true, cp.pat.pos)
    c.compilePatternAssign(cp.pat, cp.reg, isDecl = true, vkVar)

  if restParam.reg >= 0:
    c.fn.restParamReg = restParam.reg
    var names: seq[string] = @[]
    collectPatternNames(restParam.pat, names)
    for nm in names:
      if c.findLocal(nm) < 0:
        discard c.addLocal(nm, isConst = false, isVar = true, restParam.pat.pos)
    c.compilePatternAssign(restParam.pat, restParam.reg, isDecl = true, vkVar)

  # Hoist var and function declarations in body
  if n.body != nil and n.body.kind == nkBlockStmt:
    var varNames: seq[string] = @[]
    var fnDecls: seq[Node] = @[]
    for s in n.body.stmts:
      collectHoistedVars(s, varNames, fnDecls, isTop = true)
    for vn in varNames:
      if c.findLocal(vn) < 0:
        let r = c.addLocal(vn, isConst = false, isVar = true, n.pos)
        c.fn.emit(opLoadUndef, r, 0, 0, int32(n.pos.line))
    for fd in fnDecls:
      let r =
        if c.findLocal(fd.name) >= 0: c.locals[c.findLocal(fd.name)].reg
        else: c.addLocal(fd.name, isConst = false, isVar = true, fd.pos)
      let tmpl = compileFunctionNode(c, fd)
      let kc = c.fn.addFuncConst(tmpl)
      c.fn.emit(opClosure, r, kc, 0, int32(fd.pos.line))

    for s in n.body.stmts:
      c.compileStmt(s)

    let retR = c.allocReg()
    c.fn.emit(opLoadUndef, retR, 0, 0, int32(n.endPos.line))
    c.fn.emit(opReturn, retR, 0, 0, int32(n.endPos.line))
  elif n.body != nil:
    # Concise arrow function body: expression
    let retR = c.allocReg()
    c.compileExpr(n.body, retR)
    c.fn.emit(opReturn, retR, 0, 0, int32(n.body.pos.line))

  c.fn.numRegs = c.maxRegs
  c.fn

proc compileScript*(prog: Node, stop: StopProc = nil): FunctionTemplate =
  let c = CompilerState(
    fn: FunctionTemplate(
      name: "",
      file: prog.fileName,
      sourceText: prog.sourceText,
      isStrict: prog.isStrict,
      isScript: true,
      restParamReg: -1
    ),
    isScriptTop: true,
    stop: stop
  )
  c.completionReg = c.allocReg()
  c.fn.emit(opLoadUndef, c.completionReg, 0, 0, 1)

  # Hoist top-level var and function declarations
  var varNames: seq[string] = @[]
  var fnDecls: seq[Node] = @[]
  for s in prog.stmts:
    collectHoistedVars(s, varNames, fnDecls, isTop = true)
  for vn in varNames:
    let kc = c.fn.addStringConst(vn)
    c.fn.emit(opDeclGlobalVar, kc, 0, 0, 1)
  for fd in fnDecls:
    let kc = c.fn.addStringConst(fd.name)
    c.fn.emit(opDeclGlobalVar, kc, 0, 0, int32(fd.pos.line))
    let tmpl = compileFunctionNode(c, fd)
    let fc = c.fn.addFuncConst(tmpl)
    let tmp = c.allocReg()
    c.fn.emit(opClosure, tmp, fc, 0, int32(fd.pos.line))
    c.fn.emit(opSetGlobal, tmp, kc, 0, int32(fd.pos.line))
    c.freeRegTo(tmp)

  for s in prog.stmts:
    c.compileStmt(s, wantCompletion = true)

  c.fn.emit(opReturn, c.completionReg, 0, 0, 1)
  c.fn.numRegs = c.maxRegs
  c.fn

proc compileModule*(prog: Node, stop: StopProc = nil): FunctionTemplate =
  let modInfo = ModuleInfo()
  let c = CompilerState(
    fn: FunctionTemplate(
      name: "",
      file: prog.fileName,
      sourceText: prog.sourceText,
      isStrict: true,
      isModule: true,
      restParamReg: -1,
      moduleInfo: modInfo
    ),
    isModuleTop: true,
    completionReg: -1,
    stop: stop
  )

  proc addRequest(spec: string, pos: SourcePos): int32 =
    for i, r in modInfo.requests:
      if r.specifier == spec:
        return int32(i)
    result = int32(modInfo.requests.len)
    modInfo.requests.add(ModuleRequest(specifier: spec, line: int32(pos.line), col: int32(pos.col)))

  proc addExportSlot(exportName, localName: string): int32 =
    result = int32(modInfo.exports.len)
    modInfo.exports.add(ModuleExportEntry(
      exportName: exportName,
      localName: localName,
      slot: result,
      requestIdx: -1
    ))
    if localName.len > 0:
      c.exportSlots[localName] = result

  # Pass 1: collect imports and exports
  for s in prog.stmts:
    case s.kind
    of nkImportDecl:
      let reqIdx = addRequest(s.source, s.pos)
      for sp in s.specifiers:
        case sp.importKind
        of iskNamespace:
          c.importNsSlots[sp.name] = reqIdx
        of iskDefault:
          let slot = int32(modInfo.imports.len)
          modInfo.imports.add(ModuleImportEntry(requestIdx: reqIdx, importName: "default", localName: sp.name, slot: slot))
          c.importSlots[sp.name] = slot
        of iskNamed:
          let slot = int32(modInfo.imports.len)
          modInfo.imports.add(ModuleImportEntry(requestIdx: reqIdx, importName: sp.raw, localName: sp.name, slot: slot))
          c.importSlots[sp.name] = slot
    of nkExportDefaultDecl:
      let slot = addExportSlot("default", "")
      c.exportSlots["default"] = slot
    of nkExportAllDecl:
      let reqIdx = addRequest(s.source, s.pos)
      if s.name.len > 0:
        let slot = int32(modInfo.exports.len)
        modInfo.exports.add(ModuleExportEntry(
          exportName: s.name,
          slot: slot,
          requestIdx: reqIdx,
          importName: "*"
        ))
      else:
        modInfo.exports.add(ModuleExportEntry(
          slot: -1,
          requestIdx: reqIdx,
          isStarAll: true
        ))
    of nkExportNamedDecl:
      if s.source.len > 0:
        let reqIdx = addRequest(s.source, s.pos)
        for sp in s.specifiers:
          let slot = int32(modInfo.exports.len)
          modInfo.exports.add(ModuleExportEntry(
            exportName: sp.name,
            slot: slot,
            requestIdx: reqIdx,
            importName: sp.raw
          ))
      elif s.left != nil:
        case s.left.kind
        of nkVarDecl:
          for decl in s.left.stmts:
            var names: seq[string] = @[]
            collectPatternNames(decl.left, names)
            for nm in names:
              discard addExportSlot(nm, nm)
        of nkFuncDecl, nkClassDecl:
          if s.left.name.len > 0:
            discard addExportSlot(s.left.name, s.left.name)
        else:
          discard
      else:
        for sp in s.specifiers:
          discard addExportSlot(sp.name, sp.raw)
    else:
      discard

  # Pass 2: pre-declare module-level lexical bindings (so hoisted functions can capture them),
  # then hoist var and function declarations
  for s in prog.stmts:
    let inner = if s.kind == nkExportNamedDecl and s.left != nil: s.left else: s
    if inner.kind == nkVarDecl and inner.varKind in {vkLet, vkConst}:
      for decl in inner.stmts:
        var names: seq[string] = @[]
        collectPatternNames(decl.left, names)
        for nm in names:
          if c.findLocal(nm) < 0:
            discard c.addLocal(nm, isConst = (inner.varKind == vkConst), isVar = false, decl.pos)
    elif inner.kind == nkClassDecl and inner.name.len > 0:
      if c.findLocal(inner.name) < 0:
        discard c.addLocal(inner.name, isConst = false, isVar = false, inner.pos)

  var varNames: seq[string] = @[]
  var fnDecls: seq[Node] = @[]
  for s in prog.stmts:
    collectHoistedVars(s, varNames, fnDecls, isTop = true)
  for vn in varNames:
    if c.findLocal(vn) < 0:
      let r = c.addLocal(vn, isConst = false, isVar = true, prog.pos)
      c.fn.emit(opLoadUndef, r, 0, 0, 1)
  for fd in fnDecls:
    let r =
      if c.findLocal(fd.name) >= 0: c.locals[c.findLocal(fd.name)].reg
      else: c.addLocal(fd.name, isConst = false, isVar = true, fd.pos)
    let tmpl = compileFunctionNode(c, fd)
    let kc = c.fn.addFuncConst(tmpl)
    c.fn.emit(opClosure, r, kc, 0, int32(fd.pos.line))
    let locIdx = c.findLocal(fd.name)
    if locIdx >= 0:
      c.emitSyncExport(locIdx, int32(fd.pos.line))

  # Pass 3: compile statements
  for s in prog.stmts:
    c.compileStmt(s)

  # Sync any `export { x }` where x was an imported binding or local
  for exp in modInfo.exports:
    if exp.requestIdx < 0 and exp.localName.len > 0 and exp.slot >= 0:
      if exp.localName in c.importSlots:
        let tmp = c.allocReg()
        c.fn.emit(opGetModuleImport, tmp, c.importSlots[exp.localName], 0, 1)
        c.fn.emit(opSetModuleExport, exp.slot, tmp, 0, 1)
        c.freeRegTo(tmp)
      elif exp.localName in c.importNsSlots:
        let tmp = c.allocReg()
        c.fn.emit(opGetModuleNs, tmp, c.importNsSlots[exp.localName], 0, 1)
        c.fn.emit(opSetModuleExport, exp.slot, tmp, 0, 1)
        c.freeRegTo(tmp)

  let retR = c.allocReg()
  c.fn.emit(opLoadUndef, retR, 0, 0, 1)
  c.fn.emit(opReturn, retR, 0, 0, 1)
  c.fn.numRegs = c.maxRegs
  c.fn
