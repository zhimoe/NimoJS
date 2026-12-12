## Sandboxed Node.js modules for nimojs: node:fs, node:fs/promises, node:buffer, node:path.
## Every path resolves strictly inside rootDir (no `..` or symlink escape).
## Read-only by default unless allowWrite = true. Memory-accounted and Node-compatible error codes.

import std/[os, strutils, base64, tables, times]
import ../../nimojs
import ../engine/[value, vm, builtins_binary]

type
  FsAllowHook* = proc(op: string, relPath: string): bool {.closure.}

  NodeOptions* = object
    rootDir*: string
    allowWrite*: bool
    allowHook*: FsAllowHook
    installGlobalBuffer*: bool

proc argAt(args: openArray[JsValue], i: int): JsValue {.inline.} =
  if i < args.len: args[i] else: jsUndef()

proc makeNodeError(r: Realm, code, syscall, path, msg: string): JsObject =
  let fullMsg = code & ": " & msg & (if path.len > 0: ", " & syscall & " '" & path & "'" else: "")
  let err = newJsError(r, "Error", fullMsg)
  err.defineValue("code", jsStr(code), enumerable = true)
  err.defineValue("syscall", jsStr(syscall), enumerable = true)
  if path.len > 0: err.defineValue("path", jsStr(path), enumerable = true)
  err

proc raiseNodeErr(r: Realm, code, syscall, path, msg: string) {.noreturn.} =
  raise newJsException(r, jsObj(makeNodeError(r, code, syscall, path, msg)))

proc resolveSandboxPath(r: Realm, rootCanon: string, rawPath: string, syscall: string, mustExist = false): tuple[full: string, rel: string] =
  if rootCanon.len == 0:
    raiseNodeErr(r, "EACCES", syscall, rawPath, "no root directory configured")
  if '\0' in rawPath:
    raiseNodeErr(r, "EINVAL", syscall, rawPath, "path contains null byte")
  # Strip leading slashes so paths are always relative to sandbox root
  var cleaned = rawPath.replace('\\', '/')
  while cleaned.startsWith("/"): cleaned = cleaned[1..^1]
  let joined = normalizedPath(rootCanon / cleaned)
  # Check lexical prefix containment
  if joined != rootCanon and not joined.startsWith(rootCanon & DirSep):
    raiseNodeErr(r, "EACCES", syscall, rawPath, "permission denied (escapes sandbox root)")

  # Check symlink escape on existing path or deepest existing ancestor
  var checkPath = joined
  while checkPath.len > rootCanon.len and not (fileExists(checkPath) or dirExists(checkPath) or symlinkExists(checkPath)):
    checkPath = parentDir(checkPath)
  if fileExists(checkPath) or dirExists(checkPath) or symlinkExists(checkPath):
    let realCheck = expandFilename(checkPath)
    if realCheck != rootCanon and not realCheck.startsWith(rootCanon & DirSep):
      raiseNodeErr(r, "EACCES", syscall, rawPath, "permission denied (symlink escapes sandbox root)")
  if mustExist and not (fileExists(joined) or dirExists(joined)):
    raiseNodeErr(r, "ENOENT", syscall, rawPath, "no such file or directory")

  let rel = if joined == rootCanon: "." else: joined[rootCanon.len + 1 .. ^1]
  (joined, rel)

proc checkAccess(r: Realm, opts: NodeOptions, op, relPath, rawPath: string, isWrite: bool) =
  if isWrite and not opts.allowWrite:
    raiseNodeErr(r, "EROFS", op, rawPath, "read-only file system")
  if opts.allowHook != nil and not opts.allowHook(op, relPath):
    raiseNodeErr(r, "EACCES", op, rawPath, "permission denied by host policy")

# ---------------------------------------------------------------------------
# node:buffer
# ---------------------------------------------------------------------------

