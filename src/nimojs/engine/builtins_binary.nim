## Binary & Text builtins: ArrayBuffer (resizable), DataView, TypedArrays (incl. Float16Array, base64/hex), TextEncoder, TextDecoder.

import std/[tables, strutils, base64]
import ./value
import ./vm

proc argAt(args: openArray[JsValue], i: int): JsValue {.inline.} =
  if i < args.len: args[i] else: jsUndef()

proc newArrayBuffer*(r: Realm, byteLen: int, maxByteLen = -1, resizable = false): JsObject =
  if byteLen < 0: r.raiseRangeError("Invalid ArrayBuffer length")
  r.chargeMem(int64(byteLen))
  result = newJsObject(r, r.arrayBufferProto, okArrayBuffer)
  result.bufData = newSeq[byte](byteLen)
  result.bufResizable = resizable
  result.bufMaxByteLen = if resizable and maxByteLen >= byteLen: maxByteLen else: byteLen

proc newTypedArray*(r: Realm, kind: TypedArrayKind, buf: JsObject, byteOffset, length: int): JsObject =
  let esz = taElemSize(kind)
  result = newJsObject(r, r.typedArrayProto, okTypedArray)
  result.taKind = kind
  result.taBuffer = buf
  result.taByteOffset = byteOffset
  result.taLen = length
  result.taByteLen = length * esz

