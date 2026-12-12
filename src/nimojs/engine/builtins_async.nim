## Async, Generator, Proxy, and Reflect builtins.

import std/tables
import ./value
import ./vm

proc argAt(args: openArray[JsValue], i: int): JsValue {.inline.} =
  if i < args.len: args[i] else: jsUndef()

proc installAsyncProxyReflect*(r: Realm) =
  # Iterator.prototype
  r.iteratorProto.symProps[r.symIterator.id] = JsProperty(
    value: jsObj(newNativeFunc(r, "[Symbol.iterator]", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue = tv)),
    writable: true, enumerable: false, configurable: true
  )

  # Generator.prototype
  r.generatorProto.proto = r.iteratorProto
  r.defineMethod(r.generatorProto, "next", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okGenerator: r.raiseTypeError("Not a generator")
    stepGenerator(r, tv.objVal, argAt(a, 0))
  )
  r.defineMethod(r.generatorProto, "return", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okGenerator: r.raiseTypeError("Not a generator")
    stepGenerator(r, tv.objVal, argAt(a, 0), isReturn = true)
  )
  r.defineMethod(r.generatorProto, "throw", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okGenerator: r.raiseTypeError("Not a generator")
    stepGenerator(r, tv.objVal, argAt(a, 0), isThrow = true)
  )

  # AsyncGenerator.prototype
  r.asyncGeneratorProto.symProps[r.symAsyncIterator.id] = JsProperty(
    value: jsObj(newNativeFunc(r, "[Symbol.asyncIterator]", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue = tv)),
    writable: true, enumerable: false, configurable: true
  )
  r.defineMethod(r.asyncGeneratorProto, "next", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let p = newPromiseObj(r)
    try:
      let res = stepGenerator(r, tv.objVal, argAt(a, 0))
      settlePromise(r, p, res, false)
    except JsException as e:
      settlePromise(r, p, e.thrown, true)
    jsObj(p)
  )
  r.defineMethod(r.asyncGeneratorProto, "return", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let p = newPromiseObj(r)
    try:
      let res = stepGenerator(r, tv.objVal, argAt(a, 0), isReturn = true)
      settlePromise(r, p, res, false)
    except JsException as e:
      settlePromise(r, p, e.thrown, true)
    jsObj(p)
  )
  r.defineMethod(r.asyncGeneratorProto, "throw", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let p = newPromiseObj(r)
    try:
      let res = stepGenerator(r, tv.objVal, argAt(a, 0), isThrow = true)
      settlePromise(r, p, res, false)
    except JsException as e:
      settlePromise(r, p, e.thrown, true)
    jsObj(p)
  )

  # Promise
  let pp = r.promiseProto
  pp.symProps[r.symToStringTag.id] = JsProperty(value: jsStr("Promise"), writable: false, enumerable: false, configurable: true)
  r.defineMethod(pp, "then", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okPromise: r.raiseTypeError("Promise.prototype.then called on non-Promise")
    jsObj(promiseThen(r, tv.objVal, argAt(a, 0), argAt(a, 1)))
  )
  r.defineMethod(pp, "catch", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okPromise: r.raiseTypeError("Promise.prototype.catch called on non-Promise")
    jsObj(promiseThen(r, tv.objVal, jsUndef(), argAt(a, 0)))
  )
  r.defineMethod(pp, "finally", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okPromise: r.raiseTypeError("Promise.prototype.finally called on non-Promise")
    let cb = argAt(a, 0)
    if not cb.isCallable():
      return jsObj(promiseThen(r, tv.objVal, cb, cb))
    let onF = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let v = argAt(a2, 0)
      discard callValue(r2, cb, jsUndef(), [])
      v
    )
    let onR = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let reason = argAt(a2, 0)
      discard callValue(r2, cb, jsUndef(), [])
      raise newJsException(r2, reason)
    )
    jsObj(promiseThen(r, tv.objVal, jsObj(onF), jsObj(onR)))
  )

  let promCtor = newNativeFunc(r, "Promise", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let executor = argAt(a, 0)
    if not executor.isCallable(): r.raiseTypeError("Promise resolver is not a function")
    let p = newPromiseObj(r)
    let resFn = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      settlePromise(r2, p, argAt(a2, 0), false)
      jsUndef()
    )
    let rejFn = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      settlePromise(r2, p, argAt(a2, 0), true)
      jsUndef()
    )
    try:
      discard callValue(r, executor, jsUndef(), [jsObj(resFn), jsObj(rejFn)])
    except JsException as e:
      settlePromise(r, p, e.thrown, true)
    jsObj(p)
  , isCtor = true)
  promCtor.defineValue("prototype", jsObj(pp), writable = false)
  pp.defineValue("constructor", jsObj(promCtor))

  r.defineMethod(promCtor, "resolve", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let v = argAt(a, 0)
    if v.isObject() and v.objVal.kind == okPromise: return v
    let p = newPromiseObj(r)
    settlePromise(r, p, v, false)
    jsObj(p)
  )
  r.defineMethod(promCtor, "reject", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let p = newPromiseObj(r)
    settlePromise(r, p, argAt(a, 0), true)
    jsObj(p)
  )
  r.defineMethod(promCtor, "withResolvers", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let p = newPromiseObj(r)
    let resFn = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      settlePromise(r2, p, argAt(a2, 0), false); jsUndef()
    )
    let rejFn = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      settlePromise(r2, p, argAt(a2, 0), true); jsUndef()
    )
    let o = newJsObject(r)
    o.defineValue("promise", jsObj(p), enumerable = true)
    o.defineValue("resolve", jsObj(resFn), enumerable = true)
    o.defineValue("reject", jsObj(rejFn), enumerable = true)
    jsObj(o)
  )
  r.defineMethod(promCtor, "try", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0)
    let p = newPromiseObj(r)
    try:
      var callArgs: seq[JsValue] = @[]
      for i in 1..<a.len: callArgs.add(a[i])
      let res = callValue(r, cb, jsUndef(), callArgs)
      settlePromise(r, p, res, false)
    except JsException as e:
      settlePromise(r, p, e.thrown, true)
    jsObj(p)
  )
  r.defineMethod(promCtor, "all", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let p = newPromiseObj(r)
    let it = getIterator(r, argAt(a, 0))
    var items: seq[JsValue] = @[]
    while true:
      let (v, done) = iteratorNext(r, it)
      if done: break
      items.add(v)
    if items.len == 0:
      settlePromise(r, p, jsObj(newJsArray(r)), false)
      return jsObj(p)
    let results = newJsArray(r, newSeq[JsValue](items.len))
    type CounterRef = ref object
      remaining: int
    let ctr = CounterRef(remaining: items.len)
    proc attachAll(idx: int, item: JsValue) =
      var itemP: JsObject
      if item.isObject() and item.objVal.kind == okPromise: itemP = item.objVal
      else:
        itemP = newPromiseObj(r)
        settlePromise(r, itemP, item, false)
      let onF = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
        results.elements[idx] = argAt(a2, 0)
        dec ctr.remaining
        if ctr.remaining == 0: settlePromise(r2, p, jsObj(results), false)
        jsUndef()
      )
      let onR = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
        settlePromise(r2, p, argAt(a2, 0), true)
        jsUndef()
      )
      discard promiseThen(r, itemP, jsObj(onF), jsObj(onR))
    for i, item in items:
      attachAll(i, item)
    jsObj(p)
  )
  r.defineMethod(promCtor, "allSettled", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let p = newPromiseObj(r)
    let it = getIterator(r, argAt(a, 0))
    var items: seq[JsValue] = @[]
    while true:
      let (v, done) = iteratorNext(r, it)
      if done: break
      items.add(v)
    if items.len == 0:
      settlePromise(r, p, jsObj(newJsArray(r)), false)
      return jsObj(p)
    let results = newJsArray(r, newSeq[JsValue](items.len))
    type CounterRef = ref object
      remaining: int
    let ctr = CounterRef(remaining: items.len)
    proc attachSettled(idx: int, item: JsValue) =
      var itemP: JsObject
      if item.isObject() and item.objVal.kind == okPromise: itemP = item.objVal
      else:
        itemP = newPromiseObj(r)
        settlePromise(r, itemP, item, false)
      let onF = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
        let o = newJsObject(r2)
        o.defineValue("status", jsStr("fulfilled"), enumerable = true)
        o.defineValue("value", argAt(a2, 0), enumerable = true)
        results.elements[idx] = jsObj(o)
        dec ctr.remaining
        if ctr.remaining == 0: settlePromise(r2, p, jsObj(results), false)
        jsUndef()
      )
      let onR = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
        let o = newJsObject(r2)
        o.defineValue("status", jsStr("rejected"), enumerable = true)
        o.defineValue("reason", argAt(a2, 0), enumerable = true)
        results.elements[idx] = jsObj(o)
        dec ctr.remaining
        if ctr.remaining == 0: settlePromise(r2, p, jsObj(results), false)
        jsUndef()
      )
      discard promiseThen(r, itemP, jsObj(onF), jsObj(onR))
    for i, item in items:
      attachSettled(i, item)
    jsObj(p)
  )
  r.defineMethod(promCtor, "race", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let p = newPromiseObj(r)
    let it = getIterator(r, argAt(a, 0))
    while true:
      let (item, done) = iteratorNext(r, it)
      if done: break
      var itemP: JsObject
      if item.isObject() and item.objVal.kind == okPromise: itemP = item.objVal
      else:
        itemP = newPromiseObj(r)
        settlePromise(r, itemP, item, false)
      let onF = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
        settlePromise(r2, p, argAt(a2, 0), false); jsUndef()
      )
      let onR = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
        settlePromise(r2, p, argAt(a2, 0), true); jsUndef()
      )
      discard promiseThen(r, itemP, jsObj(onF), jsObj(onR))
    jsObj(p)
  )
  r.defineMethod(promCtor, "any", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let p = newPromiseObj(r)
    let it = getIterator(r, argAt(a, 0))
    var items: seq[JsValue] = @[]
    while true:
      let (v, done) = iteratorNext(r, it)
      if done: break
      items.add(v)
    if items.len == 0:
      let agg = newJsError(r, "AggregateError", "All promises were rejected", r.aggregateErrorProto)
      agg.defineValue("errors", jsObj(newJsArray(r)))
      settlePromise(r, p, jsObj(agg), true)
      return jsObj(p)
    let errs = newJsArray(r, newSeq[JsValue](items.len))
    type CounterRef = ref object
      remaining: int
    let ctr = CounterRef(remaining: items.len)
    proc attachAny(idx: int, item: JsValue) =
      var itemP: JsObject
      if item.isObject() and item.objVal.kind == okPromise: itemP = item.objVal
      else:
        itemP = newPromiseObj(r)
        settlePromise(r, itemP, item, false)
      let onF = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
        settlePromise(r2, p, argAt(a2, 0), false); jsUndef()
      )
      let onR = newNativeFunc(r, "", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
        errs.elements[idx] = argAt(a2, 0)
        dec ctr.remaining
        if ctr.remaining == 0:
          let agg = newJsError(r2, "AggregateError", "All promises were rejected", r2.aggregateErrorProto)
          agg.defineValue("errors", jsObj(errs))
          settlePromise(r2, p, jsObj(agg), true)
        jsUndef()
      )
      discard promiseThen(r, itemP, jsObj(onF), jsObj(onR))
    for i, item in items:
      attachAny(i, item)
    jsObj(p)
  )
  r.globalObj.defineValue("Promise", jsObj(promCtor))

  # Proxy
  let proxyCtor = newNativeFunc(r, "Proxy", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let target = argAt(a, 0); let handler = argAt(a, 1)
    if not target.isObject() or not handler.isObject():
      r.raiseTypeError("Cannot create proxy with a non-object as target or handler")
    let px = newJsObject(r, nil, okProxy)
    px.proxyTarget = target.objVal
    px.proxyHandler = handler.objVal
    px.isConstructor = target.objVal.isConstructor
    jsObj(px)
  , isCtor = true)
  r.defineMethod(proxyCtor, "revocable", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let pxVal = constructValue(r, jsObj(proxyCtor), a)
    let pxObj = pxVal.objVal
    let revokeFn = newNativeFunc(r, "revoke", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      pxObj.proxyRevoked = true
      pxObj.proxyTarget = nil
      pxObj.proxyHandler = nil
      jsUndef()
    )
    let res = newJsObject(r)
    res.defineValue("proxy", pxVal, enumerable = true)
    res.defineValue("revoke", jsObj(revokeFn), enumerable = true)
    jsObj(res)
  )
  r.globalObj.defineValue("Proxy", jsObj(proxyCtor))

  # Reflect
  let refObj = newJsObject(r)
  refObj.symProps[r.symToStringTag.id] = JsProperty(value: jsStr("Reflect"), writable: false, enumerable: false, configurable: true)
  r.defineMethod(refObj, "get", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let target = argAt(a, 0)
    if not target.isObject(): r.raiseTypeError("Reflect.get called on non-object")
    let recv = if a.len > 2: a[2] else: target
    let k = argAt(a, 1)
    if k.kind == vkSymbol: getSymProp(r, target.objVal, k.symVal, recv)
    else: getProp(r, target.objVal, jsToString(r, k), recv)
  )
  r.defineMethod(refObj, "set", 3, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let target = argAt(a, 0)
    if not target.isObject(): r.raiseTypeError("Reflect.set called on non-object")
    let k = argAt(a, 1); let v = argAt(a, 2)
    if k.kind == vkSymbol: jsBool(setSymProp(r, target.objVal, k.symVal, v, false))
    else: jsBool(setProp(r, target.objVal, jsToString(r, k), v, false))
  )
  r.defineMethod(refObj, "has", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let target = argAt(a, 0)
    if not target.isObject(): r.raiseTypeError("Reflect.has called on non-object")
    jsBool(hasProp(r, target.objVal, jsToString(r, argAt(a, 1))))
  )
  r.defineMethod(refObj, "deleteProperty", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let target = argAt(a, 0)
    if not target.isObject(): r.raiseTypeError("Reflect.deleteProperty called on non-object")
    jsBool(deleteProp(r, target.objVal, jsToString(r, argAt(a, 1)), false))
  )
  r.defineMethod(refObj, "apply", 3, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let fn = argAt(a, 0); let thisArg = argAt(a, 1); let argList = argAt(a, 2)
    var callArgs: seq[JsValue] = @[]
    if argList.isObject() and argList.objVal.kind == okArray: callArgs = argList.objVal.elements
    callValue(r, fn, thisArg, callArgs)
  )
  r.defineMethod(refObj, "construct", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let fn = argAt(a, 0); let argList = argAt(a, 1); let nt = argAt(a, 2)
    var callArgs: seq[JsValue] = @[]
    if argList.isObject() and argList.objVal.kind == okArray: callArgs = argList.objVal.elements
    constructValue(r, fn, callArgs, nt)
  )
  r.defineMethod(refObj, "ownKeys", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let target = argAt(a, 0)
    if not target.isObject(): r.raiseTypeError("Reflect.ownKeys called on non-object")
    var outArr: seq[JsValue] = @[]
    for k in ownEnumerableKeys(target.objVal): outArr.add(jsStr(k))
    jsObj(newJsArray(r, outArr))
  )
  r.defineMethod(refObj, "getPrototypeOf", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let target = argAt(a, 0)
    if not target.isObject(): r.raiseTypeError("Reflect.getPrototypeOf called on non-object")
    if target.objVal.proto != nil: jsObj(target.objVal.proto) else: jsNull()
  )
  r.defineMethod(refObj, "setPrototypeOf", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let target = argAt(a, 0); let p = argAt(a, 1)
    if not target.isObject(): r.raiseTypeError("Reflect.setPrototypeOf called on non-object")
    target.objVal.proto = if p.isObject(): p.objVal else: nil
    jsBool(true)
  )
  r.globalObj.defineValue("Reflect", jsObj(refObj))
