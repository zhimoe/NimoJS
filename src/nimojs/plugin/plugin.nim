## Pi & moejs plugin host with per-plugin runtimes and capability manifests.
##
## A plugin is loaded into its own Runtime with explicit capabilities
## (webapi/node/event-loop), memory/stack/time limits and a hook allowlist.
## Tools, commands and event handlers remember their owning plugin so dispatch
## always runs on that plugin's runtime. Timeouts/OOM taint and disable only the
## offending plugin; consecutive ordinary failures trip a circuit breaker.

import std/[tables, json, strutils, os]
import ../../nimojs
import ../engine/errors
import ../eventloop/eventloop
import ../webapi/webapi
import ../node/node

type
  PluginCapabilities* = object
    webApi*: bool
    node*: bool
    eventLoop*: bool
    webApiOpts*: WebApiOptions
    nodeOpts*: NodeOptions
    allowedHooks*: seq[string]   ## empty = all hooks allowed

  PluginLimits* = object
    memoryLimit*: int64          ## <= 0 = 64 MiB default
    maxStackBytes*: int          ## 0 = QuickJS default (1 MiB)
    timeoutMs*: int64            ## per eval/call; <= 0 = 2 s default
    hookTimeoutMs*: int64        ## per tool/command/event settle; 0 = timeoutMs
    maxConsecutiveFailures*: int ## <= 0 = 3
    disableDynamicCode*: bool

  PluginManifest* = object
    name*: string
    version*: string
    capabilities*: PluginCapabilities
    limits*: PluginLimits

  PluginState* = enum
    ppsReady
    ppsDisabled

  ToolDef* = object
    name*: string
    label*: string
    description*: string
    parametersJson*: JsonNode
    executeFn*: JsValue
    owner*: PluginInstance

  CommandDef* = object
    name*: string
    description*: string
    handlerFn*: JsValue
    owner*: PluginInstance

  PluginInstance* = ref object
    manifest*: PluginManifest
    rt*: Runtime
    el*: EventLoop
    nodeResolver*: Resolver
    module*: Module
    state*: PluginState
    failures*: int            ## consecutive ordinary failures
    lastError*: string
    tools*: OrderedTable[string, ToolDef]
    commands*: OrderedTable[string, CommandDef]
    eventHandlers*: Table[string, seq[JsValue]]

  PluginHostOptions* = object
    runtimeOpts*: Options
    webApiOpts*: WebApiOptions
    nodeOpts*: NodeOptions
    enableWebApi*: bool
    enableNode*: bool
    enableEventLoop*: bool
    pluginLimits*: PluginLimits
    allowedHooks*: seq[string]

  PluginHost* = ref object
    opts*: PluginHostOptions
    rt*: Runtime              ## host-side runtime (not used to load plugins)
    el*: EventLoop
    nodeResolver*: Resolver
    tools*: OrderedTable[string, ToolDef]
    commands*: OrderedTable[string, CommandDef]
    eventHandlers*: Table[string, seq[JsValue]]
    eventOwners*: Table[string, seq[PluginInstance]]
    loadedModules*: seq[Module]
    plugins*: OrderedTable[string, PluginInstance]

  PluginDisabledError* = object of NimoJsError

# ---------------------------------------------------------------------------
# Manifest defaults
# ---------------------------------------------------------------------------

proc effectiveLimits*(manifest: PluginManifest): PluginLimits =
  result = manifest.limits
  if result.memoryLimit <= 0:
    result.memoryLimit = 64 * 1024 * 1024
  if result.timeoutMs <= 0:
    result.timeoutMs = 2000
  if result.hookTimeoutMs <= 0:
    result.hookTimeoutMs = result.timeoutMs
  if result.maxConsecutiveFailures <= 0:
    result.maxConsecutiveFailures = 3

