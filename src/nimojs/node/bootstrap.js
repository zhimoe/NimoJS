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
