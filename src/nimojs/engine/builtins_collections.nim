## Collections & JSON builtins: Array, Map, Set, WeakMap, WeakSet, WeakRef, JSON.

import std/[tables, math, strutils, algorithm, json, sets]
import ./errors
import ./value
import ./vm

proc argAt(args: openArray[JsValue], i: int): JsValue {.inline.} =
  if i < args.len: args[i] else: jsUndef()

# ---------------------------------------------------------------------------
# Array
# ---------------------------------------------------------------------------

proc installArray*(r: Realm) =
  let ap = r.arrayProto

  r.defineMethod(ap, "push", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject(): r.raiseTypeError("Array.prototype.push called on non-object")
    if tv.objVal.kind == okArray:
      for x in a: tv.objVal.elements.add(x)
      return jsInt(int64(tv.objVal.elements.len))
    var ln = int(jsToUint32(r, getProp(r, tv.objVal, "length")))
    for x in a:
      discard setProp(r, tv.objVal, $ln, x, true)
      inc ln
    discard setProp(r, tv.objVal, "length", jsInt(int64(ln)), true)
    jsInt(int64(ln))
  )
  r.defineMethod(ap, "pop", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject(): r.raiseTypeError("Array.prototype.pop called on non-object")
    if tv.objVal.kind == okArray:
      if tv.objVal.elements.len == 0: return jsUndef()
      let v = tv.objVal.elements.pop()
      return if v.kind == vkHole: jsUndef() else: v
    jsUndef()
  )
  r.defineMethod(ap, "shift", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okArray: return jsUndef()
    if tv.objVal.elements.len == 0: return jsUndef()
    let v = tv.objVal.elements[0]
    tv.objVal.elements.delete(0)
    if v.kind == vkHole: jsUndef() else: v
  )
  r.defineMethod(ap, "unshift", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okArray: return jsInt(0)
    if a.len > 0:
      var newElems = @a
      newElems.add(tv.objVal.elements)
      tv.objVal.elements = newElems
    jsInt(int64(tv.objVal.elements.len))
  )
  r.defineMethod(ap, "join", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject(): return jsStr("")
    let sep = if a.len > 0 and a[0].kind != vkUndefined: jsToString(r, a[0]) else: ","
    var parts: seq[string] = @[]
    if tv.objVal.kind == okArray:
      for el in tv.objVal.elements:
        if el.kind in {vkUndefined, vkNull, vkHole}: parts.add("")
        else: parts.add(jsToString(r, el))
    else:
      let ln = int(jsToUint32(r, getProp(r, tv.objVal, "length")))
      for i in 0..<ln:
        let el = getProp(r, tv.objVal, $i)
        if el.isNullish(): parts.add("") else: parts.add(jsToString(r, el))
    jsStr(parts.join(sep))
  )
  r.defineMethod(ap, "toString", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    callValue(r, getProp(r, r.arrayProto, "join"), tv, [])
  )
  r.defineMethod(ap, "slice", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject(): return jsObj(newJsArray(r))
    let elems = if tv.objVal.kind == okArray: tv.objVal.elements else: @[]
    let ln = elems.len
    var sIdx = if a.len > 0 and a[0].kind != vkUndefined: int(jsToInt32(r, a[0])) else: 0
    var eIdx = if a.len > 1 and a[1].kind != vkUndefined: int(jsToInt32(r, a[1])) else: ln
    if sIdx < 0: sIdx = max(ln + sIdx, 0) else: sIdx = min(sIdx, ln)
    if eIdx < 0: eIdx = max(ln + eIdx, 0) else: eIdx = min(eIdx, ln)
    var outArr: seq[JsValue] = @[]
    for i in sIdx..<eIdx: outArr.add(elems[i])
    jsObj(newJsArray(r, outArr))
  )
  r.defineMethod(ap, "splice", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okArray: return jsObj(newJsArray(r))
    let arr = tv.objVal
    let ln = arr.elements.len
    var start = if a.len > 0: int(jsToInt32(r, a[0])) else: 0
    if start < 0: start = max(ln + start, 0) else: start = min(start, ln)
    let delCount =
      if a.len == 0: 0
      elif a.len == 1: ln - start
      else: clamp(int(jsToInt32(r, a[1])), 0, ln - start)
    var removed: seq[JsValue] = @[]
    for i in start ..< start + delCount: removed.add(arr.elements[i])
    var newElems: seq[JsValue] = @[]
    for i in 0..<start: newElems.add(arr.elements[i])
    for i in 2..<a.len: newElems.add(a[i])
    for i in start + delCount ..< ln: newElems.add(arr.elements[i])
    arr.elements = newElems
    jsObj(newJsArray(r, removed))
  )
  r.defineMethod(ap, "concat", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    var outArr: seq[JsValue] = @[]
    if tv.isObject() and tv.objVal.kind == okArray:
      outArr.add(tv.objVal.elements)
    else:
      outArr.add(tv)
    for x in a:
      if x.isObject() and x.objVal.kind == okArray:
        outArr.add(x.objVal.elements)
      else:
        outArr.add(x)
    jsObj(newJsArray(r, outArr))
  )
  r.defineMethod(ap, "indexOf", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okArray: return jsInt(-1)
    let elems = tv.objVal.elements
    let target = argAt(a, 0)
    var fromIdx = if a.len > 1: int(jsToInt32(r, a[1])) else: 0
    if fromIdx < 0: fromIdx = max(elems.len + fromIdx, 0)
    for i in fromIdx..<elems.len:
      if elems[i].kind != vkHole and strictEqual(elems[i], target): return jsInt(int64(i))
    jsInt(-1)
  )
  r.defineMethod(ap, "lastIndexOf", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okArray: return jsInt(-1)
    let elems = tv.objVal.elements
    let target = argAt(a, 0)
    var fromIdx = if a.len > 1: int(jsToInt32(r, a[1])) else: elems.len - 1
    if fromIdx < 0: fromIdx = elems.len + fromIdx
    fromIdx = min(fromIdx, elems.len - 1)
    for i in countdown(fromIdx, 0):
      if elems[i].kind != vkHole and strictEqual(elems[i], target): return jsInt(int64(i))
    jsInt(-1)
  )
  r.defineMethod(ap, "includes", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okArray: return jsBool(false)
    let elems = tv.objVal.elements
    let target = argAt(a, 0)
    var fromIdx = if a.len > 1: int(jsToInt32(r, a[1])) else: 0
    if fromIdx < 0: fromIdx = max(elems.len + fromIdx, 0)
    for i in fromIdx..<elems.len:
      let el = if elems[i].kind == vkHole: jsUndef() else: elems[i]
      if sameValueZero(el, target): return jsBool(true)
    jsBool(false)
  )
  r.defineMethod(ap, "at", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okArray: return jsUndef()
    var i = int(jsToInt32(r, argAt(a, 0)))
    if i < 0: i += tv.objVal.elements.len
    if i < 0 or i >= tv.objVal.elements.len: return jsUndef()
    let v = tv.objVal.elements[i]
    if v.kind == vkHole: jsUndef() else: v
  )
  r.defineMethod(ap, "forEach", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0); let thisArg = argAt(a, 1)
    if not tv.isObject() or tv.objVal.kind != okArray: return jsUndef()
    for i in 0..<tv.objVal.elements.len:
      if tv.objVal.elements[i].kind != vkHole:
        discard callValue(r, cb, thisArg, [tv.objVal.elements[i], jsInt(int64(i)), tv])
    jsUndef()
  )
  r.defineMethod(ap, "map", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0); let thisArg = argAt(a, 1)
    if not tv.isObject() or tv.objVal.kind != okArray: return jsObj(newJsArray(r))
    var outArr = newSeq[JsValue](tv.objVal.elements.len)
    for i in 0..<tv.objVal.elements.len:
      if tv.objVal.elements[i].kind == vkHole: outArr[i] = jsHole()
      else: outArr[i] = callValue(r, cb, thisArg, [tv.objVal.elements[i], jsInt(int64(i)), tv])
    jsObj(newJsArray(r, outArr))
  )
  r.defineMethod(ap, "filter", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0); let thisArg = argAt(a, 1)
    if not tv.isObject() or tv.objVal.kind != okArray: return jsObj(newJsArray(r))
    var outArr: seq[JsValue] = @[]
    for i in 0..<tv.objVal.elements.len:
      if tv.objVal.elements[i].kind != vkHole:
        if jsToBoolean(callValue(r, cb, thisArg, [tv.objVal.elements[i], jsInt(int64(i)), tv])):
          outArr.add(tv.objVal.elements[i])
    jsObj(newJsArray(r, outArr))
  )
  r.defineMethod(ap, "find", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0); let thisArg = argAt(a, 1)
    if not tv.isObject() or tv.objVal.kind != okArray: return jsUndef()
    for i in 0..<tv.objVal.elements.len:
      let el = if tv.objVal.elements[i].kind == vkHole: jsUndef() else: tv.objVal.elements[i]
      if jsToBoolean(callValue(r, cb, thisArg, [el, jsInt(int64(i)), tv])): return el
    jsUndef()
  )
  r.defineMethod(ap, "findIndex", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0); let thisArg = argAt(a, 1)
    if not tv.isObject() or tv.objVal.kind != okArray: return jsInt(-1)
    for i in 0..<tv.objVal.elements.len:
      let el = if tv.objVal.elements[i].kind == vkHole: jsUndef() else: tv.objVal.elements[i]
      if jsToBoolean(callValue(r, cb, thisArg, [el, jsInt(int64(i)), tv])): return jsInt(int64(i))
    jsInt(-1)
  )
  r.defineMethod(ap, "findLast", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0); let thisArg = argAt(a, 1)
    if not tv.isObject() or tv.objVal.kind != okArray: return jsUndef()
    for i in countdown(tv.objVal.elements.high, 0):
      let el = if tv.objVal.elements[i].kind == vkHole: jsUndef() else: tv.objVal.elements[i]
      if jsToBoolean(callValue(r, cb, thisArg, [el, jsInt(int64(i)), tv])): return el
    jsUndef()
  )
  r.defineMethod(ap, "findLastIndex", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0); let thisArg = argAt(a, 1)
    if not tv.isObject() or tv.objVal.kind != okArray: return jsInt(-1)
    for i in countdown(tv.objVal.elements.high, 0):
      let el = if tv.objVal.elements[i].kind == vkHole: jsUndef() else: tv.objVal.elements[i]
      if jsToBoolean(callValue(r, cb, thisArg, [el, jsInt(int64(i)), tv])): return jsInt(int64(i))
    jsInt(-1)
  )
  r.defineMethod(ap, "every", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0); let thisArg = argAt(a, 1)
    if not tv.isObject() or tv.objVal.kind != okArray: return jsBool(true)
    for i in 0..<tv.objVal.elements.len:
      if tv.objVal.elements[i].kind != vkHole:
        if not jsToBoolean(callValue(r, cb, thisArg, [tv.objVal.elements[i], jsInt(int64(i)), tv])):
          return jsBool(false)
    jsBool(true)
  )
  r.defineMethod(ap, "some", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0); let thisArg = argAt(a, 1)
    if not tv.isObject() or tv.objVal.kind != okArray: return jsBool(false)
    for i in 0..<tv.objVal.elements.len:
      if tv.objVal.elements[i].kind != vkHole:
        if jsToBoolean(callValue(r, cb, thisArg, [tv.objVal.elements[i], jsInt(int64(i)), tv])):
          return jsBool(true)
    jsBool(false)
  )
  r.defineMethod(ap, "reduce", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0)
    if not tv.isObject() or tv.objVal.kind != okArray: r.raiseTypeError("reduce on non-array")
    let elems = tv.objVal.elements
    var acc: JsValue
    var start = 0
    if a.len > 1:
      acc = a[1]
    else:
      var found = false
      while start < elems.len:
        if elems[start].kind != vkHole:
          acc = elems[start]; inc start; found = true; break
        inc start
      if not found: r.raiseTypeError("Reduce of empty array with no initial value")
    for i in start..<elems.len:
      if elems[i].kind != vkHole:
        acc = callValue(r, cb, jsUndef(), [acc, elems[i], jsInt(int64(i)), tv])
    acc
  )
  r.defineMethod(ap, "reduceRight", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0)
    if not tv.isObject() or tv.objVal.kind != okArray: r.raiseTypeError("reduceRight on non-array")
    let elems = tv.objVal.elements
    var acc: JsValue
    var start = elems.high
    if a.len > 1:
      acc = a[1]
    else:
      var found = false
      while start >= 0:
        if elems[start].kind != vkHole:
          acc = elems[start]; dec start; found = true; break
        dec start
      if not found: r.raiseTypeError("Reduce of empty array with no initial value")
    for i in countdown(start, 0):
      if elems[i].kind != vkHole:
        acc = callValue(r, cb, jsUndef(), [acc, elems[i], jsInt(int64(i)), tv])
    acc
  )
  r.defineMethod(ap, "reverse", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if tv.isObject() and tv.objVal.kind == okArray:
      tv.objVal.elements.reverse()
    tv
  )
  r.defineMethod(ap, "toReversed", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    var cp = if tv.isObject() and tv.objVal.kind == okArray: tv.objVal.elements else: @[]
    cp.reverse()
    jsObj(newJsArray(r, cp))
  )
  r.defineMethod(ap, "sort", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okArray: return tv
    let cmpFn = argAt(a, 0)
    tv.objVal.elements.sort(proc(x, y: JsValue): int =
      if x.kind == vkUndefined and y.kind == vkUndefined: return 0
      if x.kind == vkUndefined: return 1
      if y.kind == vkUndefined: return -1
      if cmpFn.isCallable():
        let d = jsToNumber(r, callValue(r, cmpFn, jsUndef(), [x, y]))
        if d < 0.0: return -1
        if d > 0.0: return 1
        return 0
      let sx = jsToString(r, x)
      let sy = jsToString(r, y)
      cmp(sx, sy)
    )
    tv
  )
  r.defineMethod(ap, "toSorted", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cp = newJsArray(r, if tv.isObject() and tv.objVal.kind == okArray: tv.objVal.elements else: @[])
    callValue(r, getProp(r, r.arrayProto, "sort"), jsObj(cp), a)
  )
  r.defineMethod(ap, "toSpliced", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cp = newJsArray(r, if tv.isObject() and tv.objVal.kind == okArray: tv.objVal.elements else: @[])
    discard callValue(r, getProp(r, r.arrayProto, "splice"), jsObj(cp), a)
    jsObj(cp)
  )
  r.defineMethod(ap, "with", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    var cp = if tv.isObject() and tv.objVal.kind == okArray: tv.objVal.elements else: @[]
    var idx = int(jsToInt32(r, argAt(a, 0)))
    if idx < 0: idx += cp.len
    if idx < 0 or idx >= cp.len: r.raiseRangeError("Invalid index")
    cp[idx] = argAt(a, 1)
    jsObj(newJsArray(r, cp))
  )
  r.defineMethod(ap, "fill", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okArray: return tv
    let ln = tv.objVal.elements.len
    let v = argAt(a, 0)
    var sIdx = if a.len > 1 and a[1].kind != vkUndefined: int(jsToInt32(r, a[1])) else: 0
    var eIdx = if a.len > 2 and a[2].kind != vkUndefined: int(jsToInt32(r, a[2])) else: ln
    if sIdx < 0: sIdx = max(ln + sIdx, 0) else: sIdx = min(sIdx, ln)
    if eIdx < 0: eIdx = max(ln + eIdx, 0) else: eIdx = min(eIdx, ln)
    for i in sIdx..<eIdx: tv.objVal.elements[i] = v
    tv
  )
  proc flattenRec(r: Realm, src: seq[JsValue], depth: int, dst: var seq[JsValue]) =
    for el in src:
      if el.kind == vkHole: continue
      if depth > 0 and el.isObject() and el.objVal.kind == okArray:
        flattenRec(r, el.objVal.elements, depth - 1, dst)
      else:
        dst.add(el)
  r.defineMethod(ap, "flat", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let depth = if a.len > 0 and a[0].kind != vkUndefined:
      (if a[0].kind == vkNumber and a[0].numVal == Inf: 1000 else: int(jsToInt32(r, a[0]))) else: 1
    var outArr: seq[JsValue] = @[]
    if tv.isObject() and tv.objVal.kind == okArray:
      flattenRec(r, tv.objVal.elements, depth, outArr)
    jsObj(newJsArray(r, outArr))
  )
  r.defineMethod(ap, "flatMap", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let mapped = callValue(r, getProp(r, r.arrayProto, "map"), tv, a)
    callValue(r, getProp(r, r.arrayProto, "flat"), mapped, [jsInt(1)])
  )
  r.defineMethod(ap, "values", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let arr = tv.objVal
    var idx = 0
    let it = newJsObject(r, r.iteratorProto)
    r.defineMethod(it, "next", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let res = newJsObject(r2)
      if arr != nil and idx < arr.elements.len:
        let v = arr.elements[idx]; inc idx
        res.defineValue("value", if v.kind == vkHole: jsUndef() else: v, enumerable = true)
        res.defineValue("done", jsBool(false), enumerable = true)
      else:
        res.defineValue("value", jsUndef(), enumerable = true)
        res.defineValue("done", jsBool(true), enumerable = true)
      jsObj(res)
    )
    jsObj(it)
  )
  r.defineMethod(ap, "keys", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let arr = tv.objVal
    var idx = 0
    let it = newJsObject(r, r.iteratorProto)
    r.defineMethod(it, "next", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let res = newJsObject(r2)
      if arr != nil and idx < arr.elements.len:
        let k = idx; inc idx
        res.defineValue("value", jsInt(int64(k)), enumerable = true)
        res.defineValue("done", jsBool(false), enumerable = true)
      else:
        res.defineValue("value", jsUndef(), enumerable = true)
        res.defineValue("done", jsBool(true), enumerable = true)
      jsObj(res)
    )
    jsObj(it)
  )
  r.defineMethod(ap, "entries", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let arr = tv.objVal
    var idx = 0
    let it = newJsObject(r, r.iteratorProto)
    r.defineMethod(it, "next", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let res = newJsObject(r2)
      if arr != nil and idx < arr.elements.len:
        let k = idx; let v = arr.elements[idx]; inc idx
        res.defineValue("value", jsObj(newJsArray(r2, @[jsInt(int64(k)), if v.kind == vkHole: jsUndef() else: v])), enumerable = true)
        res.defineValue("done", jsBool(false), enumerable = true)
      else:
        res.defineValue("value", jsUndef(), enumerable = true)
        res.defineValue("done", jsBool(true), enumerable = true)
      jsObj(res)
    )
    jsObj(it)
  )
  ap.symProps[r.symIterator.id] = ap.props["values"]

  let arrCtor = newNativeFunc(r, "Array", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if a.len == 1 and a[0].kind == vkNumber:
      let n = a[0].numVal
      if n < 0.0 or trunc(n) != n or n > 4294967295.0: r.raiseRangeError("Invalid array length")
      var elems = newSeq[JsValue](int(n))
      for i in 0..<elems.len: elems[i] = jsHole()
      return jsObj(newJsArray(r, elems))
    jsObj(newJsArray(r, @a))
  , isCtor = true)
  arrCtor.defineValue("prototype", jsObj(ap), writable = false)
  ap.defineValue("constructor", jsObj(arrCtor))
  r.defineMethod(arrCtor, "isArray", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let v = argAt(a, 0)
    jsBool(v.isObject() and v.objVal.kind == okArray)
  )
  r.defineMethod(arrCtor, "of", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsObj(newJsArray(r, @a))
  )
  r.defineMethod(arrCtor, "from", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let src = argAt(a, 0)
    let mapFn = argAt(a, 1)
    let thisArg = argAt(a, 2)
    var outArr: seq[JsValue] = @[]
    var idx = 0
    try:
      let it = getIterator(r, src)
      while true:
        let (v, done) = iteratorNext(r, it)
        if done: break
        let mv = if mapFn.isCallable(): callValue(r, mapFn, thisArg, [v, jsInt(int64(idx))]) else: v
        outArr.add(mv)
        inc idx
    except JsException:
      if src.isObject():
        let ln = int(jsToUint32(r, getProp(r, src.objVal, "length")))
        for i in 0..<ln:
          let v = getProp(r, src.objVal, $i)
          let mv = if mapFn.isCallable(): callValue(r, mapFn, thisArg, [v, jsInt(int64(i))]) else: v
          outArr.add(mv)
      else:
        raise
    jsObj(newJsArray(r, outArr))
  )
  r.defineMethod(arrCtor, "fromAsync", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let p = newPromiseObj(r)
    try:
      let res = callValue(r, getProp(r, arrCtor, "from"), jsObj(arrCtor), a)
      settlePromise(r, p, res, false)
    except JsException as e:
      settlePromise(r, p, e.thrown, true)
    jsObj(p)
  )
  r.globalObj.defineValue("Array", jsObj(arrCtor))

