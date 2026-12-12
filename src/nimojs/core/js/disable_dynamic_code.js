(function() {
  const deny = function() { throw new EvalError("Dynamic code evaluation is disabled"); };
  globalThis.eval = deny;
  globalThis.Function = deny;
})();
