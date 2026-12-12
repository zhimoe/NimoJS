(function() {
  for (const p of [
    Object.prototype, Array.prototype, Function.prototype, String.prototype,
    Number.prototype, Boolean.prototype, RegExp.prototype, Promise.prototype,
    Map.prototype, Set.prototype, Error.prototype, TypeError.prototype
  ]) {
    try { Object.freeze(p); } catch (_) {}
  }
})();
