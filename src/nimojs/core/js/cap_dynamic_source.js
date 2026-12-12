(function() {
  const origEval = globalThis.eval;
  const maxLen = __NIMO_MAX_DYNAMIC_SOURCE__;
  globalThis.eval = function(src) {
    if (typeof src === "string" && src.length > maxLen) {
      throw new RangeError("Dynamic source exceeds maximum length (" + maxLen + " bytes)");
    }
    return origEval(src);
  };
})();
