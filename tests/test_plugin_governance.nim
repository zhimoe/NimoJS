import std/[unittest, json, tables]
import nimojs
import nimojs/plugin/plugin
import nimojs/webapi/webapi
import nimojs/node/node

proc mkManifest(name: string, webApi = false, node = false, eventLoop = false,
                memoryLimit: int64 = 16 * 1024 * 1024,
                timeoutMs: int64 = 1000,
                hookTimeoutMs: int64 = 0,
                maxFailures = 3,
                allowedHooks: seq[string] = @[],
                fsRoot = "", fsWrite = false): PluginManifest =
  PluginManifest(
    name: name,
    capabilities: PluginCapabilities(
      webApi: webApi,
      node: node,
      eventLoop: eventLoop,
      webApiOpts: WebApiOptions(),
      nodeOpts: NodeOptions(rootDir: fsRoot, allowWrite: fsWrite),
      allowedHooks: allowedHooks),
    limits: PluginLimits(
      memoryLimit: memoryLimit,
      timeoutMs: timeoutMs,
      hookTimeoutMs: hookTimeoutMs,
      maxConsecutiveFailures: maxFailures))

# Per-plugin runtimes are supported under refc, orc and yrc.
suite "Plugin governance":
  test "manifest gates webapi, event loop and node":
    let host = newPluginHost()
    defer: host.close()
    let src = """
      export default function (pi) {
        pi.registerTool({
          name: "probe",
          execute() {
            return {
              console: typeof console,
              url: typeof URL,
              fetch: typeof fetch,
              timer: typeof setTimeout,
              require: typeof require,
              process: typeof process,
            };
          },
        });
      }
    """
    discard host.loadExtensionWithManifest(mkManifest("gated"), src)
    let probeOut = host.callTool("probe", newJObject())
    check probeOut["console"].getStr == "undefined"
    check probeOut["url"].getStr == "undefined"
    check probeOut["fetch"].getStr == "undefined"
    check probeOut["timer"].getStr == "undefined"
    check probeOut["require"].getStr == "undefined"
    check probeOut["process"].getStr == "undefined"

  test "node imports require the node capability":
    let host = newPluginHost()
    defer: host.close()
    let nodeSrc = """
      import fs from "node:fs";
      export default function (pi) { void fs; }
    """
    expect ResolveError:
      discard host.loadExtensionWithManifest(mkManifest("no-node"), nodeSrc)
    check "no-node" notin host.plugins

    discard host.loadExtensionWithManifest(mkManifest("ok"), """
      export default function (pi) {
        pi.registerTool({ name: "ok", execute() { return 1; } });
      }
    """)
    check host.callTool("ok", newJObject()).getInt == 1

  test "async tools settle on the plugin event loop":
    let host = newPluginHost()
    defer: host.close()
    let src = """
      export default function (pi) {
        pi.registerTool({
          name: "delayed",
          async execute() {
            return await new Promise((resolve) => setTimeout(() => resolve(7), 10));
          },
        });
      }
    """
    discard host.loadExtensionWithManifest(mkManifest("async", eventLoop = true), src)
    check host.callTool("delayed", newJObject()).getInt == 7

  test "a timed-out plugin is isolated and disabled":
    let host = newPluginHost()
    defer: host.close()
    let badSrc = """
      export default function (pi) {
        pi.registerTool({ name: "spin", execute() { for (;;) {} } });
      }
    """
    let goodSrc = """
      export default function (pi) {
        pi.registerTool({ name: "good", execute() { return 42; } });
      }
    """
    let bad = host.loadExtensionWithManifest(mkManifest("bad", timeoutMs = 100), badSrc)
    discard host.loadExtensionWithManifest(mkManifest("good"), goodSrc)

    expect InterruptedError:
      discard host.callTool("spin", newJObject())
    check bad.state == ppsDisabled
    check bad.rt.closed
    check host.callTool("good", newJObject()).getInt == 42
    expect PluginDisabledError:
      discard host.callTool("spin", newJObject())

  test "OOM taints only the offending plugin":
    let host = newPluginHost()
    defer: host.close()
    let oomSrc = """
      export default function (pi) {
        pi.registerTool({
          name: "oom",
          execute() { const a = []; for (;;) a.push("x".repeat(10000)); },
        });
      }
    """
    let goodSrc = """
      export default function (pi) {
        pi.registerTool({ name: "good", execute() { return 1; } });
      }
    """
    let oom = host.loadExtensionWithManifest(
      mkManifest("oom", memoryLimit = 2 * 1024 * 1024, timeoutMs = 3000), oomSrc)
    discard host.loadExtensionWithManifest(mkManifest("good"), goodSrc)
    expect MemoryLimitError:
      discard host.callTool("oom", newJObject())
    check oom.state == ppsDisabled
    check host.callTool("good", newJObject()).getInt == 1

  test "consecutive failures trip the circuit breaker":
    let host = newPluginHost()
    defer: host.close()
    let src = """
      export default function (pi) {
        pi.registerTool({ name: "boom", execute() { throw new Error("boom"); } });
        pi.registerTool({ name: "ok", execute() { return 1; } });
      }
    """
    let inst = host.loadExtensionWithManifest(
      mkManifest("breaker", maxFailures = 2), src)
    for _ in 0 ..< 2:
      expect JsException:
        discard host.callTool("boom", newJObject())
    check inst.failures == 2
    check inst.state == ppsDisabled
    check inst.rt.closed
    expect PluginDisabledError:
      discard host.callTool("boom", newJObject())
    expect PluginDisabledError:
      discard host.callTool("ok", newJObject())

  test "successful calls reset the failure streak":
    let host = newPluginHost()
    defer: host.close()
    let src = """
      export default function (pi) {
        pi.registerTool({
          name: "maybe",
          execute() { if (globalThis.fail) throw new Error("boom"); return 1; },
        });
        pi.registerTool({
          name: "setFail",
          execute(v) { globalThis.fail = v; return v; },
        });
        pi.registerTool({
          name: "ping",
          execute() { return 1; },
        });
      }
    """
    let inst = host.loadExtensionWithManifest(
      mkManifest("reset", maxFailures = 2), src)
    discard host.callTool("setFail", %* true)
    expect JsException:
      discard host.callTool("maybe", newJObject())
    discard host.callTool("ping", newJObject())
    expect JsException:
      discard host.callTool("maybe", newJObject())
    check inst.state == ppsReady
    check inst.failures == 1

  test "hook allowlist rejects undeclared hooks":
    let host = newPluginHost()
    defer: host.close()
    let badSrc = """
      export default function (pi) {
        pi.on("allowed", () => "ok");
        pi.on("forbidden", () => "no");
      }
    """
    expect JsException:
      discard host.loadExtensionWithManifest(
        mkManifest("hooks-bad", allowedHooks = @["allowed"]), badSrc)
    check "hooks-bad" notin host.plugins

    let goodSrc = """
      export default function (pi) {
        pi.on("allowed", () => "ok");
      }
    """
    discard host.loadExtensionWithManifest(
      mkManifest("hooks-ok", allowedHooks = @["allowed"]), goodSrc)
    check host.emitEvent("allowed", newJObject()) == @[%* "ok"]

  test "event handlers run on their owning runtimes":
    let host = newPluginHost()
    defer: host.close()
    let aSrc = """
      export default function (pi) {
        pi.on("evt", (payload) => ({plugin: "a", got: payload.n}));
      }
    """
    let bSrc = """
      export default function (pi) {
        pi.on("evt", (payload) => ({plugin: "b", got: payload.n * 2}));
      }
    """
    discard host.loadExtensionWithManifest(mkManifest("evt-a"), aSrc)
    discard host.loadExtensionWithManifest(mkManifest("evt-b"), bSrc)
    let outs = host.emitEvent("evt", %*{"n": 5})
    check outs.len == 2
    var names: seq[string]
    for o in outs:
      names.add o["plugin"].getStr & ":" & $o["got"].getInt
    check names == @["a:5", "b:10"]

  test "duplicate tool names reject the second plugin":
    let host = newPluginHost()
    defer: host.close()
    let srcA = """
      export default function (pi) {
        pi.registerTool({ name: "dup", execute() { return "a"; } });
      }
    """
    let srcB = """
      export default function (pi) {
        pi.registerTool({ name: "dup", execute() { return "b"; } });
      }
    """
    discard host.loadExtensionWithManifest(mkManifest("dup-a"), srcA)
    expect NimoJsError:
      discard host.loadExtensionWithManifest(mkManifest("dup-b"), srcB)
    check "dup-b" notin host.plugins
    check host.callTool("dup", newJObject()).getStr == "a"

    expect NimoJsError:
      discard host.loadExtensionWithManifest(mkManifest("dup-a"), srcA)

  test "close disables plugins and closes runtimes":
    let host = newPluginHost()
    let inst = host.loadExtensionWithManifest(mkManifest("closing"), """
      export default function (pi) {
        pi.registerTool({ name: "x", execute() { return 1; } });
      }
    """)
    host.close()
    check inst.state == ppsDisabled
    check inst.rt.closed
    check host.rt.closed
    # close() also drops the host tables, so the tool is no longer registered.
    expect HookNotFoundError:
      discard host.callTool("x", newJObject())