# ---------------------------------------------------------------------------
# Map, Set, WeakMap, WeakSet, WeakRef
# ---------------------------------------------------------------------------

proc installMapSetWeak*(r: Realm) =
  # Map
  let mp = r.mapProto
  mp.symProps[r.symToStringTag.id] = JsProperty(value: jsStr("Map"), writable: false, enumerable: false, configurable: true)
  r.defineGetter(mp, "size", proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okMap: return jsInt(0)
    var c = 0
    for e in tv.objVal.mapEntries:
      if not e.deleted: inc c
    jsInt(int64(c))
  )
  r.defineMethod(mp, "set", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let m = tv.objVal; let k = argAt(a, 0); let v = argAt(a, 1)
    for i in 0..<m.mapEntries.len:
      if not m.mapEntries[i].deleted and sameValueZero(m.mapEntries[i].key, k):
        m.mapEntries[i].val = v
        return tv
    m.mapEntries.add((false, k, v))
    tv
  )
  r.defineMethod(mp, "get", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let m = tv.objVal; let k = argAt(a, 0)
    for e in m.mapEntries:
      if not e.deleted and sameValueZero(e.key, k): return e.val
    jsUndef()
  )
  r.defineMethod(mp, "has", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let m = tv.objVal; let k = argAt(a, 0)
    for e in m.mapEntries:
      if not e.deleted and sameValueZero(e.key, k): return jsBool(true)
    jsBool(false)
  )
  r.defineMethod(mp, "delete", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let m = tv.objVal; let k = argAt(a, 0)
    for i in 0..<m.mapEntries.len:
      if not m.mapEntries[i].deleted and sameValueZero(m.mapEntries[i].key, k):
        m.mapEntries[i].deleted = true
        return jsBool(true)
    jsBool(false)
  )
  r.defineMethod(mp, "clear", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    tv.objVal.mapEntries.setLen(0)
    jsUndef()
  )
  r.defineMethod(mp, "forEach", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0); let thisArg = argAt(a, 1)
    for e in tv.objVal.mapEntries:
      if not e.deleted:
        discard callValue(r, cb, thisArg, [e.val, e.key, tv])
    jsUndef()
  )
  proc makeMapIter(r: Realm, m: JsObject, mode: int): JsValue =
    var idx = 0
    let it = newJsObject(r, r.iteratorProto)
    r.defineMethod(it, "next", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      while idx < m.mapEntries.len and m.mapEntries[idx].deleted: inc idx
      let res = newJsObject(r2)
      if idx < m.mapEntries.len:
        let e = m.mapEntries[idx]; inc idx
        let v = case mode
          of 0: e.key
          of 1: e.val
          else: jsObj(newJsArray(r2, @[e.key, e.val]))
        res.defineValue("value", v, enumerable = true)
        res.defineValue("done", jsBool(false), enumerable = true)
      else:
        res.defineValue("value", jsUndef(), enumerable = true)
        res.defineValue("done", jsBool(true), enumerable = true)
      jsObj(res)
    )
    jsObj(it)
  r.defineMethod(mp, "keys", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue = makeMapIter(r, tv.objVal, 0))
  r.defineMethod(mp, "values", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue = makeMapIter(r, tv.objVal, 1))
  r.defineMethod(mp, "entries", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue = makeMapIter(r, tv.objVal, 2))
  mp.symProps[r.symIterator.id] = mp.props["entries"]

  let mapCtor = newNativeFunc(r, "Map", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let m = newJsObject(r, r.mapProto, okMap)
    if a.len > 0 and not a[0].isNullish():
      let it = getIterator(r, a[0])
      while true:
        let (entry, done) = iteratorNext(r, it)
        if done: break
        if not entry.isObject(): r.raiseTypeError("Iterator value is not an entry object")
        let k = getValueProp(r, entry, "0")
        let v = getValueProp(r, entry, "1")
        discard callValue(r, getProp(r, r.mapProto, "set"), jsObj(m), [k, v])
    jsObj(m)
  , isCtor = true)
  mapCtor.defineValue("prototype", jsObj(mp), writable = false)
  r.globalObj.defineValue("Map", jsObj(mapCtor))

  # Set (including ES2025 Set methods)
  let stp = r.setProto
  stp.symProps[r.symToStringTag.id] = JsProperty(value: jsStr("Set"), writable: false, enumerable: false, configurable: true)
  proc setHasVal(s: JsObject, v: JsValue): bool =
    for e in s.setEntries:
      if not e.deleted and sameValueZero(e.val, v): return true
    false
  r.defineGetter(stp, "size", proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    var c = 0
    for e in tv.objVal.setEntries:
      if not e.deleted: inc c
    jsInt(int64(c))
  )
  r.defineMethod(stp, "add", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = tv.objVal; let v = argAt(a, 0)
    if not setHasVal(s, v): s.setEntries.add((false, v))
    tv
  )
  r.defineMethod(stp, "has", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsBool(setHasVal(tv.objVal, argAt(a, 0)))
  )
  r.defineMethod(stp, "delete", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = tv.objVal; let v = argAt(a, 0)
    for i in 0..<s.setEntries.len:
      if not s.setEntries[i].deleted and sameValueZero(s.setEntries[i].val, v):
        s.setEntries[i].deleted = true
        return jsBool(true)
    jsBool(false)
  )
  r.defineMethod(stp, "clear", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    tv.objVal.setEntries.setLen(0)
    jsUndef()
  )
  r.defineMethod(stp, "forEach", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0); let thisArg = argAt(a, 1)
    for e in tv.objVal.setEntries:
      if not e.deleted: discard callValue(r, cb, thisArg, [e.val, e.val, tv])
    jsUndef()
  )
  r.defineMethod(stp, "values", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = tv.objVal
    var idx = 0
    let it = newJsObject(r, r.iteratorProto)
    r.defineMethod(it, "next", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      while idx < s.setEntries.len and s.setEntries[idx].deleted: inc idx
      let res = newJsObject(r2)
      if idx < s.setEntries.len:
        let v = s.setEntries[idx].val; inc idx
        res.defineValue("value", v, enumerable = true)
        res.defineValue("done", jsBool(false), enumerable = true)
      else:
        res.defineValue("value", jsUndef(), enumerable = true)
        res.defineValue("done", jsBool(true), enumerable = true)
      jsObj(res)
    )
    jsObj(it)
  )
  stp.props["keys"] = stp.props["values"]
  stp.symProps[r.symIterator.id] = stp.props["values"]
  # ES2025 Set methods
  r.defineMethod(stp, "union", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let res = newJsObject(r, r.setProto, okSet)
    for e in tv.objVal.setEntries:
      if not e.deleted: res.setEntries.add(e)
    let other = argAt(a, 0)
    if other.isObject() and other.objVal.kind == okSet:
      for e in other.objVal.setEntries:
        if not e.deleted and not setHasVal(res, e.val): res.setEntries.add(e)
    jsObj(res)
  )
  r.defineMethod(stp, "intersection", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let res = newJsObject(r, r.setProto, okSet)
    let other = argAt(a, 0).objVal
    for e in tv.objVal.setEntries:
      if not e.deleted and other != nil and setHasVal(other, e.val): res.setEntries.add(e)
    jsObj(res)
  )
  r.defineMethod(stp, "difference", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let res = newJsObject(r, r.setProto, okSet)
    let other = argAt(a, 0).objVal
    for e in tv.objVal.setEntries:
      if not e.deleted and (other == nil or not setHasVal(other, e.val)): res.setEntries.add(e)
    jsObj(res)
  )
  r.defineMethod(stp, "symmetricDifference", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let res = newJsObject(r, r.setProto, okSet)
    let other = argAt(a, 0).objVal
    for e in tv.objVal.setEntries:
      if not e.deleted and (other == nil or not setHasVal(other, e.val)): res.setEntries.add(e)
    if other != nil:
      for e in other.setEntries:
        if not e.deleted and not setHasVal(tv.objVal, e.val): res.setEntries.add(e)
    jsObj(res)
  )
  r.defineMethod(stp, "isSubsetOf", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let other = argAt(a, 0).objVal
    for e in tv.objVal.setEntries:
      if not e.deleted and (other == nil or not setHasVal(other, e.val)): return jsBool(false)
    jsBool(true)
  )
  r.defineMethod(stp, "isSupersetOf", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let other = argAt(a, 0).objVal
    if other != nil:
      for e in other.setEntries:
        if not e.deleted and not setHasVal(tv.objVal, e.val): return jsBool(false)
    jsBool(true)
  )
  r.defineMethod(stp, "isDisjointFrom", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let other = argAt(a, 0).objVal
    if other != nil:
      for e in tv.objVal.setEntries:
        if not e.deleted and setHasVal(other, e.val): return jsBool(false)
    jsBool(true)
  )

  let setCtor = newNativeFunc(r, "Set", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = newJsObject(r, r.setProto, okSet)
    if a.len > 0 and not a[0].isNullish():
      let it = getIterator(r, a[0])
      while true:
        let (v, done) = iteratorNext(r, it)
        if done: break
        if not setHasVal(s, v): s.setEntries.add((false, v))
    jsObj(s)
  , isCtor = true)
  setCtor.defineValue("prototype", jsObj(stp), writable = false)
  r.globalObj.defineValue("Set", jsObj(setCtor))

  # WeakMap
  let wmp = r.weakMapProto
  r.defineMethod(wmp, "set", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let k = argAt(a, 0); let v = argAt(a, 1)
    if not k.isObject(): r.raiseTypeError("Invalid value used as weak map key")
    for i in 0..<tv.objVal.weakMapEntries.len:
      if tv.objVal.weakMapEntries[i].key == k.objVal:
        tv.objVal.weakMapEntries[i].val = v
        return tv
    tv.objVal.weakMapEntries.add((k.objVal, v))
    tv
  )
  r.defineMethod(wmp, "get", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let k = argAt(a, 0)
    if not k.isObject(): return jsUndef()
    for e in tv.objVal.weakMapEntries:
      if e.key == k.objVal: return e.val
    jsUndef()
  )
  r.defineMethod(wmp, "has", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let k = argAt(a, 0)
    if not k.isObject(): return jsBool(false)
    for e in tv.objVal.weakMapEntries:
      if e.key == k.objVal: return jsBool(true)
    jsBool(false)
  )
  r.defineMethod(wmp, "delete", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let k = argAt(a, 0)
    if not k.isObject(): return jsBool(false)
    for i in 0..<tv.objVal.weakMapEntries.len:
      if tv.objVal.weakMapEntries[i].key == k.objVal:
        tv.objVal.weakMapEntries.delete(i)
        return jsBool(true)
    jsBool(false)
  )
  let wmCtor = newNativeFunc(r, "WeakMap", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsObj(newJsObject(r, r.weakMapProto, okWeakMap))
  , isCtor = true)
  wmCtor.defineValue("prototype", jsObj(wmp), writable = false)
  r.globalObj.defineValue("WeakMap", jsObj(wmCtor))

  # WeakSet
  let wsp = r.weakSetProto
  r.defineMethod(wsp, "add", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let k = argAt(a, 0)
    if not k.isObject(): r.raiseTypeError("Invalid value used in weak set")
    if k.objVal notin tv.objVal.weakSetEntries: tv.objVal.weakSetEntries.add(k.objVal)
    tv
  )
  r.defineMethod(wsp, "has", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let k = argAt(a, 0)
    jsBool(k.isObject() and k.objVal in tv.objVal.weakSetEntries)
  )
  r.defineMethod(wsp, "delete", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let k = argAt(a, 0)
    if not k.isObject(): return jsBool(false)
    let idx = tv.objVal.weakSetEntries.find(k.objVal)
    if idx >= 0: tv.objVal.weakSetEntries.delete(idx); return jsBool(true)
    jsBool(false)
  )
  let wsCtor = newNativeFunc(r, "WeakSet", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsObj(newJsObject(r, r.weakSetProto, okWeakSet))
  , isCtor = true)
  wsCtor.defineValue("prototype", jsObj(wsp), writable = false)
  r.globalObj.defineValue("WeakSet", jsObj(wsCtor))

  # WeakRef
  let wrp = r.weakRefProto
  r.defineMethod(wrp, "deref", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if tv.isObject() and tv.objVal.weakTarget != nil: jsObj(tv.objVal.weakTarget) else: jsUndef()
  )
  let wrCtor = newNativeFunc(r, "WeakRef", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let t = argAt(a, 0)
    if not t.isObject(): r.raiseTypeError("WeakRef: target must be an object")
    let wr = newJsObject(r, r.weakRefProto, okWeakRef)
    wr.weakTarget = t.objVal
    jsObj(wr)
  , isCtor = true)
  wrCtor.defineValue("prototype", jsObj(wrp), writable = false)
  r.globalObj.defineValue("WeakRef", jsObj(wrCtor))

