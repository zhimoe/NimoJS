## Date and Intl builtins.

import std/[tables, times, math, strutils]
import ./value
import ./vm

proc argAt(args: openArray[JsValue], i: int): JsValue {.inline.} =
  if i < args.len: args[i] else: jsUndef()

proc nowMs*(): float64 =
  let t = getTime()
  float64(t.toUnix()) * 1000.0 + float64(t.nanosecond div 1_000_000)

proc msToUtcDateTime(ms: float64): DateTime =
  let secs = int64(floor(ms / 1000.0))
  let ns = int((ms - float64(secs) * 1000.0) * 1_000_000.0)
  initTime(secs, clamp(ns, 0, 999_999_999)).utc()

proc parseDateString(s: string): float64 =
  let t = s.strip()
  if t.len == 0: return NaN
  const fmts = [
    "yyyy-MM-dd'T'HH:mm:ss'.'fffzzz",
    "yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'",
    "yyyy-MM-dd'T'HH:mm:sszzz",
    "yyyy-MM-dd'T'HH:mm:ss'Z'",
    "yyyy-MM-dd'T'HH:mm:ss",
    "yyyy-MM-dd HH:mm:ss",
    "yyyy-MM-dd",
    "ddd, dd MMM yyyy HH:mm:ss 'GMT'"
  ]
  for f in fmts:
    try:
      let dt = parse(t, f, utc())
      let tm = dt.toTime()
      return float64(tm.toUnix()) * 1000.0 + float64(tm.nanosecond div 1_000_000)
    except TimeParseError:
      discard
  NaN

proc makeUtcMs(year, month, day, hour, minute, sec, ms: int): float64 =
  var y = year
  if y >= 0 and y <= 99: y += 1900
  # Normalize month overflow
  let totalMonths = y * 12 + month
  let ny = floorDiv(totalMonths, 12)
  let nm = floorMod(totalMonths, 12) + 1
  let base = dateTime(ny, Month(nm), 1, 0, 0, 0, 0, utc()).toTime()
  let extraMs = int64(day - 1) * 86400_000'i64 + int64(hour) * 3600_000'i64 +
                int64(minute) * 60_000'i64 + int64(sec) * 1000'i64 + int64(ms)
  float64(base.toUnix()) * 1000.0 + float64(extraMs)

