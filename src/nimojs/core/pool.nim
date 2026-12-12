## Thread-safe RuntimePool.

import std/locks
import ./types
import ./runtime

type
  RuntimePool* = ref object
    modObj*: Module
    opts*: Options
    setupFn*: proc(rt: Runtime) {.closure.}
    lock*: Lock
    idle*: seq[Runtime]
    maxSize*: int
    maxRetainedBytes*: int64  ## idle runtimes using more heap than this are discarded (0 = no check)
    discarded*: int64         ## runtimes destroyed instead of being returned to the pool

proc newRuntimePool*(m: Module, maxSize = 8, opts = Options(), setupFn: proc(rt: Runtime) {.closure.} = nil,
                     maxRetainedBytes: int64 = 0): RuntimePool =
  result = RuntimePool(modObj: m, opts: opts, setupFn: setupFn, maxSize: max(1, maxSize),
                       maxRetainedBytes: maxRetainedBytes)
  initLock(result.lock)

proc acquire*(pool: RuntimePool): Runtime =
  acquire(pool.lock)
  if pool.idle.len > 0:
    result = pool.idle.pop()
    release(pool.lock)
    result.updateStackTop()
    return result
  release(pool.lock)
  result = newRuntime(pool.opts)
  try:
    if pool.setupFn != nil:
      pool.setupFn(result)
    result.load(pool.modObj)
  except CatchableError:
    result.close()
    raise

proc retire*(pool: RuntimePool, rt: Runtime) =
  ## Destroys `rt` instead of returning it to the pool.
  if rt == nil: return
  rt.close()
  acquire(pool.lock)
  inc pool.discarded
  release(pool.lock)

proc release*(pool: RuntimePool, rt: Runtime) =
  ## Returns `rt` for reuse unless it is tainted (timeout/interrupt/OOM), closed, over the
  ## retained-memory high-water mark, or the pool is full; those are destroyed.
  if rt == nil: return
  if rt.closed: return
  var dirty = rt.tainted
  if not dirty:
    rt.clearInterrupt()
    rt.releaseCallData()
    if pool.maxRetainedBytes > 0 and rt.stats().allocBytes > pool.maxRetainedBytes:
      dirty = true
  if dirty:
    pool.retire(rt)
    return
  acquire(pool.lock)
  if pool.idle.len < pool.maxSize:
    pool.idle.add(rt)
    release(pool.lock)
  else:
    release(pool.lock)
    rt.close()
