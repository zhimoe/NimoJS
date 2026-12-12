## CodeMode: run untrusted, LLM-generated async JavaScript/TypeScript with a
## narrow tool surface. Each call gets a fresh runtime (codeModeOptions), a
## `tools` Proxy routed by the host, captured console logs and a structured
## ExecResult. Top-level `await`/`return` are supported because the user code is
## compiled as an async function and invoked immediately.

import std/[tables, json, strutils, monotimes, times, algorithm, os, asyncdispatch]
import ../nimojs
import ./qjs/quickjs
import ./eventloop/eventloop
import ./webapi/webapi

type
  ExecErrorKind* = enum
    eekNone
    eekSyntax
    eekRuntime
    eekTool
    eekTimeout
    eekMemoryLimit
    eekInterrupted
    eekConfig
    eekInternal

  ExecMetrics* = object
    durationMs*: float64
    toolCalls*: int
    logCount*: int
    allocBytes*: int64
    peakBytes*: int64

  ExecResult* = object
    ok*: bool
    value*: JsonNode
    logs*: seq[string]
    errorKind*: ExecErrorKind
    errorMessage*: string   ## includes the JS stack when one is available
    metrics*: ExecMetrics

  ToolHandler* = proc(args: JsonNode): JsonNode {.closure.}
  ToolContext* = object
    resolve*: proc(value: JsonNode) {.closure.}
    reject*: proc(message: string) {.closure.}
  AsyncToolHandler* = proc(args: JsonNode, ctx: ToolContext) {.closure.}
  FutureToolHandler* = proc(args: JsonNode): Future[JsonNode] {.closure.}

  CodeModeTool* = object
    name*: string
    description*: string
    handler*: ToolHandler
    asyncHandler*: AsyncToolHandler

  CodeModeOptions* = object
    runtime*: Options          ## defaults to codeModeOptions() via defaultCodeModeOptions()
    typeScript*: bool
    execTimeoutMs*: int64      ## overall deadline for the async function; 0 = none
    toolTimeoutMs*: int64      ## per async tool call; 0 = rely on execTimeoutMs
    abortCheck*: proc(): bool {.closure.} ## polled by the host; true cancels the run
    maxToolArgBytes*: int
    maxToolResultBytes*: int
    maxOutputBytes*: int
    maxLogs*: int
    maxLogBytes*: int

  PendingTool = object
    name: string
    startedMs: float64
    resolve: proc(v: JsValue) {.closure.}
    reject: proc(v: JsValue) {.closure.}

const
  CodeModeFile = "<codemode>"
  CodeModeLineOffset = 3   # "(async function anonymous(" / ") {" / "\"use strict\";"
  ReservedToolNames = ["then", "toJSON", "inspect", "constructor", "prototype", "__proto__"]
  BootstrapJs = staticRead("codemode_bootstrap.js")

proc defaultCodeModeOptions*(): CodeModeOptions =
  ## Strict defaults: 32 MiB heap, 512 KiB stack, 5 s, dynamic code disabled.
  CodeModeOptions(
    runtime: codeModeOptions(),
    typeScript: false,
    execTimeoutMs: 5000,
    toolTimeoutMs: 0,
    maxToolArgBytes: 1024 * 1024,
    maxToolResultBytes: 4 * 1024 * 1024,
    maxOutputBytes: 4 * 1024 * 1024,
    maxLogs: 1000,
    maxLogBytes: 256 * 1024)

proc syncTool*(name: string, handler: ToolHandler, description = ""): CodeModeTool =
  CodeModeTool(name: name, description: description, handler: handler)

proc asyncTool*(name: string, handler: AsyncToolHandler, description = ""): CodeModeTool =
  CodeModeTool(name: name, description: description, asyncHandler: handler)

