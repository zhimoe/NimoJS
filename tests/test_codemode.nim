import std/[unittest, json, strutils, asyncdispatch]
import nimojs/codemode

suite "CodeMode":
  test "top-level return, await and structured values":
    let r = runCodeMode("""
      const v = await new Promise(resolve => setTimeout(() => resolve(41), 0));
      return {sum: v + 1, list: [1, 2]};
    """, [])
    check r.ok
    check r.errorKind == eekNone
    check r.value["sum"].getInt == 42
    check r.value["list"][1].getInt == 2
    check r.metrics.allocBytes > 0
    check r.metrics.peakBytes >= r.metrics.allocBytes
    check r.metrics.durationMs >= 0

  test "sync and async tools, names and metrics":
    let tools = [
      syncTool("add", proc(args: JsonNode): JsonNode =
        %* (args[0].getInt + args[1].getInt)),
      asyncTool("later", proc(args: JsonNode, ctx: ToolContext) =
        ctx.resolve(%* (args[0].getStr & "!"))),
    ]
    let r = runCodeMode("""
      const a = await tools.add(2, 3);
      const b = await tools.later("hi");
      return [a, b, Object.keys(tools).sort()];
    """, tools)
    check r.ok
    check r.value[0].getInt == 5
    check r.value[1].getStr == "hi!"
    check r.value[2] == %* ["add", "later"]
    check r.metrics.toolCalls == 2
    check r.metrics.logCount == 0

  test "tool errors are structured and keep user stack lines":
    let tools = [
      syncTool("fail", proc(args: JsonNode): JsonNode =
        raise newException(ValueError, "tool-boom")),
      asyncTool("reject", proc(args: JsonNode, ctx: ToolContext) =
        ctx.reject("async-boom")),
    ]
    let syncFail = runCodeMode("\nawait tools.fail();\n", tools)
    check not syncFail.ok
    check syncFail.errorKind == eekTool
    check "tool-boom" in syncFail.errorMessage
    check "<codemode>:2" in syncFail.errorMessage
    check "<codemode-init>" notin syncFail.errorMessage
    check "(native)" notin syncFail.errorMessage

    let asyncFail = runCodeMode("await tools.reject();", tools)
    check asyncFail.errorKind == eekTool
    check "async-boom" in asyncFail.errorMessage
    check "<codemode>:1" in asyncFail.errorMessage

    let unknown = runCodeMode("return await tools.nope();", tools)
    check unknown.errorKind == eekTool
    check "unknown tool" in unknown.errorMessage

  test "tool argument and result validation":
    let echo = syncTool("echo", proc(args: JsonNode): JsonNode = args)
    var argOpts = defaultCodeModeOptions()
    argOpts.maxToolArgBytes = 16
    let bigArg = runCodeMode("return await tools.echo('x'.repeat(100));", [echo], argOpts)
    check bigArg.errorKind == eekTool
    check "maxToolArgBytes" in bigArg.errorMessage

    let bigintArg = runCodeMode("return await tools.echo(1n);", [echo])
    check bigintArg.errorKind == eekTool
    check "JSON-serializable" in bigintArg.errorMessage

    var resultOpts = defaultCodeModeOptions()
    resultOpts.maxToolResultBytes = 16
    let bigResult = runCodeMode("return await tools.big();",
      [syncTool("big", proc(args: JsonNode): JsonNode = %* ("x".repeat(100)))], resultOpts)
    check bigResult.errorKind == eekTool
    check "maxToolResultBytes" in bigResult.errorMessage

    var outputOpts = defaultCodeModeOptions()
    outputOpts.maxOutputBytes = 16
    let bigOutput = runCodeMode("return 'x'.repeat(100);", [], outputOpts)
    check bigOutput.errorKind == eekRuntime
    check "maxOutputBytes" in bigOutput.errorMessage

  test "tool configuration errors":
    let handler = proc(args: JsonNode): JsonNode = %* 1
    let asyncHandler = proc(args: JsonNode, ctx: ToolContext) = ctx.resolve(%* 1)
    check runCodeMode("return 1;", [CodeModeTool(name: "")]).errorKind == eekConfig
    check runCodeMode("return 1;", [CodeModeTool(name: "then", handler: handler)]).errorKind == eekConfig
    check runCodeMode("return 1;", [syncTool("x", handler), syncTool("x", handler)]).errorKind == eekConfig
    check runCodeMode("return 1;", [CodeModeTool(name: "x")]).errorKind == eekConfig
    check runCodeMode("return 1;",
      [CodeModeTool(name: "x", handler: handler, asyncHandler: asyncHandler)]).errorKind == eekConfig

  test "console logs are captured and capped":
    let r = runCodeMode("console.log('hello', 42); return 1;", [])
    check r.ok
    check r.logs == @["log: hello 42"]
    check r.metrics.logCount == 1

    var opts = defaultCodeModeOptions()
    opts.maxLogs = 2
    let capped = runCodeMode(
      "for (let i = 0; i < 5; i++) console.log('x' + i); return 1;", [], opts)
    check capped.ok
    check capped.logs.len == 3
    check capped.logs[2] == "[console output truncated]"

  test "TypeScript and strict mode":
    var tsOpts = defaultCodeModeOptions()
    tsOpts.typeScript = true
    let typed = runCodeMode("""
      interface Box<T> { value: T }
      type Num = number;
      const b: Box<Num> = { value: 41 };
      return b.value + 1;
    """, [], tsOpts)
    check typed.ok
    check typed.value.getInt == 42

    let badTs = runCodeMode("const x: number = ;", [], tsOpts)
    check badTs.errorKind == eekSyntax
    check "<codemode>:1" in badTs.errorMessage

    let strict = runCodeMode("x = 1; return x;", [])
    check strict.errorKind == eekRuntime
    check "ReferenceError" in strict.errorMessage

  test "dynamic code, node and fetch stay locked down":
    let dynamic = runCodeMode("return eval('1');", [])
    check dynamic.errorKind == eekRuntime
    check "Dynamic code evaluation is disabled" in dynamic.errorMessage

    let globals = runCodeMode("return typeof require + ':' + typeof process;", [])
    check globals.ok
    check globals.value.getStr == "undefined:undefined"

    let fetchRes = runCodeMode("""
      try { await fetch("https://example.com"); return "no"; }
      catch (e) { return e.message; }
    """, [])
    check fetchRes.ok
    check "fetch is disabled" in fetchRes.value.getStr

  test "timeouts":
    var opts = defaultCodeModeOptions()
    opts.execTimeoutMs = 150
    let syncLoop = runCodeMode("while (true) {}", [], opts)
    check syncLoop.errorKind == eekTimeout

    let pendingTool = runCodeMode("return await tools.hang();",
      [asyncTool("hang", proc(args: JsonNode, ctx: ToolContext) = discard)], opts)
    check pendingTool.errorKind == eekTimeout
    check "timed out" in pendingTool.errorMessage

    var toolOpts = defaultCodeModeOptions()
    toolOpts.execTimeoutMs = 1000
    toolOpts.toolTimeoutMs = 50
    let toolTimeout = runCodeMode("return await tools.hang();",
      [asyncTool("hang", proc(args: JsonNode, ctx: ToolContext) = discard)], toolOpts)
    check toolTimeout.errorKind == eekTimeout
    check "tool 'hang' timed out" in toolTimeout.errorMessage

    let never = runCodeMode("await new Promise(() => {});", [], opts)
    check never.errorKind == eekRuntime
    check "never settled" in never.errorMessage

  test "abortCheck cancels and short-circuits":
    var opts = defaultCodeModeOptions()
    opts.abortCheck = proc(): bool = true
    let before = runCodeMode("return 1;", [], opts)
    check before.errorKind == eekInterrupted
    check "aborted" in before.errorMessage

    var checks = 0
    var loopOpts = defaultCodeModeOptions()
    loopOpts.execTimeoutMs = 5000
    loopOpts.abortCheck = proc(): bool =
      inc checks
      checks >= 3
    let during = runCodeMode(
      "await new Promise((resolve) => setTimeout(resolve, 1000)); return 1;",
      [], loopOpts)
    check during.errorKind == eekInterrupted
    check "aborted" in during.errorMessage
    check checks >= 3

  test "memory limit":
    var opts = defaultCodeModeOptions()
    opts.runtime.memoryLimit = 2 * 1024 * 1024
    let r = runCodeMode("let a = []; for (;;) a.push('x'.repeat(10000));", [], opts)
    check r.errorKind == eekMemoryLimit

  test "Future tools":
    let okFut = newFuture[JsonNode]("ok")
    okFut.complete(%* {"v": 7})
    let badFut = newFuture[JsonNode]("bad")
    badFut.fail(newException(ValueError, "future-boom"))
    let tools = [
      futureTool("ok", proc(args: JsonNode): Future[JsonNode] = okFut),
      futureTool("bad", proc(args: JsonNode): Future[JsonNode] = badFut),
    ]
    let ok = runCodeMode("return (await tools.ok()).v;", tools)
    check ok.ok
    check ok.value.getInt == 7

    let bad = runCodeMode("await tools.bad();", tools)
    check bad.errorKind == eekTool
    check "future-boom" in bad.errorMessage

  test "null/undefined results and non-JSON values":
    let n = runCodeMode("return null;", [])
    check n.ok
    check n.value.kind == JNull

    let u = runCodeMode("return undefined;", [])
    check u.ok
    check u.value.kind == JNull

    let big = runCodeMode("return 1n;", [])
    check big.errorKind == eekRuntime
    check "JSON-serializable" in big.errorMessage
