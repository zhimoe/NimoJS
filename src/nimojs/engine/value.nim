## Core runtime value, object, realm, and abstract operation definitions for NimoJS.

import std/[tables, math, strutils, atomics, sets]
import ../bytecode/opcodes
import ./errors
import ./bigint
import ./regexp

type
  JsValueKind* = enum
    vkUndefined
    vkNull
    vkBool
    vkNumber
    vkBigInt
    vkString
    vkSymbol
    vkObject
    vkHole          # Internal TDZ / array elision sentinel

  JsSymbol* = ref object
    id*: uint64
    description*: string
    isRegistered*: bool

  JsObjectKind* = enum
    okOrdinary
    okArray
    okFunction
    okNativeFunc
    okBoundFunc
    okRegExp
    okDate
    okError
    okMap
    okSet
    okWeakMap
    okWeakSet
    okWeakRef
    okPromise
    okGenerator
    okAsyncGenerator
    okProxy
    okArrayBuffer
    okTypedArray
    okDataView
    okModuleNs
    okArguments
    okBoxedPrimitive

  TypedArrayKind* = enum
    taInt8
    taUint8
    taUint8Clamped
    taInt16
    taUint16
    taInt32
    taUint32
    taFloat16
    taFloat32
    taFloat64
    taBigInt64
    taBigUint64

  PromiseState* = enum
    psPending
    psFulfilled
    psRejected

  PromiseRejectionOp* = enum
    prReject
    prHandle

  GeneratorState* = enum
    gsSuspendedStart
    gsSuspendedYield
    gsExecuting
    gsCompleted

  JsProperty* = object
    value*: JsValue
    getter*: JsObject
    setter*: JsObject
    isAccessor*: bool
    writable*: bool
    enumerable*: bool
    configurable*: bool

  Upvalue* = ref object
    isOpen*: bool
    regIdx*: int32
    frameRegs*: ptr seq[JsValue]
    closed*: JsValue
    isConst*: bool
    exportSlot*: int32
    exportMod*: ModuleInstance

  NativeFunc* = proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue {.closure.}

  PromiseReaction* = object
    isReject*: bool
    handler*: JsValue
    resolve*: proc(v: JsValue) {.closure.}
    reject*: proc(v: JsValue) {.closure.}

  LiveReporter* = proc(): int64 {.closure.}

  JsObject* = ref object
    kind*: JsObjectKind
    realm*: Realm
    proto*: JsObject
    props*: OrderedTable[string, JsProperty]
    symProps*: OrderedTable[uint64, JsProperty]
    privateFields*: Table[string, JsValue]
    extensible*: bool
    frozen*: bool
    sealed*: bool
    # Array fast storage
    elements*: seq[JsValue]
    # Function / closure
    fnTmpl*: FunctionTemplate
    upvalues*: seq[Upvalue]
    nativeFn*: NativeFunc
    nativeName*: string
    nativeLen*: int
    homeObject*: JsObject
    isConstructor*: bool
    isClassCtor*: bool
    # Bound function
    boundTarget*: JsObject
    boundThis*: JsValue
    boundArgs*: seq[JsValue]
    # RegExp
    re*: CompiledRegExp
    # Date (ms since epoch, NaN = Invalid Date)
    dateMs*: float64
    # Error
    errName*: string
    errMsg*: string
    errStack*: string
    # Boxed primitive (new Number/String/Boolean/Symbol/BigInt)
    boxedVal*: JsValue
    # Map & Set (keyed by canonical key + original key/value order)
    mapEntries*: seq[tuple[deleted: bool, key: JsValue, val: JsValue]]
    setEntries*: seq[tuple[deleted: bool, val: JsValue]]
    # WeakMap / WeakSet / WeakRef
    weakMapEntries*: seq[tuple[key: JsObject, val: JsValue]]
    weakSetEntries*: seq[JsObject]
    weakTarget*: JsObject
    # Promise
    promiseState*: PromiseState
    promiseResult*: JsValue
    promiseHandled*: bool
    promiseReactions*: seq[PromiseReaction]
    # Generator / AsyncGenerator
    genState*: GeneratorState
    genFrame*: CallFrame
    genIsAsync*: bool
    # Proxy
    proxyTarget*: JsObject
    proxyHandler*: JsObject
    proxyRevoked*: bool
    # ArrayBuffer / TypedArray / DataView
    bufData*: seq[byte]
    bufMaxByteLen*: int
    bufResizable*: bool
    bufDetached*: bool
    taKind*: TypedArrayKind
    taBuffer*: JsObject
    taByteOffset*: int
    taByteLen*: int
    taLen*: int
    # Module namespace
    modInst*: ModuleInstance
    # Host internal data (for webapi, node, custom host objects)
    hostTag*: string
    hostInt*: int64
    hostStr*: string
    hostPtr*: pointer
    hostRef*: RootRef
    liveReporter*: LiveReporter

  JsValue* = object
    case kind*: JsValueKind
    of vkUndefined, vkNull, vkHole:
      discard
    of vkBool:
      boolVal*: bool
    of vkNumber:
      numVal*: float64
    of vkBigInt:
      bigVal*: BigInt
    of vkString:
      strVal*: string
    of vkSymbol:
      symVal*: JsSymbol
    of vkObject:
      objVal*: JsObject

  JsException* = object of NimoJsError
    thrown*: JsValue
    errName*: string
    errMessage*: string
    jsStack*: string

  TryFrame* = object
    handlerIdx*: int32
    inCatch*: bool
    inFinally*: bool
    hasPendingThrow*: bool
    pendingThrow*: JsValue
    hasPendingReturn*: bool
    pendingReturn*: JsValue

  CallFrame* = ref object
    fn*: JsObject
    tmpl*: FunctionTemplate
    regs*: seq[JsValue]
    pc*: int32
    thisVal*: JsValue
    newTarget*: JsValue
    args*: seq[JsValue]
    openUpvals*: seq[Upvalue]
    tryStack*: seq[TryFrame]
    withStack*: seq[JsObject]
    modInst*: ModuleInstance
    isConstruct*: bool
    superCalled*: bool
    # For async / generator suspension
    awaitPromise*: JsObject
    awaitDstReg*: int32
    yieldDstReg*: int32
    asyncResolve*: proc(v: JsValue) {.closure.}
    asyncReject*: proc(v: JsValue) {.closure.}

  ModuleStatus* = enum
    msUnlinked
    msLinked
    msEvaluating
    msEvaluated
    msErrored

  ModuleInstance* = ref object
    tmpl*: FunctionTemplate
    status*: ModuleStatus
    exports*: seq[JsValue]
    exportNames*: OrderedTable[string, int]
    # Re-exports: exportName -> (targetModule, targetExportName)
    reExports*: OrderedTable[string, tuple[target: ModuleInstance, name: string]]
    deps*: seq[ModuleInstance]
    namespaceObj*: JsObject
    importMetaObj*: JsObject
    evalPromise*: JsObject
    evalError*: JsValue
    hasEvalError*: bool

  Stats* = object
    allocBytes*: int64
    peakBytes*: int64
    totalAllocs*: int64
    gcCollections*: int64
    instructions*: int64
    calls*: int64
    memoryLimitHits*: int64

  ImportResolveHook* = proc(referrerName: string, specifier: string): FunctionTemplate {.closure.}
  ImportMetaHook* = proc(moduleName: string, metaObj: JsObject) {.closure.}

  RealmOptions* = object
    mutableIntrinsics*: bool
    locale*: string
    tzOffsetMinutes*: int        # 0 = local system timezone
    useCustomTz*: bool
    maxDynamicSource*: int       # 0 = default 1 MiB, <0 = unlimited
    disableDynamicCode*: bool
    memoryLimit*: int64          # 0 = unlimited

  Microtask* = proc() {.closure.}

  Realm* = ref object
    id*: uint64
    opts*: RealmOptions
    globalObj*: JsObject
    globalLex*: Table[string, tuple[val: JsValue, isConst: bool, initialized: bool]]
    # Intrinsic prototypes & constructors
    objectProto*: JsObject
    functionProto*: JsObject
    arrayProto*: JsObject
    stringProto*: JsObject
    numberProto*: JsObject
    booleanProto*: JsObject
    symbolProto*: JsObject
    bigIntProto*: JsObject
    regexpProto*: JsObject
    dateProto*: JsObject
    errorProto*: JsObject
    typeErrorProto*: JsObject
    rangeErrorProto*: JsObject
    referenceErrorProto*: JsObject
    syntaxErrorProto*: JsObject
    uriErrorProto*: JsObject
    evalErrorProto*: JsObject
    aggregateErrorProto*: JsObject
    promiseProto*: JsObject
    generatorProto*: JsObject
    asyncGeneratorProto*: JsObject
    mapProto*: JsObject
    setProto*: JsObject
    weakMapProto*: JsObject
    weakSetProto*: JsObject
    weakRefProto*: JsObject
    arrayBufferProto*: JsObject
    typedArrayProto*: JsObject
    dataViewProto*: JsObject
    iteratorProto*: JsObject

    # Well-known symbols
    symIterator*: JsSymbol
    symAsyncIterator*: JsSymbol
    symToStringTag*: JsSymbol
    symToPrimitive*: JsSymbol
    symHasInstance*: JsSymbol
    symSpecies*: JsSymbol
    symIsConcatSpreadable*: JsSymbol
    symMatch*: JsSymbol
    symReplace*: JsSymbol
    symSearch*: JsSymbol
    symSplit*: JsSymbol
    symUnscopables*: JsSymbol
    symRegistry*: Table[string, JsSymbol]

    # Execution state
    frames*: seq[CallFrame]
    microtasks*: seq[Microtask]
    holdJobsDepth*: int
    rejectionTracker*: proc(p: JsValue, op: PromiseRejectionOp) {.closure.}

    # Interrupt & Memory limit
    interrupted*: Atomic[bool]
    interruptReason*: string
    stats*: Stats
    liveRoots*: seq[LiveReporter]

    # Dynamic import & module cache
    importResolve*: ImportResolveHook
    importMetaInit*: ImportMetaHook
    moduleCache*: Table[string, ModuleInstance]

    # Call / invoke hooks wired by vm.nim
    callFn*: proc(r: Realm, callee, thisVal: JsValue, args: openArray[JsValue]): JsValue {.closure.}
    constructFn*: proc(r: Realm, callee: JsValue, args: openArray[JsValue], newTarget: JsValue): JsValue {.closure.}
    evalSourceFn*: proc(r: Realm, src: string, isStrict: bool, isDirect: bool): JsValue {.closure.}

