## Core ECMAScript builtins: Object, Function, Boolean, Number, Math, String, RegExp, Symbol, BigInt, Error, Global functions.

import std/[tables, math, strutils, base64, sets, unicode]
import ../syntax/[token, parser]
import ../compiler/compiler
import ./bigint
import ./regexp
import ./value
import ./vm

proc argAt(args: openArray[JsValue], i: int): JsValue {.inline.} =
  if i < args.len: args[i] else: jsUndef()

proc objectTag(r: Realm, v: JsValue): string =
  case v.kind
  of vkUndefined, vkHole: return "[object Undefined]"
  of vkNull: return "[object Null]"
  of vkBool: return "[object Boolean]"
  of vkNumber: return "[object Number]"
  of vkString: return "[object String]"
  of vkSymbol: return "[object Symbol]"
  of vkBigInt: return "[object BigInt]"
  of vkObject:
    let o = v.objVal
    if r.symToStringTag != nil:
      let tag = getSymProp(r, o, r.symToStringTag)
      if tag.kind == vkString:
        return "[object " & tag.strVal & "]"
    case o.kind
    of okArray: "[object Array]"
    of okFunction, okNativeFunc, okBoundFunc: "[object Function]"
    of okRegExp: "[object RegExp]"
    of okDate: "[object Date]"
    of okError: "[object Error]"
    of okMap: "[object Map]"
    of okSet: "[object Set]"
    of okWeakMap: "[object WeakMap]"
    of okWeakSet: "[object WeakSet]"
    of okWeakRef: "[object WeakRef]"
    of okPromise: "[object Promise]"
    of okGenerator: "[object Generator]"
    of okAsyncGenerator: "[object AsyncGenerator]"
    of okArrayBuffer: "[object ArrayBuffer]"
    of okDataView: "[object DataView]"
    of okArguments: "[object Arguments]"
    of okModuleNs: "[object Module]"
    else: "[object Object]"

proc installObject*(r: Realm) =
  let op = r.objectProto
  r.defineMethod(op, "toString", 0, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    jsStr(objectTag(r, thisVal))
  )
  r.defineMethod(op, "valueOf", 0, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    thisVal
  )
  r.defineMethod(op, "hasOwnProperty", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    if not thisVal.isObject(): return jsBool(false)
    let k = jsToString(r, argAt(args, 0))
    let o = thisVal.objVal
    if o.kind == okArray:
      if k == "length": return jsBool(true)
      let idx = parseArrayIndex(k)
      if idx >= 0 and idx < o.elements.len and o.elements[idx].kind != vkHole: return jsBool(true)
    jsBool(k in o.props)
  )
  r.defineMethod(op, "isPrototypeOf", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let v = argAt(args, 0)
    if not v.isObject() or not thisVal.isObject(): return jsBool(false)
    var cur = v.objVal.proto
    while cur != nil:
      if cur == thisVal.objVal: return jsBool(true)
      cur = cur.proto
    jsBool(false)
  )
  r.defineMethod(op, "propertyIsEnumerable", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    if not thisVal.isObject(): return jsBool(false)
    let k = jsToString(r, argAt(args, 0))
    if k in thisVal.objVal.props:
      return jsBool(thisVal.objVal.props[k].enumerable)
    jsBool(false)
  )

  let objCtor = newNativeFunc(r, "Object", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let a = argAt(args, 0)
    if a.isNullish(): return jsObj(newJsObject(r))
    if a.isObject(): return a
    let boxed = newJsObject(r, getProtoForValue(r, a), okBoxedPrimitive)
    boxed.boxedVal = a
    jsObj(boxed)
  , isCtor = true)
  objCtor.defineValue("prototype", jsObj(op), writable = false, enumerable = false, configurable = false)
  op.defineValue("constructor", jsObj(objCtor), writable = true, enumerable = false, configurable = true)

  r.defineMethod(objCtor, "keys", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let a = argAt(args, 0)
    if a.isNullish(): r.raiseTypeError("Cannot convert undefined or null to object")
    var outArr: seq[JsValue] = @[]
    if a.isObject():
      for k in ownEnumerableKeys(a.objVal): outArr.add(jsStr(k))
    elif a.kind == vkString:
      for i in 0..<a.strVal.len: outArr.add(jsStr($i))
    jsObj(newJsArray(r, outArr))
  )
  r.defineMethod(objCtor, "values", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let a = argAt(args, 0)
    if a.isNullish(): r.raiseTypeError("Cannot convert undefined or null to object")
    var outArr: seq[JsValue] = @[]
    if a.isObject():
      for k in ownEnumerableKeys(a.objVal): outArr.add(getProp(r, a.objVal, k))
    elif a.kind == vkString:
      for c in a.strVal: outArr.add(jsStr($c))
    jsObj(newJsArray(r, outArr))
  )
  r.defineMethod(objCtor, "entries", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let a = argAt(args, 0)
    if a.isNullish(): r.raiseTypeError("Cannot convert undefined or null to object")
    var outArr: seq[JsValue] = @[]
    if a.isObject():
      for k in ownEnumerableKeys(a.objVal):
        outArr.add(jsObj(newJsArray(r, @[jsStr(k), getProp(r, a.objVal, k)])))
    elif a.kind == vkString:
      for i, c in a.strVal:
        outArr.add(jsObj(newJsArray(r, @[jsStr($i), jsStr($c)])))
    jsObj(newJsArray(r, outArr))
  )
  r.defineMethod(objCtor, "fromEntries", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let it = getIterator(r, argAt(args, 0))
    let res = newJsObject(r)
    while true:
      let (entry, done) = iteratorNext(r, it)
      if done: break
      if not entry.isObject(): r.raiseTypeError("Iterator value is not an entry object")
      let k = jsToString(r, getValueProp(r, entry, "0"))
      let v = getValueProp(r, entry, "1")
      res.props[k] = JsProperty(value: v, writable: true, enumerable: true, configurable: true)
    jsObj(res)
  )
  r.defineMethod(objCtor, "assign", 2, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let target = argAt(args, 0)
    if not target.isObject(): r.raiseTypeError("Cannot convert undefined or null to object")
    for i in 1..<args.len:
      let src = args[i]
      if src.isObject():
        for k in ownEnumerableKeys(src.objVal):
          discard setProp(r, target.objVal, k, getProp(r, src.objVal, k), strict = true)
    target
  )
  r.defineMethod(objCtor, "create", 2, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let p = argAt(args, 0)
    if p.kind != vkNull and not p.isObject():
      r.raiseTypeError("Object prototype may only be an Object or null")
    let obj = newJsObject(r, if p.isObject(): p.objVal else: nil)
    if args.len > 1 and args[1].isObject():
      for k in ownEnumerableKeys(args[1].objVal):
        let desc = getProp(r, args[1].objVal, k)
        if desc.isObject():
          let v = getProp(r, desc.objVal, "value")
          let w = jsToBoolean(getProp(r, desc.objVal, "writable"))
          let e = jsToBoolean(getProp(r, desc.objVal, "enumerable"))
          let c = jsToBoolean(getProp(r, desc.objVal, "configurable"))
          let g = getProp(r, desc.objVal, "get")
          let s = getProp(r, desc.objVal, "set")
          if g.isCallable() or s.isCallable():
            obj.props[k] = JsProperty(
              getter: if g.isCallable(): g.objVal else: nil,
              setter: if s.isCallable(): s.objVal else: nil,
              isAccessor: true, enumerable: e, configurable: c
            )
          else:
            obj.props[k] = JsProperty(value: v, writable: w, enumerable: e, configurable: c)
    jsObj(obj)
  )
  r.defineMethod(objCtor, "defineProperty", 3, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let target = argAt(args, 0)
    if not target.isObject(): r.raiseTypeError("Object.defineProperty called on non-object")
    let keyVal = argAt(args, 1)
    let descVal = argAt(args, 2)
    if not descVal.isObject(): r.raiseTypeError("Property description must be an object")
    let o = target.objVal
    let d = descVal.objVal
    var prop = JsProperty(value: jsUndef(), writable: false, enumerable: false, configurable: false)
    let g = getProp(r, d, "get")
    let s = getProp(r, d, "set")
    if hasProp(r, d, "get") or hasProp(r, d, "set"):
      prop.isAccessor = true
      if g.isCallable(): prop.getter = g.objVal
      if s.isCallable(): prop.setter = s.objVal
    else:
      if hasProp(r, d, "value"): prop.value = getProp(r, d, "value")
      if hasProp(r, d, "writable"): prop.writable = jsToBoolean(getProp(r, d, "writable"))
    if hasProp(r, d, "enumerable"): prop.enumerable = jsToBoolean(getProp(r, d, "enumerable"))
    if hasProp(r, d, "configurable"): prop.configurable = jsToBoolean(getProp(r, d, "configurable"))
    if keyVal.kind == vkSymbol:
      o.symProps[keyVal.symVal.id] = prop
    else:
      o.props[jsToString(r, keyVal)] = prop
    target
  )
  r.defineMethod(objCtor, "getOwnPropertyDescriptor", 2, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let target = argAt(args, 0)
    if not target.isObject(): return jsUndef()
    let k = jsToString(r, argAt(args, 1))
    if k notin target.objVal.props: return jsUndef()
    let p = target.objVal.props[k]
    let d = newJsObject(r)
    if p.isAccessor:
      d.defineValue("get", if p.getter != nil: jsObj(p.getter) else: jsUndef(), enumerable = true)
      d.defineValue("set", if p.setter != nil: jsObj(p.setter) else: jsUndef(), enumerable = true)
    else:
      d.defineValue("value", p.value, enumerable = true)
      d.defineValue("writable", jsBool(p.writable), enumerable = true)
    d.defineValue("enumerable", jsBool(p.enumerable), enumerable = true)
    d.defineValue("configurable", jsBool(p.configurable), enumerable = true)
    jsObj(d)
  )
  r.defineMethod(objCtor, "getOwnPropertyNames", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let target = argAt(args, 0)
    if not target.isObject(): r.raiseTypeError("Cannot convert undefined or null to object")
    var outArr: seq[JsValue] = @[]
    if target.objVal.kind == okArray:
      for i, el in target.objVal.elements:
        if el.kind != vkHole: outArr.add(jsStr($i))
      outArr.add(jsStr("length"))
    for k in target.objVal.props.keys:
      outArr.add(jsStr(k))
    jsObj(newJsArray(r, outArr))
  )
  r.defineMethod(objCtor, "getPrototypeOf", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let a = argAt(args, 0)
    if a.isNullish(): r.raiseTypeError("Cannot convert undefined or null to object")
    if a.isObject():
      return if a.objVal.proto != nil: jsObj(a.objVal.proto) else: jsNull()
    let p = getProtoForValue(r, a)
    if p != nil: jsObj(p) else: jsNull()
  )
  r.defineMethod(objCtor, "setPrototypeOf", 2, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let a = argAt(args, 0)
    let p = argAt(args, 1)
    if not a.isObject(): return a
    if p.kind != vkNull and not p.isObject(): r.raiseTypeError("Object prototype may only be an Object or null")
    a.objVal.proto = if p.isObject(): p.objVal else: nil
    a
  )
  r.defineMethod(objCtor, "is", 2, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    jsBool(sameValue(argAt(args, 0), argAt(args, 1)))
  )
  r.defineMethod(objCtor, "hasOwn", 2, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let a = argAt(args, 0)
    if not a.isObject(): return jsBool(false)
    let k = jsToString(r, argAt(args, 1))
    if a.objVal.kind == okArray:
      if k == "length": return jsBool(true)
      let idx = parseArrayIndex(k)
      if idx >= 0 and idx < a.objVal.elements.len and a.objVal.elements[idx].kind != vkHole: return jsBool(true)
    jsBool(k in a.objVal.props)
  )
  r.defineMethod(objCtor, "freeze", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let a = argAt(args, 0)
    if a.isObject(): freezeObject(a.objVal)
    a
  )
  r.defineMethod(objCtor, "isFrozen", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let a = argAt(args, 0)
    jsBool(not a.isObject() or a.objVal.frozen)
  )
  r.defineMethod(objCtor, "seal", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let a = argAt(args, 0)
    if a.isObject():
      a.objVal.extensible = false
      a.objVal.sealed = true
    a
  )
  r.defineMethod(objCtor, "isSealed", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let a = argAt(args, 0)
    jsBool(not a.isObject() or a.objVal.sealed)
  )
  r.defineMethod(objCtor, "preventExtensions", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let a = argAt(args, 0)
    if a.isObject(): a.objVal.extensible = false
    a
  )
  r.defineMethod(objCtor, "isExtensible", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let a = argAt(args, 0)
    jsBool(a.isObject() and a.objVal.extensible)
  )
  r.defineMethod(objCtor, "groupBy", 2, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let it = getIterator(r, argAt(args, 0))
    let cb = argAt(args, 1)
    let res = newJsObject(r, nil)
    var idx = 0
    while true:
      let (v, done) = iteratorNext(r, it)
      if done: break
      let k = jsToString(r, callValue(r, cb, jsUndef(), [v, jsInt(int64(idx))]))
      if k notin res.props:
        res.props[k] = JsProperty(value: jsObj(newJsArray(r)), writable: true, enumerable: true, configurable: true)
      res.props[k].value.objVal.elements.add(v)
      inc idx
    jsObj(res)
  )
  r.globalObj.defineValue("Object", jsObj(objCtor))

