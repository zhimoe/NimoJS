## Sandboxed Node.js modules for NimoJS (QuickJS-NG):
## node:fs, node:fs/promises, node:buffer, node:path, node:process.
## Every path resolves strictly inside rootDir (blocks `..` and symlink escapes with EACCES).
## Read-only by default (EROFS) unless allowWrite = true.

import std/[os, strutils, base64, tables, times, json]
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

proc resolveSandboxPath(rootCanon, rawPath, syscall: string, mustExist = false): tuple[full: string, rel: string] =
  if rootCanon.len == 0:
    raiseNodeErr("EACCES", syscall, rawPath, "no root directory configured")
  if '\0' in rawPath:
    raiseNodeErr("EINVAL", syscall, rawPath, "path contains null byte")
  var cleaned = rawPath.replace('\\', '/')
  while cleaned.startsWith("/"): cleaned = cleaned[1..^1]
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
  if mustExist and not (fileExists(joined) or dirExists(joined)):
    raiseNodeErr("ENOENT", syscall, rawPath, "no such file or directory")

  let rel = if joined == rootCanon: "." else: joined[rootCanon.len + 1 .. ^1]
  (joined, rel)

proc checkAccess(opts: NodeOptions, op, relPath, rawPath: string, isWrite: bool) =
  if isWrite and not opts.allowWrite:
    raiseNodeErr("EROFS", op, rawPath, "read-only file system")
  if opts.allowHook != nil and not opts.allowHook(op, relPath):
    raiseNodeErr("EACCES", op, rawPath, "permission denied by host policy")