# ---------------------------------------------------------------------------
# JSON (parse + stringify with reviver, replacer, space, depth & cycle checks)
# ---------------------------------------------------------------------------

proc jsonNodeToJs*(r: Realm, jn: JsonNode, depth = 0): JsValue =
  if depth > MaxJsonDepth:
    r.raiseRangeError("JSON nesting is too deep (more than " & $MaxJsonDepth & " levels)")
  case jn.kind
  of JNull: jsNull()
  of JBool: jsBool(jn.getBool())
  of JInt: jsNum(float64(jn.getBiggestInt()))
  of JFloat: jsNum(jn.getFloat())
  of JString: jsStr(jn.getStr())
  of JArray:
    var elems = newSeq[JsValue](jn.len)
    for i in 0..<jn.len:
      elems[i] = jsonNodeToJs(r, jn[i], depth + 1)
    jsObj(newJsArray(r, elems))
  of JObject:
    let o = newJsObject(r)
    for k, v in jn.pairs:
      o.props[k] = JsProperty(value: jsonNodeToJs(r, v, depth + 1), writable: true, enumerable: true, configurable: true)
    jsObj(o)

proc jsToJsonString*(r: Realm, v: JsValue, indentStr = "", depth = 0, stack: var HashSet[pointer], replacer: JsValue = jsUndef()): tuple[ok: bool, text: string] =
  if depth > MaxJsonDepth:
    r.raiseRangeError("JSON nesting is too deep (more than " & $MaxJsonDepth & " levels)")
  var val = v
  if val.isObject():
    let toJson = getProp(r, val.objVal, "toJSON")
    if toJson.isCallable():
      val = callValue(r, toJson, val, [jsStr("")])
  case val.kind
  of vkUndefined, vkHole, vkSymbol: return (false, "")
  of vkNull: return (true, "null")
  of vkBool: return (true, if val.boolVal: "true" else: "false")
  of vkNumber:
    if isNaN(val.numVal) or abs(val.numVal) == Inf: return (true, "null")
    return (true, jsNumberToString(val.numVal))
  of vkBigInt:
    r.raiseTypeError("Do not know how to serialize a BigInt")
  of vkString:
    return (true, escapeJson(val.strVal))
  of vkObject:
    let o = val.objVal
    if o.kind in {okFunction, okNativeFunc, okBoundFunc}: return (false, "")
    if o.kind == okBoxedPrimitive:
      return jsToJsonString(r, o.boxedVal, indentStr, depth, stack, replacer)
    let p = cast[pointer](o)
    if p in stack:
      r.raiseTypeError("Converting circular structure to JSON")
    stack.incl(p)
    defer: stack.excl(p)

    let nl = if indentStr.len > 0: "\n" else: ""
    let stepIndent = if indentStr.len > 0: indentStr.repeat(depth + 1) else: ""
    let closeIndent = if indentStr.len > 0: indentStr.repeat(depth) else: ""
    let colon = if indentStr.len > 0: ": " else: ":"

    if o.kind == okArray:
      if o.elements.len == 0: return (true, "[]")
      var parts: seq[string] = @[]
      for i, el in o.elements:
        var ev = if el.kind == vkHole: jsUndef() else: el
        if replacer.isCallable():
          ev = callValue(r, replacer, val, [jsStr($i), ev])
        let (ok, txt) = jsToJsonString(r, ev, indentStr, depth + 1, stack, replacer)
        parts.add(if ok: txt else: "null")
      if indentStr.len > 0:
        return (true, "[" & nl & stepIndent & parts.join("," & nl & stepIndent) & nl & closeIndent & "]")
      return (true, "[" & parts.join(",") & "]")
    else:
      var keys = ownEnumerableKeys(o)
      if replacer.isObject() and replacer.objVal.kind == okArray:
        var allow: seq[string] = @[]
        for el in replacer.objVal.elements:
          let ks = jsToString(r, el)
          if ks notin allow: allow.add(ks)
        keys = allow
      var parts: seq[string] = @[]
      for k in keys:
        var pv = getProp(r, o, k)
        if replacer.isCallable():
          pv = callValue(r, replacer, val, [jsStr(k), pv])
        let (ok, txt) = jsToJsonString(r, pv, indentStr, depth + 1, stack, replacer)
        if ok:
          parts.add(escapeJson(k) & colon & txt)
      if parts.len == 0: return (true, "{}")
      if indentStr.len > 0:
        return (true, "{" & nl & stepIndent & parts.join("," & nl & stepIndent) & nl & closeIndent & "}")
      return (true, "{" & parts.join(",") & "}")

