if (typeof globalThis.queueMicrotask !== "function") {
  globalThis.queueMicrotask = function(cb) {
    if (typeof cb !== "function") throw new TypeError("queueMicrotask requires a function");
    Promise.resolve().then(cb);
  };
}
