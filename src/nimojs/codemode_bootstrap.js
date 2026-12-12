(function () {
  "use strict";
  const reserved = {
    then: true, toJSON: true, inspect: true,
    constructor: true, prototype: true, __proto__: true,
  };
  const names = __nimo_codemode_names();
  const known = Object.create(null);
  for (const name of names) known[name] = true;

  function callTool(name, args) {
    const res = __nimo_codemode_call(name, args);
    if (res !== null && typeof res === "object" && typeof res.then === "function") {
      const stack = new Error().stack;
      return res.catch((err) => {
        if (err !== null && typeof err === "object") {
          try {
            // Attach the call-site stack to host-created async errors.
            Object.defineProperty(err, "stack",
              { value: stack, configurable: true, writable: true });
          } catch (_) {}
        }
        throw err;
      });
    }
    return res;
  }

  globalThis.tools = new Proxy(known, {
    get(target, name) {
      if (typeof name !== "string" || reserved[name] === true) return undefined;
      const fn = (...args) => callTool(name, args);
      try { Object.defineProperty(fn, "name", { value: name }); } catch (_) {}
      return fn;
    },
    has(target, name) {
      return typeof name === "string" && target[name] === true;
    },
    ownKeys(target) {
      return Object.keys(target);
    },
    getOwnPropertyDescriptor(target, name) {
      if (typeof name === "string" && target[name] === true) {
        return { enumerable: true, configurable: true };
      }
      return undefined;
    },
    set() { return false; },
    defineProperty() { return false; },
    deleteProperty() { return false; },
  });
})();
