## Register-based bytecode ISA and compiled function/module templates for NimoJS.

type
  Opcode* = enum
    opNop
    # Loads & moves
    opLoadUndef        # R[a] = undefined
    opLoadNull         # R[a] = null
    opLoadTrue         # R[a] = true
    opLoadFalse        # R[a] = false
    opLoadInt          # R[a] = float64(b)
    opLoadConst        # R[a] = consts[b]
    opMove             # R[a] = R[b]
    opLoadThis         # R[a] = frame.thisVal
    opLoadNewTarget    # R[a] = frame.newTarget
    opLoadImportMeta   # R[a] = import.meta
    opLoadArguments    # R[a] = arguments object

    # Closures & Upvalues
    opClosure          # R[a] = newClosure(consts[b].fn)
    opGetUpval         # R[a] = upvals[b] (checks TDZ)
    opSetUpval         # upvals[b] = R[a] (checks const & TDZ)
    opInitUpval        # upvals[b] = R[a] (initializes let/const)
    opCloseUpvals      # close open upvalues >= reg a
    opCheckTdz         # if R[a] is uninitialized hole -> ReferenceError

    # Globals & Dynamic scope (with / sloppy)
    opGetGlobal        # R[a] = global[consts[b].str] (throws ReferenceError if missing)
    opSetGlobal        # global[consts[b].str] = R[a] (strict throws if missing)
    opTypeofGlobal     # R[a] = typeof global[consts[b].str] (no ReferenceError)
    opDeleteGlobal     # R[a] = delete global[consts[b].str]
    opDeclGlobalVar    # declare global var consts[a].str
    opDeclGlobalLex    # declare global let/const consts[a].str (b=1 if const)
    opInitGlobalLex    # initialize global lex consts[a].str = R[b]
    opPushWith         # push R[a] onto frame's with-stack
    opPopWith          # pop frame's with-stack

    # Objects, Arrays & Properties
    opNewObject        # R[a] = {}
    opNewArray         # R[a] = new Array(b)
    opGetProp          # R[a] = R[b][R[c]]
    opSetProp          # R[a][R[b]] = R[c]
    opGetPropName      # R[a] = R[b].(consts[c].str)
    opSetPropName      # R[a].(consts[b].str) = R[c]
    opDelProp          # R[a] = delete R[b][R[c]]
    opDefineProp       # define own data property R[a][R[b]] = R[c]
    opDefinePropName   # define own data property R[a].(consts[b].str) = R[c]
    opDefineGetter     # define getter R[a][R[b]] = R[c]
    opDefineSetter     # define setter R[a][R[b]] = R[c]
    opSpreadObject     # Object.assign-like copy own enumerable props from R[b] into R[a]
    opArrayPush        # push R[b] onto array R[a]
    opArrayPushSpread  # iterate R[b] and push all elements onto array R[a]
    opArrayHole        # increment array R[a].length by 1 (elision)
    opGetPrivate       # R[a] = R[b].#(consts[c].str)
    opSetPrivate       # R[a].#(consts[b].str) = R[c]
    opHasPrivate       # R[a] = #(consts[c].str) in R[b]
    opNewRegExp        # R[a] = new RegExp(consts[b].pattern, consts[b].flags)

    # Unary & Binary operations
    opAdd              # R[a] = R[b] + R[c]
    opSub              # R[a] = R[b] - R[c]
    opMul              # R[a] = R[b] * R[c]
    opDiv              # R[a] = R[b] / R[c]
    opMod              # R[a] = R[b] % R[c]
    opPow              # R[a] = R[b] ** R[c]
    opNeg              # R[a] = -R[b]
    opPos              # R[a] = +R[b]
    opBitNot           # R[a] = ~R[b]
    opNot              # R[a] = !R[b]
    opTypeof           # R[a] = typeof R[b]
    opBitAnd           # R[a] = R[b] & R[c]
    opBitOr            # R[a] = R[b] | R[c]
    opBitXor           # R[a] = R[b] ^ R[c]
    opShl              # R[a] = R[b] << R[c]
    opShr              # R[a] = R[b] >> R[c]
    opUShr             # R[a] = R[b] >>> R[c]
    opEq               # R[a] = R[b] == R[c]
    opNeq              # R[a] = R[b] != R[c]
    opStrictEq         # R[a] = R[b] === R[c]
    opStrictNeq        # R[a] = R[b] !== R[c]
    opLt               # R[a] = R[b] < R[c]
    opLe               # R[a] = R[b] <= R[c]
    opGt               # R[a] = R[b] > R[c]
    opGe               # R[a] = R[b] >= R[c]
    opIn               # R[a] = R[b] in R[c]
    opInstanceof       # R[a] = R[b] instanceof R[c]
    opToNumber         # R[a] = ToNumeric(R[b])
    opInc              # R[a] = R[b] + 1 (numeric/bigint)
    opDec              # R[a] = R[b] - 1 (numeric/bigint)

    # Control flow
    opJump             # pc = a
    opJumpIfFalse      # if !ToBoolean(R[a]): pc = b
    opJumpIfTrue       # if ToBoolean(R[a]): pc = b
    opJumpIfNullish    # if R[a] is null or undefined: pc = b
    opJumpIfNotNullish # if R[a] is not null/undefined: pc = b
    opJumpIfUndef      # if R[a] is undefined: pc = b
    opReturn           # return R[a]
    opThrow            # throw R[a]
    opDebugger         # no-op

    # Exceptions
    opEnterTry         # push handler index a
    opLeaveTry         # pop handler
    opSetPending       # save normal/return/throw completion before finally (handled via VM try stack)
    opEndFinally       # rethrow/resume pending completion after finally

    # Calls & Construct
    opCall             # R[a] = R[b](R[b+1 .. b+c]) (this = undefined)
    opCallMethod       # R[a] = R[b+1].call(R[b], R[b+2 .. b+1+c])
    opCallSpread       # R[a] = R[b].apply(R[c], array in R[a])
    opNew              # R[a] = new R[b](R[b+1 .. b+c])
    opNewSpread        # R[a] = Reflect.construct(R[b], array in R[c])
    opDirectEval       # R[a] = direct eval(R[b])
    opImportDyn        # R[a] = import(R[b]) -> Promise

    # Classes & Super
    opMakeClass        # R[a] = createClass(ctor=R[a], super=R[b], name=consts[c].str)
    opSuperCall        # R[a] = super(R[b .. b+c-1])
    opSuperCallSpread  # R[a] = super(...R[b])
    opGetSuperProp     # R[a] = super[R[b]]
    opSetSuperProp     # super[R[a]] = R[b]
    opDefineClassMethod # define method R[c] on target R[a] with key R[b] (non-enumerable)
    opDefineClassGetter # define getter R[c] on target R[a] with key R[b]
    opDefineClassSetter # define setter R[c] on target R[a] with key R[b]
    opInitField        # define data field R[a][R[b]] = R[c]
    opInitPrivateField # define private field R[a].#(consts[b].str) = R[c]

    # Iterators & Destructuring
    opGetIter          # R[a] = GetIterator(R[b])
    opGetAsyncIter     # R[a] = GetAsyncIterator(R[b])
    opIterNext         # step iterator R[b]: R[a] = value, R[c] = done (bool)
    opIterClose        # call iterator.return() on R[a] if present
    opForInKeys        # R[a] = array of enumerable keys of R[b] (including proto chain)
    opArrayRest        # R[a] = array of remaining elements from iterator R[b]
    opObjectRest       # R[a] = copy own enumerable props of R[b] excluding keys in array R[c]

    # Generators & Async
    opYield            # yield R[b], resume value stored in R[a]
    opYieldStar        # yield* R[b], final return value stored in R[a]
    opAwait            # await R[b], resolved value stored in R[a]

    # Modules
    opGetModuleExport  # R[a] = current module export slot b
    opSetModuleExport  # current module export slot a = R[b]
    opGetModuleImport  # R[a] = imported binding slot b
    opGetModuleNs      # R[a] = namespace object for request index b

  Inst* = object
    op*: Opcode
    a*: int32
    b*: int32
    c*: int32

  ConstKind* = enum
    ckNumber
    ckBigInt
    ckString
    ckFunc
    ckRegex

  ConstVal* = object
    case kind*: ConstKind
    of ckNumber:
      numVal*: float64
    of ckBigInt:
      bigIntStr*: string
    of ckString:
      strVal*: string
    of ckFunc:
      fnVal*: FunctionTemplate
    of ckRegex:
      pattern*: string
      flags*: string

  UpvalueDesc* = object
    isLocal*: bool
    index*: int32
    name*: string
    isConst*: bool
    exportSlot*: int32  # >= 0 if this upvalue backs a live module export

  ExceptionHandler* = object
    tryStart*: int32
    tryEnd*: int32
    catchPC*: int32    # -1 if no catch
    catchReg*: int32
    finallyPC*: int32  # -1 if no finally

  ModuleRequest* = object
    specifier*: string
    line*: int32
    col*: int32

  ModuleImportEntry* = object
    requestIdx*: int32
    importName*: string  # "*" for namespace, "default" for default
    localName*: string
    slot*: int32

  ModuleExportEntry* = object
    exportName*: string
    localName*: string   # local binding name (if local export)
    slot*: int32         # export slot index
    requestIdx*: int32   # >= 0 if re-export from module
    importName*: string  # imported name if re-export ("*" for export * as ns)
    isStarAll*: bool     # true for `export * from "..."`

  ModuleInfo* = ref object
    requests*: seq[ModuleRequest]
    imports*: seq[ModuleImportEntry]
    exports*: seq[ModuleExportEntry]
    hasTopLevelAwait*: bool
    usesImportMeta*: bool
    usesDynamicImport*: bool

  FunctionTemplate* = ref object
    name*: string
    file*: string
    sourceText*: string
    paramCount*: int32      # number of formal params (before rest/default)
    restParamReg*: int32    # >= 0 if function has a rest parameter at this register
    numRegs*: int32
    isStrict*: bool
    isAsync*: bool
    isGenerator*: bool
    isArrow*: bool
    isMethod*: bool
    isDerivedCtor*: bool
    isScript*: bool
    isModule*: bool
    code*: seq[Inst]
    lines*: seq[int32]
    consts*: seq[ConstVal]
    upvalues*: seq[UpvalueDesc]
    handlers*: seq[ExceptionHandler]
    localNames*: seq[string]
    moduleInfo*: ModuleInfo

