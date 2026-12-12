## Multi-module ES graph linking + sandboxed Node.js modules (node:fs, node:buffer, node:path).
## Run: nim c -r examples/modules_and_node_fs.nim

import std/os
import nimojs
import nimojs/node/node

proc main() =
  let sandboxDir = getTempDir() / "nimojs_example_sandbox"
  if dirExists(sandboxDir): removeDir(sandboxDir)
  createDir(sandboxDir)
  writeFile(sandboxDir / "note.txt", "NimoJS sandboxed file content")
  defer:
    if dirExists(sandboxDir): removeDir(sandboxDir)

  let helperMod = compile("helper.js", """
    import { Buffer } from "node:buffer";
    export function toHex(text) {
      return Buffer.from(text, "utf8").toString("hex");
    }
  """)

  let entryMod = compile("entry.js", """
    import fs from "node:fs";
    import path from "node:path";
    import { toHex } from "./helper.js";

    export function inspectSandbox() {
      const file = path.join(".", "note.txt");
      const text = fs.readFileSync(file, "utf8");
      let escapeBlocked = false;
      try {
        fs.readFileSync("../../etc/passwd", "utf8");
      } catch (e) {
        escapeBlocked = (e.code === "EACCES");
      }
      return { text, hexPrefix: toHex(text).slice(0, 12), escapeBlocked };
    }
  """)

  let rt = newRuntime()
  let nodeResolver = installNode(rt, NodeOptions(rootDir: sandboxDir, allowWrite: false))

  let linked = link(entryMod, proc(referrer, spec: string): Module =
    if spec == "./helper.js": return helperMod
    nodeResolver(referrer, spec)
  )

  rt.load(linked)
  let res = rt.call(linked.hook("inspectSandbox"))
  echo "Sandbox result: ", rt.appendJSON(res)

main()
