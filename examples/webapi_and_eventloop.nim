## EventLoop timers, WebAPI (console, URL, fetch with allowUrl policy, Streams), and host Promises.
## Run: nim c -r examples/webapi_and_eventloop.nim

import std/strutils
import nimojs
import nimojs/eventloop/eventloop
import nimojs/webapi/webapi

let rt = newRuntime()
let el = newEventLoop(rt)

let onConsoleCb = proc(level: string, args: seq[string]) =
  echo "[JS ", level, "] ", args.join(" ")

let allowUrlCb = proc(url: string): bool =
  url.startsWith("https://api.nimojs.dev/")

let fetchCb = proc(req: FetchRequest): FetchResponse =
  FetchResponse(
    status: 200,
    statusText: "OK",
    headers: @[("content-type", "application/json")],
    body: """{"status":"ok","echo":"""" & req.url & """"}""",
    url: req.url
  )

installWebApi(rt, WebApiOptions(
  onConsole: onConsoleCb,
  allowUrl: allowUrlCb,
  fetchHandler: fetchCb
))

discard rt.eval("""
  setTimeout(async () => {
    const u = new URL("https://api.nimojs.dev/v1/ping?from=example");
    console.log("Fetching:", u.href);
    const res = await fetch(u.href);
    const data = await res.json();
    console.log("Response:", JSON.stringify(data));

    try {
      await fetch("https://blocked.example.com/");
    } catch (e) {
      console.warn("Policy blocked:", e.message);
    }
  }, 10);
""")

el.run(timeoutMs = 2000)
