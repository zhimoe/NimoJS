## Shared core types for NimoJS.
##
## The custom `=destroy` hook must be declared in the same module as `JsValueObj`,
## so the value/runtime/module object definitions and their lifecycle live here.

import std/[tables, locks]
import ../qjs/quickjs
import ../engine/errors

type
  PromiseState* = enum
    psPending
    psFulfilled
    psRejected

  PromiseRejectionOp* = enum
    prReject
    prHandle

  Stats* = object
    allocBytes*: int64
    peakBytes*: int64
    calls*: int64
    memoryLimitHits*: int64

  MemoryUsage* = object
    ## Detailed QuickJS heap accounting (`JSMemoryUsage`).
    mallocSize*: int64
    mallocLimit*: int64
    memoryUsedSize*: int64
    mallocCount*: int64
    memoryUsedCount*: int64
    atomCount*: int64
    atomSize*: int64
    strCount*: int64
    strSize*: int64
    objCount*: int64
    objSize*: int64
    propCount*: int64
    propSize*: int64
    shapeCount*: int64
    shapeSize*: int64
    jsFuncCount*: int64
    jsFuncSize*: int64
    jsFuncCodeSize*: int64
    jsFuncPc2lineCount*: int64
    jsFuncPc2lineSize*: int64
    cFuncCount*: int64
    arrayCount*: int64
    fastArrayCount*: int64
    fastArrayElements*: int64
    binaryObjectCount*: int64
    binaryObjectSize*: int64

  LiveNode = object
    ## Manually allocated list node for a live JsValue. `=destroy` only touches
    ## this node and its neighbours: the runtime's memory may already be gone
    ## when yrc frees a dead batch containing both the runtime and its values.
    prev, next: ptr LiveNode
    sentinel: ptr LiveSentinel
    owner: ptr JsValueObj
    qjsRt: JSRuntime

  LiveSentinel = object
    ## Per-runtime head of the live-value list. Manually allocated so value
    ## destructors never dereference a possibly-collected RuntimeObj.
    head: LiveNode
    lock: Lock

  JsValueObj* = object
    rt*: Runtime
    node: ptr LiveNode       ## nil once `close()` detached this value
    raw*: RawJSValue

  JsValue* = ref JsValueObj
  Value* = JsValue

  JsException* = object of NimoJsError
    errName*: string
    errMessage*: string
    jsStack*: string
    thrown*: JsValue   ## the thrown JavaScript value (detached to undefined after close)

  HostClass* = ref object
    ## A QuickJS custom class with opaque native data and an optional finalizer.
    classId*: uint32
    name*: string
    proto*: JsValue

  NativeFunc* = proc(rt: Runtime, thisVal: JsValue, args: openArray[JsValue]): JsValue {.closure.}

  Resolver* = proc(referrerName: string, specifier: string): Module {.closure.}

  Importer* = ref object
    resolve*: Resolver
    initMeta*: proc(rt: Runtime, moduleName: string, meta: JsValue) {.closure.}

  Options* = object
    mutableIntrinsics*: bool
    locale*: string
    importer*: Importer
    maxDynamicSource*: int
    disableDynamicCode*: bool
    memoryLimit*: int64
    maxStackBytes*: int      ## 0 = default (1 MiB)
    timeoutMs*: int64        ## per eval/call wall-clock limit; 0 = none
    gcThreshold*: int64      ## GC threshold in bytes; 0 = QuickJS default

  Module* = ref object
    nameStr*: string
    jsSource*: string
    ts*: bool
    reqList*: seq[string]
    expList*: seq[string]
    starExpList*: seq[string]
    linkedDeps*: Table[string, Module]
    isLinked*: bool
    resolver*: Resolver

  Script* = ref object
    name*: string
    jsSource*: string
    strict*: bool

  Hook* = object
    exportName*: string
    members*: seq[string]
    module*: string   ## owning module name; empty = resolve against the latest loaded module

  RuntimeObj* = object
    id*: uint64
    qjsRt*: JSRuntime
    qjsCtx*: JSContext
    opts*: Options
    interruptFlag*: ptr cint
    interruptReason*: string
    nextCbId*: int64
    callbacks*: Table[int64, NativeFunc]
    loadedMod*: Module
    modNamespace*: RawJSValue  ## latest module namespace; raw to avoid a Runtime<->JsValue cycle
    moduleNamespaces*: Table[string, RawJSValue] ## every loaded module namespace
    hostClassFinalizers*: Table[uint32, proc(p: pointer) {.closure.}]
    moduleMap*: Table[string, Module]
    syntheticModules*: Table[string, RawJSValue]
    rejectionTracker*: proc(p: JsValue, op: PromiseRejectionOp) {.closure.}
    statsObj*: Stats
    closed*: bool
    tainted*: bool           ## set after timeout/interrupt/OOM; a tainted runtime must not be reused
    pluginContext*: pointer  ## host context for non-capturing native callbacks
    nodeContext*: pointer    ## NodeContext for non-capturing node callbacks
    hostRefs*: seq[RootRef]  ## keeps host context objects alive with the runtime
    liveSentinel: ptr LiveSentinel ## head of the live JsValue list
    reasonLock: Lock         ## guards interruptReason across foreign interrupt() calls

  Runtime* = ref RuntimeObj