proc bytesToEncodedString(data: openArray[byte], enc: string): string =
  let e = enc.toLowerAscii().replace("-", "")
  case e
  of "utf8", "ascii", "latin1", "binary", "":
    result = newString(data.len)
    for i, b in data: result[i] = chr(b)
  of "hex":
    const hex = "0123456789abcdef"
    result = newStringOfCap(data.len * 2)
    for b in data:
      result.add(hex[int(b shr 4)])
      result.add(hex[int(b and 0xF'u8)])
  of "base64":
    var s = newString(data.len)
    for i, b in data: s[i] = chr(b)
    result = encode(s)
  else:
    result = newString(data.len)
    for i, b in data: result[i] = chr(b)

proc stringToEncodedBytes(s: string, enc: string): seq[byte] =
  let e = enc.toLowerAscii().replace("-", "")
  case e
  of "hex":
    let n = s.len div 2
    result = newSeq[byte](n)
    for i in 0..<n:
      result[i] = byte(parseHexInt(s[i*2 .. i*2+1]))
  of "base64":
    let dec = decode(s.strip())
    result = newSeq[byte](dec.len)
    for i, c in dec: result[i] = byte(ord(c))
  else:
    result = newSeq[byte](s.len)
    for i, c in s: result[i] = byte(ord(c))

proc newBufferObj*(r: Realm, data: openArray[byte], bufProto: JsObject): JsObject =
  let ab = newArrayBuffer(r, data.len)
  for i, b in data: ab.bufData[i] = b
  result = newTypedArray(r, taUint8, ab, 0, data.len)
  result.proto = bufProto
  result.hostTag = "Buffer"

proc buildBufferCtor(r: Realm): tuple[ctor: JsObject, proto: JsObject] =
  let bufProto = newJsObject(r, r.typedArrayProto)
  r.defineMethod(bufProto, "toString", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let ta = tv.objVal
    let enc = if a.len > 0 and a[0].kind != vkUndefined: jsToString(r, a[0]) else: "utf8"
    let sIdx = if a.len > 1 and a[1].kind != vkUndefined: clamp(int(jsToInt32(r, a[1])), 0, ta.taByteLen) else: 0
    let eIdx = if a.len > 2 and a[2].kind != vkUndefined: clamp(int(jsToInt32(r, a[2])), 0, ta.taByteLen) else: ta.taByteLen
    if eIdx <= sIdx: return jsStr("")
    jsStr(bytesToEncodedString(ta.taBuffer.bufData[ta.taByteOffset + sIdx ..< ta.taByteOffset + eIdx], enc))
  )
  r.defineMethod(bufProto, "equals", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let other = argAt(a, 0)
    if not other.isObject() or other.objVal.kind != okTypedArray: r.raiseTypeError("Argument must be a Buffer/Uint8Array")
    let a1 = tv.objVal; let a2 = other.objVal
    if a1.taByteLen != a2.taByteLen: return jsBool(false)
    for i in 0..<a1.taByteLen:
      if a1.taBuffer.bufData[a1.taByteOffset + i] != a2.taBuffer.bufData[a2.taByteOffset + i]:
        return jsBool(false)
    jsBool(true)
  )
  r.defineMethod(bufProto, "toJSON", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let ta = tv.objVal
    var elems = newSeq[JsValue](ta.taByteLen)
    for i in 0..<ta.taByteLen: elems[i] = jsInt(int64(ta.taBuffer.bufData[ta.taByteOffset + i]))
    let o = newJsObject(r)
    o.defineValue("type", jsStr("Buffer"), enumerable = true)
    o.defineValue("data", jsObj(newJsArray(r, elems)), enumerable = true)
    jsObj(o)
  )

  let bufCtor = newNativeFunc(r, "Buffer", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    r.raiseTypeError("Use Buffer.from or Buffer.alloc")
  , isCtor = true)
  bufCtor.defineValue("prototype", jsObj(bufProto), writable = false)

  r.defineMethod(bufCtor, "from", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let src = argAt(a, 0)
    if src.kind == vkString:
      let enc = if a.len > 1 and a[1].kind != vkUndefined: jsToString(r, a[1]) else: "utf8"
      return jsObj(newBufferObj(r, stringToEncodedBytes(src.strVal, enc), bufProto))
    if src.isObject() and src.objVal.kind == okArray:
      var bytes = newSeq[byte](src.objVal.elements.len)
      for i, el in src.objVal.elements: bytes[i] = byte(jsToInt32(r, el) and 0xFF)
      return jsObj(newBufferObj(r, bytes, bufProto))
    if src.isObject() and src.objVal.kind == okTypedArray:
      let ta = src.objVal
      return jsObj(newBufferObj(r, ta.taBuffer.bufData[ta.taByteOffset ..< ta.taByteOffset + ta.taByteLen], bufProto))
    if src.isObject() and src.objVal.kind == okArrayBuffer:
      return jsObj(newBufferObj(r, src.objVal.bufData, bufProto))
    r.raiseTypeError("Buffer.from: unsupported argument type")
  )
  r.defineMethod(bufCtor, "alloc", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let sz = int(jsToInt32(r, argAt(a, 0)))
    if sz < 0: r.raiseRangeError("Invalid buffer size")
    var bytes = newSeq[byte](sz)
    if a.len > 1 and a[1].kind != vkUndefined:
      let fill = byte(jsToInt32(r, a[1]) and 0xFF)
      for i in 0..<sz: bytes[i] = fill
    jsObj(newBufferObj(r, bytes, bufProto))
  )
  r.defineMethod(bufCtor, "allocUnsafe", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let sz = int(jsToInt32(r, argAt(a, 0)))
    if sz < 0: r.raiseRangeError("Invalid buffer size")
    jsObj(newBufferObj(r, newSeq[byte](sz), bufProto))
  )
  r.defineMethod(bufCtor, "concat", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let list = argAt(a, 0)
    if not list.isObject() or list.objVal.kind != okArray: r.raiseTypeError("Buffer.concat requires an array")
    var all: seq[byte] = @[]
    for el in list.objVal.elements:
      if el.isObject() and el.objVal.kind == okTypedArray:
        let ta = el.objVal
        for i in 0..<ta.taByteLen: all.add(ta.taBuffer.bufData[ta.taByteOffset + i])
    if a.len > 1 and a[1].kind != vkUndefined:
      let tot = max(0, int(jsToInt32(r, a[1])))
      all.setLen(tot)
    jsObj(newBufferObj(r, all, bufProto))
  )
  r.defineMethod(bufCtor, "isBuffer", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let v = argAt(a, 0)
    jsBool(v.isObject() and v.objVal.hostTag == "Buffer")
  )
  r.defineMethod(bufCtor, "byteLength", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let v = argAt(a, 0)
    if v.kind == vkString:
      let enc = if a.len > 1 and a[1].kind != vkUndefined: jsToString(r, a[1]) else: "utf8"
      return jsInt(int64(stringToEncodedBytes(v.strVal, enc).len))
    if v.isObject() and v.objVal.kind == okTypedArray: return jsInt(int64(v.objVal.taByteLen))
    if v.isObject() and v.objVal.kind == okArrayBuffer: return jsInt(int64(v.objVal.bufData.len))
    jsInt(0)
  )
  (bufCtor, bufProto)

# ---------------------------------------------------------------------------
# node:path
# ---------------------------------------------------------------------------

proc buildPathModuleObj(r: Realm): JsObject =
  let po = newJsObject(r)
  po.defineValue("sep", jsStr("/"), enumerable = true)
  po.defineValue("delimiter", jsStr(":"), enumerable = true)
  r.defineMethod(po, "join", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    var parts: seq[string] = @[]
    for x in a:
      let s = jsToString(r, x)
      if s.len > 0: parts.add(s)
    if parts.len == 0: return jsStr(".")
    jsStr(normalizedPath(parts.join("/")).replace('\\', '/'))
  )
  r.defineMethod(po, "normalize", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = jsToString(r, argAt(a, 0))
    if s.len == 0: return jsStr(".")
    jsStr(normalizedPath(s).replace('\\', '/'))
  )
  r.defineMethod(po, "dirname", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let d = parentDir(jsToString(r, argAt(a, 0)))
    jsStr(if d.len == 0: "." else: d.replace('\\', '/'))
  )
  r.defineMethod(po, "basename", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    var b = extractFilename(jsToString(r, argAt(a, 0)))
    if a.len > 1 and a[1].kind == vkString and b.endsWith(a[1].strVal):
      b = b[0 ..< b.len - a[1].strVal.len]
    jsStr(b)
  )
  r.defineMethod(po, "extname", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let (_, _, ext) = splitFile(jsToString(r, argAt(a, 0)))
    jsStr(ext)
  )
  r.defineMethod(po, "isAbsolute", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsBool(jsToString(r, argAt(a, 0)).startsWith("/"))
  )
  r.defineMethod(po, "resolve", 0, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    var res = "/"
    for x in a:
      let s = jsToString(r, x)
      if s.startsWith("/"): res = s
      else: res = res & "/" & s
    let norm = normalizedPath(res).replace('\\', '/')
    jsStr(if norm.startsWith("/"): norm else: "/" & norm)
  )
  po.defineValue("posix", jsObj(po), enumerable = true)
  po

# ---------------------------------------------------------------------------
# node:fs & node:fs/promises
# ---------------------------------------------------------------------------

proc buildFsModules(r: Realm, opts: NodeOptions, bufProto: JsObject): tuple[fsObj: JsObject, fspObj: JsObject] =
  let rootCanon = if opts.rootDir.len > 0 and dirExists(opts.rootDir): expandFilename(opts.rootDir) else: ""

  proc doReadFile(rawPath: string, encVal: JsValue): JsValue =
    let (full, rel) = resolveSandboxPath(r, rootCanon, rawPath, "open", mustExist = true)
    checkAccess(r, opts, "readFile", rel, rawPath, isWrite = false)
    if dirExists(full):
      raiseNodeErr(r, "EISDIR", "read", rawPath, "illegal operation on a directory")
    let data =
      try: readFile(full)
      except IOError as e: raiseNodeErr(r, "EIO", "read", rawPath, e.msg)
    r.chargeMem(int64(data.len))
    var enc = ""
    if encVal.kind == vkString: enc = encVal.strVal
    elif encVal.isObject() and hasProp(r, encVal.objVal, "encoding"):
      let ev = getProp(r, encVal.objVal, "encoding")
      if ev.kind == vkString: enc = ev.strVal
    if enc.len > 0:
      var bytes = newSeq[byte](data.len)
      for i, c in data: bytes[i] = byte(ord(c))
      return jsStr(bytesToEncodedString(bytes, enc))
    var bytes = newSeq[byte](data.len)
    for i, c in data: bytes[i] = byte(ord(c))
    jsObj(newBufferObj(r, bytes, bufProto))

  proc doWriteFile(rawPath: string, dataVal: JsValue, append: bool) =
    let (full, rel) = resolveSandboxPath(r, rootCanon, rawPath, "open", mustExist = false)
    checkAccess(r, opts, if append: "appendFile" else: "writeFile", rel, rawPath, isWrite = true)
    if dirExists(full):
      raiseNodeErr(r, "EISDIR", "open", rawPath, "illegal operation on a directory")
    var content = ""
    if dataVal.kind == vkString:
      content = dataVal.strVal
    elif dataVal.isObject() and dataVal.objVal.kind == okTypedArray:
      let ta = dataVal.objVal
      content = newString(ta.taByteLen)
      for i in 0..<ta.taByteLen: content[i] = chr(ta.taBuffer.bufData[ta.taByteOffset + i])
    else:
      content = jsToString(r, dataVal)
    try:
      if append and fileExists(full):
        let f = open(full, fmAppend)
        defer: f.close()
        f.write(content)
      else:
        writeFile(full, content)
    except IOError as e:
      raiseNodeErr(r, "EIO", "write", rawPath, e.msg)

  proc doStat(rawPath: string): JsValue =
    let (full, rel) = resolveSandboxPath(r, rootCanon, rawPath, "stat", mustExist = true)
    checkAccess(r, opts, "stat", rel, rawPath, isWrite = false)
    let info = getFileInfo(full)
    let st = newJsObject(r)
    let isFile = info.kind == pcFile
    let isDir = info.kind == pcDir
    let isLink = info.kind in {pcLinkToFile, pcLinkToDir}
    st.defineValue("size", jsInt(int64(info.size)), enumerable = true)
    st.defineValue("mtimeMs", jsNum(float64(info.lastWriteTime.toUnix()) * 1000.0), enumerable = true)
    r.defineMethod(st, "isFile", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue = jsBool(isFile))
    r.defineMethod(st, "isDirectory", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue = jsBool(isDir))
    r.defineMethod(st, "isSymbolicLink", 0, proc(r2: Realm, tv2: JsValue, a2: openArray[JsValue]): JsValue = jsBool(isLink))
    jsObj(st)

  proc doReaddir(rawPath: string): JsValue =
    let (full, rel) = resolveSandboxPath(r, rootCanon, rawPath, "scandir", mustExist = true)
    checkAccess(r, opts, "readdir", rel, rawPath, isWrite = false)
    if not dirExists(full):
      raiseNodeErr(r, "ENOTDIR", "scandir", rawPath, "not a directory")
    var entries: seq[JsValue] = @[]
    for kind, path in walkDir(full):
      entries.add(jsStr(extractFilename(path)))
    jsObj(newJsArray(r, entries))

  proc doMkdir(rawPath: string, optsVal: JsValue) =
    let (full, rel) = resolveSandboxPath(r, rootCanon, rawPath, "mkdir", mustExist = false)
    checkAccess(r, opts, "mkdir", rel, rawPath, isWrite = true)
    let recursive = optsVal.isObject() and jsToBoolean(getProp(r, optsVal.objVal, "recursive"))
    if dirExists(full) or fileExists(full):
      if recursive and dirExists(full): return
      raiseNodeErr(r, "EEXIST", "mkdir", rawPath, "file already exists")
    try:
      if recursive: createDir(full)
      else:
        if not dirExists(parentDir(full)):
          raiseNodeErr(r, "ENOENT", "mkdir", rawPath, "no such file or directory")
        createDir(full)
    except OSError as e:
      raiseNodeErr(r, "EIO", "mkdir", rawPath, e.msg)

  proc doUnlink(rawPath: string) =
    let (full, rel) = resolveSandboxPath(r, rootCanon, rawPath, "unlink", mustExist = true)
    checkAccess(r, opts, "unlink", rel, rawPath, isWrite = true)
    if dirExists(full): raiseNodeErr(r, "EISDIR", "unlink", rawPath, "illegal operation on a directory")
    removeFile(full)

  proc doRm(rawPath: string, optsVal: JsValue) =
    let force = optsVal.isObject() and jsToBoolean(getProp(r, optsVal.objVal, "force"))
    let recursive = optsVal.isObject() and jsToBoolean(getProp(r, optsVal.objVal, "recursive"))
    let (full, rel) = resolveSandboxPath(r, rootCanon, rawPath, "rm", mustExist = not force)
    checkAccess(r, opts, "rm", rel, rawPath, isWrite = true)
    if not (fileExists(full) or dirExists(full)):
      if force: return
      raiseNodeErr(r, "ENOENT", "rm", rawPath, "no such file or directory")
    if dirExists(full):
      if not recursive: raiseNodeErr(r, "EISDIR", "rm", rawPath, "is a directory")
      removeDir(full)
    else:
      removeFile(full)

  proc doRename(oldRaw, newRaw: string) =
    let (oldFull, oldRel) = resolveSandboxPath(r, rootCanon, oldRaw, "rename", mustExist = true)
    let (newFull, newRel) = resolveSandboxPath(r, rootCanon, newRaw, "rename", mustExist = false)
    checkAccess(r, opts, "rename", oldRel, oldRaw, isWrite = true)
    checkAccess(r, opts, "rename", newRel, newRaw, isWrite = true)
    moveFile(oldFull, newFull)

  proc doCopyFile(srcRaw, dstRaw: string) =
    let (srcFull, srcRel) = resolveSandboxPath(r, rootCanon, srcRaw, "copyfile", mustExist = true)
    let (dstFull, dstRel) = resolveSandboxPath(r, rootCanon, dstRaw, "copyfile", mustExist = false)
    checkAccess(r, opts, "copyFile", srcRel, srcRaw, isWrite = false)
    checkAccess(r, opts, "copyFile", dstRel, dstRaw, isWrite = true)
    copyFile(srcFull, dstFull)

  proc doExists(rawPath: string): bool =
    try:
      let (full, rel) = resolveSandboxPath(r, rootCanon, rawPath, "access", mustExist = false)
      if opts.allowHook != nil and not opts.allowHook("exists", rel): return false
      fileExists(full) or dirExists(full)
    except JsException:
      false

  # Build synchronous fs object
  let fsObj = newJsObject(r)
  r.defineMethod(fsObj, "readFileSync", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    doReadFile(jsToString(r, argAt(a, 0)), argAt(a, 1))
  )
  r.defineMethod(fsObj, "writeFileSync", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    doWriteFile(jsToString(r, argAt(a, 0)), argAt(a, 1), append = false); jsUndef()
  )
  r.defineMethod(fsObj, "appendFileSync", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    doWriteFile(jsToString(r, argAt(a, 0)), argAt(a, 1), append = true); jsUndef()
  )
  r.defineMethod(fsObj, "existsSync", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    jsBool(doExists(jsToString(r, argAt(a, 0))))
  )
  r.defineMethod(fsObj, "statSync", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    doStat(jsToString(r, argAt(a, 0)))
  )
  r.defineMethod(fsObj, "lstatSync", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    doStat(jsToString(r, argAt(a, 0)))
  )
  r.defineMethod(fsObj, "readdirSync", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    doReaddir(jsToString(r, argAt(a, 0)))
  )
  r.defineMethod(fsObj, "mkdirSync", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    doMkdir(jsToString(r, argAt(a, 0)), argAt(a, 1)); jsUndef()
  )
  r.defineMethod(fsObj, "unlinkSync", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    doUnlink(jsToString(r, argAt(a, 0))); jsUndef()
  )
  r.defineMethod(fsObj, "rmSync", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    doRm(jsToString(r, argAt(a, 0)), argAt(a, 1)); jsUndef()
  )
  r.defineMethod(fsObj, "renameSync", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    doRename(jsToString(r, argAt(a, 0)), jsToString(r, argAt(a, 1))); jsUndef()
  )
  r.defineMethod(fsObj, "copyFileSync", 2, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    doCopyFile(jsToString(r, argAt(a, 0)), jsToString(r, argAt(a, 1))); jsUndef()
  )

  # Build promise-based fs/promises object
  let fspObj = newJsObject(r)
  template asyncWrap(name: string, arity: int, body: untyped) =
    r.defineMethod(fspObj, name, arity, proc(r: Realm, tv: JsValue, a {.inject.}: openArray[JsValue]): JsValue =
      let p = newPromiseObj(r)
      try:
        let res = body
        settlePromise(r, p, res, false)
      except JsException as e:
        settlePromise(r, p, e.thrown, true)
      jsObj(p)
    )
  asyncWrap("readFile", 2, doReadFile(jsToString(r, argAt(a, 0)), argAt(a, 1)))
  asyncWrap("writeFile", 2, (doWriteFile(jsToString(r, argAt(a, 0)), argAt(a, 1), false); jsUndef()))
  asyncWrap("appendFile", 2, (doWriteFile(jsToString(r, argAt(a, 0)), argAt(a, 1), true); jsUndef()))
  asyncWrap("stat", 1, doStat(jsToString(r, argAt(a, 0))))
  asyncWrap("lstat", 1, doStat(jsToString(r, argAt(a, 0))))
  asyncWrap("readdir", 1, doReaddir(jsToString(r, argAt(a, 0))))
  asyncWrap("mkdir", 2, (doMkdir(jsToString(r, argAt(a, 0)), argAt(a, 1)); jsUndef()))
  asyncWrap("unlink", 1, (doUnlink(jsToString(r, argAt(a, 0))); jsUndef()))
  asyncWrap("rm", 2, (doRm(jsToString(r, argAt(a, 0)), argAt(a, 1)); jsUndef()))
  asyncWrap("rename", 2, (doRename(jsToString(r, argAt(a, 0)), jsToString(r, argAt(a, 1))); jsUndef()))
  asyncWrap("copyFile", 2, (doCopyFile(jsToString(r, argAt(a, 0)), jsToString(r, argAt(a, 1))); jsUndef()))

  fsObj.defineValue("promises", jsObj(fspObj), enumerable = true)
  (fsObj, fspObj)

proc registerSyntheticModule(r: Realm, spec: string, exportsObj: JsObject) =
  let mi = ModuleInstance(
    tmpl: FunctionTemplate(file: spec, isModule: true),
    status: msEvaluated
  )
  var idx = 0
  mi.exports.add(jsObj(exportsObj))
  mi.exportNames["default"] = idx
  inc idx
  for k, p in exportsObj.props:
    mi.exports.add(p.value)
    mi.exportNames[k] = idx
    inc idx
  let ns = newJsObject(r, nil, okModuleNs)
  ns.modInst = mi
  ns.extensible = false
  mi.namespaceObj = ns
  r.moduleCache[spec] = mi

proc installNode*(rt: Runtime, opts = NodeOptions()): Resolver =
  ## Installs sandboxed node:fs, node:fs/promises, node:buffer, node:path into rt
  ## and returns a Resolver for `link` / `Importer` that resolves those built-in specifiers.
  let r = rt.realm()
  let (bufCtor, bufProto) = buildBufferCtor(r)
  let pathObj = buildPathModuleObj(r)
  let (fsObj, fspObj) = buildFsModules(r, opts, bufProto)

  let bufModObj = newJsObject(r)
  bufModObj.defineValue("Buffer", jsObj(bufCtor), enumerable = true)

  if opts.installGlobalBuffer:
    r.globalObj.defineValue("Buffer", jsObj(bufCtor))

  # Register synthetic evaluated module instances in realm's moduleCache
  registerSyntheticModule(r, "node:fs", fsObj)
  registerSyntheticModule(r, "fs", fsObj)
  registerSyntheticModule(r, "node:fs/promises", fspObj)
  registerSyntheticModule(r, "fs/promises", fspObj)
  registerSyntheticModule(r, "node:buffer", bufModObj)
  registerSyntheticModule(r, "buffer", bufModObj)
  registerSyntheticModule(r, "node:path", pathObj)
  registerSyntheticModule(r, "path", pathObj)

  r.resetAllocation()

  # Return a resolver for link() / dynamic import()
  let prevResolve = r.importResolve
  let nodeResolver: Resolver = proc(refName, spec: string): Module =
    if spec in ["node:fs", "fs", "node:fs/promises", "fs/promises", "node:buffer", "buffer", "node:path", "path"]:
      return Module(tmpl: r.moduleCache[spec].tmpl)
    nil
  r.importResolve = proc(refName, spec: string): FunctionTemplate =
    if spec in r.moduleCache:
      return r.moduleCache[spec].tmpl
    if prevResolve != nil:
      return prevResolve(refName, spec)
    nil
  nodeResolver
