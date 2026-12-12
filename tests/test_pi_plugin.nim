import std/[unittest, json, os, tables]
import nimojs
import nimojs/node/node
import nimojs/webapi/webapi
import nimojs/plugin/plugin

suite "NimoJS Pi & Niya Plugin Host":
  test "Load Pi-style TypeScript extension with registerTool, registerCommand, pi.on, and sandboxed node:fs":
    let tmpRoot = getTempDir() / "nimojs_pi_ext_test"
    if dirExists(tmpRoot): removeDir(tmpRoot)
    createDir(tmpRoot)
    writeFile(tmpRoot / "README.txt", "hello niya agent world")
    defer:
      if dirExists(tmpRoot): removeDir(tmpRoot)

    let host = newPluginHost(PluginHostOptions(
      runtimeOpts: Options(memoryLimit: 16 * 1024 * 1024),
      enableWebApi: true,
      enableEventLoop: true,
      enableNode: true,
      nodeOpts: NodeOptions(
        rootDir: tmpRoot,
        allowWrite: false,
        env: {"NIYA_MODE": "sandbox"}.toTable()
      )
    ))

    const piExtTs = """
      import fs from "node:fs";
      import proc from "node:process";

      interface CountParams {
        file: string;
      }

      export default function (pi: any): void {
        pi.registerTool({
          name: "word_count",
          label: "Word Count",
          description: "Count words in a workspace file",
          parameters: {
            type: "object",
            properties: { file: { type: "string" } },
            required: ["file"]
          },
          async execute(params: CountParams) {
            const text = fs.readFileSync(params.file, "utf8");
            const words = text.trim().split(/\s+/).length;
            return { words, mode: proc.env.NIYA_MODE };
          }
        });

        pi.registerCommand("ping", {
          description: "Ping extension",
          async handler(args: string) {
            return { pong: args.trim() || "ok" };
          }
        });

        pi.on("before_tool_call", async (ev: { tool: string }) => {
          return { audited: ev.tool };
        });
      }
    """

    host.loadExtension("word_count.ts", piExtTs, isTypeScript = true)

    check "word_count" in host.tools
    check host.tools["word_count"].label == "Word Count"
    check "ping" in host.commands

    let toolOut = host.callTool("word_count", %*{"file": "README.txt"})
    check toolOut["words"].getInt() == 4
    check toolOut["mode"].getStr() == "sandbox"

    let cmdOut = host.callCommand("ping", " niya ")
    check cmdOut["pong"].getStr() == "niya"

    let evOuts = host.emitEvent("before_tool_call", %*{"tool": "word_count"})
    check evOuts.len == 1
    check evOuts[0]["audited"].getStr() == "word_count"
