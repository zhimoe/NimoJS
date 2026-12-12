## Pi-style TypeScript extension demo for niya Agent (QuickJS-NG + sandboxed node:fs + WebAPI).
## Run: nim c -r examples/pi_plugin_demo.nim

import std/[json, os, tables]
import nimojs
import nimojs/node/node
import nimojs/plugin/plugin

proc main() =
  let wsDir = getTempDir() / "nimojs_pi_demo"
  if dirExists(wsDir): removeDir(wsDir)
  createDir(wsDir)
  writeFile(wsDir / "hello.md", "# Niya\nNimoJS runs Pi-style TypeScript plugins on QuickJS-NG.")
  defer:
    if dirExists(wsDir): removeDir(wsDir)

  let host = newPluginHost(PluginHostOptions(
    runtimeOpts: Options(memoryLimit: 16 * 1024 * 1024),
    enableWebApi: true,
    enableEventLoop: true,
    enableNode: true,
    nodeOpts: NodeOptions(rootDir: wsDir, allowWrite: false, env: {"AGENT": "niya"}.toTable())
  ))

  host.loadExtension("stats.ts", """
    import fs from "node:fs";
    import proc from "node:process";

    export default function (pi: any) {
      pi.registerTool({
        name: "file_stats",
        description: "Count lines and characters in a file",
        parameters: { type: "object", properties: { path: { type: "string" } } },
        async execute(params: { path: string }) {
          const content = fs.readFileSync(params.path, "utf8");
          return {
            agent: proc.env.AGENT,
            lines: content.split("\n").length,
            chars: content.length,
          };
        }
      });
    }
  """, isTypeScript = true)

  echo "Tool output: ", host.callTool("file_stats", %*{"path": "hello.md"})

main()
