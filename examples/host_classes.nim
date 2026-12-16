## Native host classes: opaque Nim data, constructors, methods, instanceof and finalizers.
## Mirrors quickjs-go ClassBuilder / rquickjs class bindings.
## Run: nim c -r examples/host_classes.nim

import nimojs

type CounterData = object
  value: int64

var freedCount = 0

let rt = newRuntime()

# Define a QuickJS custom class. The finalizer receives the opaque pointer.
let counterClass = rt.defineHostClass("Counter", proc(p: pointer) =
  inc freedCount
  deallocShared(p)
)

# Methods live on the class prototype; `this.hostData(cls)` retrieves the native pointer.
counterClass.proto.defineMethod("inc", 1, proc(r: Runtime, thisVal: JsValue,
                                                args: openArray[JsValue]): JsValue =
  let data = cast[ptr CounterData](thisVal.hostData(counterClass))
  if data == nil: return jsInt(r, -1)
  data.value += arg(args, 0, r).intVal
  jsInt(r, data.value)
)

counterClass.proto.defineMethod("value", 0, proc(r: Runtime, thisVal: JsValue,
                                                  args: openArray[JsValue]): JsValue =
  let data = cast[ptr CounterData](thisVal.hostData(counterClass))
  if data == nil: return jsInt(r, -1)
  jsInt(r, data.value)
)

# Constructor: allocates the native payload and returns the new host object.
let ctor = rt.newHostConstructor(counterClass, "Counter", 1,
  proc(r: Runtime, args: openArray[JsValue]): pointer =
    let data = cast[ptr CounterData](allocShared0(sizeof(CounterData)))
    data.value = arg(args, 0, r).intVal
    cast[pointer](data))
rt.setGlobal("Counter", ctor)

echo "result = ", rt.eval("""
  const c = new Counter(10);
  c.inc(5);
  c.inc(27);
  const ok = c instanceof Counter && c.constructor === Counter && c.value() === 42;
  globalThis.kept = c;   // keep the object alive until runtime close
  ok;
""").boolVal

echo "native value = ", cast[ptr CounterData](rt.getGlobal("kept").hostData(counterClass)).value
rt.close()  # runs the class finalizer for `kept`
echo "finalizers run = ", freedCount