proc futureTool*(name: string, handler: FutureToolHandler, description = ""): CodeModeTool =
  ## Adapts a `Future[JsonNode]` handler. Finished futures resolve immediately;
  ## pending ones need an asyncdispatch dispatcher running elsewhere.
  CodeModeTool(name: name, description: description,
    asyncHandler: proc(args: JsonNode, ctx: ToolContext) =
      let fut = handler(args)
      if fut == nil:
        ctx.reject("tool '" & name & "' returned a nil Future")
        return
      if fut.finished:
        if fut.failed: ctx.reject(fut.error.msg) else: ctx.resolve(fut.read)
      else:
        fut.addCallback(proc(f: Future[JsonNode]) {.gcsafe.} =
          {.cast(gcsafe).}:
            if f.failed: ctx.reject(f.error.msg) else: ctx.resolve(f.read)))

proc nowMs(): float64 =
  float64(inNanoseconds(getMonoTime() - MonoTime())) / 1_000_000.0

proc isReservedToolName(name: string): bool =
  for r in ReservedToolNames:
    if name == r: return true
  false

proc toolException(message: string, name = "ToolError"): ref JsException =
  result = newException(JsException, message)
  result.errName = name
  result.errMessage = message

proc raiseToolError(message: string, name = "ToolError") {.noreturn.} =
  raise toolException(message, name)

proc newJsError(rt: Runtime, name, message: string): JsValue =
  let err = wrapOwned(rt, nqjs_new_error(rt.qjsCtx, message.cstring))
  discard nqjs_define_prop_str(rt.qjsCtx, err.raw, "name",
    toJsString(rt.qjsCtx, name), JS_PROP_CONFIGURABLE or JS_PROP_WRITABLE)
  err

proc adjustLocations(s: string): string =
  ## Rewrite `<codemode>:N` frames to user-relative line numbers.
  const needle = CodeModeFile & ":"
  var i = 0
  while true:
    let p = s.find(needle, i)
    if p < 0: break
    result.add(s[i ..< p + needle.len])
    var j = p + needle.len
    let digitStart = j
    var num = 0
    while j < s.len and s[j] in {'0' .. '9'}:
      num = num * 10 + (ord(s[j]) - ord('0'))
      inc j
    if j > digitStart:
      result.add($max(1, num - CodeModeLineOffset))
    i = j
  if result.len == 0: return s
  if i < s.len: result.add(s[i .. ^1])

proc stripInternalFrames(s: string): string =
  ## Drop CodeMode's own bootstrap/native frames from user-facing stacks.
  var first = true
  for line in s.splitLines():
    let trimmed = line.strip()
    if trimmed.startsWith("at ") and
       (trimmed.contains("(<codemode-init>:") or trimmed.contains("(<init>:") or
        trimmed.contains("at <codemode-init>:") or trimmed.contains("at <init>:") or
        trimmed.contains("__nimo_codemode_call (native)")):
      continue
    if not first: result.add("\n")
    result.add(line)
    first = false

proc extractJsError(rt: Runtime, v: JsValue): tuple[name, message, stack: string] =
  if v == nil or v.isUndefined():
    return ("Error", "execution rejected with undefined", "")
  if v.isObject():
    let name = v.getProp("name").strVal
    let message = v.getProp("message").strVal
    let stack = v.getProp("stack").strVal
    if name.len > 0 or message.len > 0:
      return ((if name.len > 0: name else: "Error"), message, stack)
  var text = ""
  try:
    text = if v.isString(): v.strVal else: rt.appendJSON(v)
  except CatchableError:
    discard
  ("Error", (if text.len > 0: text else: "execution rejected"), "")

proc classifyError(name: string): ExecErrorKind =
  case name
  of "SyntaxError": eekSyntax
  of "ToolError": eekTool
  of "TimeoutError": eekTimeout
  else: eekRuntime

proc joinError(name, message, stack: string): string =
  let head =
    if message.len > 0:
      (if name.len > 0 and not message.startsWith(name & ":"): name & ": " & message else: message)
    elif name.len > 0: name
    else: "Error"
  if stack.len > 0: head & "\n" & stack else: head