proc installJSON*(r: Realm) =
  let jsonObj = newJsObject(r)
  jsonObj.symProps[r.symToStringTag.id] = JsProperty(value: jsStr("JSON"), writable: false, enumerable: false, configurable: true)
  r.defineMethod(jsonObj, "parse", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let txt = jsToString(r, argAt(a, 0))
    let reviver = argAt(a, 1)
    let jn =
      try: parseJson(txt)
      except JsonParsingError as e: r.raiseSyntaxError("JSON.parse: " & e.msg)
    let parsed = jsonNodeToJs(r, jn)
    if reviver.isCallable():
      proc revive(holder: JsObject, name: string, val: JsValue): JsValue =
        if val.isObject():
          for k in ownEnumerableKeys(val.objVal):
            let nv = revive(val.objVal, k, getProp(r, val.objVal, k))
            if nv.kind == vkUndefined: discard deleteProp(r, val.objVal, k)
            else: discard setProp(r, val.objVal, k, nv)
        callValue(r, reviver, jsObj(holder), [jsStr(name), val])
      let root = newJsObject(r)
      root.defineValue("", parsed, enumerable = true)
      return revive(root, "", parsed)
    parsed
  )
  r.defineMethod(jsonObj, "stringify", 3, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let val = argAt(a, 0)
    let replacer = argAt(a, 1)
    let spaceArg = argAt(a, 2)
    var indentStr = ""
    if spaceArg.kind == vkNumber:
      let n = clamp(int(spaceArg.numVal), 0, 10)
      indentStr = " ".repeat(n)
    elif spaceArg.kind == vkString:
      indentStr = if spaceArg.strVal.len > 10: spaceArg.strVal[0..<10] else: spaceArg.strVal
    var stack = initHashSet[pointer]()
    let (ok, txt) = jsToJsonString(r, val, indentStr, 0, stack, replacer)
    if not ok: return jsUndef()
    r.chargeMem(int64(txt.len))
    jsStr(txt)
  )
  r.globalObj.defineValue("JSON", jsObj(jsonObj))