proc installFunction*(r: Realm) =
  let fp = r.functionProto
  r.defineMethod(fp, "call", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let tv = argAt(args, 0)
    var callArgs: seq[JsValue] = @[]
    for i in 1..<args.len: callArgs.add(args[i])
    callValue(r, thisVal, tv, callArgs)
  )
  r.defineMethod(fp, "apply", 2, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let tv = argAt(args, 0)
    let arrArg = argAt(args, 1)
    var callArgs: seq[JsValue] = @[]
    if arrArg.isObject():
      if arrArg.objVal.kind in {okArray, okArguments}:
        callArgs = arrArg.objVal.elements
      else:
        let ln = int(jsToUint32(r, getProp(r, arrArg.objVal, "length")))
        for i in 0..<ln: callArgs.add(getProp(r, arrArg.objVal, $i))
    callValue(r, thisVal, tv, callArgs)
  )
  r.defineMethod(fp, "bind", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    if not thisVal.isCallable(): r.raiseTypeError("Function.prototype.bind called on non-callable")
    let bf = newJsObject(r, r.functionProto, okBoundFunc)
    bf.boundTarget = thisVal.objVal
    bf.boundThis = argAt(args, 0)
    for i in 1..<args.len: bf.boundArgs.add(args[i])
    bf.isConstructor = thisVal.objVal.isConstructor
    let tName = getProp(r, thisVal.objVal, "name")
    bf.defineValue("name", jsStr("bound " & (if tName.kind == vkString: tName.strVal else: "")), writable = false, enumerable = false, configurable = true)
    jsObj(bf)
  )
  r.defineMethod(fp, "toString", 0, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    if thisVal.isObject() and thisVal.objVal.kind == okFunction and thisVal.objVal.fnTmpl.sourceText.len > 0:
      return jsStr(thisVal.objVal.fnTmpl.sourceText)
    if thisVal.isObject() and thisVal.objVal.kind == okNativeFunc:
      return jsStr("function " & thisVal.objVal.nativeName & "() { [native code] }")
    jsStr("function () { [native code] }")
  )

  let fnCtor = newNativeFunc(r, "Function", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    if r.opts.disableDynamicCode:
      r.raiseEvalError("Dynamic code evaluation is disabled")
    var params = ""
    var body = ""
    if args.len == 1:
      body = jsToString(r, args[0])
    elif args.len > 1:
      var ps: seq[string] = @[]
      for i in 0..<args.len - 1: ps.add(jsToString(r, args[i]))
      params = ps.join(",")
      body = jsToString(r, args[^1])
    let maxLen =
      if r.opts.maxDynamicSource == 0: DefaultMaxDynamicSource
      elif r.opts.maxDynamicSource < 0: high(int)
      else: r.opts.maxDynamicSource
    if params.len + body.len > maxLen:
      r.raiseRangeError("Function source exceeds maximum length")
    let prog =
      try: parseFunctionSource("<anonymous>", params, body, false, false, false)
      except SyntaxError as e: r.raiseSyntaxError(e.detail)
    let tmpl =
      try: compileScript(prog)
      except SyntaxError as e: r.raiseSyntaxError(e.detail)
    runScript(r, tmpl)
  , isCtor = true)
  fnCtor.defineValue("prototype", jsObj(fp), writable = false, enumerable = false, configurable = false)
  fp.defineValue("constructor", jsObj(fnCtor), writable = true, enumerable = false, configurable = true)
  r.globalObj.defineValue("Function", jsObj(fnCtor))

