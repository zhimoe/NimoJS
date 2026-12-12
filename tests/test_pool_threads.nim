## Concurrent RuntimePool regression. Only yrc has a thread-safe cycle
## collector: refc cannot move Nim refs between threads, and ORC's cycle-root
## list is a threadvar, so releasing a cyclic Runtime registered by another
## thread crashes in unregisterCycle (see the note in docs/architecture.md).

import std/[unittest, atomics]
import ../src/nimojs

when defined(gcYrc):
  import std/typedthreads

  type
    WorkerArg = object
      pool: pointer
      id: int

  var failures: array[4, Atomic[int]]

  proc runOne(pool: ptr RuntimePool, id, i: int): bool {.gcsafe.} =
    # The pool serializes ownership of each Runtime. The cast suppresses Nim's
    # conservative GC-safety analysis around the module loader's indirect calls.
    {.cast(gcsafe).}:
      let rt = pool[].acquire()
      result = rt.eval($id & " + " & $i).intVal == int64(id + i)
      pool[].release(rt)

  proc worker(arg: WorkerArg) {.thread.} =
    let pool = cast[ptr RuntimePool](arg.pool)
    for i in 0 ..< 200:
      if not runOne(pool, arg.id, i):
        discard failures[arg.id].fetchAdd(1)

  suite "concurrent runtime pool":
    test "four threads acquire/release shared runtimes":
      let pool = newRuntimePool(compile("pthreads.js", "export const x = 1;\n"), maxSize = 4)
      let poolPtr = cast[pointer](unsafeAddr pool)
      var threads: array[4, Thread[WorkerArg]]
      for i in 0 ..< 4:
        createThread(threads[i], worker, WorkerArg(pool: poolPtr, id: i))
      joinThreads(threads)
      for i in 0 ..< 4:
        check failures[i].load == 0

  var interruptReasonOk: Atomic[bool]

  proc interruptWorker(arg: pointer) {.thread.} =
    let rt = cast[Runtime](arg)
    {.cast(gcsafe).}: rt.updateStackTop()
    try:
      {.cast(gcsafe).}: discard rt.eval("while(true){}")
    except InterruptedError as e:
      interruptReasonOk.store(e.reason == "from-main")

  suite "cross-thread interrupt":
    test "interrupt reason set from another thread reaches the runtime":
      interruptReasonOk.store(false)
      let rt = newRuntime()
      var thread: Thread[pointer]
      createThread(thread, interruptWorker, cast[pointer](rt))
      rt.interrupt("from-main")
      joinThread(thread)
      check interruptReasonOk.load
      check rt.tainted
      rt.close()
