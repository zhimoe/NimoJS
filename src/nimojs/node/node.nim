## Sandboxed Node.js modules for NimoJS (QuickJS-NG):
## node:fs, node:fs/promises, node:buffer, node:path, node:process.
## Every path resolves strictly inside rootDir (blocks `..`, symlink and
## Windows reparse-point escapes with EACCES).
## Read-only by default (EROFS) unless allowWrite = true.

import std/[os, strutils, base64, tables, times, json]
when defined(windows):
  import std/[winlean, widestrs]
import ../../nimojs
import ../qjs/quickjs

type
  FsAllowHook* = proc(op: string, relPath: string): bool {.closure.}

  NodeOptions* = object
    rootDir*: string
    allowWrite*: bool
    allowHook*: FsAllowHook
    installGlobalBuffer*: bool
    env*: Table[string, string]   # Explicit sandboxed env vars for node:process (never leaks host env by default)

proc raiseNodeErr(code, syscall, path, msg: string) {.noreturn.} =
  # Encode structured node error prefix so JS wrapper sets .code / .syscall / .path
  raise newException(JsException, "NODE_ERR|" & code & "|" & syscall & "|" & path & "|" & msg)

when defined(windows):
  const
    FileReadAttributes = 0x80'i32
    FileNameNormalized = 0'i32

  proc getFinalPathNameByHandleW(hFile: Handle, lpszFilePath: WideCString,
      cchFilePath, dwFlags: DWORD): DWORD {.stdcall, dynlib: "kernel32",
      importc: "GetFinalPathNameByHandleW".}

  proc isWindowsPathInside(root, path: string): bool =
    var r = root.replace('\\', '/').toLowerAscii()
    var p = path.replace('\\', '/').toLowerAscii()
    while r.len > 1 and r[^1] == '/': r.setLen(r.len - 1)
    while p.len > 1 and p[^1] == '/': p.setLen(p.len - 1)
    p == r or p.startsWith(r & "/")

  proc windowsFinalPath(path: string): string =
    ## Resolves reparse points (symlinks/junctions) through a file handle.
    ## `expandFilename` only calls GetFullPathName on Windows, which does not
    ## follow them. Returns `path` unchanged when the handle cannot be opened.
    let h = createFileW(newWideCString(path), FileReadAttributes,
      FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
      OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, Handle(0))
    if h == INVALID_HANDLE_VALUE: return path
    defer: discard closeHandle(h)
    var size = 1024
    while true:
      let buf = newWideCString(size)
      let n = getFinalPathNameByHandleW(h, buf, DWORD(size), FileNameNormalized)
      if n == 0: return path
      if n < DWORD(size):
        result = `$`(buf, int(n))
        break
      size = int(n) + 1
    if result.startsWith("\\\\?\\UNC\\"):
      result = "\\\\" & result[8 .. ^1]
    elif result.startsWith("\\\\?\\"):
      result = result[4 .. ^1]

proc isWindowsDeviceName*(name: string): bool =
  ## Win32 reserves CON, NUL, COM1..9, ... in every directory, with or without
  ## an extension. A sandboxed path must not reach those devices.
  var n = name
  while n.len > 0 and n[^1] in {' ', '.'}: n.setLen(n.len - 1)
  let dot = n.find('.')
  if dot >= 0: n = n[0 ..< dot]
  while n.len > 0 and n[^1] in {' ', '.'}: n.setLen(n.len - 1)
  let upper = n.toUpperAscii()
  if upper in ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"]:
    return true
  if upper.len >= 3 and (upper[0..2] == "COM" or upper[0..2] == "LPT"):
    return upper[3..^1] in ["1", "2", "3", "4", "5", "6", "7", "8", "9",
                            "¹", "²", "³"]
  false