proc runCodeMode*(code: string, tools: openArray[CodeModeTool],
                  opts: CodeModeOptions): ExecResult =
  let startMs = nowMs()
  var logs: seq[string]
  var logBytes = 0
  var logsTruncated = false
  var toolCalls = 0
  var rt: Runtime = nil
  var el: EventLoop = nil

  defer:
    if rt != nil: rt.close()

  proc makeMetrics(): ExecMetrics =
    result = ExecMetrics(durationMs: nowMs() - startMs, toolCalls: toolCalls,
                         logCount: logs.len)
    if rt != nil:
      let st = rt.stats()
      result.allocBytes = st.allocBytes
      result.peakBytes = st.peakBytes

  proc fail(kind: ExecErrorKind, message: string): ExecResult =
    ExecResult(ok: false, errorKind: kind, errorMessage: message,
               logs: logs, metrics: makeMetrics())

  proc interruptedFail(e: ref InterruptedError): ExecResult =
    let kind = if "timeout" in e.reason.toLowerAscii: eekTimeout else: eekInterrupted
    fail(kind, stripInternalFrames(adjustLocations(e.msg)))

  proc jsFail(e: ref JsException): ExecResult =
    let kind =
      if e.errName == "SyntaxError": eekSyntax
      elif e.errName == "ToolError": eekTool
      elif e.errName == "TimeoutError": eekTimeout
      else: eekRuntime
    let message = if e.jsStack.len > 0: e.jsStack else: e.msg
    fail(kind, stripInternalFrames(adjustLocations(message)))

  var toolMap = initTable[string, CodeModeTool]()
  var toolNames: seq[string] = @[]
  for t in tools:
    if t.name.len == 0:
      return fail(eekConfig, "codemode: tool name must not be empty")
    if isReservedToolName(t.name):
      return fail(eekConfig, "codemode: reserved tool name: " & t.name)
    if t.name in toolMap:
      return fail(eekConfig, "codemode: duplicate tool name: " & t.name)
    if (t.handler == nil) == (t.asyncHandler == nil):
      return fail(eekConfig, "codemode: tool '" & t.name &
        "' must set exactly one of handler/asyncHandler")
    toolMap[t.name] = t
    toolNames.add(t.name)
  toolNames.sort()

  if opts.abortCheck != nil and opts.abortCheck():
    return fail(eekInterrupted, "codemode: execution aborted")

  let body = "\"use strict\";\n" & code
  var script: Script
  try:
    script = if opts.typeScript:
      compileFunctionTS(CodeModeFile, "", body, FunctionOptions(async: true))
    else:
      compileFunction(CodeModeFile, "", body, FunctionOptions(async: true))
  except SyntaxError as e:
    let line = max(1, e.line - CodeModeLineOffset)
    return fail(eekSyntax, CodeModeFile & ":" & $line & ":" & $e.col &
      ": SyntaxError: " & e.detail)
  except CatchableError as e:
    return fail(eekInternal, "codemode: compile failed: " & e.msg)

  var rtOpts = opts.runtime
  if opts.execTimeoutMs > 0 and
     (rtOpts.timeoutMs == 0 or opts.execTimeoutMs < rtOpts.timeoutMs):
    rtOpts.timeoutMs = opts.execTimeoutMs
  try:
    rt = newRuntime(rtOpts)
  except CatchableError as e:
    return fail(eekInternal, "codemode: runtime setup failed: " & e.msg)

  var pending = initTable[int64, PendingTool]()
  var nextCallId = 0'i64

  proc dispatchTool(r: Runtime, tv: JsValue,
                    a: openArray[JsValue]): JsValue {.closure.} =
    if a.len < 2:
      raiseToolError("invalid tool dispatch")
    let name = a[0].strVal
    if name notin toolMap:
      raiseToolError("unknown tool: " & name)
    let argsVal = a[1]
    if not argsVal.isArray():
      raiseToolError("tool '" & name & "' received non-array arguments")
    var argText: string
    try:
      argText = r.appendJSON(argsVal)
    except JsException:
      raiseToolError("tool '" & name & "' arguments are not JSON-serializable")
    if opts.maxToolArgBytes > 0 and argText.len > opts.maxToolArgBytes:
      raiseToolError("tool '" & name & "' arguments exceed maxToolArgBytes")
    var argsNode: JsonNode
    try:
      argsNode = parseJson(argText)
    except CatchableError as e:
      raiseToolError("tool '" & name & "' received invalid JSON: " & e.msg)

    inc toolCalls
    let t = toolMap[name]
    if t.handler != nil:
      var resText: string
      try:
        let res = t.handler(argsNode)
        resText = if res == nil: "null" else: $res
      except JsException as e:
        raiseToolError("tool '" & name & "' failed: " &
          (if e.errName.len > 0: e.errName & ": " else: "") &
          (if e.errMessage.len > 0: e.errMessage else: e.msg))
      except CatchableError as e:
        raiseToolError("tool '" & name & "' failed: " & e.msg)
      if opts.maxToolResultBytes > 0 and resText.len > opts.maxToolResultBytes:
        raiseToolError("tool '" & name & "' result exceeds maxToolResultBytes")
      try:
        return r.parseJSON(resText)
      except CatchableError as e:
        raiseToolError("tool '" & name & "' returned invalid JSON: " & e.msg)

    let callId = nextCallId
    inc nextCallId
    let (promise, resolveFn, rejectFn) = r.newPromise()
    pending[callId] = PendingTool(name: name, startedMs: nowMs(),
                                  resolve: resolveFn, reject: rejectFn)
    let ctx = ToolContext(
      resolve: proc(v: JsonNode) =
        let payload = if v == nil: "null" else: $v
        if opts.maxToolResultBytes > 0 and payload.len > opts.maxToolResultBytes:
          el.post(proc() =
            if callId in pending:
              pending.del(callId)
              rejectFn(newJsError(rt, "ToolError",
                "tool '" & name & "' result exceeds maxToolResultBytes")))
          return
        el.post(proc() =
          if callId in pending:
            pending.del(callId)
            try:
              resolveFn(rt.parseJSON(payload))
            except CatchableError as e:
              rejectFn(newJsError(rt, "ToolError",
                "tool '" & name & "' returned invalid JSON: " & e.msg))),
      reject: proc(message: string) =
        el.post(proc() =
          if callId in pending:
            pending.del(callId)
            rejectFn(newJsError(rt, "ToolError", message))))
    try:
      t.asyncHandler(argsNode, ctx)
    except JsException as e:
      pending.del(callId)
      raiseToolError("tool '" & name & "' failed: " &
        (if e.errName.len > 0: e.errName & ": " else: "") &
        (if e.errMessage.len > 0: e.errMessage else: e.msg))
    except CatchableError as e:
      pending.del(callId)
      raiseToolError("tool '" & name & "' failed: " & e.msg)
    return promise

  try:
    installWebApi(rt, WebApiOptions(onConsole: proc(level: string, args: seq[string]) =
      if logsTruncated: return
      let line = level & ": " & args.join(" ")
      if (opts.maxLogs > 0 and logs.len >= opts.maxLogs) or
         (opts.maxLogBytes > 0 and logBytes + line.len > opts.maxLogBytes):
        logsTruncated = true
        logs.add("[console output truncated]")
        return
      logs.add(line)
      logBytes += line.len
    ))
    el = newEventLoop(rt)
  except CatchableError as e:
    return fail(eekInternal, "codemode: sandbox setup failed: " & e.msg)

  rt.setGlobal("__nimo_codemode_names",
    proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
      r.fromJson(%* toolNames),
    length = 0)
  rt.setGlobal("__nimo_codemode_call", dispatchTool, length = 2)
  try:
    discard rt.eval(BootstrapJs, "<codemode-init>")
  except CatchableError as e:
    return fail(eekInternal, "codemode: bootstrap failed: " & e.msg)

  var fn: JsValue
  try:
    fn = rt.runScript(script)
  except MemoryLimitError as e:
    return fail(eekMemoryLimit, adjustLocations(e.msg))
  except InterruptedError as e:
    return interruptedFail(e)
  except JsException as e:
    return jsFail(e)
  except CatchableError as e:
    return fail(eekInternal, "codemode: function compile failed: " & e.msg)

  var promise: JsValue
  try:
    promise = rt.callFunction(fn, jsUndef(rt))
  except MemoryLimitError as e:
    return fail(eekMemoryLimit, adjustLocations(e.msg))
  except InterruptedError as e:
    return interruptedFail(e)
  except JsException as e:
    return jsFail(e)
  except CatchableError as e:
    return fail(eekInternal, "codemode: execution failed: " & e.msg)

  var state = psPending
  var settled: JsValue = nil
  var timedOut = false
  var noProgress = false
  if not promise.isPromise():
    state = psFulfilled
    settled = promise
  else:
    while true:
      let pr = promise.promiseResult()
      if pr.ok and pr.state != psPending:
        state = pr.state
        settled = pr.result
        break
      if opts.abortCheck != nil and opts.abortCheck():
        return fail(eekInterrupted, "codemode: execution aborted")
      let now = nowMs()
      if opts.execTimeoutMs > 0 and now - startMs >= float64(opts.execTimeoutMs):
        timedOut = true
        break
      if opts.toolTimeoutMs > 0 and pending.len > 0:
        var expired: seq[int64]
        for id, p in pending:
          if now - p.startedMs >= float64(opts.toolTimeoutMs):
            expired.add(id)
        for id in expired:
          if id in pending:
            let p = pending[id]
            pending.del(id)
            try:
              p.reject(newJsError(rt, "TimeoutError",
                "tool '" & p.name & "' timed out"))
            except CatchableError:
              discard
      if el.hasPending():
        try:
          if not el.tick(): sleep(1)
        except MemoryLimitError as e:
          return fail(eekMemoryLimit, adjustLocations(e.msg))
        except InterruptedError as e:
          return interruptedFail(e)
        except JsException as e:
          return jsFail(e)
        except CatchableError as e:
          return fail(eekInternal, "codemode: event loop failed: " & e.msg)
      elif pending.len > 0:
        sleep(1)
      else:
        # A rejected tool promise can settle the outer promise without leaving
        # an event-loop task; re-check before declaring a deadlock.
        let last = promise.promiseResult()
        if last.ok and last.state != psPending:
          state = last.state
          settled = last.result
        else:
          noProgress = true
        break

  if timedOut:
    return fail(eekTimeout, "codemode: execution timed out after " &
      $opts.execTimeoutMs & "ms")
  if noProgress:
    return fail(eekRuntime,
      "codemode: promise never settled (no pending timers or tool calls)")

  if state == psFulfilled:
    var text: string
    try:
      text = rt.appendJSON(settled)
    except JsException as e:
      return fail(eekRuntime, "codemode: result is not JSON-serializable: " & e.msg)
    except CatchableError as e:
      return fail(eekRuntime, "codemode: result conversion failed: " & e.msg)
    if opts.maxOutputBytes > 0 and text.len > opts.maxOutputBytes:
      return fail(eekRuntime, "codemode: result exceeds maxOutputBytes (" &
        $text.len & " > " & $opts.maxOutputBytes & ")")
    var value: JsonNode
    try:
      value = parseJson(text)
    except CatchableError as e:
      return fail(eekInternal, "codemode: result JSON parse failed: " & e.msg)
    return ExecResult(ok: true, value: value, logs: logs,
                      errorKind: eekNone, metrics: makeMetrics())

  let (name, message, stack) = extractJsError(rt, settled)
  return fail(classifyError(name),
    stripInternalFrames(adjustLocations(joinError(name, message, stack))))

proc runCodeMode*(code: string, tools: openArray[CodeModeTool]): ExecResult =
  runCodeMode(code, tools, defaultCodeModeOptions())