proc defaultPluginManifest*(opts: PluginHostOptions, name = ""): PluginManifest =
  ## Starts from the host-wide options; override per-plugin fields as needed.
  var limits = opts.pluginLimits
  if limits.memoryLimit <= 0:
    limits.memoryLimit = if opts.runtimeOpts.memoryLimit > 0:
      opts.runtimeOpts.memoryLimit else: 64 * 1024 * 1024
  if limits.maxStackBytes == 0:
    limits.maxStackBytes = opts.runtimeOpts.maxStackBytes
  if limits.timeoutMs <= 0:
    limits.timeoutMs = if opts.runtimeOpts.timeoutMs > 0:
      opts.runtimeOpts.timeoutMs else: 2000
  if limits.hookTimeoutMs <= 0:
    limits.hookTimeoutMs = limits.timeoutMs
  if limits.maxConsecutiveFailures <= 0:
    limits.maxConsecutiveFailures = 3
  limits.disableDynamicCode = limits.disableDynamicCode or opts.runtimeOpts.disableDynamicCode
  PluginManifest(
    name: name,
    capabilities: PluginCapabilities(
      webApi: opts.enableWebApi,
      node: opts.enableNode,
      eventLoop: opts.enableEventLoop,
      webApiOpts: opts.webApiOpts,
      nodeOpts: opts.nodeOpts,
      allowedHooks: opts.allowedHooks),
    limits: limits)

# ---------------------------------------------------------------------------
# Host lifecycle
# ---------------------------------------------------------------------------

proc newPluginHost*(opts = PluginHostOptions(enableWebApi: true, enableEventLoop: true)): PluginHost =
  ## Creates the host runtime (kept for compatibility) plus empty plugin tables.
  ## Under yrc/refc plugins load into per-plugin runtimes; under ORC they share
  ## this host runtime (see `loadExtensionWithManifest`).
  let rt = newRuntime(opts.runtimeOpts)
  result = PluginHost(rt: rt, opts: opts)
  if opts.enableEventLoop:
    result.el = newEventLoop(rt)
  if opts.enableWebApi:
    installWebApi(rt, opts.webApiOpts)
  if opts.enableNode:
    result.nodeResolver = installNode(rt, opts.nodeOpts)

proc close*(host: PluginHost) =
  ## Closes every plugin runtime and the host runtime. Idempotent.
  ## Under ORC the shared runtime stays open until process exit (plugin tables
  ## are still cleared): closing callback-heavy runtimes currently crashes
  ## Nim's ORC cycle bookkeeping.
  if host == nil: return
  for _, inst in host.plugins:
    when not defined(gcOrc):
      if inst.rt != nil and not inst.rt.closed:
        inst.rt.close()
    inst.state = ppsDisabled
  when not defined(gcOrc):
    if host.rt != nil and not host.rt.closed:
      host.rt.close()
  # Drop host-side references to detached JsValues and PluginInstances.
  host.tools.clear()
  host.commands.clear()
  host.eventHandlers.clear()
  host.eventOwners.clear()
  host.plugins.clear()

proc disableInstance(inst: PluginInstance, reason: string) =
  if inst == nil or inst.state == ppsDisabled: return
  inst.state = ppsDisabled
  inst.lastError = reason
  when not defined(gcOrc):
    if inst.rt != nil and not inst.rt.closed:
      inst.rt.close()

proc disablePlugin*(host: PluginHost, name, reason: string) =
  if host != nil and name in host.plugins:
    disableInstance(host.plugins[name], reason)

proc ensureReady(inst: PluginInstance) =
  if inst != nil and inst.state == ppsDisabled:
    raise newException(PluginDisabledError,
      "nimojs: plugin '" & inst.manifest.name & "' is disabled" &
      (if inst.lastError.len > 0: ": " & inst.lastError else: ""))