# ---------------------------------------------------------------------------
# RAII destructors
# ---------------------------------------------------------------------------

proc unlinkLiveNode(node: ptr LiveNode) =
  node.prev.next = node.next
  node.next.prev = node.prev

proc `=destroy`*(v: var JsValueObj) =
  # NOTE: never dereference `v.rt` here: yrc may free a dead runtime and its
  # values in one batch, in any order. The list node is manually managed and
  # keeps its own JSRuntime pointer, so it stays valid.
  let node = v.node
  if node != nil:
    let sent = node.sentinel
    acquire(sent.lock)
    unlinkLiveNode(node)
    release(sent.lock)
    v.node = nil
    nqjs_free_value_rt(node.qjsRt, v.raw)
    dealloc(node)
  # A custom =destroy replaces field destruction; release the runtime ref.
  v.rt = nil

proc initRuntimeState*(rt: Runtime) =
  let sent = cast[ptr LiveSentinel](alloc0(sizeof(LiveSentinel)))
  initLock(sent.lock)
  sent.head.next = addr sent.head
  sent.head.prev = addr sent.head
  rt.liveSentinel = sent
  initLock(rt.reasonLock)

proc setInterruptReason*(rt: Runtime, reason: string) =
  acquire(rt.reasonLock)
  rt.interruptReason = reason
  release(rt.reasonLock)

proc getInterruptReason*(rt: Runtime): string =
  acquire(rt.reasonLock)
  result = rt.interruptReason
  release(rt.reasonLock)

proc track(rt: Runtime, v: JsValue): JsValue =
  let sent = rt.liveSentinel
  if sent != nil:
    let node = cast[ptr LiveNode](alloc0(sizeof(LiveNode)))
    node.sentinel = sent
    node.owner = cast[ptr JsValueObj](v)
    node.qjsRt = rt.qjsRt
    v.node = node
    acquire(sent.lock)
    let head = addr sent.head
    node.next = head
    node.prev = head.prev
    head.prev.next = node
    head.prev = node
    release(sent.lock)
  v

proc detachLiveValues*(rt: Runtime) =
  ## Frees every JsValue still referenced from Nim before the QuickJS context dies.
  ## Must only be called from `close()`, with the runtime not in use by another thread.
  ##
  ## The locked section only writes plain pointers and calls into QuickJS: no
  ## Nim allocation or ref assignment, which could synchronously collect and
  ## re-enter this lock from a JsValue destructor under refc/yrc. Detached
  ## values keep their runtime ref but become inert via `rt.closed`.
  let sent = rt.liveSentinel
  if sent == nil: return
  rt.closed = true
  let head = addr sent.head
  acquire(sent.lock)
  var node = head.next
  while node != head:
    let nextNode = node.next
    let owner = cast[ptr JsValueObj](node.owner)
    owner.node = nil
    if rt.qjsRt != nil:
      nqjs_free_value_rt(rt.qjsRt, owner.raw)
    owner.raw = nqjs_undefined()
    dealloc(node)
    node = nextNode
  head.next = head
  head.prev = head
  release(sent.lock)
  deinitLock(sent.lock)
  dealloc(sent)
  rt.liveSentinel = nil

proc wrapOwned*(rt: Runtime, raw: RawJSValue): JsValue =
  ## Takes ownership of a JSValue (caller must NOT free `raw`).
  rt.track(JsValue(rt: rt, raw: raw))

proc wrapDup*(rt: Runtime, raw: RawJSValue): JsValue =
  ## Duplicates `raw` and returns an owned JsValue.
  rt.track(JsValue(rt: rt, raw: nqjs_dup_value(rt.qjsCtx, raw)))
