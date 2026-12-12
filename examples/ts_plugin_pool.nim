## Production plugin pattern: TypeScript compileTS, Hook, RuntimePool,
## JSON unmarshaling into Nim structs, memory limits, and timeout interrupts.
## Run: nim c -r examples/ts_plugin_pool.nim

import std/os
import nimojs

const pluginSource = """
export interface TaskInput {
  prompt: string;
  model?: string;
}

export interface RequestSpec {
  method: string;
  url: string;
  headers: Record<string, string>;
  body: { prompt: string; model: string };
}

export function buildRequest(task: TaskInput): RequestSpec {
  return {
    method: "POST",
    url: "https://api.example.com/v1/chat",
    headers: { authorization: "Bearer " + utils.env("API_KEY") },
    body: {
      prompt: task.prompt.trim(),
      model: task.model ?? "default-model",
    },
  };
}

export function spinForever(): void {
  for (;;) {}
}
"""

type
  ReqBody = object
    prompt: string
    model: string

  RequestSpec = object
    `method`: string
    url: string
    body: ReqBody

# Compile TypeScript once; share across all runtimes in the pool.
let pluginMod = compileTS("plugin.ts", pluginSource)
let buildHook = pluginMod.hook("buildRequest")
let spinHook = pluginMod.hook("spinForever")

let pool = newRuntimePool(
  pluginMod,
  maxSize = 4,
  opts = Options(memoryLimit: 8 * 1024 * 1024, disableDynamicCode: true),
  setupFn = proc(rt: Runtime) =
    let utilsObj = newJsObject(rt.realm())
    rt.realm().defineMethod(utilsObj, "env", 1, proc(r: Realm, tv: JsValue, a: openArray[JsValue]): JsValue =
      if jsToString(r, arg(a, 0)) == "API_KEY": jsStr("sk-demo-123") else: jsStr("")
    )
    rt.setGlobal("utils", jsObj(utilsObj))
)

# 1. Normal plugin invocation
let rt = pool.acquire()
let inputVal = rt.parseJSONString("""{"prompt": "  explain Nim ARC/ORC  "}""")
let outVal = rt.call(buildHook, inputVal)
let spec = rt.unmarshal(outVal, RequestSpec)
echo "Method: ", spec.`method`, " URL: ", spec.url
echo "Prompt: ", spec.body.prompt, " Model: ", spec.body.model
pool.release(rt)

# 2. Interrupting a runaway plugin from another thread
let rt2 = pool.acquire()
var killer: Thread[Runtime]
proc stopAfter30ms(r: Runtime) {.thread.} =
  sleep(30)
  r.interrupt("execution timeout")

createThread(killer, stopAfter30ms, rt2)
try:
  discard rt2.call(spinHook)
except InterruptedError as e:
  echo "Caught expected interrupt: ", e.reason
joinThread(killer)
pool.release(rt2)