proc installBinaryBuiltins*(r: Realm) =
  # ArrayBuffer
  let abp = r.arrayBufferProto
  abp.symProps[r.symToStringTag.id] = JsProperty(value: jsStr("ArrayBuffer"), writable: false, enumerable: false, configurable: true)
  r.defineMethod(abp, "slice", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okArrayBuffer: r.raiseTypeError("Not an ArrayBuffer")
    let buf = tv.objVal
    let ln = buf.bufData.len
    var sIdx = if a.len > 0 and a[0].kind != vkUndefined: int(jsToInt32(r, a[0])) else: 0
    var eIdx = if a.len > 1 and a[1].kind != vkUndefined: int(jsToInt32(r, a[1])) else: ln
    if sIdx < 0: sIdx = max(ln + sIdx, 0) else: sIdx = min(sIdx, ln)
    if eIdx < 0: eIdx = max(ln + eIdx, 0) else: eIdx = min(eIdx, ln)
    let newLen = max(0, eIdx - sIdx)
    let res = newArrayBuffer(r, newLen)
    for i in 0..<newLen: res.bufData[i] = buf.bufData[sIdx + i]
    jsObj(res)
  )
  r.defineMethod(abp, "resize", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okArrayBuffer: r.raiseTypeError("Not an ArrayBuffer")
    let buf = tv.objVal
    if not buf.bufResizable: r.raiseTypeError("ArrayBuffer is not resizable")
    let newLen = int(jsToInt32(r, argAt(a, 0)))
    if newLen < 0 or newLen > buf.bufMaxByteLen: r.raiseRangeError("Invalid resize length")
    buf.bufData.setLen(newLen)
    jsUndef()
  )
  r.defineMethod(abp, "transfer", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okArrayBuffer: r.raiseTypeError("Not an ArrayBuffer")
    let buf = tv.objVal
    if buf.bufDetached: r.raiseTypeError("Cannot transfer detached ArrayBuffer")
    let newLen = if a.len > 0 and a[0].kind != vkUndefined: int(jsToInt32(r, a[0])) else: buf.bufData.len
    let res = newArrayBuffer(r, newLen)
    let copyLen = min(newLen, buf.bufData.len)
    for i in 0..<copyLen: res.bufData[i] = buf.bufData[i]
    buf.bufData.setLen(0)
    buf.bufDetached = true
    jsObj(res)
  )

  let abCtor = newNativeFunc(r, "ArrayBuffer", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let byteLen = if a.len > 0: int(jsToInt32(r, a[0])) else: 0
    var maxLen = byteLen
    var resizable = false
    if a.len > 1 and a[1].isObject() and hasProp(r, a[1].objVal, "maxByteLength"):
      maxLen = int(jsToInt32(r, getProp(r, a[1].objVal, "maxByteLength")))
      if maxLen < byteLen: r.raiseRangeError("maxByteLength must be >= byteLength")
      resizable = true
    jsObj(newArrayBuffer(r, byteLen, maxLen, resizable))
  , isCtor = true)
  abCtor.defineValue("prototype", jsObj(abp), writable = false)
  r.defineMethod(abCtor, "isView", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let v = argAt(a, 0)
    jsBool(v.isObject() and v.objVal.kind in {okTypedArray, okDataView})
  )
  r.globalObj.defineValue("ArrayBuffer", jsObj(abCtor))

  # TypedArray.prototype
  let tap = r.typedArrayProto
  r.defineMethod(tap, "subarray", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let ta = tv.objVal
    let ln = ta.taLen
    var sIdx = if a.len > 0 and a[0].kind != vkUndefined: int(jsToInt32(r, a[0])) else: 0
    var eIdx = if a.len > 1 and a[1].kind != vkUndefined: int(jsToInt32(r, a[1])) else: ln
    if sIdx < 0: sIdx = max(ln + sIdx, 0) else: sIdx = min(sIdx, ln)
    if eIdx < 0: eIdx = max(ln + eIdx, 0) else: eIdx = min(eIdx, ln)
    let newLen = max(0, eIdx - sIdx)
    jsObj(newTypedArray(r, ta.taKind, ta.taBuffer, ta.taByteOffset + sIdx * taElemSize(ta.taKind), newLen))
  )
  r.defineMethod(tap, "slice", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let ta = tv.objVal
    let ln = ta.taLen
    var sIdx = if a.len > 0 and a[0].kind != vkUndefined: int(jsToInt32(r, a[0])) else: 0
    var eIdx = if a.len > 1 and a[1].kind != vkUndefined: int(jsToInt32(r, a[1])) else: ln
    if sIdx < 0: sIdx = max(ln + sIdx, 0) else: sIdx = min(sIdx, ln)
    if eIdx < 0: eIdx = max(ln + eIdx, 0) else: eIdx = min(eIdx, ln)
    let newLen = max(0, eIdx - sIdx)
    let buf = newArrayBuffer(r, newLen * taElemSize(ta.taKind))
    let res = newTypedArray(r, ta.taKind, buf, 0, newLen)
    for i in 0..<newLen:
      writeTypedArrayElem(r, res, i, readTypedArrayElem(ta, sIdx + i))
    jsObj(res)
  )
  r.defineMethod(tap, "set", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let ta = tv.objVal
    let src = argAt(a, 0)
    let off = if a.len > 1: int(jsToInt32(r, a[1])) else: 0
    if off < 0: r.raiseRangeError("offset is out of bounds")
    if src.isObject() and src.objVal.kind == okTypedArray:
      if off + src.objVal.taLen > ta.taLen: r.raiseRangeError("offset is out of bounds")
      for i in 0..<src.objVal.taLen:
        writeTypedArrayElem(r, ta, off + i, readTypedArrayElem(src.objVal, i))
    elif src.isObject() and src.objVal.kind == okArray:
      if off + src.objVal.elements.len > ta.taLen: r.raiseRangeError("offset is out of bounds")
      for i, el in src.objVal.elements:
        writeTypedArrayElem(r, ta, off + i, el)
    jsUndef()
  )
  r.defineMethod(tap, "fill", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let ta = tv.objVal
    let v = argAt(a, 0)
    var sIdx = if a.len > 1 and a[1].kind != vkUndefined: int(jsToInt32(r, a[1])) else: 0
    var eIdx = if a.len > 2 and a[2].kind != vkUndefined: int(jsToInt32(r, a[2])) else: ta.taLen
    if sIdx < 0: sIdx = max(ta.taLen + sIdx, 0) else: sIdx = min(sIdx, ta.taLen)
    if eIdx < 0: eIdx = max(ta.taLen + eIdx, 0) else: eIdx = min(eIdx, ta.taLen)
    for i in sIdx..<eIdx: writeTypedArrayElem(r, ta, i, v)
    tv
  )
  r.defineMethod(tap, "join", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let ta = tv.objVal
    let sep = if a.len > 0 and a[0].kind != vkUndefined: jsToString(r, a[0]) else: ","
    var parts: seq[string] = @[]
    for i in 0..<ta.taLen: parts.add(jsToString(r, readTypedArrayElem(ta, i)))
    jsStr(parts.join(sep))
  )
  r.defineMethod(tap, "toString", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    callValue(r, getProp(r, r.typedArrayProto, "join"), tv, [])
  )
  # Uint8Array.prototype.toBase64 / toHex (TC39 Uint8Array Base64/Hex)
  r.defineMethod(tap, "toBase64", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let ta = tv.objVal
    var s = newString(ta.taByteLen)
    for i in 0..<ta.taByteLen: s[i] = chr(ta.taBuffer.bufData[ta.taByteOffset + i])
    jsStr(encode(s))
  )
  r.defineMethod(tap, "toHex", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let ta = tv.objVal
    const hex = "0123456789abcdef"
    var s = newStringOfCap(ta.taByteLen * 2)
    for i in 0..<ta.taByteLen:
      let b = ta.taBuffer.bufData[ta.taByteOffset + i]
      s.add(hex[int(b shr 4)])
      s.add(hex[int(b and 0xF'u8)])
    jsStr(s)
  )
  tap.symProps[r.symIterator.id] = JsProperty(
    value: jsObj(newNativeFunc(r, "[Symbol.iterator]", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
      let ta = tv.objVal
      var idx = 0
      let it = newJsObject(r, r.iteratorProto)
      r.defineMethod(it, "next", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
        let res = newJsObject(r2)
        if idx < ta.taLen:
          let v = readTypedArrayElem(ta, idx); inc idx
          res.defineValue("value", v, enumerable = true)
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

  proc makeTypedArrayCtor(name: string, kind: TypedArrayKind): JsObject =
    let esz = taElemSize(kind)
    let ctor = newNativeFunc(r, name, 3, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
      let first = argAt(a, 0)
      if first.kind == vkUndefined:
        return jsObj(newTypedArray(r, kind, newArrayBuffer(r, 0), 0, 0))
      if first.kind == vkNumber:
        let ln = int(jsToInt32(r, first))
        if ln < 0: r.raiseRangeError("Invalid typed array length")
        return jsObj(newTypedArray(r, kind, newArrayBuffer(r, ln * esz), 0, ln))
      if first.isObject() and first.objVal.kind == okArrayBuffer:
        let buf = first.objVal
        let byteOff = if a.len > 1 and a[1].kind != vkUndefined: int(jsToInt32(r, a[1])) else: 0
        let ln = if a.len > 2 and a[2].kind != vkUndefined: int(jsToInt32(r, a[2])) else: (buf.bufData.len - byteOff) div esz
        return jsObj(newTypedArray(r, kind, buf, byteOff, ln))
      if first.isObject() and first.objVal.kind == okArray:
        let ln = first.objVal.elements.len
        let ta = newTypedArray(r, kind, newArrayBuffer(r, ln * esz), 0, ln)
        for i, el in first.objVal.elements: writeTypedArrayElem(r, ta, i, el)
        return jsObj(ta)
      if first.isObject() and first.objVal.kind == okTypedArray:
        let ln = first.objVal.taLen
        let ta = newTypedArray(r, kind, newArrayBuffer(r, ln * esz), 0, ln)
        for i in 0..<ln: writeTypedArrayElem(r, ta, i, readTypedArrayElem(first.objVal, i))
        return jsObj(ta)
      # Generic iterable
      let it = getIterator(r, first)
      var vals: seq[JsValue] = @[]
      while true:
        let (v, done) = iteratorNext(r, it)
        if done: break
        vals.add(v)
      let ta = newTypedArray(r, kind, newArrayBuffer(r, vals.len * esz), 0, vals.len)
      for i, v in vals: writeTypedArrayElem(r, ta, i, v)
      jsObj(ta)
    , isCtor = true)
    ctor.defineValue("BYTES_PER_ELEMENT", jsInt(int64(esz)), writable = false)
    ctor.defineValue("prototype", jsObj(tap), writable = false)
    r.defineMethod(ctor, "from", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
      constructValue(r, jsObj(ctor), [argAt(a, 0)])
    )
    r.defineMethod(ctor, "of", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
      constructValue(r, jsObj(ctor), [jsObj(newJsArray(r, @a))])
    )
    if kind == taUint8:
      r.defineMethod(ctor, "fromBase64", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
        let raw = decode(jsToString(r, argAt(a, 0)).strip())
        let buf = newArrayBuffer(r, raw.len)
        for i, c in raw: buf.bufData[i] = byte(ord(c))
        jsObj(newTypedArray(r, taUint8, buf, 0, raw.len))
      )
      r.defineMethod(ctor, "fromHex", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
        let hx = jsToString(r, argAt(a, 0))
        if (hx.len and 1) != 0: r.raiseSyntaxError("Invalid hex string")
        let n = hx.len div 2
        let buf = newArrayBuffer(r, n)
        for i in 0..<n:
          buf.bufData[i] = byte(parseHexInt(hx[i*2 .. i*2+1]))
        jsObj(newTypedArray(r, taUint8, buf, 0, n))
      )
    ctor

  r.globalObj.defineValue("Int8Array", jsObj(makeTypedArrayCtor("Int8Array", taInt8)))
  r.globalObj.defineValue("Uint8Array", jsObj(makeTypedArrayCtor("Uint8Array", taUint8)))
  r.globalObj.defineValue("Uint8ClampedArray", jsObj(makeTypedArrayCtor("Uint8ClampedArray", taUint8Clamped)))
  r.globalObj.defineValue("Int16Array", jsObj(makeTypedArrayCtor("Int16Array", taInt16)))
  r.globalObj.defineValue("Uint16Array", jsObj(makeTypedArrayCtor("Uint16Array", taUint16)))
  r.globalObj.defineValue("Int32Array", jsObj(makeTypedArrayCtor("Int32Array", taInt32)))
  r.globalObj.defineValue("Uint32Array", jsObj(makeTypedArrayCtor("Uint32Array", taUint32)))
  r.globalObj.defineValue("Float16Array", jsObj(makeTypedArrayCtor("Float16Array", taFloat16)))
  r.globalObj.defineValue("Float32Array", jsObj(makeTypedArrayCtor("Float32Array", taFloat32)))
  r.globalObj.defineValue("Float64Array", jsObj(makeTypedArrayCtor("Float64Array", taFloat64)))
  r.globalObj.defineValue("BigInt64Array", jsObj(makeTypedArrayCtor("BigInt64Array", taBigInt64)))
  r.globalObj.defineValue("BigUint64Array", jsObj(makeTypedArrayCtor("BigUint64Array", taBigUint64)))

  # DataView
  let dvp = r.dataViewProto
  r.defineMethod(dvp, "getUint8", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let dv = tv.objVal; let off = dv.taByteOffset + int(jsToInt32(r, argAt(a, 0)))
    jsInt(int64(dv.taBuffer.bufData[off]))
  )
  r.defineMethod(dvp, "setUint8", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let dv = tv.objVal; let off = dv.taByteOffset + int(jsToInt32(r, argAt(a, 0)))
    dv.taBuffer.bufData[off] = byte(jsToInt32(r, argAt(a, 1)) and 0xFF)
    jsUndef()
  )
  r.defineMethod(dvp, "getInt32", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let dv = tv.objVal; let off = dv.taByteOffset + int(jsToInt32(r, argAt(a, 0)))
    let le = jsToBoolean(argAt(a, 1))
    let d = dv.taBuffer.bufData
    let u =
      if le: uint32(d[off]) or (uint32(d[off+1]) shl 8) or (uint32(d[off+2]) shl 16) or (uint32(d[off+3]) shl 24)
      else: (uint32(d[off]) shl 24) or (uint32(d[off+1]) shl 16) or (uint32(d[off+2]) shl 8) or uint32(d[off+3])
    jsInt(int64(cast[int32](u)))
  )
  r.defineMethod(dvp, "setInt32", 3, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let dv = tv.objVal; let off = dv.taByteOffset + int(jsToInt32(r, argAt(a, 0)))
    let u = jsToUint32(r, argAt(a, 1)); let le = jsToBoolean(argAt(a, 2))
    if le:
      for i in 0..<4: dv.taBuffer.bufData[off + i] = byte((u shr (i * 8)) and 0xFF'u32)
    else:
      for i in 0..<4: dv.taBuffer.bufData[off + i] = byte((u shr ((3 - i) * 8)) and 0xFF'u32)
    jsUndef()
  )
  let dvCtor = newNativeFunc(r, "DataView", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let bufArg = argAt(a, 0)
    if not bufArg.isObject() or bufArg.objVal.kind != okArrayBuffer: r.raiseTypeError("First argument to DataView constructor must be an ArrayBuffer")
    let buf = bufArg.objVal
    let byteOff = if a.len > 1 and a[1].kind != vkUndefined: int(jsToInt32(r, a[1])) else: 0
    let byteLen = if a.len > 2 and a[2].kind != vkUndefined: int(jsToInt32(r, a[2])) else: buf.bufData.len - byteOff
    let dv = newJsObject(r, r.dataViewProto, okDataView)
    dv.taBuffer = buf; dv.taByteOffset = byteOff; dv.taByteLen = byteLen
    dv.defineValue("buffer", jsObj(buf), writable = false)
    dv.defineValue("byteOffset", jsInt(int64(byteOff)), writable = false)
    dv.defineValue("byteLength", jsInt(int64(byteLen)), writable = false)
    jsObj(dv)
  , isCtor = true)
  dvCtor.defineValue("prototype", jsObj(dvp), writable = false)
  r.globalObj.defineValue("DataView", jsObj(dvCtor))

  # TextEncoder / TextDecoder
  let teProto = newJsObject(r)
  teProto.defineValue("encoding", jsStr("utf-8"), writable = false, enumerable = true)
  r.defineMethod(teProto, "encode", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = if a.len > 0 and a[0].kind != vkUndefined: jsToString(r, a[0]) else: ""
    let buf = newArrayBuffer(r, s.len)
    for i, c in s: buf.bufData[i] = byte(ord(c))
    jsObj(newTypedArray(r, taUint8, buf, 0, s.len))
  )
  let teCtor = newNativeFunc(r, "TextEncoder", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsObj(newJsObject(r, teProto))
  , isCtor = true)
  teCtor.defineValue("prototype", jsObj(teProto), writable = false)
  r.globalObj.defineValue("TextEncoder", jsObj(teCtor))

  let tdProto = newJsObject(r)
  tdProto.defineValue("encoding", jsStr("utf-8"), writable = false, enumerable = true)
  r.defineMethod(tdProto, "decode", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let inp = argAt(a, 0)
    if inp.isNullish(): return jsStr("")
    if inp.isObject() and inp.objVal.kind == okTypedArray:
      let ta = inp.objVal
      var s = newString(ta.taByteLen)
      for i in 0..<ta.taByteLen: s[i] = chr(ta.taBuffer.bufData[ta.taByteOffset + i])
      return jsStr(s)
    if inp.isObject() and inp.objVal.kind == okArrayBuffer:
      let buf = inp.objVal
      var s = newString(buf.bufData.len)
      for i, b in buf.bufData: s[i] = chr(b)
      return jsStr(s)
    jsStr("")
  )
  let tdCtor = newNativeFunc(r, "TextDecoder", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let o = newJsObject(r, tdProto)
    if a.len > 0 and a[0].kind != vkUndefined:
      o.defineValue("encoding", jsStr(jsToString(r, a[0]).toLowerAscii()), writable = false, enumerable = true)
    jsObj(o)
  , isCtor = true)
  tdCtor.defineValue("prototype", jsObj(tdProto), writable = false)
  r.globalObj.defineValue("TextDecoder", jsObj(tdCtor))
