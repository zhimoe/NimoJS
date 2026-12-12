## Event loop and timers (setTimeout, setInterval, setImmediate, clear*, host async wakeup) for NimoJS.

import std/[monotimes, times, os, locks]
import ../../nimojs
import ../engine/[value, vm]

type
  TimerEntry = object
    id: int64
    dueMs: int64
    intervalMs: int64
    isInterval: bool
    isImmediate: bool
    cancelled: bool
    callback: JsValue
    args: seq[JsValue]

  EventLoop* = ref object
    rt*: Runtime
    nextId: int64
    timers: seq[TimerEntry]
    postedLock: Lock
    posted: seq[proc() {.closure.}]

proc monoMs(): int64 =
  inMilliseconds(getMonoTime() - MonoTime())

proc argAt(args: openArray[JsValue], i: int): JsValue {.inline.} =
  if i < args.len: args[i] else: jsUndef()

proc newEventLoop*(rt: Runtime): EventLoop =
  result = EventLoop(rt: rt, nextId: 1)
  initLock(result.postedLock)
  let el = result
  let r = rt.realm()

  r.defineMethod(r.globalObj, "setTimeout", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0)
    if not cb.isCallable(): r.raiseTypeError("setTimeout callback must be a function")
    let delay = if a.len > 1: max(0'i64, int64(jsToInt32(r, a[1]))) else: 0'i64
    var cbArgs: seq[JsValue] = @[]
    for i in 2..<a.len: cbArgs.add(a[i])
    let id = el.nextId
    inc el.nextId
    el.timers.add(TimerEntry(
      id: id,
      dueMs: monoMs() + delay,
      intervalMs: 0,
      isInterval: false,
      isImmediate: false,
      callback: cb,
      args: cbArgs
    ))
    jsInt(id)
  )

  r.defineMethod(r.globalObj, "setInterval", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0)
    if not cb.isCallable(): r.raiseTypeError("setInterval callback must be a function")
    let delay = if a.len > 1: max(1'i64, int64(jsToInt32(r, a[1]))) else: 1'i64
    var cbArgs: seq[JsValue] = @[]
    for i in 2..<a.len: cbArgs.add(a[i])
    let id = el.nextId
    inc el.nextId
    el.timers.add(TimerEntry(
      id: id,
      dueMs: monoMs() + delay,
      intervalMs: delay,
      isInterval: true,
      isImmediate: false,
      callback: cb,
      args: cbArgs
    ))
    jsInt(id)
  )

  r.defineMethod(r.globalObj, "setImmediate", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = argAt(a, 0)
    if not cb.isCallable(): r.raiseTypeError("setImmediate callback must be a function")
    var cbArgs: seq[JsValue] = @[]
    for i in 1..<a.len: cbArgs.add(a[i])
    let id = el.nextId
    inc el.nextId
    el.timers.add(TimerEntry(
      id: id,
      dueMs: monoMs(),
      intervalMs: 0,
      isInterval: false,
      isImmediate: true,
      callback: cb,
      args: cbArgs
    ))
    jsInt(id)
  )

  proc cancelTimer(idVal: JsValue) =
    if idVal.isNullish(): return
    let id = int64(jsToInt32(r, idVal))
    for i in 0..<el.timers.len:
      if el.timers[i].id == id:
        el.timers[i].cancelled = true
        break

  r.defineMethod(r.globalObj, "clearTimeout", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    cancelTimer(argAt(a, 0)); jsUndef()
  )
  r.defineMethod(r.globalObj, "clearInterval", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    cancelTimer(argAt(a, 0)); jsUndef()
  )
  r.defineMethod(r.globalObj, "clearImmediate", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
    cancelTimer(argAt(a, 0)); jsUndef()
  )
  r.resetAllocation()

proc post*(el: EventLoop, task: proc() {.closure.}) =
  ## Thread-safe: enqueues a host callback to run on the event loop thread (e.g. settling a Promise).
  acquire(el.postedLock)
  el.posted.add(task)
  release(el.postedLock)

proc hasPending*(el: EventLoop): bool =
  if el.rt.realm().microtasks.len > 0: return true
  for t in el.timers:
    if not t.cancelled: return true
  acquire(el.postedLock)
  result = el.posted.len > 0
  release(el.postedLock)

proc tick*(el: EventLoop): bool =
  ## Runs all due timers, posted host callbacks, and microtasks. Returns true if any work ran.
  let r = el.rt.realm()
  r.checkInterrupt()
  result = false

  # 1. Drain microtasks
  if r.microtasks.len > 0:
    r.drainMicrotasks()
    result = true

  # 2. Drain posted host callbacks
  var hostTasks: seq[proc() {.closure.}] = @[]
  acquire(el.postedLock)
  if el.posted.len > 0:
    hostTasks = el.posted
    el.posted.setLen(0)
  release(el.postedLock)
  for task in hostTasks:
    r.checkInterrupt()
    task()
    r.drainMicrotasks()
    result = true

  # 3. Fire due timers (immediates first, then earliest due)
  let now = monoMs()
  var i = 0
  while i < el.timers.len:
    if el.timers[i].cancelled:
      el.timers.delete(i)
      continue
    if el.timers[i].isImmediate or el.timers[i].dueMs <= now:
      let t = el.timers[i]
      if t.isInterval:
        el.timers[i].dueMs = now + t.intervalMs
        inc i
      else:
        el.timers.delete(i)
      r.checkInterrupt()
      discard callValue(r, t.callback, jsUndef(), t.args)
      r.drainMicrotasks()
      result = true
    else:
      inc i

proc run*(el: EventLoop, timeoutMs: int64 = -1) =
  ## Drives the event loop until no pending work remains or timeout/interrupt occurs.
  let startMs = monoMs()
  while el.hasPending():
    el.rt.realm().checkInterrupt()
    if timeoutMs >= 0 and monoMs() - startMs >= timeoutMs:
      break
    if not el.tick():
      # Compute sleep until next timer
      var nextDue = high(int64)
      for t in el.timers:
        if not t.cancelled and t.dueMs < nextDue:
          nextDue = t.dueMs
      let now = monoMs()
      let waitMs = if nextDue == high(int64): 5'i64 else: clamp(nextDue - now, 1'i64, 10'i64)
      sleep(int(waitMs))