proc installBooleanNumberMath*(r: Realm) =
  # Boolean
  let bp = r.booleanProto
  r.defineMethod(bp, "toString", 0, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let b = if thisVal.kind == vkBool: thisVal.boolVal
            elif thisVal.isObject() and thisVal.objVal.kind == okBoxedPrimitive: thisVal.objVal.boxedVal.boolVal
            else: r.raiseTypeError("Boolean.prototype.toString requires a Boolean")
    jsStr(if b: "true" else: "false")
  )
  r.defineMethod(bp, "valueOf", 0, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    if thisVal.kind == vkBool: return thisVal
    if thisVal.isObject() and thisVal.objVal.kind == okBoxedPrimitive: return thisVal.objVal.boxedVal
    r.raiseTypeError("Boolean.prototype.valueOf requires a Boolean")
  )
  let boolCtor = newNativeFunc(r, "Boolean", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    jsBool(jsToBoolean(argAt(args, 0)))
  , isCtor = true)
  boolCtor.defineValue("prototype", jsObj(bp), writable = false)
  r.globalObj.defineValue("Boolean", jsObj(boolCtor))

  # Number
  let np = r.numberProto
  r.defineMethod(np, "toString", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let n = if thisVal.kind == vkNumber: thisVal.numVal
            elif thisVal.isObject() and thisVal.objVal.kind == okBoxedPrimitive: thisVal.objVal.boxedVal.numVal
            else: r.raiseTypeError("Number.prototype.toString requires a Number")
    let radix = if args.len > 0 and args[0].kind != vkUndefined: int(jsToInt32(r, args[0])) else: 10
    if radix < 2 or radix > 36: r.raiseRangeError("toString() radix argument must be between 2 and 36")
    jsStr(jsNumberToString(n, radix))
  )
  r.defineMethod(np, "toFixed", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let n = if thisVal.kind == vkNumber: thisVal.numVal else: jsToNumber(r, thisVal)
    let digits = if args.len > 0 and args[0].kind != vkUndefined: int(jsToInt32(r, args[0])) else: 0
    if digits < 0 or digits > 100: r.raiseRangeError("toFixed() digits argument must be between 0 and 100")
    if isNaN(n) or abs(n) == Inf: return jsStr(jsNumberToString(n))
    jsStr(formatFloat(n, ffDecimal, digits))
  )
  r.defineMethod(np, "toPrecision", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    let n = if thisVal.kind == vkNumber: thisVal.numVal else: jsToNumber(r, thisVal)
    if args.len == 0 or args[0].kind == vkUndefined: return jsStr(jsNumberToString(n))
    let p = int(jsToInt32(r, args[0]))
    if p < 1 or p > 100: r.raiseRangeError("toPrecision() argument must be between 1 and 100")
    jsStr(formatFloat(n, ffDefault, p))
  )
  r.defineMethod(np, "valueOf", 0, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    if thisVal.kind == vkNumber: return thisVal
    if thisVal.isObject() and thisVal.objVal.kind == okBoxedPrimitive: return thisVal.objVal.boxedVal
    r.raiseTypeError("Number.prototype.valueOf requires a Number")
  )

  let numCtor = newNativeFunc(r, "Number", 1, proc(r: Realm, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    if args.len == 0: return jsNum(0.0)
    if args[0].kind == vkBigInt: return jsNum(args[0].bigVal.toFloat64())
    jsNum(jsToNumber(r, args[0]))
  , isCtor = true)
  numCtor.defineValue("prototype", jsObj(np), writable = false)
  numCtor.defineValue("NaN", jsNum(NaN), writable = false)
  numCtor.defineValue("POSITIVE_INFINITY", jsNum(Inf), writable = false)
  numCtor.defineValue("NEGATIVE_INFINITY", jsNum(NegInf), writable = false)
  numCtor.defineValue("MAX_VALUE", jsNum(1.7976931348623157e308), writable = false)
  numCtor.defineValue("MIN_VALUE", jsNum(5e-324), writable = false)
  numCtor.defineValue("MAX_SAFE_INTEGER", jsNum(9007199254740991.0), writable = false)
  numCtor.defineValue("MIN_SAFE_INTEGER", jsNum(-9007199254740991.0), writable = false)
  numCtor.defineValue("EPSILON", jsNum(2.220446049250313e-16), writable = false)
  r.defineMethod(numCtor, "isNaN", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let v = argAt(a, 0)
    jsBool(v.kind == vkNumber and isNaN(v.numVal))
  )
  r.defineMethod(numCtor, "isFinite", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let v = argAt(a, 0)
    jsBool(v.kind == vkNumber and not isNaN(v.numVal) and abs(v.numVal) != Inf)
  )
  r.defineMethod(numCtor, "isInteger", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let v = argAt(a, 0)
    jsBool(v.kind == vkNumber and not isNaN(v.numVal) and abs(v.numVal) != Inf and trunc(v.numVal) == v.numVal)
  )
  r.defineMethod(numCtor, "isSafeInteger", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let v = argAt(a, 0)
    jsBool(v.kind == vkNumber and not isNaN(v.numVal) and trunc(v.numVal) == v.numVal and abs(v.numVal) <= 9007199254740991.0)
  )
  r.globalObj.defineValue("Number", jsObj(numCtor))

  # Math
  let mathObj = newJsObject(r)
  mathObj.symProps[r.symToStringTag.id] = JsProperty(value: jsStr("Math"), writable: false, enumerable: false, configurable: true)
  mathObj.defineValue("PI", jsNum(PI), writable = false)
  mathObj.defineValue("E", jsNum(E), writable = false)
  mathObj.defineValue("LN2", jsNum(ln(2.0)), writable = false)
  mathObj.defineValue("LN10", jsNum(ln(10.0)), writable = false)
  mathObj.defineValue("LOG2E", jsNum(1.0 / ln(2.0)), writable = false)
  mathObj.defineValue("LOG10E", jsNum(1.0 / ln(10.0)), writable = false)
  mathObj.defineValue("SQRT2", jsNum(sqrt(2.0)), writable = false)
  mathObj.defineValue("SQRT1_2", jsNum(sqrt(0.5)), writable = false)

  template math1(nm: string, body: untyped) =
    r.defineMethod(mathObj, nm, 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
      let x {.inject.} = jsToNumber(r, argAt(a, 0))
      jsNum(body)
    )
  math1("abs", abs(x))
  math1("floor", floor(x))
  math1("ceil", ceil(x))
  math1("round", if isNaN(x) or abs(x) == Inf: x else: floor(x + 0.5))
  math1("trunc", trunc(x))
  math1("sqrt", sqrt(x))
  math1("cbrt", cbrt(x))
  math1("sin", sin(x))
  math1("cos", cos(x))
  math1("tan", tan(x))
  math1("asin", arcsin(x))
  math1("acos", arccos(x))
  math1("atan", arctan(x))
  math1("sinh", sinh(x))
  math1("cosh", cosh(x))
  math1("tanh", tanh(x))
  math1("exp", exp(x))
  math1("expm1", exp(x) - 1.0)
  math1("log", ln(x))
  math1("log2", log2(x))
  math1("log10", log10(x))
  math1("log1p", ln(1.0 + x))
  math1("sign", if isNaN(x) or x == 0.0: x elif x > 0.0: 1.0 else: -1.0)
  math1("fround", float64(float32(x)))
  r.defineMethod(mathObj, "pow", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsNum(pow(jsToNumber(r, argAt(a, 0)), jsToNumber(r, argAt(a, 1))))
  )
  r.defineMethod(mathObj, "atan2", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsNum(arctan2(jsToNumber(r, argAt(a, 0)), jsToNumber(r, argAt(a, 1))))
  )
  r.defineMethod(mathObj, "max", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if a.len == 0: return jsNum(NegInf)
    var best = NegInf
    for v in a:
      let n = jsToNumber(r, v)
      if isNaN(n): return jsNum(NaN)
      if n > best: best = n
    jsNum(best)
  )
  r.defineMethod(mathObj, "min", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if a.len == 0: return jsNum(Inf)
    var best = Inf
    for v in a:
      let n = jsToNumber(r, v)
      if isNaN(n): return jsNum(NaN)
      if n < best: best = n
    jsNum(best)
  )
  r.defineMethod(mathObj, "hypot", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    var sum = 0.0
    for v in a:
      let n = jsToNumber(r, v)
      if abs(n) == Inf: return jsNum(Inf)
      sum += n * n
    jsNum(sqrt(sum))
  )
  r.defineMethod(mathObj, "imul", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let x = uint32(jsToInt32(r, argAt(a, 0)))
    let y = uint32(jsToInt32(r, argAt(a, 1)))
    jsInt(int64(cast[int32](x * y)))
  )
  r.defineMethod(mathObj, "clz32", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let u = jsToUint32(r, argAt(a, 0))
    if u == 0'u32: return jsInt(32)
    var c = 0
    var v = u
    while (v and 0x8000_0000'u32) == 0:
      inc c
      v = v shl 1
    jsInt(int64(c))
  )
  var rngState: uint64 = 0x9E3779B97F4A7C15'u64
  r.defineMethod(mathObj, "random", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    rngState = rngState xor (rngState shl 13)
    rngState = rngState xor (rngState shr 7)
    rngState = rngState xor (rngState shl 17)
    jsNum(float64(rngState shr 11) / 9007199254740992.0)
  )
  r.defineMethod(mathObj, "sumPrecise", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    # Kahan / Shewchuk compensated summation
    let it = getIterator(r, argAt(a, 0))
    var sum = 0.0
    var comp = 0.0
    var hasPosInf = false
    var hasNegInf = false
    var hasNaN = false
    while true:
      let (v, done) = iteratorNext(r, it)
      if done: break
      if v.kind != vkNumber: r.raiseTypeError("Math.sumPrecise requires numbers")
      let x = v.numVal
      if isNaN(x): hasNaN = true
      elif x == Inf: hasPosInf = true
      elif x == NegInf: hasNegInf = true
      else:
        let t = sum + x
        if abs(sum) >= abs(x): comp += (sum - t) + x
        else: comp += (x - t) + sum
        sum = t
    if hasNaN or (hasPosInf and hasNegInf): return jsNum(NaN)
    if hasPosInf: return jsNum(Inf)
    if hasNegInf: return jsNum(NegInf)
    jsNum(sum + comp)
  )
  r.globalObj.defineValue("Math", jsObj(mathObj))

proc installStringAndRegExp*(r: Realm) =
  let sp = r.stringProto
  r.defineMethod(sp, "toString", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if tv.kind == vkString: return tv
    if tv.isObject() and tv.objVal.kind == okBoxedPrimitive: return tv.objVal.boxedVal
    jsStr(jsToString(r, tv))
  )
  r.defineMethod(sp, "valueOf", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if tv.kind == vkString: return tv
    if tv.isObject() and tv.objVal.kind == okBoxedPrimitive: return tv.objVal.boxedVal
    jsStr(jsToString(r, tv))
  )
  r.defineMethod(sp, "charAt", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let i = int(jsToInt32(r, argAt(a, 0)))
    if i < 0 or i >= s.len: return jsStr("")
    jsStr($s[i])
  )
  r.defineMethod(sp, "charCodeAt", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let i = int(jsToInt32(r, argAt(a, 0)))
    if i < 0 or i >= s.len: return jsNum(NaN)
    jsInt(int64(ord(s[i])))
  )
  r.defineMethod(sp, "codePointAt", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let i = int(jsToInt32(r, argAt(a, 0)))
    if i < 0 or i >= s.len: return jsUndef()
    var rn: Rune
    fastRuneAt(s, i, rn, doInc = false)
    jsInt(int64(rn))
  )
  r.defineMethod(sp, "at", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    var i = int(jsToInt32(r, argAt(a, 0)))
    if i < 0: i += s.len
    if i < 0 or i >= s.len: return jsUndef()
    jsStr($s[i])
  )
  r.defineMethod(sp, "slice", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    var sIdx = if a.len > 0 and a[0].kind != vkUndefined: int(jsToInt32(r, a[0])) else: 0
    var eIdx = if a.len > 1 and a[1].kind != vkUndefined: int(jsToInt32(r, a[1])) else: s.len
    if sIdx < 0: sIdx = max(s.len + sIdx, 0) else: sIdx = min(sIdx, s.len)
    if eIdx < 0: eIdx = max(s.len + eIdx, 0) else: eIdx = min(eIdx, s.len)
    if eIdx <= sIdx: return jsStr("")
    jsStr(s[sIdx ..< eIdx])
  )
  r.defineMethod(sp, "substring", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    var sIdx = if a.len > 0 and a[0].kind != vkUndefined: clamp(int(jsToInt32(r, a[0])), 0, s.len) else: 0
    var eIdx = if a.len > 1 and a[1].kind != vkUndefined: clamp(int(jsToInt32(r, a[1])), 0, s.len) else: s.len
    if sIdx > eIdx: swap(sIdx, eIdx)
    jsStr(s[sIdx ..< eIdx])
  )
  r.defineMethod(sp, "indexOf", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let sub = jsToString(r, argAt(a, 0))
    let fromIdx = if a.len > 1: clamp(int(jsToInt32(r, a[1])), 0, s.len) else: 0
    if sub.len == 0: return jsInt(int64(fromIdx))
    jsInt(int64(s.find(sub, fromIdx)))
  )
  r.defineMethod(sp, "lastIndexOf", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let sub = jsToString(r, argAt(a, 0))
    let fromIdx = if a.len > 1 and a[1].kind != vkUndefined: clamp(int(jsToInt32(r, a[1])), 0, s.len) else: s.len
    if sub.len == 0: return jsInt(int64(fromIdx))
    let idx = s.rfind(sub, last = min(fromIdx + sub.len - 1, s.len - 1))
    jsInt(int64(idx))
  )
  r.defineMethod(sp, "includes", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let sub = jsToString(r, argAt(a, 0))
    let fromIdx = if a.len > 1: clamp(int(jsToInt32(r, a[1])), 0, s.len) else: 0
    jsBool(s.find(sub, fromIdx) >= 0)
  )
  r.defineMethod(sp, "startsWith", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let sub = jsToString(r, argAt(a, 0))
    let pos = if a.len > 1: clamp(int(jsToInt32(r, a[1])), 0, s.len) else: 0
    jsBool(pos + sub.len <= s.len and s[pos ..< pos + sub.len] == sub)
  )
  r.defineMethod(sp, "endsWith", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let sub = jsToString(r, argAt(a, 0))
    let endPos = if a.len > 1 and a[1].kind != vkUndefined: clamp(int(jsToInt32(r, a[1])), 0, s.len) else: s.len
    let startPos = endPos - sub.len
    jsBool(startPos >= 0 and s[startPos ..< endPos] == sub)
  )
  r.defineMethod(sp, "toLowerCase", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsStr(jsToString(r, tv).toLowerAscii())
  )
  r.defineMethod(sp, "toUpperCase", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsStr(jsToString(r, tv).toUpperAscii())
  )
  r.defineMethod(sp, "trim", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsStr(jsToString(r, tv).strip())
  )
  r.defineMethod(sp, "trimStart", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsStr(jsToString(r, tv).strip(leading = true, trailing = false))
  )
  r.defineMethod(sp, "trimEnd", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsStr(jsToString(r, tv).strip(leading = false, trailing = true))
  )
  r.defineMethod(sp, "repeat", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let count = int(jsToInt32(r, argAt(a, 0)))
    if count < 0: r.raiseRangeError("Invalid count value")
    if count == 0 or s.len == 0: return jsStr("")
    r.chargeMem(int64(s.len) * int64(count))
    jsStr(s.repeat(count))
  )
  r.defineMethod(sp, "padStart", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let targetLen = int(jsToInt32(r, argAt(a, 0)))
    if targetLen <= s.len: return jsStr(s)
    let padStr = if a.len > 1 and a[1].kind != vkUndefined: jsToString(r, a[1]) else: " "
    if padStr.len == 0: return jsStr(s)
    let need = targetLen - s.len
    var pad = ""
    while pad.len < need: pad.add(padStr)
    jsStr(pad[0 ..< need] & s)
  )
  r.defineMethod(sp, "padEnd", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let targetLen = int(jsToInt32(r, argAt(a, 0)))
    if targetLen <= s.len: return jsStr(s)
    let padStr = if a.len > 1 and a[1].kind != vkUndefined: jsToString(r, a[1]) else: " "
    if padStr.len == 0: return jsStr(s)
    let need = targetLen - s.len
    var pad = ""
    while pad.len < need: pad.add(padStr)
    jsStr(s & pad[0 ..< need])
  )
  r.defineMethod(sp, "concat", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    var res = jsToString(r, tv)
    for x in a: res.add(jsToString(r, x))
    jsStr(res)
  )
  r.defineMethod(sp, "split", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let sep = argAt(a, 0)
    let limit = if a.len > 1 and a[1].kind != vkUndefined: int(jsToUint32(r, a[1])) else: high(int)
    if limit == 0: return jsObj(newJsArray(r))
    if sep.kind == vkUndefined: return jsObj(newJsArray(r, @[jsStr(s)]))
    var parts: seq[JsValue] = @[]
    if sep.isObject() and sep.objVal.kind == okRegExp:
      let re = sep.objVal.re
      var pos = 0
      while pos <= s.len and parts.len < limit:
        let m = execRegExp(re, s, pos)
        if not m.matched: break
        parts.add(jsStr(s[pos ..< m.startIdx]))
        for g in m.groups:
          if parts.len >= limit: break
          if g.matched: parts.add(jsStr(s[g.startIdx ..< g.endIdx]))
          else: parts.add(jsUndef())
        pos = if m.endIdx == pos: pos + 1 else: m.endIdx
      if parts.len < limit:
        parts.add(jsStr(if pos <= s.len: s[pos..^1] else: ""))
    else:
      let sepStr = jsToString(r, sep)
      if sepStr.len == 0:
        for i, c in s:
          if i >= limit: break
          parts.add(jsStr($c))
      else:
        for p in s.split(sepStr):
          if parts.len >= limit: break
          parts.add(jsStr(p))
    jsObj(newJsArray(r, parts))
  )
  r.defineMethod(sp, "replace", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let searchVal = argAt(a, 0)
    let repVal = argAt(a, 1)
    let isFn = repVal.isCallable()
    if searchVal.isObject() and searchVal.objVal.kind == okRegExp:
      let re = searchVal.objVal.re
      var res = ""
      var pos = 0
      while pos <= s.len:
        let m = execRegExp(re, s, pos)
        if not m.matched: break
        res.add(s[pos ..< m.startIdx])
        if isFn:
          var cbArgs: seq[JsValue] = @[jsStr(s[m.startIdx ..< m.endIdx])]
          for g in m.groups:
            cbArgs.add(if g.matched: jsStr(s[g.startIdx ..< g.endIdx]) else: jsUndef())
          cbArgs.add(jsInt(int64(m.startIdx)))
          cbArgs.add(jsStr(s))
          res.add(jsToString(r, callValue(r, repVal, jsUndef(), cbArgs)))
        else:
          var rep = jsToString(r, repVal)
          # Handle $&, $1..$9, $$
          var expanded = ""
          var i = 0
          while i < rep.len:
            if rep[i] == '$' and i + 1 < rep.len:
              let nc = rep[i + 1]
              if nc == '&': expanded.add(s[m.startIdx ..< m.endIdx]); i += 2
              elif nc == '$': expanded.add('$'); i += 2
              elif nc in '1'..'9':
                let gidx = ord(nc) - ord('1')
                if gidx < m.groups.len and m.groups[gidx].matched:
                  expanded.add(s[m.groups[gidx].startIdx ..< m.groups[gidx].endIdx])
                i += 2
              else: expanded.add(rep[i]); inc i
            else: expanded.add(rep[i]); inc i
          res.add(expanded)
        pos = m.endIdx
        if not re.global: break
        if m.startIdx == m.endIdx:
          if pos < s.len: res.add(s[pos])
          inc pos
      if pos <= s.len: res.add(s[pos..^1])
      return jsStr(res)
    else:
      let needle = jsToString(r, searchVal)
      let idx = s.find(needle)
      if idx < 0: return jsStr(s)
      let rep =
        if isFn: jsToString(r, callValue(r, repVal, jsUndef(), [jsStr(needle), jsInt(int64(idx)), jsStr(s)]))
        else: jsToString(r, repVal)
      return jsStr(s[0 ..< idx] & rep & s[idx + needle.len .. ^1])
  )
  r.defineMethod(sp, "replaceAll", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let searchVal = argAt(a, 0)
    let repVal = argAt(a, 1)
    if searchVal.isObject() and searchVal.objVal.kind == okRegExp:
      if not searchVal.objVal.re.global:
        r.raiseTypeError("String.prototype.replaceAll called with a non-global RegExp argument")
      return callValue(r, getProp(r, r.stringProto, "replace"), tv, a)
    let needle = jsToString(r, searchVal)
    let rep = jsToString(r, repVal)
    jsStr(s.replace(needle, rep))
  )
  r.defineMethod(sp, "match", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let arg = argAt(a, 0)
    let re = if arg.isObject() and arg.objVal.kind == okRegExp: arg.objVal.re
             else: compileRegExp(if arg.kind == vkUndefined: "" else: jsToString(r, arg), "")
    if re.global:
      var matches: seq[JsValue] = @[]
      var pos = 0
      while pos <= s.len:
        let m = execRegExp(re, s, pos)
        if not m.matched: break
        matches.add(jsStr(s[m.startIdx ..< m.endIdx]))
        pos = if m.endIdx == pos: pos + 1 else: m.endIdx
      if matches.len == 0: return jsNull()
      return jsObj(newJsArray(r, matches))
    else:
      let m = execRegExp(re, s, 0)
      if not m.matched: return jsNull()
      var elems = @[jsStr(s[m.startIdx ..< m.endIdx])]
      for g in m.groups:
        elems.add(if g.matched: jsStr(s[g.startIdx ..< g.endIdx]) else: jsUndef())
      let arr = newJsArray(r, elems)
      arr.defineValue("index", jsInt(int64(m.startIdx)), enumerable = true)
      arr.defineValue("input", jsStr(s), enumerable = true)
      if m.namedGroups.len > 0:
        let grpObj = newJsObject(r, nil)
        for k, g in m.namedGroups:
          grpObj.defineValue(k, if g.matched: jsStr(s[g.startIdx ..< g.endIdx]) else: jsUndef(), enumerable = true)
        arr.defineValue("groups", jsObj(grpObj), enumerable = true)
      return jsObj(arr)
  )
  r.defineMethod(sp, "search", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, tv)
    let arg = argAt(a, 0)
    let re = if arg.isObject() and arg.objVal.kind == okRegExp: arg.objVal.re
             else: compileRegExp(if arg.kind == vkUndefined: "" else: jsToString(r, arg), "")
    let m = execRegExp(re, s, 0)
    jsInt(if m.matched: int64(m.startIdx) else: -1'i64)
  )
  # String[Symbol.iterator]
  sp.symProps[r.symIterator.id] = JsProperty(
    value: jsObj(newNativeFunc(r, "[Symbol.iterator]", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
      let s = jsToString(r, tv)
      var idx = 0
      let it = newJsObject(r, r.iteratorProto)
      r.defineMethod(it, "next", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
        let res = newJsObject(r2)
        if idx < s.len:
          let rLen = runeLenAt(s, idx)
          let ch = s[idx ..< idx + rLen]
          idx += rLen
          res.defineValue("value", jsStr(ch), enumerable = true)
          res.defineValue("done", jsBool(false), enumerable = true)
        else:
          res.defineValue("value", jsUndef(), enumerable = true)
          res.defineValue("done", jsBool(true), enumerable = true)
        jsObj(res)
      )
      jsObj(it)
    )),
    writable: true, enumerable: false, configurable: true
  )

  let strCtor = newNativeFunc(r, "String", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if a.len == 0: return jsStr("")
    if a[0].kind == vkSymbol: return jsStr("Symbol(" & a[0].symVal.description & ")")
    jsStr(jsToString(r, a[0]))
  , isCtor = true)
  strCtor.defineValue("prototype", jsObj(sp), writable = false)
  r.defineMethod(strCtor, "fromCharCode", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    var res = ""
    for v in a:
      let cp = int(jsToUint32(r, v) and 0xFFFF'u32)
      res.add(Rune(cp).toUTF8())
    jsStr(res)
  )
  r.defineMethod(strCtor, "fromCodePoint", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    var res = ""
    for v in a:
      let n = jsToNumber(r, v)
      if isNaN(n) or n < 0.0 or n > 0x10FFFF.float64 or trunc(n) != n:
        r.raiseRangeError("Invalid code point")
      res.add(Rune(int(n)).toUTF8())
    jsStr(res)
  )
  r.defineMethod(strCtor, "raw", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let tmpl = argAt(a, 0)
    if not tmpl.isObject(): r.raiseTypeError("Cannot convert undefined or null to object")
    let raw = getProp(r, tmpl.objVal, "raw")
    if not raw.isObject(): r.raiseTypeError("Cannot convert undefined or null to object")
    let ln = int(jsToUint32(r, getProp(r, raw.objVal, "length")))
    var res = ""
    for i in 0..<ln:
      res.add(jsToString(r, getProp(r, raw.objVal, $i)))
      if i + 1 < ln and i + 1 < a.len:
        res.add(jsToString(r, a[i + 1]))
    jsStr(res)
  )
  r.globalObj.defineValue("String", jsObj(strCtor))

  # RegExp
  let rp = r.regexpProto
  r.defineGetter(rp, "source", proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if tv.isObject() and tv.objVal.kind == okRegExp: jsStr(tv.objVal.re.pattern) else: jsStr("(?:)")
  )
  r.defineGetter(rp, "flags", proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if tv.isObject() and tv.objVal.kind == okRegExp: jsStr(tv.objVal.re.flags) else: jsStr("")
  )
  r.defineGetter(rp, "global", proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsBool(tv.isObject() and tv.objVal.kind == okRegExp and tv.objVal.re.global)
  )
  r.defineGetter(rp, "ignoreCase", proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsBool(tv.isObject() and tv.objVal.kind == okRegExp and tv.objVal.re.ignoreCase)
  )
  r.defineGetter(rp, "multiline", proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsBool(tv.isObject() and tv.objVal.kind == okRegExp and tv.objVal.re.multiline)
  )
  r.defineMethod(rp, "exec", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okRegExp:
      r.raiseTypeError("RegExp.prototype.exec called on incompatible receiver")
    let s = jsToString(r, argAt(a, 0))
    let re = tv.objVal.re
    let startIdx = if re.global or re.sticky: int(jsToInt32(r, getProp(r, tv.objVal, "lastIndex"))) else: 0
    let m = execRegExp(re, s, startIdx)
    if not m.matched:
      if re.global or re.sticky:
        discard setProp(r, tv.objVal, "lastIndex", jsInt(0))
      return jsNull()
    if re.global or re.sticky:
      discard setProp(r, tv.objVal, "lastIndex", jsInt(int64(m.endIdx)))
    var elems = @[jsStr(s[m.startIdx ..< m.endIdx])]
    for g in m.groups:
      elems.add(if g.matched: jsStr(s[g.startIdx ..< g.endIdx]) else: jsUndef())
    let arr = newJsArray(r, elems)
    arr.defineValue("index", jsInt(int64(m.startIdx)), enumerable = true)
    arr.defineValue("input", jsStr(s), enumerable = true)
    if m.namedGroups.len > 0:
      let grpObj = newJsObject(r, nil)
      for k, g in m.namedGroups:
        grpObj.defineValue(k, if g.matched: jsStr(s[g.startIdx ..< g.endIdx]) else: jsUndef(), enumerable = true)
      arr.defineValue("groups", jsObj(grpObj), enumerable = true)
    jsObj(arr)
  )
  r.defineMethod(rp, "test", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let res = callValue(r, getProp(r, r.regexpProto, "exec"), tv, a)
    jsBool(res.kind != vkNull)
  )
  r.defineMethod(rp, "toString", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if tv.isObject() and tv.objVal.kind == okRegExp:
      return jsStr("/" & tv.objVal.re.pattern & "/" & tv.objVal.re.flags)
    jsStr("/(?:)/")
  )
  let reCtor = newNativeFunc(r, "RegExp", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let patArg = argAt(a, 0)
    let flgArg = argAt(a, 1)
    var pat = ""
    var flg = ""
    if patArg.isObject() and patArg.objVal.kind == okRegExp:
      pat = patArg.objVal.re.pattern
      flg = if flgArg.kind == vkUndefined: patArg.objVal.re.flags else: jsToString(r, flgArg)
    else:
      pat = if patArg.kind == vkUndefined: "(?:)" else: jsToString(r, patArg)
      flg = if flgArg.kind == vkUndefined: "" else: jsToString(r, flgArg)
    let reObj = newJsObject(r, r.regexpProto, okRegExp)
    try:
      reObj.re = compileRegExp(pat, flg)
    except ValueError as e:
      r.raiseSyntaxError(e.msg)
    reObj.defineValue("lastIndex", jsInt(0), writable = true, enumerable = false, configurable = false)
    jsObj(reObj)
  , isCtor = true)
  reCtor.defineValue("prototype", jsObj(rp), writable = false)
  r.globalObj.defineValue("RegExp", jsObj(reCtor))

proc installSymbolBigIntErrorGlobals*(r: Realm) =
  # Symbol
  let symCtor = newNativeFunc(r, "Symbol", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let desc = if a.len > 0 and a[0].kind != vkUndefined: jsToString(r, a[0]) else: ""
    jsSym(newSymbol(desc))
  )
  symCtor.defineValue("prototype", jsObj(r.symbolProto), writable = false)
  symCtor.defineValue("iterator", jsSym(r.symIterator), writable = false)
  symCtor.defineValue("asyncIterator", jsSym(r.symAsyncIterator), writable = false)
  symCtor.defineValue("toStringTag", jsSym(r.symToStringTag), writable = false)
  symCtor.defineValue("toPrimitive", jsSym(r.symToPrimitive), writable = false)
  symCtor.defineValue("hasInstance", jsSym(r.symHasInstance), writable = false)
  symCtor.defineValue("species", jsSym(r.symSpecies), writable = false)
  symCtor.defineValue("isConcatSpreadable", jsSym(r.symIsConcatSpreadable), writable = false)
  symCtor.defineValue("match", jsSym(r.symMatch), writable = false)
  symCtor.defineValue("replace", jsSym(r.symReplace), writable = false)
  symCtor.defineValue("search", jsSym(r.symSearch), writable = false)
  symCtor.defineValue("split", jsSym(r.symSplit), writable = false)
  symCtor.defineValue("unscopables", jsSym(r.symUnscopables), writable = false)
  r.defineMethod(symCtor, "for", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let k = jsToString(r, argAt(a, 0))
    if k notin r.symRegistry:
      r.symRegistry[k] = newSymbol(k, registered = true)
    jsSym(r.symRegistry[k])
  )
  r.defineMethod(symCtor, "keyFor", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = argAt(a, 0)
    if s.kind != vkSymbol: r.raiseTypeError("Symbol.keyFor requires a Symbol")
    if s.symVal.isRegistered: jsStr(s.symVal.description) else: jsUndef()
  )
  r.defineGetter(r.symbolProto, "description", proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if tv.kind == vkSymbol: jsStr(tv.symVal.description) else: jsUndef()
  )
  r.defineMethod(r.symbolProto, "toString", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if tv.kind == vkSymbol: jsStr("Symbol(" & tv.symVal.description & ")") else: jsStr("Symbol()")
  )
  r.globalObj.defineValue("Symbol", jsObj(symCtor))

  # BigInt
  r.defineMethod(r.bigIntProto, "toString", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if tv.kind != vkBigInt: r.raiseTypeError("BigInt.prototype.toString requires a BigInt")
    let radix = if a.len > 0 and a[0].kind != vkUndefined: int(jsToInt32(r, a[0])) else: 10
    if radix < 2 or radix > 36: r.raiseRangeError("radix must be between 2 and 36")
    jsStr(tv.bigVal.toString(radix))
  )
  let biCtor = newNativeFunc(r, "BigInt", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let v = argAt(a, 0)
    case v.kind
    of vkBigInt: return v
    of vkBool: return jsBigInt(bigFromInt64(if v.boolVal: 1 else: 0))
    of vkNumber:
      if isNaN(v.numVal) or abs(v.numVal) == Inf or trunc(v.numVal) != v.numVal:
        r.raiseRangeError("The number cannot be converted to a BigInt because it is not an integer")
      return jsBigInt(bigFromInt64(int64(v.numVal)))
    of vkString:
      let (ok, bi) = parseBigInt(v.strVal)
      if not ok: r.raiseSyntaxError("Cannot convert " & v.strVal & " to a BigInt")
      return jsBigInt(bi)
    else:
      let prim = jsToPrimitive(r, v, "number")
      if prim.kind == vkBigInt: return prim
      let (ok, bi) = parseBigInt(jsToString(r, prim))
      if not ok: r.raiseSyntaxError("Cannot convert value to a BigInt")
      return jsBigInt(bi)
  )
  biCtor.defineValue("prototype", jsObj(r.bigIntProto), writable = false)
  r.globalObj.defineValue("BigInt", jsObj(biCtor))

  # Error & Subclasses
  r.defineMethod(r.errorProto, "toString", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject(): r.raiseTypeError("Error.prototype.toString called on non-object")
    let nm = getProp(r, tv.objVal, "name")
    let ms = getProp(r, tv.objVal, "message")
    let nameStr = if nm.kind == vkUndefined: "Error" else: jsToString(r, nm)
    let msgStr = if ms.kind == vkUndefined: "" else: jsToString(r, ms)
    if nameStr.len == 0: return jsStr(msgStr)
    if msgStr.len == 0: return jsStr(nameStr)
    jsStr(nameStr & ": " & msgStr)
  )
  r.errorProto.defineValue("name", jsStr("Error"))
  r.errorProto.defineValue("message", jsStr(""))

  proc makeErrorCtor(name: string, proto: JsObject): JsObject =
    proto.proto = r.errorProto
    proto.defineValue("name", jsStr(name))
    proto.defineValue("message", jsStr(""))
    let ctor = newNativeFunc(r, name, 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
      let msg = if a.len > 0 and a[0].kind != vkUndefined: jsToString(r, a[0]) else: ""
      let errObj = newJsError(r, name, msg, proto)
      if a.len > 1 and a[1].isObject() and hasProp(r, a[1].objVal, "cause"):
        errObj.defineValue("cause", getProp(r, a[1].objVal, "cause"))
      jsObj(errObj)
    , isCtor = true)
    ctor.defineValue("prototype", jsObj(proto), writable = false)
    proto.defineValue("constructor", jsObj(ctor))
    ctor

  let errCtor = newNativeFunc(r, "Error", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let msg = if a.len > 0 and a[0].kind != vkUndefined: jsToString(r, a[0]) else: ""
    let errObj = newJsError(r, "Error", msg, r.errorProto)
    if a.len > 1 and a[1].isObject() and hasProp(r, a[1].objVal, "cause"):
      errObj.defineValue("cause", getProp(r, a[1].objVal, "cause"))
    jsObj(errObj)
  , isCtor = true)
  errCtor.defineValue("prototype", jsObj(r.errorProto), writable = false)
  r.errorProto.defineValue("constructor", jsObj(errCtor))
  r.defineMethod(errCtor, "isError", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let v = argAt(a, 0)
    jsBool(v.isObject() and v.objVal.kind == okError)
  )
  r.globalObj.defineValue("Error", jsObj(errCtor))
  r.globalObj.defineValue("TypeError", jsObj(makeErrorCtor("TypeError", r.typeErrorProto)))
  r.globalObj.defineValue("RangeError", jsObj(makeErrorCtor("RangeError", r.rangeErrorProto)))
  r.globalObj.defineValue("ReferenceError", jsObj(makeErrorCtor("ReferenceError", r.referenceErrorProto)))
  r.globalObj.defineValue("SyntaxError", jsObj(makeErrorCtor("SyntaxError", r.syntaxErrorProto)))
  r.globalObj.defineValue("URIError", jsObj(makeErrorCtor("URIError", r.uriErrorProto)))
  r.globalObj.defineValue("EvalError", jsObj(makeErrorCtor("EvalError", r.evalErrorProto)))

  r.aggregateErrorProto.proto = r.errorProto
  r.aggregateErrorProto.defineValue("name", jsStr("AggregateError"))
  let aggCtor = newNativeFunc(r, "AggregateError", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let it = getIterator(r, argAt(a, 0))
    var errs: seq[JsValue] = @[]
    while true:
      let (v, done) = iteratorNext(r, it)
      if done: break
      errs.add(v)
    let msg = if a.len > 1 and a[1].kind != vkUndefined: jsToString(r, a[1]) else: ""
    let errObj = newJsError(r, "AggregateError", msg, r.aggregateErrorProto)
    errObj.defineValue("errors", jsObj(newJsArray(r, errs)))
    jsObj(errObj)
  , isCtor = true)
  aggCtor.defineValue("prototype", jsObj(r.aggregateErrorProto), writable = false)
  r.globalObj.defineValue("AggregateError", jsObj(aggCtor))

  # Global values & functions
  r.globalObj.defineValue("undefined", jsUndef(), writable = false, enumerable = false, configurable = false)
  r.globalObj.defineValue("NaN", jsNum(NaN), writable = false, enumerable = false, configurable = false)
  r.globalObj.defineValue("Infinity", jsNum(Inf), writable = false, enumerable = false, configurable = false)
  r.globalObj.defineValue("globalThis", jsObj(r.globalObj), writable = true, enumerable = false, configurable = true)

  r.defineMethod(r.globalObj, "isNaN", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsBool(isNaN(jsToNumber(r, argAt(a, 0))))
  )
  r.defineMethod(r.globalObj, "isFinite", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let n = jsToNumber(r, argAt(a, 0))
    jsBool(not isNaN(n) and abs(n) != Inf)
  )
  r.defineMethod(r.globalObj, "parseInt", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, argAt(a, 0)).strip()
    if s.len == 0: return jsNum(NaN)
    var idx = 0
    var sign = 1.0
    if s[0] == '-': sign = -1.0; inc idx
    elif s[0] == '+': inc idx
    var radix = if a.len > 1 and a[1].kind != vkUndefined: int(jsToInt32(r, a[1])) else: 0
    if radix == 0:
      if idx + 1 < s.len and s[idx] == '0' and s[idx + 1] in {'x', 'X'}:
        radix = 16; idx += 2
      else:
        radix = 10
    elif radix == 16 and idx + 1 < s.len and s[idx] == '0' and s[idx + 1] in {'x', 'X'}:
      idx += 2
    if radix < 2 or radix > 36: return jsNum(NaN)
    var acc = 0.0
    var digits = 0
    while idx < s.len:
      let c = s[idx]
      let d =
        if c in '0'..'9': ord(c) - ord('0')
        elif c in 'a'..'z': ord(c) - ord('a') + 10
        elif c in 'A'..'Z': ord(c) - ord('A') + 10
        else: -1
      if d < 0 or d >= radix: break
      acc = acc * float64(radix) + float64(d)
      inc digits
      inc idx
    if digits == 0: return jsNum(NaN)
    jsNum(sign * acc)
  )
  r.defineMethod(r.globalObj, "parseFloat", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, argAt(a, 0)).strip()
    if s.len == 0: return jsNum(NaN)
    if s.startsWith("Infinity") or s.startsWith("+Infinity"): return jsNum(Inf)
    if s.startsWith("-Infinity"): return jsNum(NegInf)
    # Find longest valid float prefix
    var endIdx = 0
    if endIdx < s.len and s[endIdx] in {'+', '-'}: inc endIdx
    var hasDigit = false
    while endIdx < s.len and s[endIdx] in {'0'..'9'}: hasDigit = true; inc endIdx
    if endIdx < s.len and s[endIdx] == '.':
      inc endIdx
      while endIdx < s.len and s[endIdx] in {'0'..'9'}: hasDigit = true; inc endIdx
    if hasDigit and endIdx < s.len and s[endIdx] in {'e', 'E'}:
      let saved = endIdx
      inc endIdx
      if endIdx < s.len and s[endIdx] in {'+', '-'}: inc endIdx
      var expDigits = 0
      while endIdx < s.len and s[endIdx] in {'0'..'9'}: inc expDigits; inc endIdx
      if expDigits == 0: endIdx = saved
    if not hasDigit: return jsNum(NaN)
    try: jsNum(parseFloat(s[0 ..< endIdx]))
    except ValueError: jsNum(NaN)
  )
  r.defineMethod(r.globalObj, "eval", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let arg = argAt(a, 0)
    if arg.kind != vkString: return arg
    evalDynamicSource(r, arg.strVal, false, false)
  )
  r.defineMethod(r.globalObj, "queueMicrotask", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0)
    if not cb.isCallable(): r.raiseTypeError("queueMicrotask requires a callback function")
    r.enqueueMicrotask(proc() =
      discard callValue(r, cb, jsUndef(), [])
    )
    jsUndef()
  )
  # URI encode/decode
  proc uriEncode(s: string, keepSet: set[char]): string =
    const hex = "0123456789ABCDEF"
    for c in s:
      if c in keepSet: result.add(c)
      else:
        let b = ord(c)
        result.add('%')
        result.add(hex[(b shr 4) and 0xF])
        result.add(hex[b and 0xF])
  proc uriDecode(r: Realm, s: string, reserved: set[char]): string =
    var i = 0
    while i < s.len:
      if s[i] == '%':
        if i + 2 >= s.len: r.raiseURIError("URI malformed")
        try:
          let b = parseHexInt(s[i+1 .. i+2])
          let ch = chr(b)
          if ch in reserved:
            result.add(s[i .. i+2])
          else:
            result.add(ch)
          i += 3
        except ValueError:
          r.raiseURIError("URI malformed")
      else:
        result.add(s[i])
        inc i
  const uriUnescaped = {'A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.', '!', '~', '*', '\'', '(', ')'}
  const uriReserved = {';', '/', '?', ':', '@', '&', '=', '+', '$', ',', '#'}
  r.defineMethod(r.globalObj, "encodeURIComponent", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsStr(uriEncode(jsToString(r, argAt(a, 0)), uriUnescaped))
  )
  r.defineMethod(r.globalObj, "decodeURIComponent", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsStr(uriDecode(r, jsToString(r, argAt(a, 0)), {}))
  )
  r.defineMethod(r.globalObj, "encodeURI", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsStr(uriEncode(jsToString(r, argAt(a, 0)), uriUnescaped + uriReserved))
  )
  r.defineMethod(r.globalObj, "decodeURI", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsStr(uriDecode(r, jsToString(r, argAt(a, 0)), uriReserved))
  )
  r.defineMethod(r.globalObj, "btoa", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsStr(encode(jsToString(r, argAt(a, 0))))
  )
  r.defineMethod(r.globalObj, "atob", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    try: jsStr(decode(jsToString(r, argAt(a, 0)).strip()))
    except ValueError: r.raiseJsError("InvalidCharacterError", "The string to be decoded is not correctly encoded.")
  )
  # structuredClone
  proc cloneValue(r: Realm, v: JsValue, seen: var Table[pointer, JsObject]): JsValue =
    if not v.isObject(): return v
    let o = v.objVal
    let p = cast[pointer](o)
    if p in seen: return jsObj(seen[p])
    case o.kind
    of okFunction, okNativeFunc, okBoundFunc:
      r.raiseJsError("DataCloneError", "Function could not be cloned")
    of okArray:
      let cp = newJsArray(r)
      seen[p] = cp
      cp.elements = newSeq[JsValue](o.elements.len)
      for i, el in o.elements:
        cp.elements[i] = if el.kind == vkHole: jsHole() else: cloneValue(r, el, seen)
      return jsObj(cp)
    of okDate:
      let cp = newJsObject(r, r.dateProto, okDate)
      cp.dateMs = o.dateMs
      seen[p] = cp
      return jsObj(cp)
    of okRegExp:
      let cp = newJsObject(r, r.regexpProto, okRegExp)
      cp.re = o.re
      seen[p] = cp
      return jsObj(cp)
    of okMap:
      let cp = newJsObject(r, r.mapProto, okMap)
      seen[p] = cp
      for e in o.mapEntries:
        if not e.deleted:
          cp.mapEntries.add((false, cloneValue(r, e.key, seen), cloneValue(r, e.val, seen)))
      return jsObj(cp)
    of okSet:
      let cp = newJsObject(r, r.setProto, okSet)
      seen[p] = cp
      for e in o.setEntries:
        if not e.deleted:
          cp.setEntries.add((false, cloneValue(r, e.val, seen)))
      return jsObj(cp)
    of okArrayBuffer:
      let cp = newJsObject(r, r.arrayBufferProto, okArrayBuffer)
      cp.bufData = o.bufData
      cp.bufMaxByteLen = o.bufMaxByteLen
      cp.bufResizable = o.bufResizable
      seen[p] = cp
      return jsObj(cp)
    else:
      let cp = newJsObject(r)
      seen[p] = cp
      for k in ownEnumerableKeys(o):
        cp.props[k] = JsProperty(value: cloneValue(r, getProp(r, o, k), seen), writable: true, enumerable: true, configurable: true)
      return jsObj(cp)
  r.defineMethod(r.globalObj, "structuredClone", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    var seen = initTable[pointer, JsObject]()
    cloneValue(r, argAt(a, 0), seen)
  )