proc addConst*(fn: FunctionTemplate, cv: ConstVal): int32 =
  # Deduplicate primitive constants
  for i, existing in fn.consts:
    if existing.kind == cv.kind:
      case cv.kind
      of ckString:
        if existing.strVal == cv.strVal: return int32(i)
      of ckNumber:
        if existing.numVal == cv.numVal and (existing.numVal != 0.0 or (1.0 / existing.numVal == 1.0 / cv.numVal)):
          return int32(i)
      of ckBigInt:
        if existing.bigIntStr == cv.bigIntStr: return int32(i)
      else:
        discard
  result = int32(fn.consts.len)
  fn.consts.add(cv)

proc addStringConst*(fn: FunctionTemplate, s: string): int32 =
  fn.addConst(ConstVal(kind: ckString, strVal: s))

proc addNumberConst*(fn: FunctionTemplate, n: float64): int32 =
  fn.addConst(ConstVal(kind: ckNumber, numVal: n))

proc addFuncConst*(fn: FunctionTemplate, child: FunctionTemplate): int32 =
  result = int32(fn.consts.len)
  fn.consts.add(ConstVal(kind: ckFunc, fnVal: child))

proc emit*(fn: FunctionTemplate, op: Opcode, a: int32 = 0, b: int32 = 0, c: int32 = 0, line: int32 = 1): int32 {.discardable.} =
  result = int32(fn.code.len)
  fn.code.add(Inst(op: op, a: a, b: b, c: c))
  fn.lines.add(line)

proc patchJump*(fn: FunctionTemplate, idx: int32, target: int32 = -1) =
  let dst = if target >= 0: target else: int32(fn.code.len)
  case fn.code[idx].op
  of opJump:
    fn.code[idx].a = dst
  of opJumpIfFalse, opJumpIfTrue, opJumpIfNullish, opJumpIfNotNullish, opJumpIfUndef:
    fn.code[idx].b = dst
  else:
    discard