proc recordFailure(inst: PluginInstance, e: ref CatchableError) =
  if inst == nil: return
  inc inst.failures
  inst.lastError = e.msg
  if e of InterruptedError:
    # Timeouts and OOM taint the QuickJS runtime; never reuse it.
    disableInstance(inst, "plugin runtime tainted: " & e.msg)
  else:
    let limits = effectiveLimits(inst.manifest)
    if inst.failures >= limits.maxConsecutiveFailures:
      disableInstance(inst, "circuit breaker: " & $inst.failures &
        " consecutive failures: " & e.msg)

proc hookTimeout(inst: PluginInstance): int64 =
  let limits = effectiveLimits(inst.manifest)
  if limits.hookTimeoutMs > 0: limits.hookTimeoutMs else: 5000

# ---------------------------------------------------------------------------
# Promise settling & error extraction
# ---------------------------------------------------------------------------

proc rejectedError(rt: Runtime, v: JsValue): ref JsException =
  var name = "Error"
  var message = ""
  var stack = ""
  if v != nil and v.isObject():
    name = v.getProp("name").strVal
    message = v.getProp("message").strVal
    stack = v.getProp("stack").strVal
  if message.len == 0:
    try:
      message = if v != nil and v.isString(): v.strVal
                elif v != nil: rt.appendJSON(v)
                else: "plugin promise rejected"
    except CatchableError:
      message = "plugin promise rejected"
  if name.len == 0: name = "Error"
  result = newException(JsException, message)
  result.errName = name
  result.errMessage = message
  result.jsStack = if stack.len > 0: message & "\n" & stack else: message

proc settleIfPromise(inst: PluginInstance, val: JsValue, timeoutMs: int64): JsValue =
  if val == nil or not val.isPromise():
    return val
  inst.rt.drainMicrotasks()
  if inst.el != nil:
    inst.el.run(timeoutMs = timeoutMs)
  let (state, res, ok) = promiseResult(val)
  if ok:
    if state == psFulfilled: return res
    if state == psRejected:
      raise rejectedError(inst.rt, res)
  raise newInterruptedError("plugin hook timeout", "")

# ---------------------------------------------------------------------------
# Pi API object (per plugin instance)
# ---------------------------------------------------------------------------

proc piContext(r: Runtime): PluginInstance =
  if r.pluginContext == nil:
    raise newException(JsException, "TypeError: plugin context is missing")
  cast[PluginInstance](r.pluginContext)

