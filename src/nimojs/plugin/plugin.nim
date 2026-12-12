## Unified Pi & moejs Plugin Host Adapter for niya (and custom Nim Agent ecosystems).
## Supports:
##   1. Pi-style extensions: `export default function (pi) { pi.registerTool(...); pi.registerCommand(...); pi.on(...); }`
##   2. moejs-style hook plugins: `export function buildRequest(...) { ... }`
##   3. Both JavaScript (.js/.mjs) and TypeScript (.ts) plugins via type-stripping!

import std/[tables, json, strutils, os]
import ../../nimojs
import ../eventloop/eventloop
import ../webapi/webapi
import ../node/node

type
  ToolDef* = object
    name*: string
    label*: string
    description*: string
    parametersJson*: JsonNode
    executeFn*: JsValue

  CommandDef* = object
    name*: string
    description*: string
    handlerFn*: JsValue

  PluginHostOptions* = object
    runtimeOpts*: Options
    webApiOpts*: WebApiOptions
    nodeOpts*: NodeOptions
    enableWebApi*: bool
    enableNode*: bool
    enableEventLoop*: bool

  PluginHost* = ref object
    rt*: Runtime
    el*: EventLoop
    nodeResolver*: Resolver
    tools*: OrderedTable[string, ToolDef]
    commands*: OrderedTable[string, CommandDef]
    eventHandlers*: Table[string, seq[JsValue]]
    loadedModules*: seq[Module]

proc newPluginHost*(opts = PluginHostOptions(enableWebApi: true, enableEventLoop: true)): PluginHost =
  let rt = newRuntime(opts.runtimeOpts)
  result = PluginHost(rt: rt)
  if opts.enableEventLoop:
    result.el = newEventLoop(rt)
  if opts.enableWebApi:
    installWebApi(rt, opts.webApiOpts)
  if opts.enableNode:
    result.nodeResolver = installNode(rt, opts.nodeOpts)

proc buildPiApiObject(host: PluginHost): JsValue =
  let rt = host.rt
  let piObj = newJsObject(rt)

  piObj.defineMethod("registerTool", 1, proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let spec = arg(a, 0, r)
    if not spec.isObject():
      raise newException(JsException, "TypeError: registerTool expects an object")
    let name = spec.getProp("name").strVal
    if name.len == 0:
      raise newException(JsException, "TypeError: registerTool requires a non-empty name")
    let label = if spec.hasProp("label"): spec.getProp("label").strVal else: name
    let desc = if spec.hasProp("description"): spec.getProp("description").strVal else: ""
    let params = if spec.hasProp("parameters") and not spec.getProp("parameters").isNullish():
      r.toJson(spec.getProp("parameters"))
    else:
      %*{"type": "object", "properties": {}}
    let execFn = spec.getProp("execute")
    if not execFn.isCallable():
      raise newException(JsException, "TypeError: registerTool requires an execute function")
    host.tools[name] = ToolDef(
      name: name,
      label: label,
      description: desc,
      parametersJson: params,
      executeFn: execFn
    )
    jsUndef(r)
  )

  piObj.defineMethod("registerCommand", 2, proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let name = arg(a, 0, r).strVal
    let spec = arg(a, 1, r)
    if name.len == 0 or not spec.isObject():
      raise newException(JsException, "TypeError: registerCommand(name, { description, handler })")
    let desc = if spec.hasProp("description"): spec.getProp("description").strVal else: ""
    let handlerFn = spec.getProp("handler")
    if not handlerFn.isCallable():
      raise newException(JsException, "TypeError: registerCommand requires a handler function")
    host.commands[name] = CommandDef(name: name, description: desc, handlerFn: handlerFn)
    jsUndef(r)
  )

  piObj.defineMethod("on", 2, proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let evName = arg(a, 0, r).strVal
    let cb = arg(a, 1, r)
    if evName.len == 0 or not cb.isCallable():
      raise newException(JsException, "TypeError: pi.on(eventName, callback)")
    if evName notin host.eventHandlers:
      host.eventHandlers[evName] = @[]
    host.eventHandlers[evName].add(cb)
    jsUndef(r)
  )

  piObj