proc resolveSandboxPath(rootCanon, rawPath, syscall: string, mustExist = false): tuple[full: string, rel: string] =
  if rootCanon.len == 0:
    raiseNodeErr("EACCES", syscall, rawPath, "no root directory configured")
  if '\0' in rawPath:
    raiseNodeErr("EINVAL", syscall, rawPath, "path contains null byte")
  var cleaned = rawPath.replace('\\', '/')
  while cleaned.startsWith("/"): cleaned = cleaned[1..^1]
  when defined(windows):
    if ':' in cleaned:
      raiseNodeErr("EACCES", syscall, rawPath, "invalid path on Windows")
    for part in cleaned.split('/'):
      if isWindowsDeviceName(part):
        raiseNodeErr("EACCES", syscall, rawPath, "reserved Windows device name")
  let joined = normalizedPath(rootCanon / cleaned)
  if joined != rootCanon and not joined.startsWith(rootCanon & DirSep):
    raiseNodeErr("EACCES", syscall, rawPath, "permission denied (escapes sandbox root)")

  var checkPath = joined
  while checkPath.len > rootCanon.len and not (fileExists(checkPath) or dirExists(checkPath) or symlinkExists(checkPath)):
    checkPath = parentDir(checkPath)
  if fileExists(checkPath) or dirExists(checkPath) or symlinkExists(checkPath):
    let realCheck = expandFilename(checkPath)
    if realCheck != rootCanon and not realCheck.startsWith(rootCanon & DirSep):
      raiseNodeErr("EACCES", syscall, rawPath, "permission denied (symlink escapes sandbox root)")
    when defined(windows):
      if not isWindowsPathInside(windowsFinalPath(rootCanon), windowsFinalPath(checkPath)):
        raiseNodeErr("EACCES", syscall, rawPath, "permission denied (reparse point escapes sandbox root)")
  if mustExist and not (fileExists(joined) or dirExists(joined)):
    raiseNodeErr("ENOENT", syscall, rawPath, "no such file or directory")

  let rel = if joined == rootCanon: "." else: joined[rootCanon.len + 1 .. ^1]
  (joined, rel)

proc checkAccess(opts: NodeOptions, op, relPath, rawPath: string, isWrite: bool) =
  if isWrite and not opts.allowWrite:
    raiseNodeErr("EROFS", op, rawPath, "read-only file system")
  if opts.allowHook != nil and not opts.allowHook(op, relPath):
    raiseNodeErr("EACCES", op, rawPath, "permission denied by host policy")

const nodeBootstrapJs = staticRead("bootstrap.js")

type
  NodeContext* = ref object of RootObj
    rootCanon*: string
    opts*: NodeOptions