const
  DefaultMaxDynamicSource* = 1024 * 1024

var
  gNextSymbolId {.global.}: Atomic[uint64]
  gNextRealmId {.global.}: Atomic[uint64]

proc nextRealmId*(): uint64 =
  gNextRealmId.fetchAdd(1'u64) + 1'u64

proc newSymbol*(desc: string, registered = false): JsSymbol =
  JsSymbol(id: gNextSymbolId.fetchAdd(1'u64) + 1'u64, description: desc, isRegistered: registered)

# ---------------------------------------------------------------------------
# Value constructors
# ---------------------------------------------------------------------------

proc jsUndef*(): JsValue {.inline.} = JsValue(kind: vkUndefined)
proc jsNull*(): JsValue {.inline.} = JsValue(kind: vkNull)
proc jsHole*(): JsValue {.inline.} = JsValue(kind: vkHole)
proc jsBool*(b: bool): JsValue {.inline.} = JsValue(kind: vkBool, boolVal: b)
proc jsNum*(n: float64): JsValue {.inline.} = JsValue(kind: vkNumber, numVal: n)
proc jsInt*(n: int64): JsValue {.inline.} = JsValue(kind: vkNumber, numVal: float64(n))
proc jsBigInt*(b: BigInt): JsValue {.inline.} = JsValue(kind: vkBigInt, bigVal: b)
proc jsStr*(s: string): JsValue {.inline.} = JsValue(kind: vkString, strVal: s)
proc jsSym*(s: JsSymbol): JsValue {.inline.} = JsValue(kind: vkSymbol, symVal: s)
proc jsObj*(o: JsObject): JsValue {.inline.} =
  if o == nil: JsValue(kind: vkNull)
  else: JsValue(kind: vkObject, objVal: o)

proc isNullish*(v: JsValue): bool {.inline.} =
  v.kind in {vkUndefined, vkNull}

proc isObject*(v: JsValue): bool {.inline.} =
  v.kind == vkObject and v.objVal != nil

proc isCallable*(v: JsValue): bool {.inline.} =
  if not v.isObject(): return false
  let o = v.objVal
  if o.kind in {okFunction, okNativeFunc, okBoundFunc}: return true
  if o.kind == okProxy and not o.proxyRevoked and o.proxyTarget != nil:
    return isCallable(jsObj(o.proxyTarget))
  false

# ---------------------------------------------------------------------------
# Memory accounting & Interrupts
# ---------------------------------------------------------------------------

proc formatStackTrace*(r: Realm): string =
  if r == nil or r.frames.len == 0: return ""
  var lines: seq[string] = @[]
  for i in countdown(r.frames.high, 0):
    let f = r.frames[i]
    if f.tmpl != nil:
      let fnName = if f.tmpl.name.len > 0: f.tmpl.name else: "<anonymous>"
      let pcIdx = max(0, min(int(f.pc) - 1, f.tmpl.lines.high))
      let ln = if pcIdx < f.tmpl.lines.len: f.tmpl.lines[pcIdx] else: 1'i32
      let file = if f.tmpl.file.len > 0: f.tmpl.file else: "<eval>"
      lines.add("    at " & fnName & " (" & file & ":" & $ln & ":1)")
  lines.join("\n")

proc checkInterrupt*(r: Realm) {.inline.} =
  if r != nil and r.interrupted.load(moRelaxed):
    raise newInterruptedError(r.interruptReason, r.formatStackTrace())

proc chargeMem*(r: Realm, bytes: int64) =
  if r == nil or bytes <= 0: return
  r.stats.allocBytes += bytes
  inc r.stats.totalAllocs
  if r.stats.allocBytes > r.stats.peakBytes:
    r.stats.peakBytes = r.stats.allocBytes
  if r.opts.memoryLimit > 0 and r.stats.allocBytes > r.opts.memoryLimit:
    # Include any live reporters
    var total = r.stats.allocBytes
    for rep in r.liveRoots:
      total += rep()
    if total > r.opts.memoryLimit:
      inc r.stats.memoryLimitHits
      r.interruptReason = "memory limit exceeded"
      r.interrupted.store(true, moRelaxed)
      raise newMemoryLimitError(r.opts.memoryLimit, total, r.formatStackTrace())

proc resetAllocation*(r: Realm) =
  if r != nil:
    r.stats.allocBytes = 0

# ---------------------------------------------------------------------------
# Object creation helpers
# ---------------------------------------------------------------------------

proc newJsObject*(r: Realm, proto: JsObject = nil, kind = okOrdinary): JsObject =
  let p = if proto != nil: proto elif r != nil: r.objectProto else: nil
  result = JsObject(
    kind: kind,
    realm: r,
    proto: p,
    extensible: true
  )
  if r != nil:
    r.chargeMem(128)

proc newJsArray*(r: Realm, elems: seq[JsValue] = @[]): JsObject =
  result = newJsObject(r, if r != nil: r.arrayProto else: nil, okArray)
  result.elements = elems
  if r != nil and elems.len > 0:
    r.chargeMem(int64(elems.len) * 24)

proc newNativeFunc*(r: Realm, name: string, length: int, fn: NativeFunc, isCtor = false): JsObject =
  result = newJsObject(r, if r != nil: r.functionProto else: nil, okNativeFunc)
  result.nativeFn = fn
  result.nativeName = name
  result.nativeLen = max(0, length)
  result.isConstructor = isCtor
  result.props["name"] = JsProperty(value: jsStr(name), writable: false, enumerable: false, configurable: true)
  result.props["length"] = JsProperty(value: jsInt(int64(max(0, length))), writable: false, enumerable: false, configurable: true)

proc newJsError*(r: Realm, errName, message: string, proto: JsObject = nil): JsObject =
  let p =
    if proto != nil: proto
    elif r == nil: nil
    else:
      case errName
      of "TypeError": r.typeErrorProto
      of "RangeError": r.rangeErrorProto
      of "ReferenceError": r.referenceErrorProto
      of "SyntaxError": r.syntaxErrorProto
      of "URIError": r.uriErrorProto
      of "EvalError": r.evalErrorProto
      of "AggregateError": r.aggregateErrorProto
      else: r.errorProto
  result = newJsObject(r, p, okError)
  result.errName = errName
  result.errMsg = message
  let stackBody = if r != nil: r.formatStackTrace() else: ""
  let header = if message.len > 0: errName & ": " & message else: errName
  result.errStack = if stackBody.len > 0: header & "\n" & stackBody else: header
  result.props["name"] = JsProperty(value: jsStr(errName), writable: true, enumerable: false, configurable: true)
  result.props["message"] = JsProperty(value: jsStr(message), writable: true, enumerable: false, configurable: true)
  result.props["stack"] = JsProperty(value: jsStr(result.errStack), writable: true, enumerable: false, configurable: true)

proc newJsException*(r: Realm, thrown: JsValue): ref JsException =
  var eName = "Error"
  var eMsg = ""
  var eStack = ""
  if thrown.isObject() and thrown.objVal.kind == okError:
    eName = thrown.objVal.errName
    eMsg = thrown.objVal.errMsg
    eStack = thrown.objVal.errStack
  elif thrown.isObject():
    if "name" in thrown.objVal.props and thrown.objVal.props["name"].value.kind == vkString:
      eName = thrown.objVal.props["name"].value.strVal
    if "message" in thrown.objVal.props and thrown.objVal.props["message"].value.kind == vkString:
      eMsg = thrown.objVal.props["message"].value.strVal
    if "stack" in thrown.objVal.props and thrown.objVal.props["stack"].value.kind == vkString:
      eStack = thrown.objVal.props["stack"].value.strVal
  else:
    eName = ""
    case thrown.kind
    of vkString: eMsg = thrown.strVal
    of vkNumber: eMsg = $thrown.numVal
    of vkBool: eMsg = $thrown.boolVal
    of vkNull: eMsg = "null"
    of vkUndefined: eMsg = "undefined"
    of vkBigInt: eMsg = thrown.bigVal.toString() & "n"
    of vkSymbol: eMsg = "Symbol(" & thrown.symVal.description & ")"
    else: discard
  let fullMsg =
    if eName.len > 0 and eMsg.len > 0: eName & ": " & eMsg
    elif eName.len > 0: eName
    else: eMsg
  result = newException(JsException, fullMsg)
  result.thrown = thrown
  result.errName = eName
  result.errMessage = eMsg
  result.jsStack = if eStack.len > 0: eStack elif r != nil: r.formatStackTrace() else: ""

proc raiseJsError*(r: Realm, errName, message: string) {.noreturn.} =
  let errObj = newJsError(r, errName, message)
  raise newJsException(r, jsObj(errObj))

proc raiseTypeError*(r: Realm, msg: string) {.noreturn.} = raiseJsError(r, "TypeError", msg)
proc raiseRangeError*(r: Realm, msg: string) {.noreturn.} = raiseJsError(r, "RangeError", msg)
proc raiseReferenceError*(r: Realm, msg: string) {.noreturn.} = raiseJsError(r, "ReferenceError", msg)
proc raiseSyntaxError*(r: Realm, msg: string) {.noreturn.} = raiseJsError(r, "SyntaxError", msg)
proc raiseURIError*(r: Realm, msg: string) {.noreturn.} = raiseJsError(r, "URIError", msg)
proc raiseEvalError*(r: Realm, msg: string) {.noreturn.} = raiseJsError(r, "EvalError", msg)

# ---------------------------------------------------------------------------
# Number / String formatting & ECMAScript coercions
# ---------------------------------------------------------------------------

proc jsNumberToString*(n: float64, radix = 10): string =
  if isNaN(n): return "NaN"
  if n == 0.0: return "0"
  if n == Inf: return "Infinity"
  if n == NegInf: return "-Infinity"
  if radix == 10:
    if n == trunc(n) and abs(n) < 1e21:
      if abs(n) < 9.007199254740992e15:
        return $int64(n)
    result = $n
    if result.endsWith(".0"):
      result = result[0..^3]
    # Normalize Nim scientific notation e+05 -> e+5
    let ePos = result.find('e')
    if ePos >= 0:
      var mant = result[0..<ePos]
      if mant.endsWith(".0"): mant = mant[0..^3]
      let expPart = result[ePos+1..^1]
      try:
        let ev = parseInt(expPart)
        if ev >= 0: result = mant & "e+" & $ev
        else: result = mant & "e" & $ev
      except ValueError:
        discard
    return result
  # Non-base-10
  const digits = "0123456789abcdefghijklmnopqrstuvwxyz"
  let neg = n < 0
  var v = abs(n)
  var intPart = floor(v)
  var fracPart = v - intPart
  var intStr = ""
  if intPart == 0.0:
    intStr = "0"
  else:
    var tmp = intPart
    while tmp >= 1.0:
      let d = int(tmp mod float64(radix))
      intStr = digits[d] & intStr
      tmp = floor(tmp / float64(radix))
  if fracPart > 0.0:
    intStr.add('.')
    for _ in 0..<20:
      fracPart *= float64(radix)
      let d = int(floor(fracPart))
      intStr.add(digits[d])
      fracPart -= float64(d)
      if fracPart == 0.0: break
  if neg: "-" & intStr else: intStr

proc jsToBoolean*(v: JsValue): bool {.inline.} =
  case v.kind
  of vkUndefined, vkNull, vkHole: false
  of vkBool: v.boolVal
  of vkNumber: v.numVal != 0.0 and not isNaN(v.numVal)
  of vkBigInt: not v.bigVal.isZero()
  of vkString: v.strVal.len > 0
  of vkSymbol, vkObject: true

proc jsStringToNumber*(s: string): float64 =
  let t = s.strip()
  if t.len == 0: return 0.0
  if t == "Infinity" or t == "+Infinity": return Inf
  if t == "-Infinity": return NegInf
  if t.startsWith("0x") or t.startsWith("0X"):
    try:
      var u: uint64
      var i = 2
      if i >= t.len: return NaN
      while i < t.len:
        let c = t[i]
        let d =
          if c in '0'..'9': ord(c) - ord('0')
          elif c in 'a'..'f': ord(c) - ord('a') + 10
          elif c in 'A'..'F': ord(c) - ord('A') + 10
          else: return NaN
        u = (u shl 4) or uint64(d)
        inc i
      return float64(u)
    except CatchableError:
      return NaN
  if t.startsWith("0b") or t.startsWith("0B"):
    if t.len <= 2: return NaN
    var u = 0.0
    for i in 2..<t.len:
      if t[i] == '0': u = u * 2.0
      elif t[i] == '1': u = u * 2.0 + 1.0
      else: return NaN
    return u
  if t.startsWith("0o") or t.startsWith("0O"):
    if t.len <= 2: return NaN
    var u = 0.0
    for i in 2..<t.len:
      if t[i] in '0'..'7': u = u * 8.0 + float64(ord(t[i]) - ord('0'))
      else: return NaN
    return u
  try:
    return parseFloat(t)
  except ValueError:
    return NaN

proc getProp*(r: Realm, obj: JsObject, key: string, receiver: JsValue = jsUndef()): JsValue
proc getSymProp*(r: Realm, obj: JsObject, sym: JsSymbol, receiver: JsValue = jsUndef()): JsValue

proc jsToPrimitive*(r: Realm, v: JsValue, hint = "default"): JsValue =
  if not v.isObject(): return v
  let o = v.objVal
  if o.kind == okBoxedPrimitive:
    return o.boxedVal
  if r != nil and r.callFn != nil:
    if r.symToPrimitive != nil:
      let exotic = getSymProp(r, o, r.symToPrimitive, v)
      if not exotic.isNullish():
        if not exotic.isCallable():
          r.raiseTypeError("@@toPrimitive is not a function")
        let res = r.callFn(r, exotic, v, [jsStr(hint)])
        if res.isObject():
          r.raiseTypeError("Cannot convert object to primitive value")
        return res
    let order = if hint == "string": ["toString", "valueOf"] else: ["valueOf", "toString"]
    for m in order:
      let fn = getProp(r, o, m, v)
      if fn.isCallable():
        let res = r.callFn(r, fn, v, [])
        if not res.isObject():
          return res
    r.raiseTypeError("Cannot convert object to primitive value")
  jsStr("[object Object]")

proc jsToString*(r: Realm, v: JsValue): string =
  case v.kind
  of vkUndefined, vkHole: "undefined"
  of vkNull: "null"
  of vkBool: (if v.boolVal: "true" else: "false")
  of vkNumber: jsNumberToString(v.numVal)
  of vkBigInt: v.bigVal.toString()
  of vkString: v.strVal
  of vkSymbol:
    if r != nil: r.raiseTypeError("Cannot convert a Symbol value to a string")
    "Symbol(" & v.symVal.description & ")"
  of vkObject:
    let prim = jsToPrimitive(r, v, "string")
    jsToString(r, prim)

proc jsToNumber*(r: Realm, v: JsValue): float64 =
  case v.kind
  of vkUndefined, vkHole: NaN
  of vkNull: 0.0
  of vkBool: (if v.boolVal: 1.0 else: 0.0)
  of vkNumber: v.numVal
  of vkBigInt:
    if r != nil: r.raiseTypeError("Cannot convert a BigInt value to a number")
    NaN
  of vkString: jsStringToNumber(v.strVal)
  of vkSymbol:
    if r != nil: r.raiseTypeError("Cannot convert a Symbol value to a number")
    NaN
  of vkObject:
    let prim = jsToPrimitive(r, v, "number")
    jsToNumber(r, prim)

proc jsToInt32*(r: Realm, v: JsValue): int32 =
  let n = jsToNumber(r, v)
  if isNaN(n) or n == 0.0 or n == Inf or n == NegInf: return 0'i32
  let intVal = trunc(n)
  var rem = intVal mod 4294967296.0
  if rem < 0.0: rem += 4294967296.0
  if rem >= 2147483648.0: rem -= 4294967296.0
  int32(int64(rem))

proc jsToUint32*(r: Realm, v: JsValue): uint32 =
  uint32(jsToInt32(r, v))

proc jsTypeof*(v: JsValue): string =
  case v.kind
  of vkUndefined, vkHole: "undefined"
  of vkNull: "object"
  of vkBool: "boolean"
  of vkNumber: "number"
  of vkBigInt: "bigint"
  of vkString: "string"
  of vkSymbol: "symbol"
  of vkObject:
    if isCallable(v): "function" else: "object"

proc sameValue*(a, b: JsValue): bool =
  if a.kind != b.kind: return false
  case a.kind
  of vkUndefined, vkNull, vkHole: true
  of vkBool: a.boolVal == b.boolVal
  of vkNumber:
    if isNaN(a.numVal) and isNaN(b.numVal): return true
    if a.numVal == 0.0 and b.numVal == 0.0:
      return (1.0 / a.numVal > 0.0) == (1.0 / b.numVal > 0.0)
    a.numVal == b.numVal
  of vkBigInt: a.bigVal == b.bigVal
  of vkString: a.strVal == b.strVal
  of vkSymbol: a.symVal == b.symVal
  of vkObject: a.objVal == b.objVal

proc sameValueZero*(a, b: JsValue): bool =
  if a.kind != b.kind: return false
  case a.kind
  of vkUndefined, vkNull, vkHole: true
  of vkBool: a.boolVal == b.boolVal
  of vkNumber:
    if isNaN(a.numVal) and isNaN(b.numVal): return true
    a.numVal == b.numVal
  of vkBigInt: a.bigVal == b.bigVal
  of vkString: a.strVal == b.strVal
  of vkSymbol: a.symVal == b.symVal
  of vkObject: a.objVal == b.objVal

proc strictEqual*(a, b: JsValue): bool =
  if a.kind != b.kind: return false
  case a.kind
  of vkUndefined, vkNull, vkHole: true
  of vkBool: a.boolVal == b.boolVal
  of vkNumber:
    if isNaN(a.numVal) or isNaN(b.numVal): return false
    a.numVal == b.numVal
  of vkBigInt: a.bigVal == b.bigVal
  of vkString: a.strVal == b.strVal
  of vkSymbol: a.symVal == b.symVal
  of vkObject: a.objVal == b.objVal

proc abstractEqual*(r: Realm, a, b: JsValue): bool =
  if a.kind == b.kind: return strictEqual(a, b)
  if a.isNullish() and b.isNullish(): return true
  if a.kind == vkNumber and b.kind == vkString:
    return a.numVal == jsStringToNumber(b.strVal)
  if a.kind == vkString and b.kind == vkNumber:
    return jsStringToNumber(a.strVal) == b.numVal
  if a.kind == vkBool:
    return abstractEqual(r, jsNum(if a.boolVal: 1.0 else: 0.0), b)
  if b.kind == vkBool:
    return abstractEqual(r, a, jsNum(if b.boolVal: 1.0 else: 0.0))
  if a.kind == vkBigInt and b.kind == vkString:
    let (ok, bv) = parseBigInt(b.strVal)
    return ok and a.bigVal == bv
  if a.kind == vkString and b.kind == vkBigInt:
    let (ok, bv) = parseBigInt(a.strVal)
    return ok and bv == b.bigVal
  if a.kind == vkBigInt and b.kind == vkNumber:
    if isNaN(b.numVal) or b.numVal == Inf or b.numVal == NegInf or b.numVal != trunc(b.numVal):
      return false
    return a.bigVal.toFloat64() == b.numVal
  if a.kind == vkNumber and b.kind == vkBigInt:
    return abstractEqual(r, b, a)
  if a.isObject() and b.kind in {vkString, vkNumber, vkBigInt, vkSymbol}:
    return abstractEqual(r, jsToPrimitive(r, a), b)
  if b.isObject() and a.kind in {vkString, vkNumber, vkBigInt, vkSymbol}:
    return abstractEqual(r, a, jsToPrimitive(r, b))
  false

# ---------------------------------------------------------------------------
# Property access (with Array, TypedArray, String, Proxy, Getters/Setters)
# ---------------------------------------------------------------------------

proc parseArrayIndex*(s: string): int =
  if s.len == 0 or s.len > 10: return -1
  if s.len > 1 and s[0] == '0': return -1
  var acc: int64 = 0
  for c in s:
    if c notin '0'..'9': return -1
    acc = acc * 10 + int64(ord(c) - ord('0'))
  if acc >= 0 and acc < 0x7FFF_FFFF'i64: int(acc) else: -1

proc taElemSize*(k: TypedArrayKind): int =
  case k
  of taInt8, taUint8, taUint8Clamped: 1
  of taInt16, taUint16, taFloat16: 2
  of taInt32, taUint32, taFloat32: 4
  of taFloat64, taBigInt64, taBigUint64: 8

proc readTypedArrayElem*(o: JsObject, idx: int): JsValue =
  if idx < 0 or idx >= o.taLen or o.taBuffer == nil or o.taBuffer.bufDetached:
    return jsUndef()
  let esz = taElemSize(o.taKind)
  let off = o.taByteOffset + idx * esz
  if off + esz > o.taBuffer.bufData.len: return jsUndef()
  template b(i: int): uint64 = uint64(o.taBuffer.bufData[off + i])
  case o.taKind
  of taInt8: jsInt(int64(cast[int8](o.taBuffer.bufData[off])))
  of taUint8, taUint8Clamped: jsInt(int64(o.taBuffer.bufData[off]))
  of taInt16:
    let u = uint16(b(0) or (b(1) shl 8))
    jsInt(int64(cast[int16](u)))
  of taUint16:
    jsInt(int64(b(0) or (b(1) shl 8)))
  of taInt32:
    let u = uint32(b(0) or (b(1) shl 8) or (b(2) shl 16) or (b(3) shl 24))
    jsInt(int64(cast[int32](u)))
  of taUint32:
    jsInt(int64(b(0) or (b(1) shl 8) or (b(2) shl 16) or (b(3) shl 24)))
  of taFloat16:
    let h = uint16(b(0) or (b(1) shl 8))
    let sign = if (h and 0x8000'u16) != 0: -1.0 else: 1.0
    let exp = int((h shr 10) and 0x1F'u16)
    let frac = int(h and 0x3FF'u16)
    if exp == 0: jsNum(sign * pow(2.0, -14.0) * (float64(frac) / 1024.0))
    elif exp == 31: jsNum(if frac == 0: sign * Inf else: NaN)
    else: jsNum(sign * pow(2.0, float64(exp - 15)) * (1.0 + float64(frac) / 1024.0))
  of taFloat32:
    let u = uint32(b(0) or (b(1) shl 8) or (b(2) shl 16) or (b(3) shl 24))
    jsNum(float64(cast[float32](u)))
  of taFloat64:
    let u = b(0) or (b(1) shl 8) or (b(2) shl 16) or (b(3) shl 24) or
            (b(4) shl 32) or (b(5) shl 40) or (b(6) shl 48) or (b(7) shl 56)
    jsNum(cast[float64](u))
  of taBigInt64:
    let u = b(0) or (b(1) shl 8) or (b(2) shl 16) or (b(3) shl 24) or
            (b(4) shl 32) or (b(5) shl 40) or (b(6) shl 48) or (b(7) shl 56)
    jsBigInt(bigFromInt64(cast[int64](u)))
  of taBigUint64:
    let u = b(0) or (b(1) shl 8) or (b(2) shl 16) or (b(3) shl 24) or
            (b(4) shl 32) or (b(5) shl 40) or (b(6) shl 48) or (b(7) shl 56)
    jsBigInt(bigFromUInt64(u))

proc writeTypedArrayElem*(r: Realm, o: JsObject, idx: int, val: JsValue) =
  if idx < 0 or idx >= o.taLen or o.taBuffer == nil or o.taBuffer.bufDetached:
    return
  let esz = taElemSize(o.taKind)
  let off = o.taByteOffset + idx * esz
  if off + esz > o.taBuffer.bufData.len: return
  case o.taKind
  of taInt8:
    let v = jsToInt32(r, val)
    o.taBuffer.bufData[off] = byte(v and 0xFF)
  of taUint8:
    let v = jsToInt32(r, val)
    o.taBuffer.bufData[off] = byte(v and 0xFF)
  of taUint8Clamped:
    let n = jsToNumber(r, val)
    let c = if isNaN(n) or n <= 0.0: 0 elif n >= 255.0: 255 else: int(round(n))
    o.taBuffer.bufData[off] = byte(c)
  of taInt16, taUint16:
    let v = uint16(jsToInt32(r, val) and 0xFFFF)
    o.taBuffer.bufData[off] = byte(v and 0xFF'u16)
    o.taBuffer.bufData[off + 1] = byte((v shr 8) and 0xFF'u16)
  of taInt32, taUint32:
    let v = jsToUint32(r, val)
    o.taBuffer.bufData[off] = byte(v and 0xFF'u32)
    o.taBuffer.bufData[off + 1] = byte((v shr 8) and 0xFF'u32)
    o.taBuffer.bufData[off + 2] = byte((v shr 16) and 0xFF'u32)
    o.taBuffer.bufData[off + 3] = byte((v shr 24) and 0xFF'u32)
  of taFloat16:
    let f = float32(jsToNumber(r, val))
    let bits = cast[uint32](f)
    let sign = uint16((bits shr 16) and 0x8000'u32)
    let exp = int((bits shr 23) and 0xFF'u32) - 127 + 15
    var h: uint16
    if exp <= 0: h = sign
    elif exp >= 31: h = sign or 0x7C00'u16
    else: h = sign or uint16(exp shl 10) or uint16((bits shr 13) and 0x3FF'u32)
    o.taBuffer.bufData[off] = byte(h and 0xFF'u16)
    o.taBuffer.bufData[off + 1] = byte((h shr 8) and 0xFF'u16)
  of taFloat32:
    let u = cast[uint32](float32(jsToNumber(r, val)))
    for i in 0..<4: o.taBuffer.bufData[off + i] = byte((u shr (i * 8)) and 0xFF'u32)
  of taFloat64:
    let u = cast[uint64](jsToNumber(r, val))
    for i in 0..<8: o.taBuffer.bufData[off + i] = byte((u shr (i * 8)) and 0xFF'u64)
  of taBigInt64, taBigUint64:
    let bi = if val.kind == vkBigInt: val.bigVal else: bigFromInt64(int64(jsToNumber(r, val)))
    let u = cast[uint64](bi.toInt64())
    for i in 0..<8: o.taBuffer.bufData[off + i] = byte((u shr (i * 8)) and 0xFF'u64)

proc getProp*(r: Realm, obj: JsObject, key: string, receiver: JsValue = jsUndef()): JsValue =
  if obj == nil: return jsUndef()
  let recv = if receiver.kind == vkUndefined: jsObj(obj) else: receiver
  var cur = obj
  var hops = 0
  while cur != nil and hops < 128:
    inc hops
    if cur.kind == okProxy:
      if cur.proxyRevoked:
        r.raiseTypeError("Cannot perform 'get' on a proxy that has been revoked")
      let trap = getProp(r, cur.proxyHandler, "get")
      if trap.isCallable() and r != nil and r.callFn != nil:
        return r.callFn(r, trap, jsObj(cur.proxyHandler), [jsObj(cur.proxyTarget), jsStr(key), recv])
      return getProp(r, cur.proxyTarget, key, recv)

    if cur.kind == okArray or cur.kind == okArguments:
      if key == "length":
        return jsInt(int64(cur.elements.len))
      let idx = parseArrayIndex(key)
      if idx >= 0 and idx < cur.elements.len:
        let el = cur.elements[idx]
        if el.kind != vkHole:
          return el
    elif cur.kind == okTypedArray:
      if key == "length": return jsInt(int64(cur.taLen))
      if key == "byteLength": return jsInt(int64(cur.taByteLen))
      if key == "byteOffset": return jsInt(int64(cur.taByteOffset))
      if key == "buffer": return jsObj(cur.taBuffer)
      let idx = parseArrayIndex(key)
      if idx >= 0 and idx < cur.taLen:
        return readTypedArrayElem(cur, idx)
    elif cur.kind == okArrayBuffer:
      if key == "byteLength": return jsInt(int64(if cur.bufDetached: 0 else: cur.bufData.len))
      if key == "maxByteLength": return jsInt(int64(cur.bufMaxByteLen))
      if key == "resizable": return jsBool(cur.bufResizable)
      if key == "detached": return jsBool(cur.bufDetached)
    elif cur.kind == okBoxedPrimitive and cur.boxedVal.kind == vkString:
      if key == "length": return jsInt(int64(cur.boxedVal.strVal.len))
      let idx = parseArrayIndex(key)
      if idx >= 0 and idx < cur.boxedVal.strVal.len:
        return jsStr($cur.boxedVal.strVal[idx])
    elif cur.kind == okModuleNs and cur.modInst != nil:
      if key in cur.modInst.exportNames:
        let slot = cur.modInst.exportNames[key]
        if slot >= 0 and slot < cur.modInst.exports.len:
          return cur.modInst.exports[slot]
      if key in cur.modInst.reExports:
        let re = cur.modInst.reExports[key]
        return getProp(r, re.target.namespaceObj, re.name)

    if key in cur.props:
      let p = cur.props[key]
      if p.isAccessor:
        if p.getter != nil and r != nil and r.callFn != nil:
          return r.callFn(r, jsObj(p.getter), recv, [])
        return jsUndef()
      return p.value

    cur = cur.proto
  jsUndef()

proc getSymProp*(r: Realm, obj: JsObject, sym: JsSymbol, receiver: JsValue = jsUndef()): JsValue =
  if obj == nil or sym == nil: return jsUndef()
  let recv = if receiver.kind == vkUndefined: jsObj(obj) else: receiver
  var cur = obj
  var hops = 0
  while cur != nil and hops < 128:
    inc hops
    if cur.kind == okProxy:
      if cur.proxyRevoked:
        r.raiseTypeError("Cannot perform 'get' on a proxy that has been revoked")
      let trap = getProp(r, cur.proxyHandler, "get")
      if trap.isCallable() and r != nil and r.callFn != nil:
        return r.callFn(r, trap, jsObj(cur.proxyHandler), [jsObj(cur.proxyTarget), jsSym(sym), recv])
      return getSymProp(r, cur.proxyTarget, sym, recv)
    if sym.id in cur.symProps:
      let p = cur.symProps[sym.id]
      if p.isAccessor:
        if p.getter != nil and r != nil and r.callFn != nil:
          return r.callFn(r, jsObj(p.getter), recv, [])
        return jsUndef()
      return p.value
    cur = cur.proto
  jsUndef()

proc setProp*(r: Realm, obj: JsObject, key: string, val: JsValue, strict = false): bool {.discardable.} =
  if obj == nil: return false
  if obj.kind == okProxy:
    if obj.proxyRevoked:
      r.raiseTypeError("Cannot perform 'set' on a proxy that has been revoked")
    let trap = getProp(r, obj.proxyHandler, "set")
    if trap.isCallable() and r != nil and r.callFn != nil:
      let res = r.callFn(r, trap, jsObj(obj.proxyHandler), [jsObj(obj.proxyTarget), jsStr(key), val, jsObj(obj)])
      if not jsToBoolean(res) and strict:
        r.raiseTypeError("Proxy 'set' trap returned falsy for property '" & key & "'")
      return jsToBoolean(res)
    return setProp(r, obj.proxyTarget, key, val, strict)

  if obj.frozen:
    if strict: r.raiseTypeError("Cannot assign to read only property '" & key & "' of object")
    return false

  if obj.kind == okArray:
    if key == "length":
      let newLen = int(jsToUint32(r, val))
      let numLen = jsToNumber(r, val)
      if float64(newLen) != numLen:
        r.raiseRangeError("Invalid array length")
      if newLen < obj.elements.len:
        obj.elements.setLen(newLen)
      elif newLen > obj.elements.len:
        let oldLen = obj.elements.len
        obj.elements.setLen(newLen)
        for i in oldLen..<newLen:
          obj.elements[i] = jsHole()
      return true
    let idx = parseArrayIndex(key)
    if idx >= 0:
      if idx >= obj.elements.len:
        let oldLen = obj.elements.len
        obj.elements.setLen(idx + 1)
        for i in oldLen..<idx:
          obj.elements[i] = jsHole()
        if r != nil: r.chargeMem(int64(idx + 1 - oldLen) * 24)
      obj.elements[idx] = val
      return true
  elif obj.kind == okTypedArray:
    let idx = parseArrayIndex(key)
    if idx >= 0:
      writeTypedArrayElem(r, obj, idx, val)
      return true

  # Check own property or inherited setter
  if key in obj.props:
    var p = obj.props[key]
    if p.isAccessor:
      if p.setter != nil and r != nil and r.callFn != nil:
        discard r.callFn(r, jsObj(p.setter), jsObj(obj), [val])
        return true
      if strict: r.raiseTypeError("Cannot set property " & key & " which has only a getter")
      return false
    if not p.writable:
      if strict: r.raiseTypeError("Cannot assign to read only property '" & key & "'")
      return false
    p.value = val
    obj.props[key] = p
    return true

  # Walk prototype chain for setter or non-writable data property
  var cur = obj.proto
  var hops = 0
  while cur != nil and hops < 128:
    inc hops
    if key in cur.props:
      let p = cur.props[key]
      if p.isAccessor:
        if p.setter != nil and r != nil and r.callFn != nil:
          discard r.callFn(r, jsObj(p.setter), jsObj(obj), [val])
          return true
        if strict: r.raiseTypeError("Cannot set property " & key & " which has only a getter")
        return false
      if not p.writable:
        if strict: r.raiseTypeError("Cannot assign to read only property '" & key & "'")
        return false
      break
    cur = cur.proto

  if not obj.extensible:
    if strict: r.raiseTypeError("Cannot add property " & key & ", object is not extensible")
    return false

  obj.props[key] = JsProperty(value: val, writable: true, enumerable: true, configurable: true)
  if r != nil: r.chargeMem(64)
  true

proc setSymProp*(r: Realm, obj: JsObject, sym: JsSymbol, val: JsValue, strict = false): bool {.discardable.} =
  if obj == nil or sym == nil: return false
  if obj.frozen:
    if strict: r.raiseTypeError("Cannot assign to read only symbol property")
    return false
  if sym.id in obj.symProps:
    var p = obj.symProps[sym.id]
    if p.isAccessor:
      if p.setter != nil and r != nil and r.callFn != nil:
        discard r.callFn(r, jsObj(p.setter), jsObj(obj), [val])
        return true
      return false
    if not p.writable: return false
    p.value = val
    obj.symProps[sym.id] = p
    return true
  if not obj.extensible: return false
  obj.symProps[sym.id] = JsProperty(value: val, writable: true, enumerable: true, configurable: true)
  true

proc hasProp*(r: Realm, obj: JsObject, key: string): bool =
  if obj == nil: return false
  var cur = obj
  var hops = 0
  while cur != nil and hops < 128:
    inc hops
    if cur.kind == okProxy:
      if cur.proxyRevoked:
        r.raiseTypeError("Cannot perform 'has' on a proxy that has been revoked")
      let trap = getProp(r, cur.proxyHandler, "has")
      if trap.isCallable() and r != nil and r.callFn != nil:
        return jsToBoolean(r.callFn(r, trap, jsObj(cur.proxyHandler), [jsObj(cur.proxyTarget), jsStr(key)]))
      return hasProp(r, cur.proxyTarget, key)
    if cur.kind == okArray or cur.kind == okArguments:
      if key == "length": return true
      let idx = parseArrayIndex(key)
      if idx >= 0 and idx < cur.elements.len and cur.elements[idx].kind != vkHole:
        return true
    elif cur.kind == okTypedArray:
      let idx = parseArrayIndex(key)
      if idx >= 0 and idx < cur.taLen: return true
    elif cur.kind == okModuleNs and cur.modInst != nil:
      if key in cur.modInst.exportNames or key in cur.modInst.reExports: return true
    if key in cur.props: return true
    cur = cur.proto
  false

proc deleteProp*(r: Realm, obj: JsObject, key: string, strict = false): bool =
  if obj == nil: return true
  if obj.kind == okProxy:
    if obj.proxyRevoked:
      r.raiseTypeError("Cannot perform 'deleteProperty' on a proxy that has been revoked")
    let trap = getProp(r, obj.proxyHandler, "deleteProperty")
    if trap.isCallable() and r != nil and r.callFn != nil:
      let res = jsToBoolean(r.callFn(r, trap, jsObj(obj.proxyHandler), [jsObj(obj.proxyTarget), jsStr(key)]))
      if not res and strict: r.raiseTypeError("Proxy 'deleteProperty' returned falsy")
      return res
    return deleteProp(r, obj.proxyTarget, key, strict)
  if obj.kind == okArray:
    let idx = parseArrayIndex(key)
    if idx >= 0 and idx < obj.elements.len:
      obj.elements[idx] = jsHole()
      return true
  if key in obj.props:
    if not obj.props[key].configurable:
      if strict: r.raiseTypeError("Cannot delete property '" & key & "' of object")
      return false
    obj.props.del(key)
  true

proc ownEnumerableKeys*(obj: JsObject): seq[string] =
  if obj == nil: return @[]
  if obj.kind == okArray or obj.kind == okArguments:
    for i, el in obj.elements:
      if el.kind != vkHole:
        result.add($i)
  elif obj.kind == okTypedArray:
    for i in 0..<obj.taLen:
      result.add($i)
  elif obj.kind == okModuleNs and obj.modInst != nil:
    for k in obj.modInst.exportNames.keys: result.add(k)
    for k in obj.modInst.reExports.keys:
      if k notin obj.modInst.exportNames: result.add(k)
  for k, p in obj.props:
    if p.enumerable:
      result.add(k)

proc allEnumerableKeys*(obj: JsObject): seq[string] =
  var seen = initHashSet[string]()
  var cur = obj
  var hops = 0
  while cur != nil and hops < 128:
    inc hops
    for k in ownEnumerableKeys(cur):
      if k notin seen:
        seen.incl(k)
        result.add(k)
    cur = cur.proto

proc defineMethod*(r: Realm, obj: JsObject, name: string, length: int, fn: NativeFunc) =
  let f = newNativeFunc(r, name, length, fn)
  obj.props[name] = JsProperty(value: jsObj(f), writable: true, enumerable: false, configurable: true)

proc defineGetter*(r: Realm, obj: JsObject, name: string, fn: NativeFunc) =
  let g = newNativeFunc(r, "get " & name, 0, fn)
  obj.props[name] = JsProperty(getter: g, isAccessor: true, enumerable: false, configurable: true)

proc defineValue*(obj: JsObject, name: string, val: JsValue, writable = true, enumerable = false, configurable = true) =
  obj.props[name] = JsProperty(value: val, writable: writable, enumerable: enumerable, configurable: configurable)

proc freezeObject*(obj: JsObject) =
  if obj == nil: return
  obj.extensible = false
  obj.sealed = true
  obj.frozen = true
  var keys: seq[string] = @[]
  for k in obj.props.keys: keys.add(k)
  for k in keys:
    var p = obj.props[k]
    p.writable = false
    p.configurable = false
    obj.props[k] = p
