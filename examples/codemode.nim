## CodeMode: run async user code against host-routed sync/async/Future tools.
import std/[json, asyncdispatch]
import nimojs/codemode

var tools = @[
  syncTool("add", proc(args: JsonNode): JsonNode =
    %* (args[0].getInt + args[1].getInt)),
  asyncTool("later", proc(args: JsonNode, ctx: ToolContext) =
    ctx.resolve(%* (args[0].getStr & "!"))),
]

let fut = newFuture[JsonNode]("demo")
fut.complete(%* {"v": 7})
tools.add futureTool("future", proc(args: JsonNode): Future[JsonNode] = fut)

let result = runCodeMode("""
  const sum = await tools.add(2, 3);
  const msg = await tools.later("hi");
  const extra = await tools.future();
  console.log("computed", sum, msg);
  return {sum: sum, msg: msg, extra: extra.v};
""", tools)

if result.ok:
  echo "ok: ", result.value
  for line in result.logs:
    echo "log: ", line
  echo "tool calls: ", result.metrics.toolCalls,
       ", duration ms: ", result.metrics.durationMs
else:
  echo "error(", result.errorKind, "): ", result.errorMessage
