## Realm construction and intrinsic initialization (with optional frozen intrinsics like moejs SES lockdown).

import ./value
import ./vm
import ./builtins_core
import ./builtins_collections
import ./builtins_binary
import ./builtins_async
import ./builtins_date

proc newRealm*(opts = RealmOptions()): Realm =
  result = Realm(
    id: nextRealmId(),
    opts: opts
  )
  let r = result

  # Wire VM callbacks
  r.callFn = proc(r: Realm, callee, thisVal: JsValue, args: openArray[JsValue]): JsValue =
    callValue(r, callee, thisVal, args)
  r.constructFn = proc(r: Realm, callee: JsValue, args: openArray[JsValue], newTarget: JsValue): JsValue =
    constructValue(r, callee, args, newTarget)
  r.evalSourceFn = proc(r: Realm, src: string, isStrict: bool, isDirect: bool): JsValue =
    evalDynamicSource(r, src, isStrict, isDirect)

  # Well-known symbols
  r.symIterator = newSymbol("Symbol.iterator")
  r.symAsyncIterator = newSymbol("Symbol.asyncIterator")
  r.symToStringTag = newSymbol("Symbol.toStringTag")
  r.symToPrimitive = newSymbol("Symbol.toPrimitive")
  r.symHasInstance = newSymbol("Symbol.hasInstance")
  r.symSpecies = newSymbol("Symbol.species")
  r.symIsConcatSpreadable = newSymbol("Symbol.isConcatSpreadable")
  r.symMatch = newSymbol("Symbol.match")
  r.symReplace = newSymbol("Symbol.replace")
  r.symSearch = newSymbol("Symbol.search")
  r.symSplit = newSymbol("Symbol.split")
  r.symUnscopables = newSymbol("Symbol.unscopables")

  # Bootstrap core prototype hierarchy
  r.objectProto = JsObject(kind: okOrdinary, realm: r, proto: nil, extensible: true)
  r.functionProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.arrayProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.stringProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.numberProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.booleanProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.symbolProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.bigIntProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.regexpProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.dateProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.errorProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.typeErrorProto = JsObject(kind: okOrdinary, realm: r, proto: r.errorProto, extensible: true)
  r.rangeErrorProto = JsObject(kind: okOrdinary, realm: r, proto: r.errorProto, extensible: true)
  r.referenceErrorProto = JsObject(kind: okOrdinary, realm: r, proto: r.errorProto, extensible: true)
  r.syntaxErrorProto = JsObject(kind: okOrdinary, realm: r, proto: r.errorProto, extensible: true)
  r.uriErrorProto = JsObject(kind: okOrdinary, realm: r, proto: r.errorProto, extensible: true)
  r.evalErrorProto = JsObject(kind: okOrdinary, realm: r, proto: r.errorProto, extensible: true)
  r.aggregateErrorProto = JsObject(kind: okOrdinary, realm: r, proto: r.errorProto, extensible: true)
  r.promiseProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.iteratorProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.generatorProto = JsObject(kind: okOrdinary, realm: r, proto: r.iteratorProto, extensible: true)
  r.asyncGeneratorProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.mapProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.setProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.weakMapProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.weakSetProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.weakRefProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.arrayBufferProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.typedArrayProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)
  r.dataViewProto = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)

  r.globalObj = JsObject(kind: okOrdinary, realm: r, proto: r.objectProto, extensible: true)

  # Install all ECMAScript builtins
  installObject(r)
  installFunction(r)
  installBooleanNumberMath(r)
  installStringAndRegExp(r)
  installSymbolBigIntErrorGlobals(r)
  installArray(r)
  installMapSetWeak(r)
  installJSON(r)
  installBinaryBuiltins(r)
  installAsyncProxyReflect(r)
  installDateAndIntl(r)

  # Freeze intrinsics by default (moejs SES lockdown model) unless MutableIntrinsics is true
  if not opts.mutableIntrinsics:
    for proto in [
      r.objectProto, r.functionProto, r.arrayProto, r.stringProto,
      r.numberProto, r.booleanProto, r.symbolProto, r.bigIntProto,
      r.regexpProto, r.dateProto, r.errorProto, r.typeErrorProto,
      r.rangeErrorProto, r.referenceErrorProto, r.syntaxErrorProto,
      r.uriErrorProto, r.evalErrorProto, r.aggregateErrorProto,
      r.promiseProto, r.iteratorProto, r.generatorProto, r.asyncGeneratorProto,
      r.mapProto, r.setProto, r.weakMapProto, r.weakSetProto, r.weakRefProto,
      r.arrayBufferProto, r.typedArrayProto, r.dataViewProto
    ]:
      freezeObject(proto)

  # Setup allocations do not count against the first request budget
  r.resetAllocation()