proc settleIfPromise(host: PluginHost, val: JsValue, timeoutMs: int64 = 5000): JsValue =
  if val == nil or not val.isPromise():
    return val
  host.rt.drainMicrotasks()
  if host.el != nil:
    host.el.run(timeoutMs = timeoutMs)
  let (st, res, ok) = promiseResult(val)
  if ok:
    if st == psFulfilled: return res
    if st == psRejected:
      raise newException(JsException, res.strVal)
  val

proc loadExtension*(host: PluginHost, name, source: string, isTypeScript = false, resolver: Resolver = nil) =
  ## Loads a Pi-style or moejs-style JS/TS extension into the host.
  ## If the module exports a `default` function, it is automatically invoked with the `pi` API object.
  let m = if isTypeScript: compileTS(name, source) else: compile(name, source)
  let effectiveResolver: Resolver = proc(refName, spec: string): Module =
    if resolver != nil:
      let found = resolver(refName, spec)
      if found != nil: return found
    if host.nodeResolver != nil:
      return host.nodeResolver(refName, spec)
    nil
  let linked = if m.requests().len > 0: link(m, effectiveResolver) else: m
  host.rt.load(linked)
  host.loadedModules.add(linked)

  # If Pi-style `export default function (pi) { ... }` is present, invoke it
  let defExport = host.rt.exportVal("default")
  if defExport != nil and defExport.isCallable():
    let piObj = host.buildPiApiObject()
    let initRes = host.rt.callFunction(defExport, jsUndef(host.rt), piObj)
    discard host.settleIfPromise(initRes)

proc loadExtensionFile*(host: PluginHost, filePath: string, resolver: Resolver = nil) =
  let src = readFile(filePath)
  let isTs = filePath.toLowerAscii().endsWith(".ts") or filePath.toLowerAscii().endsWith(".mts")
  host.loadExtension(extractFilename(filePath), src, isTypeScript = isTs, resolver = resolver)

proc callTool*(host: PluginHost, toolName: string, params: JsonNode, ctx: JsonNode = newJObject()): JsonNode =
  if toolName notin host.tools:
    raise newException(HookNotFoundError, "nimojs: plugin tool not found: " & toolName)
  let t = host.tools[toolName]
  let pVal = host.rt.fromJson(params)
  let cVal = host.rt.fromJson(ctx)
  let res = host.rt.callFunction(t.executeFn, jsUndef(host.rt), pVal, cVal)
  let settled = host.settleIfPromise(res)
  host.rt.toJson(settled)

proc callCommand*(host: PluginHost, cmdName: string, argsStr: string, ctx: JsonNode = newJObject()): JsonNode =
  if cmdName notin host.commands:
    raise newException(HookNotFoundError, "nimojs: plugin command not found: " & cmdName)
  let c = host.commands[cmdName]
  let res = host.rt.callFunction(c.handlerFn, jsUndef(host.rt), jsStr(host.rt, argsStr), host.rt.fromJson(ctx))
  let settled = host.settleIfPromise(res)
  host.rt.toJson(settled)

proc emitEvent*(host: PluginHost, eventName: string, payload: JsonNode, ctx: JsonNode = newJObject()): seq[JsonNode] =
  if eventName notin host.eventHandlers: return @[]
  let evVal = host.rt.fromJson(payload)
  let cVal = host.rt.fromJson(ctx)
  for cb in host.eventHandlers[eventName]:
    let res = host.rt.callFunction(cb, jsUndef(host.rt), evVal, cVal)
    let settled = host.settleIfPromise(res)
    if settled != nil and not settled.isUndefined():
      result.add(host.rt.toJson(settled))
