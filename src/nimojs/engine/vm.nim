## Register-based bytecode VM, Promise/Microtask runner, Generators, Async/Await, and Module Graph evaluator.

import std/[tables, math, sets]
import ../syntax/[token, parser]
import ../bytecode/opcodes
import ../compiler/compiler
import ./errors
import ./bigint
import ./regexp
import ./value

# Forward declarations
proc callValue*(r: Realm, callee, thisVal: JsValue, args: openArray[JsValue]): JsValue
proc constructValue*(r: Realm, callee: JsValue, args: openArray[JsValue], newTarget: JsValue = jsUndef()): JsValue
proc runFrame*(r: Realm, frame: CallFrame, resumeVal: JsValue = jsUndef(), resumeThrow = false, resumeReturn = false): tuple[done: bool, val: JsValue, yielded: bool, awaited: bool]
proc settlePromise*(r: Realm, p: JsObject, val: JsValue, isReject: bool)
proc drainMicrotasks*(r: Realm)
proc instantiateModule*(r: Realm, tmpl: FunctionTemplate, resolve: proc(refName, spec: string): FunctionTemplate): ModuleInstance
proc evaluateModule*(r: Realm, mi: ModuleInstance)

proc enqueueMicrotask*(r: Realm, task: Microtask) =
  r.microtasks.add(task)

proc drainMicrotasks*(r: Realm) =
  if r.holdJobsDepth > 0: return
  var i = 0
  while i < r.microtasks.len:
    r.checkInterrupt()
    let task = r.microtasks[i]
    inc i
    if i >= r.microtasks.len:
      r.microtasks.setLen(0)
      i = 0
    task()
  r.microtasks.setLen(0)

proc newPromiseObj*(r: Realm): JsObject =
  result = newJsObject(r, r.promiseProto, okPromise)
  result.promiseState = psPending
  result.promiseResult = jsUndef()

proc enqueueReaction(r: Realm, state: PromiseState, res: JsValue, rx: PromiseReaction) =
  r.enqueueMicrotask(proc() =
    if state == psFulfilled:
      if not rx.isReject:
        if rx.handler.isCallable():
          try:
            let outVal = callValue(r, rx.handler, jsUndef(), [res])
            if rx.resolve != nil: rx.resolve(outVal)
          except JsException as e:
            if rx.reject != nil: rx.reject(e.thrown)
        else:
          if rx.resolve != nil: rx.resolve(res)
    elif state == psRejected:
      if rx.isReject:
        if rx.handler.isCallable():
          try:
            let outVal = callValue(r, rx.handler, jsUndef(), [res])
            if rx.resolve != nil: rx.resolve(outVal)
          except JsException as e:
            if rx.reject != nil: rx.reject(e.thrown)
        else:
          if rx.reject != nil: rx.reject(res)
  )

proc triggerPromiseReactions(r: Realm, p: JsObject) =
  let reactions = p.promiseReactions
  p.promiseReactions.setLen(0)
  let state = p.promiseState
  let res = p.promiseResult
  for rx in reactions:
    enqueueReaction(r, state, res, rx)

