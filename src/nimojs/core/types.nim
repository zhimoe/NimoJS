## Shared core types for NimoJS.
##
## The custom `=destroy` hook must be declared in the same module as `JsValueObj`,
## so the value/runtime/module object definitions and their lifecycle live here.

import std/[tables, sets, locks]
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

  JsException* = object of NimoJsError
    errName*: string
    errMessage*: string
    jsStack*: string

  JsValueObj* = object
    rt*: Runtime
    rtp: pointer             ## same runtime as `rt`, as a plain pointer for =destroy (see below)
    raw*: RawJSValue

  JsValue* = ref JsValueObj
  Value* = JsValue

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

  Hook* = object
    exportName*: string
    members*: seq[string]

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
    modNamespace*: JsValue
    moduleMap*: Table[string, Module]
    syntheticModules*: Table[string, JsValue]
    rejectionTracker*: proc(p: JsValue, op: PromiseRejectionOp) {.closure.}
    statsObj*: Stats
    closed*: bool
    tainted*: bool           ## set after timeout/interrupt/OOM; a tainted runtime must not be reused
    liveLock: Lock
    live: HashSet[pointer]   ## addresses of live JsValueObj owned by this runtime
    reasonLock: Lock         ## guards interruptReason across foreign interrupt() calls

  Runtime* = ref RuntimeObj

# ---------------------------------------------------------------------------
# RAII destructors
# ---------------------------------------------------------------------------

proc `=destroy`*(v: var JsValueObj) =
  # NOTE: under --mm:yrc the collector may already have cleared ref fields (`v.rt`) when this
  # hook runs, so the runtime is reached through the plain pointer `rtp`.
  let rtp = v.rtp
  if rtp != nil:
    let rt = cast[ptr RuntimeObj](rtp)  # plain pointer: no refcount traffic inside =destroy
    acquire(rt.liveLock)
    # `close()` detaches every live value (sets v.rtp = nil) under this same lock.
    if v.rtp != nil and not rt.closed and rt.qjsRt != nil:
      nqjs_free_value_rt(rt.qjsRt, v.raw)
      rt.live.excl(cast[pointer](addr v))
      v.rtp = nil
    release(rt.liveLock)

proc initRuntimeState*(rt: Runtime) =
  initLock(rt.liveLock)
  rt.live = initHashSet[pointer]()
  initLock(rt.reasonLock)

proc setInterruptReason*(rt: Runtime, reason: string) =
  acquire(rt.reasonLock)
  rt.interruptReason = reason
  release(rt.reasonLock)

proc getInterruptReason*(rt: Runtime): string =
  acquire(rt.reasonLock)
  result = rt.interruptReason
  release(rt.reasonLock)

proc trackLive*(rt: Runtime, v: pointer) =
  acquire(rt.liveLock)
  rt.live.incl(v)
  release(rt.liveLock)

proc detachLiveValues*(rt: Runtime) =
  ## Frees every JsValue still referenced from Nim before the QuickJS context dies.
  ## Must only be called from `close()`, with the runtime not in use by another thread.
  ##
  ## Detach outside `liveLock`: clearing `v.rt` can trigger a yrc cycle collection,
  ## and a collected JsValue's destructor acquires the same lock. Keep strong refs
  ## so those values stay alive while their JSValue is released.
  var values = newSeqOfCap[JsValue](max(1, rt.live.len))
  acquire(rt.liveLock)
  for p in rt.live:
    values.add(cast[JsValue](p))
  rt.live.clear()
  rt.closed = true
  release(rt.liveLock)
  for v in values:
    nqjs_free_value_rt(rt.qjsRt, v.raw)
    v.raw = nqjs_undefined()
    v.rtp = nil
    v.rt = nil

proc track(rt: Runtime, v: JsValue): JsValue =
  rt.trackLive(cast[pointer](v))
  v

proc wrapOwned*(rt: Runtime, raw: RawJSValue): JsValue =
  ## Takes ownership of a JSValue (caller must NOT free `raw`).
  rt.track(JsValue(rt: rt, rtp: cast[pointer](rt), raw: raw))

proc wrapDup*(rt: Runtime, raw: RawJSValue): JsValue =
  ## Duplicates `raw` and returns an owned JsValue.
  rt.track(JsValue(rt: rt, rtp: cast[pointer](rt), raw: nqjs_dup_value(rt.qjsCtx, raw)))