const nodeBootstrapJs = """
(function() {
  function wrapErr(e) {
    const m = e && typeof e.message === "string" ? e.message : String(e);
    if (m.startsWith("NODE_ERR|")) {
      const parts = m.split("|");
      const code = parts[1], syscall = parts[2], path = parts[3], msg = parts.slice(4).join("|");
      const err = new Error(code + ": " + msg + (path ? ", " + syscall + " '" + path + "'" : ""));
      err.code = code;
      err.syscall = syscall;
      if (path) err.path = path;
      throw err;
    }
    throw e;
  }

  class Buffer extends Uint8Array {
    static from(src, enc = "utf8") {
      if (typeof src === "string") {
        const bytes = __nimo_buf_encode(src, String(enc));
        const b = new Buffer(bytes.length);
        b.set(bytes);
        return b;
      }
      if (Array.isArray(src) || ArrayBuffer.isView(src)) {
        const b = new Buffer(src.length);
        b.set(src);
        return b;
      }
      if (src instanceof ArrayBuffer) {
        const b = new Buffer(src.byteLength);
        b.set(new Uint8Array(src));
        return b;
      }
      throw new TypeError("Buffer.from: unsupported argument type");
    }
    static alloc(size, fill = 0) {
      const b = new Buffer(size);
      if (fill !== 0) b.fill(fill);
      return b;
    }
    static allocUnsafe(size) { return new Buffer(size); }
    static concat(list, totalLength) {
      let tot = totalLength !== undefined ? totalLength : list.reduce((a, x) => a + x.length, 0);
      const out = new Buffer(tot);
      let off = 0;
      for (const item of list) {
        if (off >= tot) break;
        const slice = item.subarray(0, Math.min(item.length, tot - off));
        out.set(slice, off);
        off += slice.length;
      }
      return out;
    }
    static isBuffer(x) { return x instanceof Buffer; }
    static byteLength(v, enc = "utf8") {
      if (typeof v === "string") return __nimo_buf_encode(v, String(enc)).length;
      return v && v.byteLength !== undefined ? v.byteLength : 0;
    }
    toString(enc = "utf8", start = 0, end = this.length) {
      return __nimo_buf_decode(this.subarray(start, end), String(enc));
    }
    equals(other) {
      if (!(other instanceof Uint8Array) || other.length !== this.length) return false;
      for (let i = 0; i < this.length; i++) if (this[i] !== other[i]) return false;
      return true;
    }
    toJSON() { return { type: "Buffer", data: Array.from(this) }; }
  }

  function makeStat(info) {
    return {
      size: info.size,
      mtimeMs: info.mtimeMs,
      isFile: () => info.isFile,
      isDirectory: () => info.isDirectory,
      isSymbolicLink: () => info.isSymbolicLink,
    };
  }

  const fs = {
    readFileSync(p, opts) {
      try {
        const enc = typeof opts === "string" ? opts : (opts && opts.encoding ? opts.encoding : "");
        const bytes = __nimo_fs_read(String(p));
        const buf = Buffer.from(bytes);
        return enc ? buf.toString(enc) : buf;
      } catch (e) { wrapErr(e); }
    },
    writeFileSync(p, data) {
      try {
        const str = typeof data === "string" ? data : (data instanceof Uint8Array ? Buffer.from(data).toString("latin1") : String(data));
        __nimo_fs_write(String(p), str, false);
      } catch (e) { wrapErr(e); }
    },
    appendFileSync(p, data) {
      try {
        const str = typeof data === "string" ? data : (data instanceof Uint8Array ? Buffer.from(data).toString("latin1") : String(data));
        __nimo_fs_write(String(p), str, true);
      } catch (e) { wrapErr(e); }
    },
    existsSync(p) { return __nimo_fs_exists(String(p)); },
    statSync(p) { try { return makeStat(__nimo_fs_stat(String(p))); } catch (e) { wrapErr(e); } },
    lstatSync(p) { try { return makeStat(__nimo_fs_stat(String(p))); } catch (e) { wrapErr(e); } },
    readdirSync(p) { try { return __nimo_fs_readdir(String(p)); } catch (e) { wrapErr(e); } },
    mkdirSync(p, opts) { try { __nimo_fs_mkdir(String(p), Boolean(opts && opts.recursive)); } catch (e) { wrapErr(e); } },
    unlinkSync(p) { try { __nimo_fs_unlink(String(p)); } catch (e) { wrapErr(e); } },
    rmSync(p, opts) { try { __nimo_fs_rm(String(p), Boolean(opts && opts.recursive), Boolean(opts && opts.force)); } catch (e) { wrapErr(e); } },
    renameSync(a, b) { try { __nimo_fs_rename(String(a), String(b)); } catch (e) { wrapErr(e); } },
    copyFileSync(a, b) { try { __nimo_fs_copy(String(a), String(b)); } catch (e) { wrapErr(e); } },
  };

  const fsp = {
    readFile: async (p, opts) => fs.readFileSync(p, opts),
    writeFile: async (p, data) => fs.writeFileSync(p, data),
    appendFile: async (p, data) => fs.appendFileSync(p, data),
    stat: async (p) => fs.statSync(p),
    lstat: async (p) => fs.lstatSync(p),
    readdir: async (p) => fs.readdirSync(p),
    mkdir: async (p, opts) => fs.mkdirSync(p, opts),
    unlink: async (p) => fs.unlinkSync(p),
    rm: async (p, opts) => fs.rmSync(p, opts),
    rename: async (a, b) => fs.renameSync(a, b),
    copyFile: async (a, b) => fs.copyFileSync(a, b),
  };
  fs.promises = fsp;

  const path = {
    sep: "/",
    delimiter: ":",
    join: (...parts) => __nimo_path_join(parts.map(String)),
    normalize: (p) => __nimo_path_norm(String(p)),
    dirname: (p) => __nimo_path_dirname(String(p)),
    basename: (p, ext = "") => __nimo_path_basename(String(p), String(ext)),
    extname: (p) => __nimo_path_extname(String(p)),
    isAbsolute: (p) => String(p).startsWith("/"),
    resolve: (...parts) => __nimo_path_resolve(parts.map(String)),
  };
  path.posix = path;

  const processMod = {
    platform: __nimo_proc_platform(),
    cwd: () => "/",
    env: __nimo_proc_env(),
  };

  return { fs, fsp, buffer: { Buffer }, Buffer, path, process: processMod };
})();
"""