proc installDateAndIntl*(r: Realm) =
  let dp = r.dateProto
  r.defineMethod(dp, "getTime", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if not tv.isObject() or tv.objVal.kind != okDate: r.raiseTypeError("Not a Date")
    jsNum(tv.objVal.dateMs)
  )
  dp.props["valueOf"] = dp.props["getTime"]
  r.defineMethod(dp, "getUTCFullYear", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(msToUtcDateTime(tv.objVal.dateMs).year))
  )
  r.defineMethod(dp, "getUTCMonth", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(ord(msToUtcDateTime(tv.objVal.dateMs).month) - 1))
  )
  r.defineMethod(dp, "getUTCDate", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(msToUtcDateTime(tv.objVal.dateMs).monthday))
  )
  r.defineMethod(dp, "getUTCDay", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    let wd = msToUtcDateTime(tv.objVal.dateMs).weekday
    jsInt(int64((ord(wd) + 1) mod 7)) # Sunday=0
  )
  r.defineMethod(dp, "getUTCHours", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(msToUtcDateTime(tv.objVal.dateMs).hour))
  )
  r.defineMethod(dp, "getUTCMinutes", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(msToUtcDateTime(tv.objVal.dateMs).minute))
  )
  r.defineMethod(dp, "getUTCSeconds", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(msToUtcDateTime(tv.objVal.dateMs).second))
  )
  r.defineMethod(dp, "getUTCMilliseconds", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(msToUtcDateTime(tv.objVal.dateMs).nanosecond div 1_000_000))
  )
  # Local getters (apply tzOffsetMinutes if custom, else local)
  proc localDt(r: Realm, ms: float64): DateTime =
    let secs = int64(floor(ms / 1000.0))
    let ns = int((ms - float64(secs) * 1000.0) * 1_000_000.0)
    if r.opts.useCustomTz:
      let adj = secs - int64(r.opts.tzOffsetMinutes) * 60
      return initTime(adj, clamp(ns, 0, 999_999_999)).utc()
    initTime(secs, clamp(ns, 0, 999_999_999)).local()

  r.defineMethod(dp, "getFullYear", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(localDt(r, tv.objVal.dateMs).year))
  )
  r.defineMethod(dp, "getMonth", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(ord(localDt(r, tv.objVal.dateMs).month) - 1))
  )
  r.defineMethod(dp, "getDate", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(localDt(r, tv.objVal.dateMs).monthday))
  )
  r.defineMethod(dp, "getDay", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64((ord(localDt(r, tv.objVal.dateMs).weekday) + 1) mod 7))
  )
  r.defineMethod(dp, "getHours", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(localDt(r, tv.objVal.dateMs).hour))
  )
  r.defineMethod(dp, "getMinutes", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(localDt(r, tv.objVal.dateMs).minute))
  )
  r.defineMethod(dp, "getSeconds", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(localDt(r, tv.objVal.dateMs).second))
  )
  r.defineMethod(dp, "getMilliseconds", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNum(NaN)
    jsInt(int64(localDt(r, tv.objVal.dateMs).nanosecond div 1_000_000))
  )
  r.defineMethod(dp, "getTimezoneOffset", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if r.opts.useCustomTz: return jsInt(int64(r.opts.tzOffsetMinutes))
    jsInt(int64(localDt(r, tv.objVal.dateMs).utcOffset div 60))
  )
  r.defineMethod(dp, "setTime", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    tv.objVal.dateMs = jsToNumber(r, argAt(a, 0))
    jsNum(tv.objVal.dateMs)
  )
  r.defineMethod(dp, "toISOString", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): r.raiseRangeError("Invalid time value")
    let dt = msToUtcDateTime(tv.objVal.dateMs)
    let ms = dt.nanosecond div 1_000_000
    jsStr(dt.format("yyyy-MM-dd'T'HH:mm:ss") & "." & align($ms, 3, '0') & "Z")
  )
  r.defineMethod(dp, "toUTCString", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsStr("Invalid Date")
    jsStr(msToUtcDateTime(tv.objVal.dateMs).format("ddd, dd MMM yyyy HH:mm:ss 'GMT'"))
  )
  r.defineMethod(dp, "toString", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsStr("Invalid Date")
    jsStr(localDt(r, tv.objVal.dateMs).format("ddd MMM dd yyyy HH:mm:ss 'GMT'zzz"))
  )
  r.defineMethod(dp, "toJSON", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if isNaN(tv.objVal.dateMs): return jsNull()
    callValue(r, getProp(r, r.dateProto, "toISOString"), tv, [])
  )

  let dateCtor = newNativeFunc(r, "Date", 7, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let d = newJsObject(r, r.dateProto, okDate)
    if a.len == 0:
      d.dateMs = nowMs()
    elif a.len == 1:
      let v = a[0]
      if v.isObject() and v.objVal.kind == okDate:
        d.dateMs = v.objVal.dateMs
      elif v.kind == vkString:
        d.dateMs = parseDateString(v.strVal)
      else:
        d.dateMs = jsToNumber(r, v)
    else:
      let yr = int(jsToInt32(r, a[0]))
      let mo = int(jsToInt32(r, a[1]))
      let dy = if a.len > 2: int(jsToInt32(r, a[2])) else: 1
      let hr = if a.len > 3: int(jsToInt32(r, a[3])) else: 0
      let mn = if a.len > 4: int(jsToInt32(r, a[4])) else: 0
      let sc = if a.len > 5: int(jsToInt32(r, a[5])) else: 0
      let ms = if a.len > 6: int(jsToInt32(r, a[6])) else: 0
      d.dateMs = makeUtcMs(yr, mo, dy, hr, mn, sc, ms)
    jsObj(d)
  , isCtor = true)
  dateCtor.defineValue("prototype", jsObj(dp), writable = false)
  r.defineMethod(dateCtor, "now", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue = jsNum(nowMs()))
  r.defineMethod(dateCtor, "parse", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsNum(parseDateString(jsToString(r, argAt(a, 0))))
  )
  r.defineMethod(dateCtor, "UTC", 7, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    if a.len == 0: return jsNum(NaN)
    let yr = int(jsToInt32(r, a[0]))
    let mo = if a.len > 1: int(jsToInt32(r, a[1])) else: 0
    let dy = if a.len > 2: int(jsToInt32(r, a[2])) else: 1
    let hr = if a.len > 3: int(jsToInt32(r, a[3])) else: 0
    let mn = if a.len > 4: int(jsToInt32(r, a[4])) else: 0
    let sc = if a.len > 5: int(jsToInt32(r, a[5])) else: 0
    let ms = if a.len > 6: int(jsToInt32(r, a[6])) else: 0
    jsNum(makeUtcMs(yr, mo, dy, hr, mn, sc, ms))
  )
  r.globalObj.defineValue("Date", jsObj(dateCtor))

  # Intl (basic Intl.NumberFormat, Intl.DateTimeFormat, Intl.Locale, Intl.PluralRules)
  let intlObj = newJsObject(r)
  intlObj.symProps[r.symToStringTag.id] = JsProperty(value: jsStr("Intl"), writable: false, enumerable: false, configurable: true)
  let nfCtor = newNativeFunc(r, "NumberFormat", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let loc = if a.len > 0 and a[0].kind == vkString: a[0].strVal else: (if r.opts.locale.len > 0: r.opts.locale else: "en-US")
    let o = newJsObject(r)
    r.defineMethod(o, "format", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let n = jsToNumber(r2, argAt(a2, 0))
      jsStr(jsNumberToString(n))
    )
    r.defineMethod(o, "resolvedOptions", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let ro = newJsObject(r2)
      ro.defineValue("locale", jsStr(loc), enumerable = true)
      jsObj(ro)
    )
    jsObj(o)
  , isCtor = true)
  let dtfCtor = newNativeFunc(r, "DateTimeFormat", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let loc = if a.len > 0 and a[0].kind == vkString: a[0].strVal else: (if r.opts.locale.len > 0: r.opts.locale else: "en-US")
    let o = newJsObject(r)
    r.defineMethod(o, "format", 1, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let arg = argAt(a2, 0)
      let ms = if arg.isObject() and arg.objVal.kind == okDate: arg.objVal.dateMs
               elif arg.kind == vkUndefined: nowMs()
               else: jsToNumber(r2, arg)
      jsStr(msToUtcDateTime(ms).format("yyyy-MM-dd HH:mm:ss"))
    )
    r.defineMethod(o, "resolvedOptions", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue =
      let ro = newJsObject(r2)
      ro.defineValue("locale", jsStr(loc), enumerable = true)
      jsObj(ro)
    )
    jsObj(o)
  , isCtor = true)
  let locCtor = newNativeFunc(r, "Locale", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let tag = jsToString(r, argAt(a, 0))
    let parts = tag.split('-')
    let o = newJsObject(r)
    o.defineValue("baseName", jsStr(tag), enumerable = true)
    o.defineValue("language", jsStr(if parts.len > 0: parts[0] else: "en"), enumerable = true)
    o.defineValue("region", if parts.len > 1: jsStr(parts[^1]) else: jsUndef(), enumerable = true)
    r.defineMethod(o, "toString", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue = jsStr(tag))
    jsObj(o)
  , isCtor = true)
  intlObj.defineValue("NumberFormat", jsObj(nfCtor))
  intlObj.defineValue("DateTimeFormat", jsObj(dtfCtor))
  intlObj.defineValue("Locale", jsObj(locCtor))
  r.globalObj.defineValue("Intl", jsObj(intlObj))