# These are deliberately top-level procs, not closures capturing the instance:
# Nim conservatively marks closure environments as cyclic, and ORC's cycle
# bookkeeping can crash when a node-enabled runtime tears such an env down.
proc piRegisterTool(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let inst = piContext(r)
  let spec = arg(a, 0, r)
  if not spec.isObject():
    raise newException(JsException, "TypeError: registerTool expects an object")
  let name = spec.getProp("name").strVal
  if name.len == 0:
    raise newException(JsException, "TypeError: registerTool requires a non-empty name")
  if name in inst.tools:
    raise newException(JsException, "TypeError: duplicate tool: " & name)
  let label = if spec.hasProp("label"): spec.getProp("label").strVal else: name
  let desc = if spec.hasProp("description"): spec.getProp("description").strVal else: ""
  let params = if spec.hasProp("parameters") and not spec.getProp("parameters").isNullish():
    r.toJson(spec.getProp("parameters"))
  else:
    %*{"type": "object", "properties": {}}
  let execFn = spec.getProp("execute")
  if not execFn.isCallable():
    raise newException(JsException, "TypeError: registerTool requires an execute function")
  inst.tools[name] = ToolDef(
    name: name,
    label: label,
    description: desc,
    parametersJson: params,
    executeFn: execFn
  )
  jsUndef(r)

proc piRegisterCommand(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let inst = piContext(r)
  let name = arg(a, 0, r).strVal
  let spec = arg(a, 1, r)
  if name.len == 0 or not spec.isObject():
    raise newException(JsException, "TypeError: registerCommand(name, { description, handler })")
  if name in inst.commands:
    raise newException(JsException, "TypeError: duplicate command: " & name)
  let desc = if spec.hasProp("description"): spec.getProp("description").strVal else: ""
  let handlerFn = spec.getProp("handler")
  if not handlerFn.isCallable():
    raise newException(JsException, "TypeError: registerCommand requires a handler function")
  inst.commands[name] = CommandDef(
    name: name, description: desc, handlerFn: handlerFn)
  jsUndef(r)

proc piOn(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
  let inst = piContext(r)
  let evName = arg(a, 0, r).strVal
  let cb = arg(a, 1, r)
  if evName.len == 0 or not cb.isCallable():
    raise newException(JsException, "TypeError: pi.on(eventName, callback)")
  let allowed = inst.manifest.capabilities.allowedHooks
  if allowed.len > 0 and evName notin allowed:
    raise newException(JsException,
      "TypeError: hook '" & evName & "' is not allowed by the plugin manifest")
  if evName notin inst.eventHandlers:
    inst.eventHandlers[evName] = @[]
  inst.eventHandlers[evName].add(cb)
  jsUndef(r)

proc buildPiApiObject(inst: PluginInstance): JsValue =
  inst.rt.pluginContext = cast[pointer](inst)
  let piObj = newJsObject(inst.rt)
  piObj.defineMethod("registerTool", 1, piRegisterTool)
  piObj.defineMethod("registerCommand", 2, piRegisterCommand)
  piObj.defineMethod("on", 2, piOn)
  piObj

# ---------------------------------------------------------------------------
# Loading
# ---------------------------------------------------------------------------

proc createPluginInstance(host: PluginHost, manifest: PluginManifest): PluginInstance =
  let limits = effectiveLimits(manifest)
  let rt = newRuntime(Options(
    memoryLimit: limits.memoryLimit,
    maxStackBytes: limits.maxStackBytes,
    timeoutMs: limits.timeoutMs,
    disableDynamicCode: limits.disableDynamicCode))
  result = PluginInstance(
    manifest: manifest,
    rt: rt,
    state: ppsReady,
    tools: initOrderedTable[string, ToolDef](),
    commands: initOrderedTable[string, CommandDef](),
    eventHandlers: initTable[string, seq[JsValue]]())
  try:
    let caps = manifest.capabilities
    if caps.webApi:
      installWebApi(rt, caps.webApiOpts)
    if caps.eventLoop:
      result.el = newEventLoop(rt)
    if caps.node:
      result.nodeResolver = installNode(rt, caps.nodeOpts)
  except CatchableError:
    rt.close()
    raise

proc mergePlugin(host: PluginHost, inst: PluginInstance) =
  # Check for cross-plugin name collisions before mutating the host tables.
  for name in inst.tools.keys:
    if name in host.tools:
      raise newException(NimoJsError, "nimojs: duplicate plugin tool: " & name)
  for name in inst.commands.keys:
    if name in host.commands:
      raise newException(NimoJsError, "nimojs: duplicate plugin command: " & name)
  for name, t in inst.tools:
    host.tools[name] = ToolDef(
      name: t.name, label: t.label, description: t.description,
      parametersJson: t.parametersJson, executeFn: t.executeFn, owner: inst)
  for name, c in inst.commands:
    host.commands[name] = CommandDef(
      name: c.name, description: c.description, handlerFn: c.handlerFn, owner: inst)
  for evName, handlers in inst.eventHandlers:
    if evName notin host.eventHandlers:
      host.eventHandlers[evName] = @[]
    if evName notin host.eventOwners:
      host.eventOwners[evName] = @[]
    for cb in handlers:
      host.eventHandlers[evName].add(cb)
      host.eventOwners[evName].add(inst)
  host.plugins[inst.manifest.name] = inst

proc loadExtensionWithManifest*(host: PluginHost, manifest: PluginManifest,
                                source: string, isTypeScript = false,
                                resolver: Resolver = nil): PluginInstance =
  when defined(gcOrc):
    raise newException(NimoJsError,
      "nimojs: per-plugin manifests require --mm:yrc or --mm:refc; " &
      "under ORC use loadExtension (shared host runtime)")
  else:
    if host == nil:
      raise newException(NimoJsError, "nimojs: nil PluginHost")
    if manifest.name.len == 0:
      raise newException(NimoJsError, "nimojs: plugin manifest requires a name")
    if manifest.name in host.plugins:
      raise newException(NimoJsError, "nimojs: plugin already loaded: " & manifest.name)

    var inst: PluginInstance = nil
    try:
      inst = createPluginInstance(host, manifest)
      let m = if isTypeScript: compileTS(manifest.name, source)
              else: compile(manifest.name, source)
      let nodeResolver = inst.nodeResolver
      let effectiveResolver: Resolver = proc(refName, spec: string): Module =
        if resolver != nil:
          let found = resolver(refName, spec)
          if found != nil: return found
        if nodeResolver != nil:
          return nodeResolver(refName, spec)
        nil
      let linked = if m.requests().len > 0: link(m, effectiveResolver) else: m
      inst.module = linked
      inst.rt.load(linked)

      let defExport = inst.rt.exportVal("default")
      if defExport != nil and defExport.isCallable():
        let piObj = buildPiApiObject(inst)
        let initRes = inst.rt.callFunction(defExport, jsUndef(inst.rt), piObj)
        discard settleIfPromise(inst, initRes, hookTimeout(inst))

      mergePlugin(host, inst)
      # The host tables are now authoritative. Dropping the instance-local copies
      # avoids duplicate JsValue/JsonNode refs and inst <-> tools cycles that the
      # ORC cycle collector mishandles when a node-enabled runtime is closed.
      inst.tools.clear()
      inst.commands.clear()
      inst.eventHandlers.clear()
      host.loadedModules.add(linked)
      result = inst
    except CatchableError:
      if inst != nil and inst.rt != nil:
        inst.rt.close()
        inst.state = ppsDisabled
      raise

when defined(gcOrc):
  proc loadSharedExtension(host: PluginHost, manifest: PluginManifest,
                           source: string, isTypeScript = false,
                           resolver: Resolver = nil): PluginInstance =
    ## ORC fallback: all plugins share the host runtime; per-plugin
    ## capabilities/limits are not enforced. `Runtime.load` supports one module
    ## per runtime, so only one shared extension can be loaded.
    if host == nil:
      raise newException(NimoJsError, "nimojs: nil PluginHost")
    if manifest.name.len == 0:
      raise newException(NimoJsError, "nimojs: plugin manifest requires a name")
    if manifest.name in host.plugins:
      raise newException(NimoJsError, "nimojs: plugin already loaded: " & manifest.name)
    let inst = PluginInstance(
      manifest: manifest,
      rt: host.rt,
      el: host.el,
      nodeResolver: host.nodeResolver,
      state: ppsReady,
      tools: initOrderedTable[string, ToolDef](),
      commands: initOrderedTable[string, CommandDef](),
      eventHandlers: initTable[string, seq[JsValue]]())
    let m = if isTypeScript: compileTS(manifest.name, source)
            else: compile(manifest.name, source)
    let nodeResolver = host.nodeResolver
    let effectiveResolver: Resolver = proc(refName, spec: string): Module =
      if resolver != nil:
        let found = resolver(refName, spec)
        if found != nil: return found
      if nodeResolver != nil:
        return nodeResolver(refName, spec)
      nil
    let linked = if m.requests().len > 0: link(m, effectiveResolver) else: m
    inst.module = linked
    host.rt.load(linked)
    let defExport = host.rt.exportVal("default")
    if defExport != nil and defExport.isCallable():
      let piObj = buildPiApiObject(inst)
      let initRes = host.rt.callFunction(defExport, jsUndef(host.rt), piObj)
      discard settleIfPromise(inst, initRes, hookTimeout(inst))
    mergePlugin(host, inst)
    inst.tools.clear()
    inst.commands.clear()
    inst.eventHandlers.clear()
    host.loadedModules.add(linked)
    inst

proc loadExtension*(host: PluginHost, name, source: string,
                    isTypeScript = false, resolver: Resolver = nil) =
  ## Under yrc/refc this is an isolated per-plugin runtime; under ORC it uses
  ## the shared host runtime (no per-plugin capabilities/limits).
  when defined(gcOrc):
    discard loadSharedExtension(host, defaultPluginManifest(host.opts, name),
                                source, isTypeScript, resolver)
  else:
    discard loadExtensionWithManifest(host, defaultPluginManifest(host.opts, name),
                                      source, isTypeScript, resolver)

proc loadExtensionFile*(host: PluginHost, filePath: string, resolver: Resolver = nil) =
  let src = readFile(filePath)
  let lower = filePath.toLowerAscii()
  host.loadExtension(extractFilename(filePath), src,
                     isTypeScript = lower.endsWith(".ts") or lower.endsWith(".mts"),
                     resolver = resolver)

proc loadExtensionFileWithManifest*(host: PluginHost, manifest: PluginManifest,
                                    filePath: string,
                                    resolver: Resolver = nil): PluginInstance =
  let src = readFile(filePath)
  let lower = filePath.toLowerAscii()
  loadExtensionWithManifest(host, manifest, src,
    isTypeScript = lower.endsWith(".ts") or lower.endsWith(".mts"),
    resolver = resolver)

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------

proc callTool*(host: PluginHost, toolName: string, params: JsonNode,
               ctx: JsonNode = newJObject()): JsonNode =
  if toolName notin host.tools:
    raise newException(HookNotFoundError, "nimojs: plugin tool not found: " & toolName)
  let t = host.tools[toolName]
  let inst = t.owner
  ensureReady(inst)
  let rt = inst.rt
  try:
    let pVal = rt.fromJson(params)
    let cVal = rt.fromJson(ctx)
    let res = rt.callFunction(t.executeFn, jsUndef(rt), pVal, cVal)
    let settled = settleIfPromise(inst, res, hookTimeout(inst))
    result = rt.toJson(settled)
    inst.failures = 0
  except CatchableError as e:
    recordFailure(inst, e)
    raise

proc callCommand*(host: PluginHost, cmdName: string, argsStr: string,
                  ctx: JsonNode = newJObject()): JsonNode =
  if cmdName notin host.commands:
    raise newException(HookNotFoundError, "nimojs: plugin command not found: " & cmdName)
  let c = host.commands[cmdName]
  let inst = c.owner
  ensureReady(inst)
  let rt = inst.rt
  try:
    let res = rt.callFunction(c.handlerFn, jsUndef(rt),
                              jsStr(rt, argsStr), rt.fromJson(ctx))
    let settled = settleIfPromise(inst, res, hookTimeout(inst))
    result = rt.toJson(settled)
    inst.failures = 0
  except CatchableError as e:
    recordFailure(inst, e)
    raise

proc emitEvent*(host: PluginHost, eventName: string, payload: JsonNode,
                ctx: JsonNode = newJObject()): seq[JsonNode] =
  if eventName notin host.eventHandlers:
    return @[]
  let callbacks = host.eventHandlers[eventName]
  let owners = host.eventOwners.getOrDefault(eventName, @[])
  for i in 0 ..< callbacks.len:
    let inst = if i < owners.len: owners[i] else: nil
    if inst == nil or inst.state == ppsDisabled:
      continue
    let rt = inst.rt
    try:
      let res = rt.callFunction(callbacks[i], jsUndef(rt),
                                rt.fromJson(payload), rt.fromJson(ctx))
      let settled = settleIfPromise(inst, res, hookTimeout(inst))
      let value = if settled != nil and not settled.isUndefined():
        rt.toJson(settled) else: nil
      inst.failures = 0
      if value != nil: result.add(value)
    except CatchableError as e:
      # One plugin's failure must not prevent the others from seeing the event.
      recordFailure(inst, e)
