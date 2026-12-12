import std/[unittest, os, strutils]
import nimojs
import nimojs/eventloop/eventloop
import nimojs/webapi/webapi
import nimojs/node/node

suite "NimoJS EventLoop, WebAPI & Sandboxed Node Modules":
  test "EventLoop: setTimeout, clearTimeout, setInterval, setImmediate":
    let rt = newRuntime()
    let el = newEventLoop(rt)
    discard rt.eval("""
      globalThis.order = [];
      const tCancel = setTimeout(() => order.push("never"), 5);
      clearTimeout(tCancel);
      setTimeout(() => order.push("t20"), 20);
      setImmediate(() => order.push("imm"));
      let count = 0;
      const iv = setInterval(() => {
        count++;
        order.push("iv" + count);
        if (count === 2) clearInterval(iv);
      }, 8);
    """)
    el.run(timeoutMs = 2000)
    let outStr = rt.eval("order.join(',')").strVal
    check "imm" in outStr
    check "iv1" in outStr
    check "iv2" in outStr
    check "t20" in outStr
    check "never" notin outStr

  test "WebAPI: console, URL, Headers, fetch (mock + policy + abort), Streams, crypto, performance":
    var logs: seq[string] = @[]
    let rt = newRuntime()
    installWebApi(rt, WebApiOptions(
      onConsole: proc(lvl: string, args: seq[string]) =
        logs.add(lvl & ":" & args.join(" ")),
      allowUrl: proc(url: string): bool =
        url.startsWith("https://allowed.test/"),
      fetchHandler: proc(req: FetchRequest): FetchResponse =
        FetchResponse(
          status: 200,
          statusText: "OK",
          headers: @[("content-type", "application/json")],
          body: """{"ok":true,"url":"""" & req.url & """"}""",
          url: req.url
        )
    ))
    let p = rt.eval("""
      console.log("hello", 42);
      const u = new URL("https://allowed.test/api?a=1&b=2");
      u.searchParams.set("c", "3");
      const uuid = crypto.randomUUID();
      const now = performance.now();

      async function run() {
        const res = await fetch("https://allowed.test/data");
        const data = await res.json();
        let blocked = false;
        try {
          await fetch("https://evil.test/secret");
        } catch (e) {
          blocked = true;
        }
        const ac = new AbortController();
        ac.abort("stop!");
        let aborted = false;
        try {
          await fetch("https://allowed.test/data", { signal: ac.signal });
        } catch (e) {
          aborted = (e === "stop!");
        }
        // Streams
        const rs = new ReadableStream({
          start(ctrl) {
            ctrl.enqueue("chunk1");
            ctrl.enqueue("chunk2");
            ctrl.close();
          }
        });
        const reader = rs.getReader();
        const r1 = await reader.read();
        const r2 = await reader.read();
        const r3 = await reader.read();
        return `${u.hostname}|${u.searchParams.get("c")}|${uuid.length}|${now >= 0}|${data.ok}|${blocked}|${aborted}|${r1.value}+${r2.value}+${r3.done}`;
      }
      run();
    """)
    let (st, res, ok) = promiseResult(p)
    check ok and st == psFulfilled
    check res.strVal == "allowed.test|3|36|true|true|true|true|chunk1+chunk2+true"
    check logs == @["log:hello 42"]

  test "Node modules: sandboxed node:fs, node:fs/promises, node:buffer, node:path":
    let tmpRoot = getTempDir() / "nimojs_nim_sandbox_test"
    if dirExists(tmpRoot): removeDir(tmpRoot)
    createDir(tmpRoot)
    writeFile(tmpRoot / "hello.txt", "hello from sandbox")
    defer:
      if dirExists(tmpRoot): removeDir(tmpRoot)

    # 1. Read-only mode (default)
    let rtRo = newRuntime()
    let nodeResRo = installNode(rtRo, NodeOptions(rootDir: tmpRoot, allowWrite: false))
    let modRo = compile("ro.js", """
      import fs from "node:fs";
      import { Buffer } from "node:buffer";
      import path from "node:path";

      export function testRo() {
        const txt = fs.readFileSync("hello.txt", "utf8");
        const buf = Buffer.from("niya", "utf8");
        const joined = path.join("a", "b", "../c.txt");
        let roCode = "";
        try {
          fs.writeFileSync("out.txt", "nope");
        } catch (e) {
          roCode = e.code;
        }
        let escCode = "";
        try {
          fs.readFileSync("../../etc/passwd", "utf8");
        } catch (e) {
          escCode = e.code;
        }
        let noEntCode = "";
        try {
          fs.readFileSync("missing.txt", "utf8");
        } catch (e) {
          noEntCode = e.code;
        }
        return `${txt}|${buf.toString("hex")}|${joined}|${roCode}|${escCode}|${noEntCode}`;
      }
    """)
    let linkedRo = link(modRo, nodeResRo)
    rtRo.load(linkedRo)
    check rtRo.call(linkedRo.hook("testRo")).strVal == "hello from sandbox|6e697961|a/c.txt|EROFS|EACCES|ENOENT"

    # 2. Read-write mode with node:fs/promises
    let rtRw = newRuntime()
    let nodeResRw = installNode(rtRw, NodeOptions(rootDir: tmpRoot, allowWrite: true))
    let modRw = compile("rw.js", """
      import fsp from "node:fs/promises";
      import fs from "node:fs";

      export async function testRw() {
        await fsp.mkdir("sub/dir", { recursive: true });
        await fsp.writeFile("sub/dir/a.txt", "abc");
        await fsp.appendFile("sub/dir/a.txt", "def");
        const content = await fsp.readFile("sub/dir/a.txt", "utf8");
        const st = await fsp.stat("sub/dir/a.txt");
        const entries = await fsp.readdir("sub/dir");
        return `${content}|${st.isFile()}|${st.size}|${entries.join(",")}|${fs.existsSync("sub/dir/a.txt")}`;
      }
    """)
    let linkedRw = link(modRw, nodeResRw)
    rtRw.load(linkedRw)
    let p = rtRw.call(linkedRw.hook("testRw"))
    let (st, res, ok) = promiseResult(p)
    check ok and st == psFulfilled
    check res.strVal == "abcdef|true|6|a.txt|true"

    # 3. Symlink escape outside sandbox & allowHook policy
    when defined(posix):
      let outsideFile = getTempDir() / "nimojs_outside_secret.txt"
      writeFile(outsideFile, "top-secret")
      defer:
        if fileExists(outsideFile): removeFile(outsideFile)
      let symPath = tmpRoot / "escape_link"
      if not symlinkExists(symPath):
        createSymlink(outsideFile, symPath)
      let rtSym = newRuntime()
      let nodeResSym = installNode(rtSym, NodeOptions(
        rootDir: tmpRoot,
        allowWrite: false,
        allowHook: proc(op, relPath: string): bool =
          relPath != "blocked.txt"
      ))
      writeFile(tmpRoot / "blocked.txt", "secret")
      let modSym = compile("sym.js", """
        import fs from "node:fs";
        export function testSandbox() {
          let symCode = "";
          try { fs.readFileSync("escape_link", "utf8"); } catch (e) { symCode = e.code; }
          let hookCode = "";
          try { fs.readFileSync("blocked.txt", "utf8"); } catch (e) { hookCode = e.code; }
          return symCode + "|" + hookCode;
        }
      """)
      let linkedSym = link(modSym, nodeResSym)
      rtSym.load(linkedSym)
      check rtSym.call(linkedSym.hook("testSandbox")).strVal == "EACCES|EACCES"

  test "EventLoop.post() settling host Promise from another thread & Streams TransformStream/pipeTo":
    let rt = newRuntime()
    let el = newEventLoop(rt)
    installWebApi(rt)

    let (hostP, resolveHost, _) = rt.newPromise()
    rt.setGlobal("hostPromise", hostP)

    discard rt.eval("""
      globalThis.asyncOut = "";
      (async () => {
        const v = await hostPromise;
        const ts = new TransformStream({
          transform(chunk, ctrl) { ctrl.enqueue(chunk.toUpperCase()); }
        });
        const w = ts.writable.getWriter();
        await w.write(v);
        await w.close();
        const r = ts.readable.getReader();
        const item = await r.read();
        globalThis.asyncOut = item.value;
      })();
    """)

    el.post(proc() =
      resolveHost(jsStr(rt, "hello-nimo"))
    )
    el.run(timeoutMs = 2000)
    check rt.eval("globalThis.asyncOut").strVal == "HELLO-NIMO"

  test "Windows reserved device names are detected":
    check isWindowsDeviceName("CON")
    check isWindowsDeviceName("nul.txt")
    check isWindowsDeviceName("COM1")
    check isWindowsDeviceName("lpt9.log")
    check isWindowsDeviceName("COM¹")
    check isWindowsDeviceName("CONOUT$")
    check not isWindowsDeviceName("console")
    check not isWindowsDeviceName("com0")
    check not isWindowsDeviceName("readme.md")

  when defined(windows):
    test "Node sandbox blocks junction escapes":
      let base = getTempDir() / "nimojs_junction_test"
      let root = base / "root"
      let outside = base / "outside"
      if dirExists(base): removeDir(base)
      createDir(root)
      createDir(outside)
      writeFile(root / "ok.txt", "ok")
      writeFile(outside / "secret.txt", "top-secret")
      let junctionPath = root / "link"
      defer:
        # rmdir (without /S) removes the junction itself, not its target.
        discard execShellCmd("cmd /c rmdir \"" & junctionPath & "\" >NUL 2>NUL")
        if dirExists(base): removeDir(base)

      let rc = execShellCmd("cmd /c mklink /J \"" & junctionPath & "\" \"" &
        outside & "\" >NUL")
      if rc != 0:
        echo "junction creation unavailable; skipping reparse-point test"
      else:
        let rt = newRuntime()
        defer: rt.close()
        let nodeRes = installNode(rt, NodeOptions(rootDir: root, allowWrite: false))
        let m = link(compile("junction.js", """
          import fs from "node:fs";
          export function read(p) {
            try { return fs.readFileSync(p, "utf8"); }
            catch (e) { return e.code || e.name || "error"; }
          }
        """), nodeRes)
        rt.load(m)
        let f = m.hook("read")
        check rt.call(f, jsStr(rt, "ok.txt")).strVal == "ok"
        check rt.call(f, jsStr(rt, "link/secret.txt")).strVal == "EACCES"

    test "Node sandbox blocks Windows device paths":
      let tmpRoot = getTempDir() / "nimojs_win_device_test"
      if dirExists(tmpRoot): removeDir(tmpRoot)
      createDir(tmpRoot)
      defer:
        if dirExists(tmpRoot): removeDir(tmpRoot)

      let rt = newRuntime()
      defer: rt.close()
      let nodeRes = installNode(rt, NodeOptions(rootDir: tmpRoot, allowWrite: true))
      let m = link(compile("dev.js", """
        import fs from "node:fs";
        export function tryWrite(p) {
          try { fs.writeFileSync(p, "x"); return "ok"; }
          catch (e) { return e.code || e.name || "error"; }
        }
      """), nodeRes)
      rt.load(m)
      let f = m.hook("tryWrite")
      check rt.call(f, jsStr(rt, "ok.txt")).strVal == "ok"
      for p in ["NUL", "CON", "sub/COM1", "C:/escape.txt"]:
        check rt.call(f, jsStr(rt, p)).strVal == "EACCES"