proc installNode*(rt: Runtime, opts = NodeOptions()): Resolver =
  let o = opts
  let rootCanon = if o.rootDir.len > 0 and dirExists(o.rootDir): expandFilename(o.rootDir) else: ""

  rt.setGlobal("__nimo_buf_encode", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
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
  , length = 2)

  rt.setGlobal("__nimo_buf_decode", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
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
  , length = 2)

  rt.setGlobal("__nimo_fs_read", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let rawPath = arg(a, 0, r).strVal
    let (full, rel) = resolveSandboxPath(rootCanon, rawPath, "open", mustExist = true)
    checkAccess(o, "readFile", rel, rawPath, isWrite = false)
    if dirExists(full): raiseNodeErr("EISDIR", "read", rawPath, "illegal operation on a directory")
    let data = readFile(full)
    let p = if data.len > 0: cast[ptr uint8](unsafeAddr data[0]) else: nil
    wrapOwned(r, nqjs_new_uint8_array_copy(r.qjsCtx, p, csize_t(data.len)))
  , length = 1)

  rt.setGlobal("__nimo_fs_write", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let rawPath = arg(a, 0, r).strVal
    let content = arg(a, 1, r).strVal
    let append = arg(a, 2, r).boolVal
    let (full, rel) = resolveSandboxPath(rootCanon, rawPath, "open", mustExist = false)
    checkAccess(o, if append: "appendFile" else: "writeFile", rel, rawPath, isWrite = true)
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
  , length = 3)

  rt.setGlobal("__nimo_fs_exists", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let rawPath = arg(a, 0, r).strVal
    try:
      let (full, rel) = resolveSandboxPath(rootCanon, rawPath, "access", mustExist = false)
      if o.allowHook != nil and not o.allowHook("exists", rel): return jsBool(r, false)
      jsBool(r, fileExists(full) or dirExists(full))
    except CatchableError:
      jsBool(r, false)
  , length = 1)

  rt.setGlobal("__nimo_fs_stat", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let rawPath = arg(a, 0, r).strVal
    let (full, rel) = resolveSandboxPath(rootCanon, rawPath, "stat", mustExist = true)
    checkAccess(o, "stat", rel, rawPath, isWrite = false)
    let info = getFileInfo(full)
    r.fromJson(%*{
      "size": info.size,
      "mtimeMs": float64(info.lastWriteTime.toUnix()) * 1000.0,
      "isFile": info.kind == pcFile,
      "isDirectory": info.kind == pcDir,
      "isSymbolicLink": info.kind in {pcLinkToFile, pcLinkToDir}
    })
  , length = 1)

  rt.setGlobal("__nimo_fs_readdir", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let rawPath = arg(a, 0, r).strVal
    let (full, rel) = resolveSandboxPath(rootCanon, rawPath, "scandir", mustExist = true)
    checkAccess(o, "readdir", rel, rawPath, isWrite = false)
    if not dirExists(full): raiseNodeErr("ENOTDIR", "scandir", rawPath, "not a directory")
    var arr = newJArray()
    for _, path in walkDir(full): arr.add(%extractFilename(path))
    r.fromJson(arr)
  , length = 1)

  rt.setGlobal("__nimo_fs_mkdir", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let rawPath = arg(a, 0, r).strVal
    let recursive = arg(a, 1, r).boolVal
    let (full, rel) = resolveSandboxPath(rootCanon, rawPath, "mkdir", mustExist = false)
    checkAccess(o, "mkdir", rel, rawPath, isWrite = true)
    if dirExists(full) or fileExists(full):
      if recursive and dirExists(full): return jsUndef(r)
      raiseNodeErr("EEXIST", "mkdir", rawPath, "file already exists")
    if not recursive and not dirExists(parentDir(full)):
      raiseNodeErr("ENOENT", "mkdir", rawPath, "no such file or directory")
    createDir(full)
    jsUndef(r)
  , length = 2)

  rt.setGlobal("__nimo_fs_unlink", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let rawPath = arg(a, 0, r).strVal
    let (full, rel) = resolveSandboxPath(rootCanon, rawPath, "unlink", mustExist = true)
    checkAccess(o, "unlink", rel, rawPath, isWrite = true)
    if dirExists(full): raiseNodeErr("EISDIR", "unlink", rawPath, "illegal operation on a directory")
    removeFile(full)
    jsUndef(r)
  , length = 1)

  rt.setGlobal("__nimo_fs_rm", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let rawPath = arg(a, 0, r).strVal
    let recursive = arg(a, 1, r).boolVal
    let force = arg(a, 2, r).boolVal
    let (full, rel) = resolveSandboxPath(rootCanon, rawPath, "rm", mustExist = not force)
    checkAccess(o, "rm", rel, rawPath, isWrite = true)
    if not (fileExists(full) or dirExists(full)):
      if force: return jsUndef(r)
      raiseNodeErr("ENOENT", "rm", rawPath, "no such file or directory")
    if dirExists(full):
      if not recursive: raiseNodeErr("EISDIR", "rm", rawPath, "is a directory")
      removeDir(full)
    else: removeFile(full)
    jsUndef(r)
  , length = 3)

  rt.setGlobal("__nimo_fs_rename", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let oldRaw = arg(a, 0, r).strVal; let newRaw = arg(a, 1, r).strVal
    let (oldFull, oldRel) = resolveSandboxPath(rootCanon, oldRaw, "rename", mustExist = true)
    let (newFull, newRel) = resolveSandboxPath(rootCanon, newRaw, "rename", mustExist = false)
    checkAccess(o, "rename", oldRel, oldRaw, isWrite = true)
    checkAccess(o, "rename", newRel, newRaw, isWrite = true)
    moveFile(oldFull, newFull)
    jsUndef(r)
  , length = 2)

  rt.setGlobal("__nimo_fs_copy", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let srcRaw = arg(a, 0, r).strVal; let dstRaw = arg(a, 1, r).strVal
    let (srcFull, srcRel) = resolveSandboxPath(rootCanon, srcRaw, "copyfile", mustExist = true)
    let (dstFull, dstRel) = resolveSandboxPath(rootCanon, dstRaw, "copyfile", mustExist = false)
    checkAccess(o, "copyFile", srcRel, srcRaw, isWrite = false)
    checkAccess(o, "copyFile", dstRel, dstRaw, isWrite = true)
    copyFile(srcFull, dstFull)
    jsUndef(r)
  , length = 2)

  rt.setGlobal("__nimo_path_join", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let arr = arg(a, 0, r)
    var parts: seq[string] = @[]
    for i in 0..<arr.arrayLen():
      let s = arr.getIndex(i).strVal
      if s.len > 0: parts.add(s)
    if parts.len == 0: return jsStr(r, ".")
    jsStr(r, normalizedPath(parts.join("/")).replace('\\', '/'))
  , length = 1)

  rt.setGlobal("__nimo_path_norm", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let s = arg(a, 0, r).strVal
    if s.len == 0: return jsStr(r, ".")
    jsStr(r, normalizedPath(s).replace('\\', '/'))
  , length = 1)

  rt.setGlobal("__nimo_path_dirname", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let d = parentDir(arg(a, 0, r).strVal)
    jsStr(r, if d.len == 0: "." else: d.replace('\\', '/'))
  , length = 1)

  rt.setGlobal("__nimo_path_basename", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    var b = extractFilename(arg(a, 0, r).strVal)
    let ext = if a.len > 1: a[1].strVal else: ""
    if ext.len > 0 and b.endsWith(ext): b = b[0 ..< b.len - ext.len]
    jsStr(r, b)
  , length = 2)

  rt.setGlobal("__nimo_path_extname", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let (_, _, ext) = splitFile(arg(a, 0, r).strVal)
    jsStr(r, ext)
  , length = 1)

  rt.setGlobal("__nimo_path_resolve", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let arr = arg(a, 0, r)
    var res = "/"
    for i in 0..<arr.arrayLen():
      let s = arr.getIndex(i).strVal
      if s.startsWith("/"): res = s else: res = res & "/" & s
    let norm = normalizedPath(res).replace('\\', '/')
    jsStr(r, if norm.startsWith("/"): norm else: "/" & norm)
  , length = 1)

  rt.setGlobal("__nimo_proc_platform", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    when defined(macosx): jsStr(r, "darwin")
    elif defined(windows): jsStr(r, "win32")
    else: jsStr(r, "linux")
  , length = 0)

  rt.setGlobal("__nimo_proc_env", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let j = newJObject()
    for k, v in o.env: j[k] = %v
    r.fromJson(j)
  , length = 0)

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