proc ownStr(s: string): string =
  ## Forces an independent allocation. Plain assignments of strings that were
  ## blitted into a temporary options object can alias the caller's buffer.
  result = newString(s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc nodeCtx(r: Runtime): NodeContext =
  if r.nodeContext == nil:
    raise newException(InternalError, "nimojs: node context is missing")
  cast[NodeContext](r.nodeContext)

proc nodeImplNimoBufEncode(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let s = arg(a, 0, r).strVal
  let enc = arg(a, 1, r).strVal.toLowerAscii().replace("-", "")
  var bytes: seq[byte]
  case enc
  of "hex":
    let n = s.len div 2
    bytes = newSeq[byte](n)
    for i in 0..<n: bytes[i] = byte(parseHexInt(s[i*2 .. i*2+1]))
  of "base64":
    let dec = decode(s.strip())
    bytes = newSeq[byte](dec.len)
    for i, c in dec: bytes[i] = byte(ord(c))
  else:
    bytes = newSeq[byte](s.len)
    for i, c in s: bytes[i] = byte(ord(c))
  let p = if bytes.len > 0: cast[ptr uint8](addr bytes[0]) else: nil
  wrapOwned(r, nqjs_new_uint8_array_copy(r.qjsCtx, p, csize_t(bytes.len)))

proc nodeImplNimoBufDecode(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let v = arg(a, 0, r)
  let enc = arg(a, 1, r).strVal.toLowerAscii().replace("-", "")
  var sz: csize_t = 0
  let p = nqjs_get_uint8_array(r.qjsCtx, addr sz, v.raw)
  if p == nil or sz == 0: return jsStr(r, "")
  let data = cast[ptr UncheckedArray[byte]](p)
  case enc
  of "hex":
    const hex = "0123456789abcdef"
    var s = newStringOfCap(int(sz) * 2)
    for i in 0..<int(sz):
      s.add(hex[int(data[i] shr 4)])
      s.add(hex[int(data[i] and 0xF'u8)])
    jsStr(r, s)
  of "base64":
    var s = newString(int(sz))
    copyMem(addr s[0], p, int(sz))
    jsStr(r, encode(s))
  else:
    var s = newString(int(sz))
    copyMem(addr s[0], p, int(sz))
    jsStr(r, s)

proc nodeImplNimoFsRead(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let rawPath = arg(a, 0, r).strVal
  let (full, rel) = resolveSandboxPath(nodeCtx(r).rootCanon, rawPath, "open", mustExist = true)
  checkAccess(nodeCtx(r).opts, "readFile", rel, rawPath, isWrite = false)
  if dirExists(full): raiseNodeErr("EISDIR", "read", rawPath, "illegal operation on a directory")
  let data = readFile(full)
  let p = if data.len > 0: cast[ptr uint8](unsafeAddr data[0]) else: nil
  wrapOwned(r, nqjs_new_uint8_array_copy(r.qjsCtx, p, csize_t(data.len)))

proc nodeImplNimoFsWrite(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let rawPath = arg(a, 0, r).strVal
  let content = arg(a, 1, r).strVal
  let append = arg(a, 2, r).boolVal
  let (full, rel) = resolveSandboxPath(nodeCtx(r).rootCanon, rawPath, "open", mustExist = false)
  checkAccess(nodeCtx(r).opts, if append: "appendFile" else: "writeFile", rel, rawPath, isWrite = true)
  if dirExists(full): raiseNodeErr("EISDIR", "open", rawPath, "illegal operation on a directory")
  if append and fileExists(full):
    let f = open(full, fmAppend)
    try:
      f.write(content)
    finally:
      f.close()
  else:
    writeFile(full, content)
  jsUndef(r)

proc nodeImplNimoFsExists(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let rawPath = arg(a, 0, r).strVal
  try:
    let (full, rel) = resolveSandboxPath(nodeCtx(r).rootCanon, rawPath, "access", mustExist = false)
    if nodeCtx(r).opts.allowHook != nil and not nodeCtx(r).opts.allowHook("exists", rel): return jsBool(r, false)
    jsBool(r, fileExists(full) or dirExists(full))
  except CatchableError:
    jsBool(r, false)

proc nodeImplNimoFsStat(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let rawPath = arg(a, 0, r).strVal
  let (full, rel) = resolveSandboxPath(nodeCtx(r).rootCanon, rawPath, "stat", mustExist = true)
  checkAccess(nodeCtx(r).opts, "stat", rel, rawPath, isWrite = false)
  let info = getFileInfo(full)
  r.fromJson(%*{
    "size": info.size,
    "mtimeMs": float64(info.lastWriteTime.toUnix()) * 1000.0,
    "isFile": info.kind == pcFile,
    "isDirectory": info.kind == pcDir,
    "isSymbolicLink": info.kind in {pcLinkToFile, pcLinkToDir}
  })

proc nodeImplNimoFsReaddir(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let rawPath = arg(a, 0, r).strVal
  let (full, rel) = resolveSandboxPath(nodeCtx(r).rootCanon, rawPath, "scandir", mustExist = true)
  checkAccess(nodeCtx(r).opts, "readdir", rel, rawPath, isWrite = false)
  if not dirExists(full): raiseNodeErr("ENOTDIR", "scandir", rawPath, "not a directory")
  var arr = newJArray()
  for _, path in walkDir(full): arr.add(%extractFilename(path))
  r.fromJson(arr)

proc nodeImplNimoFsMkdir(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let rawPath = arg(a, 0, r).strVal
  let recursive = arg(a, 1, r).boolVal
  let (full, rel) = resolveSandboxPath(nodeCtx(r).rootCanon, rawPath, "mkdir", mustExist = false)
  checkAccess(nodeCtx(r).opts, "mkdir", rel, rawPath, isWrite = true)
  if dirExists(full) or fileExists(full):
    if recursive and dirExists(full): return jsUndef(r)
    raiseNodeErr("EEXIST", "mkdir", rawPath, "file already exists")
  if not recursive and not dirExists(parentDir(full)):
    raiseNodeErr("ENOENT", "mkdir", rawPath, "no such file or directory")
  createDir(full)
  jsUndef(r)

proc nodeImplNimoFsUnlink(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let rawPath = arg(a, 0, r).strVal
  let (full, rel) = resolveSandboxPath(nodeCtx(r).rootCanon, rawPath, "unlink", mustExist = true)
  checkAccess(nodeCtx(r).opts, "unlink", rel, rawPath, isWrite = true)
  if dirExists(full): raiseNodeErr("EISDIR", "unlink", rawPath, "illegal operation on a directory")
  removeFile(full)
  jsUndef(r)

proc nodeImplNimoFsRm(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let rawPath = arg(a, 0, r).strVal
  let recursive = arg(a, 1, r).boolVal
  let force = arg(a, 2, r).boolVal
  let (full, rel) = resolveSandboxPath(nodeCtx(r).rootCanon, rawPath, "rm", mustExist = not force)
  checkAccess(nodeCtx(r).opts, "rm", rel, rawPath, isWrite = true)
  if not (fileExists(full) or dirExists(full)):
    if force: return jsUndef(r)
    raiseNodeErr("ENOENT", "rm", rawPath, "no such file or directory")
  if dirExists(full):
    if not recursive: raiseNodeErr("EISDIR", "rm", rawPath, "is a directory")
    removeDir(full)
  else: removeFile(full)
  jsUndef(r)

proc nodeImplNimoFsRename(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let oldRaw = arg(a, 0, r).strVal; let newRaw = arg(a, 1, r).strVal
  let (oldFull, oldRel) = resolveSandboxPath(nodeCtx(r).rootCanon, oldRaw, "rename", mustExist = true)
  let (newFull, newRel) = resolveSandboxPath(nodeCtx(r).rootCanon, newRaw, "rename", mustExist = false)
  checkAccess(nodeCtx(r).opts, "rename", oldRel, oldRaw, isWrite = true)
  checkAccess(nodeCtx(r).opts, "rename", newRel, newRaw, isWrite = true)
  moveFile(oldFull, newFull)
  jsUndef(r)

proc nodeImplNimoFsCopy(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let srcRaw = arg(a, 0, r).strVal; let dstRaw = arg(a, 1, r).strVal
  let (srcFull, srcRel) = resolveSandboxPath(nodeCtx(r).rootCanon, srcRaw, "copyfile", mustExist = true)
  let (dstFull, dstRel) = resolveSandboxPath(nodeCtx(r).rootCanon, dstRaw, "copyfile", mustExist = false)
  checkAccess(nodeCtx(r).opts, "copyFile", srcRel, srcRaw, isWrite = false)
  checkAccess(nodeCtx(r).opts, "copyFile", dstRel, dstRaw, isWrite = true)
  copyFile(srcFull, dstFull)
  jsUndef(r)

proc nodeImplNimoPathJoin(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let arr = arg(a, 0, r)
  var parts: seq[string] = @[]
  for i in 0..<arr.arrayLen():
    let s = arr.getIndex(i).strVal
    if s.len > 0: parts.add(s)
  if parts.len == 0: return jsStr(r, ".")
  jsStr(r, normalizedPath(parts.join("/")).replace('\\', '/'))

proc nodeImplNimoPathNorm(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let s = arg(a, 0, r).strVal
  if s.len == 0: return jsStr(r, ".")
  jsStr(r, normalizedPath(s).replace('\\', '/'))

proc nodeImplNimoPathDirname(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let d = parentDir(arg(a, 0, r).strVal)
  jsStr(r, if d.len == 0: "." else: d.replace('\\', '/'))

proc nodeImplNimoPathBasename(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  var b = extractFilename(arg(a, 0, r).strVal)
  let ext = if a.len > 1: a[1].strVal else: ""
  if ext.len > 0 and b.endsWith(ext): b = b[0 ..< b.len - ext.len]
  jsStr(r, b)

proc nodeImplNimoPathExtname(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let (_, _, ext) = splitFile(arg(a, 0, r).strVal)
  jsStr(r, ext)

proc nodeImplNimoPathResolve(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let arr = arg(a, 0, r)
  var res = "/"
  for i in 0..<arr.arrayLen():
    let s = arr.getIndex(i).strVal
    if s.startsWith("/"): res = s else: res = res & "/" & s
  let norm = normalizedPath(res).replace('\\', '/')
  jsStr(r, if norm.startsWith("/"): norm else: "/" & norm)

proc nodeImplNimoProcPlatform(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  when defined(macosx): jsStr(r, "darwin")
  elif defined(windows): jsStr(r, "win32")
  else: jsStr(r, "linux")

proc nodeImplNimoProcEnv(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let j = newJObject()
  for k, v in nodeCtx(r).opts.env: j[k] = %v
  r.fromJson(j)

proc installNode*(rt: Runtime, opts = NodeOptions()): Resolver =
  let o = opts
  let rootCanon = if o.rootDir.len > 0 and dirExists(o.rootDir): expandFilename(o.rootDir) else: ""
  # Build the context field by field. `NodeContext(rootCanon: ..., opts: o)`
  # blits `o` into the new object (no copy hook), so destroying the local `o`
  # at scope exit would leave ctx.opts aliasing freed strings/table payloads.
  let ctx = NodeContext()
  ctx.rootCanon = ownStr(rootCanon)
  ctx.opts.rootDir = ownStr(o.rootDir)
  ctx.opts.allowWrite = o.allowWrite
  ctx.opts.allowHook = o.allowHook
  ctx.opts.installGlobalBuffer = o.installGlobalBuffer
  for k, v in o.env:
    ctx.opts.env[ownStr(k)] = ownStr(v)
  rt.nodeContext = cast[pointer](ctx)
  rt.hostRefs.add(ctx)
  rt.setGlobal("__nimo_buf_encode", nodeImplNimoBufEncode, length = 2)
  rt.setGlobal("__nimo_buf_decode", nodeImplNimoBufDecode, length = 2)
  rt.setGlobal("__nimo_fs_read", nodeImplNimoFsRead, length = 1)
  rt.setGlobal("__nimo_fs_write", nodeImplNimoFsWrite, length = 3)
  rt.setGlobal("__nimo_fs_exists", nodeImplNimoFsExists, length = 1)
  rt.setGlobal("__nimo_fs_stat", nodeImplNimoFsStat, length = 1)
  rt.setGlobal("__nimo_fs_readdir", nodeImplNimoFsReaddir, length = 1)
  rt.setGlobal("__nimo_fs_mkdir", nodeImplNimoFsMkdir, length = 2)
  rt.setGlobal("__nimo_fs_unlink", nodeImplNimoFsUnlink, length = 1)
  rt.setGlobal("__nimo_fs_rm", nodeImplNimoFsRm, length = 3)
  rt.setGlobal("__nimo_fs_rename", nodeImplNimoFsRename, length = 2)
  rt.setGlobal("__nimo_fs_copy", nodeImplNimoFsCopy, length = 2)
  rt.setGlobal("__nimo_path_join", nodeImplNimoPathJoin, length = 1)
  rt.setGlobal("__nimo_path_norm", nodeImplNimoPathNorm, length = 1)
  rt.setGlobal("__nimo_path_dirname", nodeImplNimoPathDirname, length = 1)
  rt.setGlobal("__nimo_path_basename", nodeImplNimoPathBasename, length = 2)
  rt.setGlobal("__nimo_path_extname", nodeImplNimoPathExtname, length = 1)
  rt.setGlobal("__nimo_path_resolve", nodeImplNimoPathResolve, length = 1)
  rt.setGlobal("__nimo_proc_platform", nodeImplNimoProcPlatform, length = 0)
  rt.setGlobal("__nimo_proc_env", nodeImplNimoProcEnv, length = 0)

  let mods = rt.eval(nodeBootstrapJs, "<node>")
  let fsObj = mods.getProp("fs")
  let fspObj = mods.getProp("fsp")
  let bufModObj = mods.getProp("buffer")
  let pathObj = mods.getProp("path")
  let procObj = mods.getProp("process")

  if o.installGlobalBuffer:
    rt.setGlobal("Buffer", mods.getProp("Buffer"))

  rt.registerSyntheticModule("node:fs", fsObj)
  rt.registerSyntheticModule("fs", fsObj)
  rt.registerSyntheticModule("node:fs/promises", fspObj)
  rt.registerSyntheticModule("fs/promises", fspObj)
  rt.registerSyntheticModule("node:buffer", bufModObj)
  rt.registerSyntheticModule("buffer", bufModObj)
  rt.registerSyntheticModule("node:path", pathObj)
  rt.registerSyntheticModule("path", pathObj)
  rt.registerSyntheticModule("node:process", procObj)
  rt.registerSyntheticModule("process", procObj)

  # Resolver for link() — synthetic modules resolve to lightweight sentinel Modules
  proc(refName, spec: string): Module =
    if spec in ["node:fs", "fs", "node:fs/promises", "fs/promises", "node:buffer", "buffer", "node:path", "path", "node:process", "process"]:
      return Module(nameStr: spec)
    nil