proc settlePromise*(r: Realm, p: JsObject, val: JsValue, isReject: bool) =
  if p == nil or p.kind != okPromise or p.promiseState != psPending:
    return
  if not isReject:
    if val.isObject() and val.objVal == p:
      let err = newJsError(r, "TypeError", "Chaining cycle detected for promise")
      settlePromise(r, p, jsObj(err), isReject = true)
      return
    # Adopt thenable
    if val.isObject():
      if val.objVal.kind == okPromise:
        let inner = val.objVal
        if inner.promiseState == psFulfilled:
          p.promiseState = psFulfilled
          p.promiseResult = inner.promiseResult
          triggerPromiseReactions(r, p)
          return
        elif inner.promiseState == psRejected:
          inner.promiseHandled = true
          p.promiseState = psRejected
          p.promiseResult = inner.promiseResult
          if not p.promiseHandled and r.rejectionTracker != nil:
            r.rejectionTracker(jsObj(p), prReject)
          triggerPromiseReactions(r, p)
          return
        else:
          inner.promiseHandled = true
          inner.promiseReactions.add(PromiseReaction(
            isReject: false,
            handler: jsUndef(),
            resolve: proc(v: JsValue) = settlePromise(r, p, v, false),
            reject: proc(v: JsValue) = settlePromise(r, p, v, true)
          ))
          inner.promiseReactions.add(PromiseReaction(
            isReject: true,
            handler: jsUndef(),
            resolve: proc(v: JsValue) = settlePromise(r, p, v, false),
            reject: proc(v: JsValue) = settlePromise(r, p, v, true)
          ))
          return
      else:
        try:
          let thenFn = getProp(r, val.objVal, "then")
          if thenFn.isCallable():
            var called = false
            let resFn = newNativeFunc(r, "", 1, proc(r2: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
              if not called:
                called = true
                settlePromise(r2, p, if a.len > 0: a[0] else: jsUndef(), false)
              jsUndef()
            )
            let rejFn = newNativeFunc(r, "", 1, proc(r2: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
              if not called:
                called = true
                settlePromise(r2, p, if a.len > 0: a[0] else: jsUndef(), true)
              jsUndef()
            )
            r.enqueueMicrotask(proc() =
              try:
                discard callValue(r, thenFn, val, [jsObj(resFn), jsObj(rejFn)])
              except JsException as e:
                if not called:
                  called = true
                  settlePromise(r, p, e.thrown, true)
            )
            return
        except JsException as e:
          settlePromise(r, p, e.thrown, isReject = true)
          return

  p.promiseState = if isReject: psRejected else: psFulfilled
  p.promiseResult = val
  if isReject and not p.promiseHandled and r.rejectionTracker != nil:
    r.rejectionTracker(jsObj(p), prReject)
  triggerPromiseReactions(r, p)

proc promiseThen*(r: Realm, p: JsObject, onFulfilled, onRejected: JsValue): JsObject =
  let child = newPromiseObj(r)
  let resCb = proc(v: JsValue) = settlePromise(r, child, v, false)
  let rejCb = proc(v: JsValue) = settlePromise(r, child, v, true)
  if p.promiseState == psRejected and not p.promiseHandled and r.rejectionTracker != nil:
    r.rejectionTracker(jsObj(p), prHandle)
  p.promiseHandled = true
  p.promiseReactions.add(PromiseReaction(isReject: false, handler: onFulfilled, resolve: resCb, reject: rejCb))
  p.promiseReactions.add(PromiseReaction(isReject: true, handler: onRejected, resolve: resCb, reject: rejCb))
  if p.promiseState != psPending:
    triggerPromiseReactions(r, p)
  child

# ---------------------------------------------------------------------------
# Property access on arbitrary JsValue (including primitive boxing)
# ---------------------------------------------------------------------------

proc getProtoForValue*(r: Realm, v: JsValue): JsObject =
  case v.kind
  of vkObject: v.objVal
  of vkString: r.stringProto
  of vkNumber: r.numberProto
  of vkBool: r.booleanProto
  of vkSymbol: r.symbolProto
  of vkBigInt: r.bigIntProto
  else: nil

proc getValueProp*(r: Realm, objVal: JsValue, key: string): JsValue =
  if objVal.isNullish():
    r.raiseTypeError("Cannot read properties of " & (if objVal.kind == vkNull: "null" else: "undefined") & " (reading '" & key & "')")
  if objVal.kind == vkString:
    if key == "length":
      return jsInt(int64(objVal.strVal.len))
    let idx = parseArrayIndex(key)
    if idx >= 0 and idx < objVal.strVal.len:
      return jsStr($objVal.strVal[idx])
    return getProp(r, r.stringProto, key, objVal)
  if objVal.isObject():
    return getProp(r, objVal.objVal, key, objVal)
  let proto = getProtoForValue(r, objVal)
  if proto != nil:
    return getProp(r, proto, key, objVal)
  jsUndef()

proc getValueKey*(r: Realm, objVal, keyVal: JsValue): JsValue =
  if objVal.isNullish():
    r.raiseTypeError("Cannot read properties of " & (if objVal.kind == vkNull: "null" else: "undefined"))
  if keyVal.kind == vkSymbol:
    let target = if objVal.isObject(): objVal.objVal else: getProtoForValue(r, objVal)
    return getSymProp(r, target, keyVal.symVal, objVal)
  if keyVal.kind == vkNumber and objVal.isObject() and objVal.objVal.kind == okArray:
    let n = keyVal.numVal
    if n >= 0.0 and n == trunc(n) and n < float64(objVal.objVal.elements.len):
      let el = objVal.objVal.elements[int(n)]
      if el.kind != vkHole: return el
  if keyVal.kind == vkNumber and objVal.isObject() and objVal.objVal.kind == okTypedArray:
    let n = keyVal.numVal
    if n >= 0.0 and n == trunc(n) and n < float64(objVal.objVal.taLen):
      return readTypedArrayElem(objVal.objVal, int(n))
  getValueProp(r, objVal, jsToString(r, keyVal))

proc setValueKey*(r: Realm, objVal, keyVal, val: JsValue, strict: bool) =
  if objVal.isNullish():
    r.raiseTypeError("Cannot set properties of " & (if objVal.kind == vkNull: "null" else: "undefined"))
  if not objVal.isObject():
    if strict: r.raiseTypeError("Cannot create property on primitive value")
    return
  if keyVal.kind == vkSymbol:
    discard setSymProp(r, objVal.objVal, keyVal.symVal, val, strict)
    return
  if keyVal.kind == vkNumber and objVal.objVal.kind == okArray:
    let n = keyVal.numVal
    if n >= 0.0 and n == trunc(n) and n < 2147483647.0:
      let idx = int(n)
      if idx >= objVal.objVal.elements.len:
        let oldLen = objVal.objVal.elements.len
        objVal.objVal.elements.setLen(idx + 1)
        for i in oldLen..<idx: objVal.objVal.elements[i] = jsHole()
      objVal.objVal.elements[idx] = val
      return
  if keyVal.kind == vkNumber and objVal.objVal.kind == okTypedArray:
    let n = keyVal.numVal
    if n >= 0.0 and n == trunc(n) and n < float64(objVal.objVal.taLen):
      writeTypedArrayElem(r, objVal.objVal, int(n), val)
      return
  discard setProp(r, objVal.objVal, jsToString(r, keyVal), val, strict)

# ---------------------------------------------------------------------------
# Iterators
# ---------------------------------------------------------------------------

proc getIterator*(r: Realm, iterable: JsValue, isAsync = false): JsObject =
  if iterable.isNullish():
    r.raiseTypeError("Value is not iterable")
  var iterMethod = jsUndef()
  if isAsync and r.symAsyncIterator != nil:
    let target = if iterable.isObject(): iterable.objVal else: getProtoForValue(r, iterable)
    iterMethod = getSymProp(r, target, r.symAsyncIterator, iterable)
  if iterMethod.isNullish() and r.symIterator != nil:
    let target = if iterable.isObject(): iterable.objVal else: getProtoForValue(r, iterable)
    iterMethod = getSymProp(r, target, r.symIterator, iterable)
  if iterMethod.isCallable():
    let res = callValue(r, iterMethod, iterable, [])
    if not res.isObject():
      r.raiseTypeError("Result of the Symbol.iterator method is not an object")
    return res.objVal
  # Fast fallback for arrays/strings/typedarrays if prototype lacks Symbol.iterator
  if iterable.isObject() and iterable.objVal.kind == okArray:
    let arr = iterable.objVal
    var idx = 0
    let it = newJsObject(r, r.iteratorProto)
    r.defineMethod(it, "next", 0, proc(r2: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
      let res = newJsObject(r2)
      if idx < arr.elements.len:
        let v = arr.elements[idx]
        inc idx
        res.defineValue("value", if v.kind == vkHole: jsUndef() else: v, enumerable = true)
        res.defineValue("done", jsBool(false), enumerable = true)
      else:
        res.defineValue("value", jsUndef(), enumerable = true)
        res.defineValue("done", jsBool(true), enumerable = true)
      jsObj(res)
    )
    return it
  r.raiseTypeError("Value is not iterable")

proc iteratorNext*(r: Realm, iterObj: JsObject): tuple[val: JsValue, done: bool] =
  let nextFn = getProp(r, iterObj, "next")
  if not nextFn.isCallable():
    r.raiseTypeError("iterator.next is not a function")
  let res = callValue(r, nextFn, jsObj(iterObj), [])
  if not res.isObject():
    r.raiseTypeError("Iterator result is not an object")
  let done = jsToBoolean(getProp(r, res.objVal, "done"))
  let val = if done: jsUndef() else: getProp(r, res.objVal, "value")
  (val, done)

# ---------------------------------------------------------------------------
# Upvalues
# ---------------------------------------------------------------------------

proc captureUpvalue(frame: CallFrame, regIdx: int32, isConst: bool, exportSlot: int32 = -1): Upvalue =
  for uv in frame.openUpvals:
    if uv.isOpen and uv.regIdx == regIdx:
      if exportSlot >= 0 and uv.exportSlot < 0:
        uv.exportSlot = exportSlot
        uv.exportMod = frame.modInst
      return uv
  result = Upvalue(
    isOpen: true,
    regIdx: regIdx,
    frameRegs: addr frame.regs,
    isConst: isConst,
    exportSlot: exportSlot,
    exportMod: if exportSlot >= 0: frame.modInst else: nil
  )
  frame.openUpvals.add(result)

proc closeUpvalues(frame: CallFrame, minReg: int32) =
  var i = 0
  while i < frame.openUpvals.len:
    let uv = frame.openUpvals[i]
    if uv.isOpen and uv.regIdx >= minReg:
      if uv.regIdx < int32(frame.regs.len):
        uv.closed = frame.regs[uv.regIdx]
      uv.isOpen = false
      uv.frameRegs = nil
      frame.openUpvals.del(i)
    else:
      inc i

proc readUpvalue(uv: Upvalue): JsValue {.inline.} =
  if uv.isOpen and uv.frameRegs != nil:
    uv.frameRegs[][uv.regIdx]
  else:
    uv.closed

proc writeUpvalue(uv: Upvalue, val: JsValue) {.inline.} =
  if uv.isOpen and uv.frameRegs != nil:
    uv.frameRegs[][uv.regIdx] = val
  else:
    uv.closed = val
  if uv.exportSlot >= 0 and uv.exportMod != nil and uv.exportSlot < int32(uv.exportMod.exports.len):
    uv.exportMod.exports[uv.exportSlot] = val

# ---------------------------------------------------------------------------
# Generators & Async Functions
# ---------------------------------------------------------------------------

proc makeIterResult(r: Realm, val: JsValue, done: bool): JsValue =
  let o = newJsObject(r)
  o.defineValue("value", val, enumerable = true)
  o.defineValue("done", jsBool(done), enumerable = true)
  jsObj(o)

proc stepGenerator*(r: Realm, gen: JsObject, sendVal: JsValue, isThrow = false, isReturn = false): JsValue =
  if gen.genState == gsExecuting:
    r.raiseTypeError("Generator is already running")
  if gen.genState == gsCompleted:
    if isThrow:
      raise newJsException(r, sendVal)
    return makeIterResult(r, if isReturn: sendVal else: jsUndef(), true)

  if gen.genState == gsSuspendedStart:
    if isReturn:
      gen.genState = gsCompleted
      return makeIterResult(r, sendVal, true)
    if isThrow:
      gen.genState = gsCompleted
      raise newJsException(r, sendVal)

  gen.genState = gsExecuting
  let frame = gen.genFrame
  r.frames.add(frame)
  try:
    let res = runFrame(r, frame, sendVal, resumeThrow = isThrow, resumeReturn = isReturn)
    discard r.frames.pop()
    if res.yielded:
      gen.genState = gsSuspendedYield
      return makeIterResult(r, res.val, false)
    else:
      gen.genState = gsCompleted
      return makeIterResult(r, res.val, true)
  except CatchableError:
    discard r.frames.pop()
    gen.genState = gsCompleted
    raise

proc driveAsyncFrame(r: Realm, frame: CallFrame, resumeVal: JsValue, isThrow: bool) =
  r.frames.add(frame)
  try:
    let res = runFrame(r, frame, resumeVal, resumeThrow = isThrow)
    discard r.frames.pop()
    if res.awaited:
      let awaitedVal = res.val
      var p: JsObject
      if awaitedVal.isObject() and awaitedVal.objVal.kind == okPromise:
        p = awaitedVal.objVal
      else:
        p = newPromiseObj(r)
        settlePromise(r, p, awaitedVal, false)
      let onFulfill = newNativeFunc(r, "", 1, proc(r2: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
        driveAsyncFrame(r2, frame, if a.len > 0: a[0] else: jsUndef(), false)
        jsUndef()
      )
      let onReject = newNativeFunc(r, "", 1, proc(r2: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
        driveAsyncFrame(r2, frame, if a.len > 0: a[0] else: jsUndef(), true)
        jsUndef()
      )
      discard promiseThen(r, p, jsObj(onFulfill), jsObj(onReject))
    else:
      if frame.asyncResolve != nil:
        frame.asyncResolve(res.val)
  except JsException as e:
    discard r.frames.pop()
    if frame.asyncReject != nil:
      frame.asyncReject(e.thrown)
  except CatchableError:
    discard r.frames.pop()
    raise

# ---------------------------------------------------------------------------
# Function invocation & Construction
# ---------------------------------------------------------------------------

proc newClosureObj*(r: Realm, tmpl: FunctionTemplate, parentFrame: CallFrame): JsObject =
  result = newJsObject(r, r.functionProto, okFunction)
  result.fnTmpl = tmpl
  result.modInst = if parentFrame != nil: parentFrame.modInst else: nil
  result.isConstructor = not tmpl.isArrow and not tmpl.isAsync and not tmpl.isGenerator
  result.upvalues = newSeq[Upvalue](tmpl.upvalues.len)
  for i, uvDesc in tmpl.upvalues:
    if uvDesc.isLocal and parentFrame != nil:
      result.upvalues[i] = captureUpvalue(parentFrame, uvDesc.index, uvDesc.isConst, uvDesc.exportSlot)
    elif parentFrame != nil and parentFrame.fn != nil and uvDesc.index < int32(parentFrame.fn.upvalues.len):
      result.upvalues[i] = parentFrame.fn.upvalues[uvDesc.index]
  result.defineValue("name", jsStr(tmpl.name), writable = false, enumerable = false, configurable = true)
  result.defineValue("length", jsInt(int64(tmpl.paramCount)), writable = false, enumerable = false, configurable = true)
  if result.isConstructor:
    let protoObj = newJsObject(r)
    protoObj.defineValue("constructor", jsObj(result), writable = true, enumerable = false, configurable = true)
    result.defineValue("prototype", jsObj(protoObj), writable = true, enumerable = false, configurable = false)

proc makeCallFrame(r: Realm, fnObj: JsObject, thisVal, newTarget: JsValue, args: openArray[JsValue], isConstruct: bool): CallFrame =
  let tmpl = fnObj.fnTmpl
  let nRegs = max(int(tmpl.numRegs), int(tmpl.paramCount) + 4)
  result = CallFrame(
    fn: fnObj,
    tmpl: tmpl,
    regs: newSeq[JsValue](nRegs),
    pc: 0,
    thisVal: thisVal,
    newTarget: newTarget,
    args: @args,
    isConstruct: isConstruct,
    awaitDstReg: -1,
    yieldDstReg: -1,
    modInst: if fnObj.modInst != nil: fnObj.modInst elif r.frames.len > 0: r.frames[^1].modInst else: nil
  )
  if tmpl.restParamReg >= 0:
    let rIdx = int(tmpl.restParamReg)
    for i in 0..<min(rIdx, args.len):
      result.regs[i] = args[i]
    var restElems: seq[JsValue] = @[]
    for i in rIdx..<args.len:
      restElems.add(args[i])
    result.regs[rIdx] = jsObj(newJsArray(r, restElems))
  else:
    for i in 0..<min(args.len, nRegs):
      result.regs[i] = args[i]

proc callValue*(r: Realm, callee, thisVal: JsValue, args: openArray[JsValue]): JsValue =
  r.checkInterrupt()
  inc r.stats.calls
  if not callee.isObject():
    r.raiseTypeError(jsToString(r, callee) & " is not a function")
  let fnObj = callee.objVal
  if fnObj.realm != nil and fnObj.realm.id != r.id:
    raise newException(ForeignObjectError, "nimojs: foreign function from another runtime")

  case fnObj.kind
  of okProxy:
    if fnObj.proxyRevoked:
      r.raiseTypeError("Cannot perform 'apply' on a proxy that has been revoked")
    let trap = getProp(r, fnObj.proxyHandler, "apply")
    if trap.isCallable():
      let argsArr = newJsArray(r, @args)
      return callValue(r, trap, jsObj(fnObj.proxyHandler), [jsObj(fnObj.proxyTarget), thisVal, jsObj(argsArr)])
    return callValue(r, jsObj(fnObj.proxyTarget), thisVal, args)
  of okBoundFunc:
    var merged: seq[JsValue] = @[]
    merged.add(fnObj.boundArgs)
    for a in args: merged.add(a)
    return callValue(r, jsObj(fnObj.boundTarget), fnObj.boundThis, merged)
  of okNativeFunc:
    if r.frames.len > 512:
      r.raiseRangeError("Maximum call stack size exceeded")
    return fnObj.nativeFn(r, thisVal, args)
  of okFunction:
    if r.frames.len > 512:
      r.raiseRangeError("Maximum call stack size exceeded")
    if fnObj.isClassCtor:
      r.raiseTypeError("Class constructor " & fnObj.fnTmpl.name & " cannot be invoked without 'new'")
    let tmpl = fnObj.fnTmpl
    var actualThis = thisVal
    if tmpl.isArrow:
      if r.frames.len > 0:
        actualThis = r.frames[^1].thisVal
    elif not tmpl.isStrict and actualThis.isNullish():
      actualThis = jsObj(r.globalObj)

    let frame = makeCallFrame(r, fnObj, actualThis, jsUndef(), args, isConstruct = false)
    if tmpl.isGenerator and not tmpl.isAsync:
      let gen = newJsObject(r, r.generatorProto, okGenerator)
      gen.genState = gsSuspendedStart
      gen.genFrame = frame
      return jsObj(gen)
    elif tmpl.isGenerator and tmpl.isAsync:
      let gen = newJsObject(r, r.asyncGeneratorProto, okAsyncGenerator)
      gen.genState = gsSuspendedStart
      gen.genFrame = frame
      gen.genIsAsync = true
      return jsObj(gen)
    elif tmpl.isAsync:
      let p = newPromiseObj(r)
      frame.asyncResolve = proc(v: JsValue) = settlePromise(r, p, v, false)
      frame.asyncReject = proc(v: JsValue) = settlePromise(r, p, v, true)
      driveAsyncFrame(r, frame, jsUndef(), false)
      return jsObj(p)
    else:
      r.frames.add(frame)
      try:
        let res = runFrame(r, frame)
        closeUpvalues(frame, 0)
        discard r.frames.pop()
        return res.val
      except CatchableError:
        closeUpvalues(frame, 0)
        discard r.frames.pop()
        raise
  else:
    r.raiseTypeError("Value is not a function")

proc constructValue*(r: Realm, callee: JsValue, args: openArray[JsValue], newTarget: JsValue = jsUndef()): JsValue =
  r.checkInterrupt()
  inc r.stats.calls
  if not callee.isObject():
    r.raiseTypeError("Value is not a constructor")
  let fnObj = callee.objVal
  let nt = if newTarget.kind == vkUndefined: callee else: newTarget

  case fnObj.kind
  of okProxy:
    if fnObj.proxyRevoked:
      r.raiseTypeError("Cannot perform 'construct' on a proxy that has been revoked")
    let trap = getProp(r, fnObj.proxyHandler, "construct")
    if trap.isCallable():
      let argsArr = newJsArray(r, @args)
      let res = callValue(r, trap, jsObj(fnObj.proxyHandler), [jsObj(fnObj.proxyTarget), jsObj(argsArr), nt])
      if not res.isObject(): r.raiseTypeError("Proxy 'construct' trap must return an object")
      return res
    return constructValue(r, jsObj(fnObj.proxyTarget), args, nt)
  of okBoundFunc:
    var merged: seq[JsValue] = @[]
    merged.add(fnObj.boundArgs)
    for a in args: merged.add(a)
    let nextNt = if nt.isObject() and nt.objVal == fnObj: jsObj(fnObj.boundTarget) else: nt
    return constructValue(r, jsObj(fnObj.boundTarget), merged, nextNt)
  of okNativeFunc:
    if not fnObj.isConstructor:
      r.raiseTypeError(fnObj.nativeName & " is not a constructor")
    let protoVal = getProp(r, fnObj, "prototype")
    let inst = newJsObject(r, if protoVal.isObject(): protoVal.objVal else: r.objectProto)
    let res = fnObj.nativeFn(r, jsObj(inst), args)
    if res.isObject(): return res
    return jsObj(inst)
  of okFunction:
    if not fnObj.isConstructor:
      r.raiseTypeError(fnObj.fnTmpl.name & " is not a constructor")
    let protoVal = getProp(r, if nt.isObject(): nt.objVal else: fnObj, "prototype")
    let inst = newJsObject(r, if protoVal.isObject(): protoVal.objVal else: r.objectProto)
    # Run instance field initializer for base class before constructor body
    if not fnObj.fnTmpl.isDerivedCtor and "__nimojs_initFields__" in fnObj.props:
      let initFn = fnObj.props["__nimojs_initFields__"].value
      if initFn.isCallable():
        discard callValue(r, initFn, jsObj(inst), [])
    let frame = makeCallFrame(r, fnObj, jsObj(inst), nt, args, isConstruct = true)
    r.frames.add(frame)
    try:
      let res = runFrame(r, frame)
      closeUpvalues(frame, 0)
      discard r.frames.pop()
      if res.val.isObject(): return res.val
      return frame.thisVal
    except CatchableError:
      closeUpvalues(frame, 0)
      discard r.frames.pop()
      raise
  else:
    r.raiseTypeError("Value is not a constructor")

# ---------------------------------------------------------------------------
# Binary / Arithmetic helpers
# ---------------------------------------------------------------------------

proc jsAdd(r: Realm, a, b: JsValue): JsValue =
  let pa = if a.isObject(): jsToPrimitive(r, a) else: a
  let pb = if b.isObject(): jsToPrimitive(r, b) else: b
  if pa.kind == vkString or pb.kind == vkString:
    let s = jsToString(r, pa) & jsToString(r, pb)
    r.chargeMem(int64(s.len))
    return jsStr(s)
  if pa.kind == vkBigInt and pb.kind == vkBigInt:
    return jsBigInt(pa.bigVal + pb.bigVal)
  if pa.kind == vkBigInt or pb.kind == vkBigInt:
    r.raiseTypeError("Cannot mix BigInt and other types, use explicit conversions")
  jsNum(jsToNumber(r, pa) + jsToNumber(r, pb))

proc jsRelationalLt(r: Realm, a, b: JsValue): int =
  ## Returns 1 if a < b, 0 if false, -1 if undefined (NaN)
  let pa = if a.isObject(): jsToPrimitive(r, a, "number") else: a
  let pb = if b.isObject(): jsToPrimitive(r, b, "number") else: b
  if pa.kind == vkString and pb.kind == vkString:
    return if pa.strVal < pb.strVal: 1 else: 0
  if pa.kind == vkBigInt and pb.kind == vkBigInt:
    return if pa.bigVal < pb.bigVal: 1 else: 0
  if pa.kind == vkBigInt and pb.kind == vkNumber:
    if isNaN(pb.numVal): return -1
    if pb.numVal == Inf: return 1
    if pb.numVal == NegInf: return 0
    return if pa.bigVal.toFloat64() < pb.numVal: 1 else: 0
  if pa.kind == vkNumber and pb.kind == vkBigInt:
    if isNaN(pa.numVal): return -1
    if pa.numVal == NegInf: return 1
    if pa.numVal == Inf: return 0
    return if pa.numVal < pb.bigVal.toFloat64(): 1 else: 0
  let na = jsToNumber(r, pa)
  let nb = jsToNumber(r, pb)
  if isNaN(na) or isNaN(nb): return -1
  if na < nb: 1 else: 0

proc jsInstanceof(r: Realm, lhs, rhs: JsValue): bool =
  if not rhs.isObject():
    r.raiseTypeError("Right-hand side of 'instanceof' is not an object")
  if r.symHasInstance != nil:
    let hi = getSymProp(r, rhs.objVal, r.symHasInstance)
    if hi.isCallable():
      return jsToBoolean(callValue(r, hi, rhs, [lhs]))
  if not rhs.isCallable():
    r.raiseTypeError("Right-hand side of 'instanceof' is not callable")
  if not lhs.isObject(): return false
  let targetProto = getProp(r, rhs.objVal, "prototype")
  if not targetProto.isObject():
    r.raiseTypeError("Function has non-object prototype in instanceof check")
  var cur = lhs.objVal.proto
  var hops = 0
  while cur != nil and hops < 128:
    inc hops
    if cur == targetProto.objVal: return true
    cur = cur.proto
  false

# ---------------------------------------------------------------------------
# Main Register Bytecode Interpreter Loop
# ---------------------------------------------------------------------------

proc runFrame*(r: Realm, frame: CallFrame, resumeVal: JsValue = jsUndef(), resumeThrow = false, resumeReturn = false): tuple[done: bool, val: JsValue, yielded: bool, awaited: bool] =
  let tmpl = frame.tmpl
  let code = tmpl.code
  let consts = tmpl.consts
  let strict = tmpl.isStrict

  # Handle resumption from yield / await
  if frame.pc > 0:
    if resumeThrow:
      let ex = newJsException(r, resumeVal)
      # Dispatch into exception handler below
      var handled = false
      while frame.tryStack.len > 0:
        var tf = addr frame.tryStack[^1]
        let h = tmpl.handlers[tf.handlerIdx]
        if not tf.inCatch and not tf.inFinally and h.catchPC >= 0:
          tf.inCatch = true
          frame.regs[h.catchReg] = ex.thrown
          frame.pc = h.catchPC
          handled = true
          break
        elif not tf.inFinally and h.finallyPC >= 0:
          tf.inFinally = true
          tf.hasPendingThrow = true
          tf.pendingThrow = ex.thrown
          frame.pc = h.finallyPC
          handled = true
          break
        else:
          discard frame.tryStack.pop()
      if not handled:
        raise ex
    elif resumeReturn:
      return (true, resumeVal, false, false)
    else:
      if frame.awaitDstReg >= 0:
        frame.regs[frame.awaitDstReg] = resumeVal
        frame.awaitDstReg = -1
      elif frame.yieldDstReg >= 0:
        frame.regs[frame.yieldDstReg] = resumeVal
        frame.yieldDstReg = -1

  while int(frame.pc) < code.len:
    let inst = code[frame.pc]
    inc frame.pc
    inc r.stats.instructions
    if (r.stats.instructions and 4095) == 0:
      r.checkInterrupt()

    try:
      case inst.op
      of opNop, opDebugger:
        discard
      of opLoadUndef:
        frame.regs[inst.a] = jsUndef()
      of opLoadNull:
        frame.regs[inst.a] = jsNull()
      of opLoadTrue:
        frame.regs[inst.a] = jsBool(true)
      of opLoadFalse:
        frame.regs[inst.a] = jsBool(false)
      of opLoadInt:
        frame.regs[inst.a] = jsNum(float64(inst.b))
      of opLoadConst:
        let cv = consts[inst.b]
        case cv.kind
        of ckNumber: frame.regs[inst.a] = jsNum(cv.numVal)
        of ckString: frame.regs[inst.a] = jsStr(cv.strVal)
        of ckBigInt:
          let (_, bi) = parseBigInt(cv.bigIntStr)
          frame.regs[inst.a] = jsBigInt(bi)
        of ckFunc:
          frame.regs[inst.a] = jsObj(newClosureObj(r, cv.fnVal, frame))
        of ckRegex:
          let reObj = newJsObject(r, r.regexpProto, okRegExp)
          reObj.re = compileRegExp(cv.pattern, cv.flags)
          reObj.defineValue("lastIndex", jsInt(0), writable = true, enumerable = false, configurable = false)
          frame.regs[inst.a] = jsObj(reObj)
      of opMove:
        frame.regs[inst.a] = frame.regs[inst.b]
      of opLoadThis:
        frame.regs[inst.a] = frame.thisVal
      of opLoadNewTarget:
        frame.regs[inst.a] = frame.newTarget
      of opLoadImportMeta:
        if frame.modInst != nil:
          if frame.modInst.importMetaObj == nil:
            frame.modInst.importMetaObj = newJsObject(r, nil)
            frame.modInst.importMetaObj.defineValue("url", jsStr(frame.modInst.tmpl.file), enumerable = true)
            if r.importMetaInit != nil:
              r.importMetaInit(frame.modInst.tmpl.file, frame.modInst.importMetaObj)
          frame.regs[inst.a] = jsObj(frame.modInst.importMetaObj)
        else:
          frame.regs[inst.a] = jsObj(newJsObject(r, nil))
      of opLoadArguments:
        let argsObj = newJsObject(r, r.objectProto, okArguments)
        argsObj.elements = frame.args
        frame.regs[inst.a] = jsObj(argsObj)

      of opClosure:
        let childTmpl = consts[inst.b].fnVal
        frame.regs[inst.a] = jsObj(newClosureObj(r, childTmpl, frame))
      of opGetUpval:
        let uv = frame.fn.upvalues[inst.b]
        let v = readUpvalue(uv)
        if v.kind == vkHole:
          r.raiseReferenceError("Cannot access variable before initialization")
        frame.regs[inst.a] = v
      of opSetUpval:
        let uv = frame.fn.upvalues[inst.b]
        if uv.isConst:
          r.raiseTypeError("Assignment to constant variable.")
        writeUpvalue(uv, frame.regs[inst.a])
      of opInitUpval:
        let uv = frame.fn.upvalues[inst.b]
        writeUpvalue(uv, frame.regs[inst.a])
      of opCloseUpvals:
        closeUpvalues(frame, inst.a)
      of opCheckTdz:
        if frame.regs[inst.a].kind == vkHole:
          r.raiseReferenceError("Cannot access variable before initialization")

      of opGetGlobal:
        let name = consts[inst.b].strVal
        var found = false
        for i in countdown(frame.withStack.high, 0):
          if hasProp(r, frame.withStack[i], name):
            frame.regs[inst.a] = getProp(r, frame.withStack[i], name)
            found = true
            break
        if not found:
          if name in r.globalLex:
            let entry = r.globalLex[name]
            if not entry.initialized:
              r.raiseReferenceError("Cannot access '" & name & "' before initialization")
            frame.regs[inst.a] = entry.val
          elif hasProp(r, r.globalObj, name):
            frame.regs[inst.a] = getProp(r, r.globalObj, name)
          else:
            r.raiseReferenceError(name & " is not defined")
      of opSetGlobal:
        let name = consts[inst.b].strVal
        let val = frame.regs[inst.a]
        var handled = false
        for i in countdown(frame.withStack.high, 0):
          if hasProp(r, frame.withStack[i], name):
            discard setProp(r, frame.withStack[i], name, val, strict)
            handled = true
            break
        if not handled:
          if name in r.globalLex:
            var entry = r.globalLex[name]
            if not entry.initialized:
              r.raiseReferenceError("Cannot access '" & name & "' before initialization")
            if entry.isConst:
              r.raiseTypeError("Assignment to constant variable.")
            entry.val = val
            r.globalLex[name] = entry
          elif strict and not hasProp(r, r.globalObj, name):
            r.raiseReferenceError(name & " is not defined")
          else:
            discard setProp(r, r.globalObj, name, val, strict)
      of opTypeofGlobal:
        let name = consts[inst.b].strVal
        var val = jsUndef()
        var found = false
        for i in countdown(frame.withStack.high, 0):
          if hasProp(r, frame.withStack[i], name):
            val = getProp(r, frame.withStack[i], name)
            found = true
            break
        if not found:
          if name in r.globalLex:
            let entry = r.globalLex[name]
            if not entry.initialized:
              r.raiseReferenceError("Cannot access '" & name & "' before initialization")
            val = entry.val
          elif hasProp(r, r.globalObj, name):
            val = getProp(r, r.globalObj, name)
        frame.regs[inst.a] = jsStr(jsTypeof(val))
      of opDeleteGlobal:
        let name = consts[inst.b].strVal
        if name in r.globalLex:
          frame.regs[inst.a] = jsBool(false)
        else:
          frame.regs[inst.a] = jsBool(deleteProp(r, r.globalObj, name, strict))
      of opDeclGlobalVar:
        let name = consts[inst.a].strVal
        if name notin r.globalObj.props:
          r.globalObj.props[name] = JsProperty(value: jsUndef(), writable: true, enumerable: true, configurable: false)
      of opDeclGlobalLex:
        let name = consts[inst.a].strVal
        if name in r.globalLex:
          r.raiseSyntaxError("Identifier '" & name & "' has already been declared")
        r.globalLex[name] = (jsUndef(), inst.b != 0, false)
      of opInitGlobalLex:
        let name = consts[inst.a].strVal
        if name in r.globalLex:
          var e = r.globalLex[name]
          e.val = frame.regs[inst.b]
          e.initialized = true
          r.globalLex[name] = e
      of opPushWith:
        let v = frame.regs[inst.a]
        if not v.isObject():
          r.raiseTypeError("Cannot convert undefined or null to object")
        frame.withStack.add(v.objVal)
      of opPopWith:
        if frame.withStack.len > 0:
          discard frame.withStack.pop()

      of opNewObject:
        frame.regs[inst.a] = jsObj(newJsObject(r))
      of opNewArray:
        frame.regs[inst.a] = jsObj(newJsArray(r))
      of opGetProp:
        frame.regs[inst.a] = getValueKey(r, frame.regs[inst.b], frame.regs[inst.c])
      of opSetProp:
        setValueKey(r, frame.regs[inst.a], frame.regs[inst.b], frame.regs[inst.c], strict)
      of opGetPropName:
        frame.regs[inst.a] = getValueProp(r, frame.regs[inst.b], consts[inst.c].strVal)
      of opSetPropName:
        let objVal = frame.regs[inst.a]
        let key = consts[inst.b].strVal
        if objVal.isNullish():
          r.raiseTypeError("Cannot set properties of " & (if objVal.kind == vkNull: "null" else: "undefined") & " (setting '" & key & "')")
        if objVal.isObject():
          discard setProp(r, objVal.objVal, key, frame.regs[inst.c], strict)
        elif strict:
          r.raiseTypeError("Cannot create property '" & key & "' on primitive value")
      of opDelProp:
        let objVal = frame.regs[inst.b]
        if objVal.isNullish():
          r.raiseTypeError("Cannot convert undefined or null to object")
        if objVal.isObject():
          let k = jsToString(r, frame.regs[inst.c])
          frame.regs[inst.a] = jsBool(deleteProp(r, objVal.objVal, k, strict))
        else:
          frame.regs[inst.a] = jsBool(true)
      of opDefineProp:
        let obj = frame.regs[inst.a].objVal
        let keyVal = frame.regs[inst.b]
        if keyVal.kind == vkSymbol:
          obj.symProps[keyVal.symVal.id] = JsProperty(value: frame.regs[inst.c], writable: true, enumerable: true, configurable: true)
        else:
          let k = jsToString(r, keyVal)
          obj.props[k] = JsProperty(value: frame.regs[inst.c], writable: true, enumerable: true, configurable: true)
      of opDefinePropName:
        let obj = frame.regs[inst.a].objVal
        let k = consts[inst.b].strVal
        obj.props[k] = JsProperty(value: frame.regs[inst.c], writable: true, enumerable: true, configurable: true)
      of opDefineGetter:
        let obj = frame.regs[inst.a].objVal
        let k = jsToString(r, frame.regs[inst.b])
        let existing = if k in obj.props and obj.props[k].isAccessor: obj.props[k].setter else: nil
        obj.props[k] = JsProperty(getter: frame.regs[inst.c].objVal, setter: existing, isAccessor: true, enumerable: true, configurable: true)
      of opDefineSetter:
        let obj = frame.regs[inst.a].objVal
        let k = jsToString(r, frame.regs[inst.b])
        let existing = if k in obj.props and obj.props[k].isAccessor: obj.props[k].getter else: nil
        obj.props[k] = JsProperty(getter: existing, setter: frame.regs[inst.c].objVal, isAccessor: true, enumerable: true, configurable: true)
      of opSpreadObject:
        let dstObj = frame.regs[inst.a].objVal
        let srcVal = frame.regs[inst.b]
        if srcVal.isObject():
          for k in ownEnumerableKeys(srcVal.objVal):
            dstObj.props[k] = JsProperty(value: getProp(r, srcVal.objVal, k), writable: true, enumerable: true, configurable: true)
      of opArrayPush:
        let arr = frame.regs[inst.a].objVal
        arr.elements.add(frame.regs[inst.b])
      of opArrayPushSpread:
        let arr = frame.regs[inst.a].objVal
        let it = getIterator(r, frame.regs[inst.b])
        while true:
          let (v, done) = iteratorNext(r, it)
          if done: break
          arr.elements.add(v)
      of opArrayHole:
        let arr = frame.regs[inst.a].objVal
        arr.elements.add(jsHole())
      of opGetPrivate:
        let objVal = frame.regs[inst.b]
        let name = consts[inst.c].strVal
        if not objVal.isObject():
          r.raiseTypeError("Cannot read private member #" & name & " from non-object")
        var cur = objVal.objVal
        var found = false
        while cur != nil:
          if name in cur.privateFields:
            frame.regs[inst.a] = cur.privateFields[name]
            found = true
            break
          cur = cur.proto
        if not found:
          r.raiseTypeError("Cannot read private member #" & name & " from an object whose class did not declare it")
      of opSetPrivate:
        let objVal = frame.regs[inst.a]
        let name = consts[inst.b].strVal
        if not objVal.isObject():
          r.raiseTypeError("Cannot write private member #" & name & " to non-object")
        if name notin objVal.objVal.privateFields:
          r.raiseTypeError("Cannot write private member #" & name & " to an object whose class did not declare it")
        objVal.objVal.privateFields[name] = frame.regs[inst.c]
      of opHasPrivate:
        let objVal = frame.regs[inst.b]
        let name = consts[inst.c].strVal
        if not objVal.isObject():
          r.raiseTypeError("Cannot use 'in' operator to search for #" & name & " in non-object")
        var cur = objVal.objVal
        var found = false
        while cur != nil:
          if name in cur.privateFields:
            found = true
            break
          cur = cur.proto
        frame.regs[inst.a] = jsBool(found)
      of opNewRegExp:
        let cv = consts[inst.b]
        let reObj = newJsObject(r, r.regexpProto, okRegExp)
        try:
          reObj.re = compileRegExp(cv.pattern, cv.flags)
        except ValueError as e:
          r.raiseSyntaxError(e.msg)
        reObj.defineValue("lastIndex", jsInt(0), writable = true, enumerable = false, configurable = false)
        frame.regs[inst.a] = jsObj(reObj)

      of opAdd:
        frame.regs[inst.a] = jsAdd(r, frame.regs[inst.b], frame.regs[inst.c])
      of opSub:
        let lb = frame.regs[inst.b]; let rc = frame.regs[inst.c]
        if lb.kind == vkBigInt and rc.kind == vkBigInt:
          frame.regs[inst.a] = jsBigInt(lb.bigVal - rc.bigVal)
        else:
          frame.regs[inst.a] = jsNum(jsToNumber(r, lb) - jsToNumber(r, rc))
      of opMul:
        let lb = frame.regs[inst.b]; let rc = frame.regs[inst.c]
        if lb.kind == vkBigInt and rc.kind == vkBigInt:
          frame.regs[inst.a] = jsBigInt(lb.bigVal * rc.bigVal)
        else:
          frame.regs[inst.a] = jsNum(jsToNumber(r, lb) * jsToNumber(r, rc))
      of opDiv:
        let lb = frame.regs[inst.b]; let rc = frame.regs[inst.c]
        if lb.kind == vkBigInt and rc.kind == vkBigInt:
          if rc.bigVal.isZero(): r.raiseRangeError("Division by zero")
          frame.regs[inst.a] = jsBigInt(lb.bigVal div rc.bigVal)
        else:
          frame.regs[inst.a] = jsNum(jsToNumber(r, lb) / jsToNumber(r, rc))
      of opMod:
        let lb = frame.regs[inst.b]; let rc = frame.regs[inst.c]
        if lb.kind == vkBigInt and rc.kind == vkBigInt:
          if rc.bigVal.isZero(): r.raiseRangeError("Division by zero")
          frame.regs[inst.a] = jsBigInt(lb.bigVal mod rc.bigVal)
        else:
          let a = jsToNumber(r, lb); let b = jsToNumber(r, rc)
          frame.regs[inst.a] = jsNum(if b == 0.0 or isNaN(a) or isNaN(b) or abs(a) == Inf: NaN else: a mod b)
      of opPow:
        let lb = frame.regs[inst.b]; let rc = frame.regs[inst.c]
        if lb.kind == vkBigInt and rc.kind == vkBigInt:
          if rc.bigVal.neg: r.raiseRangeError("Exponent must be positive")
          frame.regs[inst.a] = jsBigInt(pow(lb.bigVal, rc.bigVal))
        else:
          frame.regs[inst.a] = jsNum(pow(jsToNumber(r, lb), jsToNumber(r, rc)))
      of opNeg:
        let v = frame.regs[inst.b]
        if v.kind == vkBigInt: frame.regs[inst.a] = jsBigInt(v.bigVal.neg())
        else: frame.regs[inst.a] = jsNum(-jsToNumber(r, v))
      of opPos:
        frame.regs[inst.a] = jsNum(jsToNumber(r, frame.regs[inst.b]))
      of opBitNot:
        let v = frame.regs[inst.b]
        if v.kind == vkBigInt: frame.regs[inst.a] = jsBigInt(v.bigVal.bitNot())
        else: frame.regs[inst.a] = jsInt(int64(not jsToInt32(r, v)))
      of opNot:
        frame.regs[inst.a] = jsBool(not jsToBoolean(frame.regs[inst.b]))
      of opTypeof:
        frame.regs[inst.a] = jsStr(jsTypeof(frame.regs[inst.b]))
      of opBitAnd:
        let lb = frame.regs[inst.b]; let rc = frame.regs[inst.c]
        if lb.kind == vkBigInt and rc.kind == vkBigInt: frame.regs[inst.a] = jsBigInt(bitAnd(lb.bigVal, rc.bigVal))
        else: frame.regs[inst.a] = jsInt(int64(jsToInt32(r, lb) and jsToInt32(r, rc)))
      of opBitOr:
        let lb = frame.regs[inst.b]; let rc = frame.regs[inst.c]
        if lb.kind == vkBigInt and rc.kind == vkBigInt: frame.regs[inst.a] = jsBigInt(bitOr(lb.bigVal, rc.bigVal))
        else: frame.regs[inst.a] = jsInt(int64(jsToInt32(r, lb) or jsToInt32(r, rc)))
      of opBitXor:
        let lb = frame.regs[inst.b]; let rc = frame.regs[inst.c]
        if lb.kind == vkBigInt and rc.kind == vkBigInt: frame.regs[inst.a] = jsBigInt(bitXor(lb.bigVal, rc.bigVal))
        else: frame.regs[inst.a] = jsInt(int64(jsToInt32(r, lb) xor jsToInt32(r, rc)))
      of opShl:
        let lb = frame.regs[inst.b]; let rc = frame.regs[inst.c]
        if lb.kind == vkBigInt and rc.kind == vkBigInt: frame.regs[inst.a] = jsBigInt(bitShl(lb.bigVal, int(rc.bigVal.toInt64())))
        else: frame.regs[inst.a] = jsInt(int64(jsToInt32(r, lb) shl (jsToUint32(r, rc) and 0x1F'u32)))
      of opShr:
        let lb = frame.regs[inst.b]; let rc = frame.regs[inst.c]
        if lb.kind == vkBigInt and rc.kind == vkBigInt: frame.regs[inst.a] = jsBigInt(bitShr(lb.bigVal, int(rc.bigVal.toInt64())))
        else: frame.regs[inst.a] = jsInt(int64(ashr(jsToInt32(r, lb), int(jsToUint32(r, rc) and 0x1F'u32))))
      of opUShr:
        frame.regs[inst.a] = jsInt(int64(jsToUint32(r, frame.regs[inst.b]) shr (jsToUint32(r, frame.regs[inst.c]) and 0x1F'u32)))
      of opEq:
        frame.regs[inst.a] = jsBool(abstractEqual(r, frame.regs[inst.b], frame.regs[inst.c]))
      of opNeq:
        frame.regs[inst.a] = jsBool(not abstractEqual(r, frame.regs[inst.b], frame.regs[inst.c]))
      of opStrictEq:
        frame.regs[inst.a] = jsBool(strictEqual(frame.regs[inst.b], frame.regs[inst.c]))
      of opStrictNeq:
        frame.regs[inst.a] = jsBool(not strictEqual(frame.regs[inst.b], frame.regs[inst.c]))
      of opLt:
        frame.regs[inst.a] = jsBool(jsRelationalLt(r, frame.regs[inst.b], frame.regs[inst.c]) == 1)
      of opLe:
        frame.regs[inst.a] = jsBool(jsRelationalLt(r, frame.regs[inst.c], frame.regs[inst.b]) == 0)
      of opGt:
        frame.regs[inst.a] = jsBool(jsRelationalLt(r, frame.regs[inst.c], frame.regs[inst.b]) == 1)
      of opGe:
        frame.regs[inst.a] = jsBool(jsRelationalLt(r, frame.regs[inst.b], frame.regs[inst.c]) == 0)
      of opIn:
        let rhs = frame.regs[inst.c]
        if not rhs.isObject():
          r.raiseTypeError("Cannot use 'in' operator to search in non-object")
        let keyVal = frame.regs[inst.b]
        if keyVal.kind == vkSymbol:
          frame.regs[inst.a] = jsBool(keyVal.symVal.id in rhs.objVal.symProps)
        else:
          frame.regs[inst.a] = jsBool(hasProp(r, rhs.objVal, jsToString(r, keyVal)))
      of opInstanceof:
        frame.regs[inst.a] = jsBool(jsInstanceof(r, frame.regs[inst.b], frame.regs[inst.c]))
      of opToNumber:
        let v = frame.regs[inst.b]
        if v.kind == vkBigInt: frame.regs[inst.a] = v
        else: frame.regs[inst.a] = jsNum(jsToNumber(r, v))
      of opInc:
        let v = frame.regs[inst.b]
        if v.kind == vkBigInt: frame.regs[inst.a] = jsBigInt(v.bigVal + bigFromInt64(1))
        else: frame.regs[inst.a] = jsNum(v.numVal + 1.0)
      of opDec:
        let v = frame.regs[inst.b]
        if v.kind == vkBigInt: frame.regs[inst.a] = jsBigInt(v.bigVal - bigFromInt64(1))
        else: frame.regs[inst.a] = jsNum(v.numVal - 1.0)

      of opJump:
        if inst.a <= frame.pc: r.checkInterrupt()
        frame.pc = inst.a
      of opJumpIfFalse:
        if not jsToBoolean(frame.regs[inst.a]):
          if inst.b <= frame.pc: r.checkInterrupt()
          frame.pc = inst.b
      of opJumpIfTrue:
        if jsToBoolean(frame.regs[inst.a]):
          if inst.b <= frame.pc: r.checkInterrupt()
          frame.pc = inst.b
      of opJumpIfNullish:
        if frame.regs[inst.a].isNullish():
          frame.pc = inst.b
      of opJumpIfNotNullish:
        if not frame.regs[inst.a].isNullish():
          frame.pc = inst.b
      of opJumpIfUndef:
        if frame.regs[inst.a].kind == vkUndefined:
          frame.pc = inst.b

      of opReturn:
        let retVal = frame.regs[inst.a]
        # Check if we are inside a try block with a finally clause!
        var jumpedToFinally = false
        for i in countdown(frame.tryStack.high, 0):
          var tf = addr frame.tryStack[i]
          let h = tmpl.handlers[tf.handlerIdx]
          if not tf.inFinally and h.finallyPC >= 0:
            tf.inFinally = true
            tf.hasPendingReturn = true
            tf.pendingReturn = retVal
            frame.tryStack.setLen(i + 1)
            frame.pc = h.finallyPC
            jumpedToFinally = true
            break
        if not jumpedToFinally:
          return (true, retVal, false, false)

      of opThrow:
        raise newJsException(r, frame.regs[inst.a])

      of opEnterTry:
        frame.tryStack.add(TryFrame(handlerIdx: inst.a))
      of opLeaveTry:
        if frame.tryStack.len > 0:
          let tf = frame.tryStack[^1]
          let h = tmpl.handlers[tf.handlerIdx]
          if h.finallyPC < 0:
            discard frame.tryStack.pop()
      of opSetPending:
        discard
      of opEndFinally:
        if frame.tryStack.len > 0:
          let tf = frame.tryStack.pop()
          if tf.hasPendingThrow:
            raise newJsException(r, tf.pendingThrow)
          if tf.hasPendingReturn:
            return (true, tf.pendingReturn, false, false)

      of opCall:
        let callee = frame.regs[inst.b]
        var args = newSeq[JsValue](inst.c)
        for i in 0..<inst.c:
          args[i] = frame.regs[inst.b + 1 + i]
        frame.regs[inst.a] = callValue(r, callee, jsUndef(), args)
      of opCallMethod:
        let thisV = frame.regs[inst.b]
        let callee = frame.regs[inst.b + 1]
        var args = newSeq[JsValue](inst.c)
        for i in 0..<inst.c:
          args[i] = frame.regs[inst.b + 2 + i]
        frame.regs[inst.a] = callValue(r, callee, thisV, args)
      of opCallSpread:
        let callee = frame.regs[inst.b]
        let thisV = frame.regs[inst.c]
        let argsArr = frame.regs[inst.a]
        let args = if argsArr.isObject() and argsArr.objVal.kind == okArray: argsArr.objVal.elements else: @[]
        frame.regs[inst.a] = callValue(r, callee, thisV, args)
      of opNew:
        let callee = frame.regs[inst.b]
        var args = newSeq[JsValue](inst.c)
        for i in 0..<inst.c:
          args[i] = frame.regs[inst.b + 1 + i]
        frame.regs[inst.a] = constructValue(r, callee, args)
      of opNewSpread:
        let callee = frame.regs[inst.b]
        let argsArr = frame.regs[inst.c]
        let args = if argsArr.isObject() and argsArr.objVal.kind == okArray: argsArr.objVal.elements else: @[]
        frame.regs[inst.a] = constructValue(r, callee, args)
      of opDirectEval:
        let arg = frame.regs[inst.b]
        if arg.kind != vkString:
          frame.regs[inst.a] = arg
        elif r.evalSourceFn != nil:
          frame.regs[inst.a] = r.evalSourceFn(r, arg.strVal, strict, true)
        else:
          r.raiseEvalError("eval is not available")
      of opImportDyn:
        let spec = jsToString(r, frame.regs[inst.b])
        let p = newPromiseObj(r)
        if r.importResolve == nil:
          let err = newJsError(r, "TypeError", "Dynamic import is not configured: " & spec)
          settlePromise(r, p, jsObj(err), isReject = true)
        else:
          try:
            let refName = if frame.tmpl != nil: frame.tmpl.file else: ""
            let depTmpl = r.importResolve(refName, spec)
            if depTmpl == nil:
              let err = newJsError(r, "Error", "Cannot resolve module \"" & spec & "\"")
              settlePromise(r, p, jsObj(err), isReject = true)
            else:
              # Forward to module evaluator (defined below)
              if depTmpl.file in r.moduleCache:
                let instMod = r.moduleCache[depTmpl.file]
                settlePromise(r, p, jsObj(instMod.namespaceObj), isReject = false)
              else:
                let instMod = instantiateModule(r, depTmpl, r.importResolve)
                evaluateModule(r, instMod)
                settlePromise(r, p, jsObj(instMod.namespaceObj), isReject = false)
          except CatchableError as e:
            let err = newJsError(r, "Error", e.msg)
            settlePromise(r, p, jsObj(err), isReject = true)
        frame.regs[inst.a] = jsObj(p)

      of opMakeClass:
        let ctorObj = frame.regs[inst.a].objVal
        let superVal = frame.regs[inst.b]
        ctorObj.isClassCtor = true
        ctorObj.isConstructor = true
        if superVal.isObject():
          ctorObj.proto = superVal.objVal
          let superProto = getProp(r, superVal.objVal, "prototype")
          let ctorProto = getProp(r, ctorObj, "prototype")
          if ctorProto.isObject() and superProto.isObject():
            ctorProto.objVal.proto = superProto.objVal
      of opSuperCall:
        let superCtor = frame.fn.proto
        var args = newSeq[JsValue](inst.c)
        for i in 0..<inst.c:
          args[i] = frame.regs[inst.b + i]
        let instObj = constructValue(r, jsObj(superCtor), args, frame.newTarget)
        frame.thisVal = instObj
        frame.superCalled = true
        # Run derived class instance field initializer if any
        if "__nimojs_initFields__" in frame.fn.props:
          let initFn = frame.fn.props["__nimojs_initFields__"].value
          if initFn.isCallable():
            discard callValue(r, initFn, instObj, [])
        frame.regs[inst.a] = instObj
      of opSuperCallSpread:
        let superCtor = frame.fn.proto
        let argsArr = frame.regs[inst.b]
        let args = if argsArr.isObject() and argsArr.objVal.kind == okArray: argsArr.objVal.elements else: @[]
        let instObj = constructValue(r, jsObj(superCtor), args, frame.newTarget)
        frame.thisVal = instObj
        frame.superCalled = true
        if "__nimojs_initFields__" in frame.fn.props:
          let initFn = frame.fn.props["__nimojs_initFields__"].value
          if initFn.isCallable():
            discard callValue(r, initFn, instObj, [])
        frame.regs[inst.a] = instObj
      of opGetSuperProp:
        let key = jsToString(r, frame.regs[inst.b])
        let baseProto =
          if frame.fn != nil and frame.fn.homeObject != nil and frame.fn.homeObject.proto != nil:
            frame.fn.homeObject.proto
          elif frame.thisVal.isObject() and frame.thisVal.objVal.proto != nil:
            frame.thisVal.objVal.proto.proto
          else: nil
        frame.regs[inst.a] = getProp(r, baseProto, key, frame.thisVal)
      of opSetSuperProp:
        let key = jsToString(r, frame.regs[inst.a])
        if frame.thisVal.isObject():
          discard setProp(r, frame.thisVal.objVal, key, frame.regs[inst.b], strict)
      of opDefineClassMethod:
        let target = frame.regs[inst.a].objVal
        let keyVal = frame.regs[inst.b]
        let fnVal = frame.regs[inst.c]
        if fnVal.isObject():
          fnVal.objVal.homeObject = target
          fnVal.objVal.isConstructor = false
        if keyVal.kind == vkSymbol:
          target.symProps[keyVal.symVal.id] = JsProperty(value: fnVal, writable: true, enumerable: false, configurable: true)
        else:
          target.props[jsToString(r, keyVal)] = JsProperty(value: fnVal, writable: true, enumerable: false, configurable: true)
      of opDefineClassGetter:
        let target = frame.regs[inst.a].objVal
        let k = jsToString(r, frame.regs[inst.b])
        let fnObj = frame.regs[inst.c].objVal
        fnObj.homeObject = target
        let existing = if k in target.props and target.props[k].isAccessor: target.props[k].setter else: nil
        target.props[k] = JsProperty(getter: fnObj, setter: existing, isAccessor: true, enumerable: false, configurable: true)
      of opDefineClassSetter:
        let target = frame.regs[inst.a].objVal
        let k = jsToString(r, frame.regs[inst.b])
        let fnObj = frame.regs[inst.c].objVal
        fnObj.homeObject = target
        let existing = if k in target.props and target.props[k].isAccessor: target.props[k].getter else: nil
        target.props[k] = JsProperty(getter: existing, setter: fnObj, isAccessor: true, enumerable: false, configurable: true)
      of opInitField:
        let target = frame.regs[inst.a].objVal
        let keyVal = frame.regs[inst.b]
        if keyVal.kind == vkSymbol:
          target.symProps[keyVal.symVal.id] = JsProperty(value: frame.regs[inst.c], writable: true, enumerable: true, configurable: true)
        else:
          target.props[jsToString(r, keyVal)] = JsProperty(value: frame.regs[inst.c], writable: true, enumerable: true, configurable: true)
      of opInitPrivateField:
        let target = frame.regs[inst.a].objVal
        let name = consts[inst.b].strVal
        target.privateFields[name] = frame.regs[inst.c]

      of opGetIter:
        frame.regs[inst.a] = jsObj(getIterator(r, frame.regs[inst.b], isAsync = false))
      of opGetAsyncIter:
        frame.regs[inst.a] = jsObj(getIterator(r, frame.regs[inst.b], isAsync = true))
      of opIterNext:
        let (v, done) = iteratorNext(r, frame.regs[inst.b].objVal)
        frame.regs[inst.a] = v
        frame.regs[inst.c] = jsBool(done)
      of opIterClose:
        if frame.regs[inst.a].isObject():
          let retFn = getProp(r, frame.regs[inst.a].objVal, "return")
          if retFn.isCallable():
            discard callValue(r, retFn, frame.regs[inst.a], [])
      of opForInKeys:
        let v = frame.regs[inst.b]
        var keys: seq[JsValue] = @[]
        if v.isObject():
          for k in allEnumerableKeys(v.objVal):
            keys.add(jsStr(k))
        elif v.kind == vkString:
          for i in 0..<v.strVal.len:
            keys.add(jsStr($i))
        frame.regs[inst.a] = jsObj(newJsArray(r, keys))
      of opArrayRest:
        let it = frame.regs[inst.b].objVal
        var elems: seq[JsValue] = @[]
        while true:
          let (v, done) = iteratorNext(r, it)
          if done: break
          elems.add(v)
        frame.regs[inst.a] = jsObj(newJsArray(r, elems))
      of opObjectRest:
        let src = frame.regs[inst.b]
        let exclArr = frame.regs[inst.c].objVal
        var excl = initHashSet[string]()
        for el in exclArr.elements:
          excl.incl(jsToString(r, el))
        let dstObj = newJsObject(r)
        if src.isObject():
          for k in ownEnumerableKeys(src.objVal):
            if k notin excl:
              dstObj.props[k] = JsProperty(value: getProp(r, src.objVal, k), writable: true, enumerable: true, configurable: true)
        frame.regs[inst.a] = jsObj(dstObj)

      of opYield:
        frame.yieldDstReg = inst.a
        return (false, frame.regs[inst.b], true, false)
      of opYieldStar:
        # Delegate yield* to sub-iterator
        let subIter = getIterator(r, frame.regs[inst.b])
        let (v, done) = iteratorNext(r, subIter)
        if not done:
          frame.yieldDstReg = inst.a
          return (false, v, true, false)
        frame.regs[inst.a] = v
      of opAwait:
        frame.awaitDstReg = inst.a
        return (false, frame.regs[inst.b], false, true)

      of opGetModuleExport:
        if frame.modInst != nil and inst.b < int32(frame.modInst.exports.len):
          frame.regs[inst.a] = frame.modInst.exports[inst.b]
        else:
          frame.regs[inst.a] = jsUndef()
      of opSetModuleExport:
        if frame.modInst != nil and inst.a < int32(frame.modInst.exports.len):
          frame.modInst.exports[inst.a] = frame.regs[inst.b]
      of opGetModuleImport:
        if frame.modInst != nil and frame.modInst.tmpl.moduleInfo != nil:
          let imp = frame.modInst.tmpl.moduleInfo.imports[inst.b]
          let dep = frame.modInst.deps[imp.requestIdx]
          if dep != nil:
            frame.regs[inst.a] = getProp(r, dep.namespaceObj, imp.importName)
          else:
            frame.regs[inst.a] = jsUndef()
      of opGetModuleNs:
        if frame.modInst != nil and inst.b < int32(frame.modInst.deps.len):
          let dep = frame.modInst.deps[inst.b]
          if dep != nil:
            frame.regs[inst.a] = jsObj(dep.namespaceObj)
          else:
            frame.regs[inst.a] = jsUndef()

    except JsException as ex:
      var handled = false
      while frame.tryStack.len > 0:
        var tf = addr frame.tryStack[^1]
        let h = tmpl.handlers[tf.handlerIdx]
        if not tf.inCatch and not tf.inFinally and h.catchPC >= 0:
          tf.inCatch = true
          frame.regs[h.catchReg] = ex.thrown
          frame.pc = h.catchPC
          handled = true
          break
        elif not tf.inFinally and h.finallyPC >= 0:
          tf.inFinally = true
          tf.hasPendingThrow = true
          tf.pendingThrow = ex.thrown
          frame.pc = h.finallyPC
          handled = true
          break
        else:
          discard frame.tryStack.pop()
      if not handled:
        raise ex

  (true, jsUndef(), false, false)

# ---------------------------------------------------------------------------
# Script & Module evaluation
# ---------------------------------------------------------------------------

proc runScript*(r: Realm, tmpl: FunctionTemplate): JsValue =
  r.checkInterrupt()
  let fnObj = newClosureObj(r, tmpl, nil)
  let frame = makeCallFrame(r, fnObj, jsObj(r.globalObj), jsUndef(), [], isConstruct = false)
  r.frames.add(frame)
  try:
    let res = runFrame(r, frame)
    closeUpvalues(frame, 0)
    discard r.frames.pop()
    r.drainMicrotasks()
    return res.val
  except CatchableError:
    closeUpvalues(frame, 0)
    discard r.frames.pop()
    raise

proc instantiateModule*(r: Realm, tmpl: FunctionTemplate, resolve: proc(refName, spec: string): FunctionTemplate): ModuleInstance =
  if tmpl.file in r.moduleCache:
    return r.moduleCache[tmpl.file]
  let mi = ModuleInstance(
    tmpl: tmpl,
    status: msLinked
  )
  let ns = newJsObject(r, nil, okModuleNs)
  ns.modInst = mi
  ns.extensible = false
  mi.namespaceObj = ns
  r.moduleCache[tmpl.file] = mi

  let info = tmpl.moduleInfo
  if info != nil:
    mi.exports = newSeq[JsValue](info.exports.len)
    for exp in info.exports:
      if exp.requestIdx < 0 and not exp.isStarAll and exp.exportName.len > 0:
        mi.exportNames[exp.exportName] = int(exp.slot)

    mi.deps = newSeq[ModuleInstance](info.requests.len)
    for i, req in info.requests:
      if resolve == nil:
        raise newResolveError(tmpl.file, int(req.line), int(req.col), req.specifier, "no module resolver configured")
      let depTmpl = resolve(tmpl.file, req.specifier)
      if depTmpl == nil:
        raise newResolveError(tmpl.file, int(req.line), int(req.col), req.specifier, "module not found")
      mi.deps[i] = instantiateModule(r, depTmpl, resolve)

    # Wire re-exports and export *
    for exp in info.exports:
      if exp.isStarAll:
        let dep = mi.deps[exp.requestIdx]
        for k in dep.exportNames.keys:
          if k != "default" and k notin mi.exportNames:
            mi.reExports[k] = (dep, k)
        for k, re in dep.reExports:
          if k != "default" and k notin mi.exportNames:
            mi.reExports[k] = re
      elif exp.requestIdx >= 0:
        let dep = mi.deps[exp.requestIdx]
        if exp.importName == "*":
          mi.exports[exp.slot] = jsObj(dep.namespaceObj)
          mi.exportNames[exp.exportName] = int(exp.slot)
        else:
          mi.reExports[exp.exportName] = (dep, exp.importName)
  mi

proc evaluateModule*(r: Realm, mi: ModuleInstance) =
  if mi.status == msEvaluated or mi.status == msEvaluating:
    return
  if mi.status == msErrored:
    raise newJsException(r, mi.evalError)

  mi.status = msEvaluating
  # Evaluate dependencies first in order
  for dep in mi.deps:
    if dep != nil:
      evaluateModule(r, dep)

  let fnObj = newClosureObj(r, mi.tmpl, nil)
  let frame = makeCallFrame(r, fnObj, jsUndef(), jsUndef(), [], isConstruct = false)
  frame.modInst = mi

  if mi.tmpl.moduleInfo != nil and mi.tmpl.moduleInfo.hasTopLevelAwait:
    let p = newPromiseObj(r)
    mi.evalPromise = p
    frame.asyncResolve = proc(v: JsValue) =
      mi.status = msEvaluated
      settlePromise(r, p, jsUndef(), false)
    frame.asyncReject = proc(v: JsValue) =
      mi.status = msErrored
      mi.hasEvalError = true
      mi.evalError = v
      settlePromise(r, p, v, true)
    driveAsyncFrame(r, frame, jsUndef(), false)
    r.drainMicrotasks()
    if p.promiseState == psRejected:
      raise newJsException(r, p.promiseResult)
    elif p.promiseState == psPending:
      raise newException(ModulePendingError, "nimojs: module evaluation still pending (top-level await)")
  else:
    r.frames.add(frame)
    try:
      discard runFrame(r, frame)
      closeUpvalues(frame, 0)
      discard r.frames.pop()
      mi.status = msEvaluated
      r.drainMicrotasks()
    except JsException as e:
      closeUpvalues(frame, 0)
      discard r.frames.pop()
      mi.status = msErrored
      mi.hasEvalError = true
      mi.evalError = e.thrown
      raise e
    except CatchableError:
      closeUpvalues(frame, 0)
      discard r.frames.pop()
      mi.status = msErrored
      raise

proc evalDynamicSource*(r: Realm, src: string, isStrict: bool, isDirect: bool): JsValue =
  if r.opts.disableDynamicCode:
    r.raiseEvalError("Dynamic code evaluation is disabled")
  let maxLen =
    if r.opts.maxDynamicSource == 0: DefaultMaxDynamicSource
    elif r.opts.maxDynamicSource < 0: high(int)
    else: r.opts.maxDynamicSource
  if src.len > maxLen:
    r.raiseRangeError("Dynamic source exceeds maximum length (" & $maxLen & " bytes)")
  let prog =
    try:
      parseScript("<eval>", src, ParseOptions(isStrict: isStrict))
    except SyntaxError as e:
      r.raiseSyntaxError(e.detail)
  let tmpl =
    try:
      compileScript(prog)
    except SyntaxError as e:
      r.raiseSyntaxError(e.detail)
  runScript(r, tmpl)
