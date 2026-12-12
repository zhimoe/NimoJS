## Event loop and timers (setTimeout, setInterval, setImmediate, clear*, thread-safe post) for NimoJS (QuickJS-NG).

import std/[monotimes, times, os, locks]
import ../../nimojs
import ../engine/errors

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

proc newEventLoop*(rt: Runtime): EventLoop =
  result = EventLoop(rt: rt, nextId: 1)
  initLock(result.postedLock)
  let el = result

  rt.setGlobal("setTimeout", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = arg(a, 0, r)
    if not cb.isCallable():
      raise newException(JsException, "TypeError: setTimeout callback must be a function")
    let delay = if a.len > 1: max(0'i64, a[1].intVal) else: 0'i64
    var cbArgs: seq[JsValue] = @[]
    for i in 2..<a.len: cbArgs.add(a[i])
    let id = el.nextId
    inc el.nextId
    el.timers.add(TimerEntry(
      id: id,
      dueMs: monoMs() + delay,
      isInterval: false,
      isImmediate: false,
      callback: cb,
      args: cbArgs
    ))
    jsInt(r, id)
  , length = 1)

  rt.setGlobal("setInterval", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = arg(a, 0, r)
    if not cb.isCallable():
      raise newException(JsException, "TypeError: setInterval callback must be a function")
    let delay = if a.len > 1: max(1'i64, a[1].intVal) else: 1'i64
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
    jsInt(r, id)
  , length = 1)

  rt.setGlobal("setImmediate", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    let cb = arg(a, 0, r)
    if not cb.isCallable():
      raise newException(JsException, "TypeError: setImmediate callback must be a function")
    var cbArgs: seq[JsValue] = @[]
    for i in 1..<a.len: cbArgs.add(a[i])
    let id = el.nextId
    inc el.nextId
    el.timers.add(TimerEntry(
      id: id,
      dueMs: monoMs(),
      isInterval: false,
      isImmediate: true,
      callback: cb,
      args: cbArgs
    ))
    jsInt(r, id)
  , length = 1)

  proc cancelTimer(idVal: JsValue) =
    if idVal == nil or idVal.isNullish(): return
    let id = idVal.intVal
    for i in 0..<el.timers.len:
      if el.timers[i].id == id:
        el.timers[i].cancelled = true
        break

  rt.setGlobal("clearTimeout", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    cancelTimer(arg(a, 0, r)); jsUndef(r)
  , length = 1)
  rt.setGlobal("clearInterval", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    cancelTimer(arg(a, 0, r)); jsUndef(r)
  , length = 1)
  rt.setGlobal("clearImmediate", proc(r: Runtime, tv: JsValue, a: openArray[JsValue]): JsValue =
    cancelTimer(arg(a, 0, r)); jsUndef(r)
  , length = 1)

proc post*(el: EventLoop, task: proc() {.closure.}) =
  ## Thread-safe: enqueues a host callback to run on the event loop thread.
  acquire(el.postedLock)
  el.posted.add(task)
  release(el.postedLock)

proc hasPending*(el: EventLoop): bool =
  for t in el.timers:
    if not t.cancelled: return true
  acquire(el.postedLock)
  result = el.posted.len > 0
  release(el.postedLock)

proc tick*(el: EventLoop): bool =
  let r = el.rt
  if r.interruptFlag != nil and r.interruptFlag[] != 0:
    let reason = r.getInterruptReason()
    raise newInterruptedError(if reason.len > 0: reason else: "interrupted")
  result = false
  r.drainMicrotasks()

  var hostTasks: seq[proc() {.closure.}] = @[]
  acquire(el.postedLock)
  if el.posted.len > 0:
    hostTasks = el.posted
    el.posted.setLen(0)
  release(el.postedLock)
  for task in hostTasks:
    task()
    r.drainMicrotasks()
    result = true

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
      discard r.callFunction(t.callback, jsUndef(r), t.args)
      r.drainMicrotasks()
      result = true
    else:
      inc i

proc run*(el: EventLoop, timeoutMs: int64 = -1) =
  let startMs = monoMs()
  while el.hasPending():
    if el.rt.interruptFlag != nil and el.rt.interruptFlag[] != 0:
      let reason = el.rt.getInterruptReason()
      raise newInterruptedError(if reason.len > 0: reason else: "interrupted")
    if timeoutMs >= 0 and monoMs() - startMs >= timeoutMs:
      break
    if not el.tick():
      var nextDue = high(int64)
      for t in el.timers:
        if not t.cancelled and t.dueMs < nextDue:
          nextDue = t.dueMs
      let now = monoMs()
      let waitMs = if nextDue == high(int64): 5'i64 else: clamp(nextDue - now, 1'i64, 10'i64)
      sleep(int(waitMs))
