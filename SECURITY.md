# Security

## Reporting a vulnerability

Please report security issues privately to the project maintainer (open a
GitHub security advisory on the repository) rather than filing a public issue.
Include a minimal reproduction, affected version/commit and impact.

## Hardening model

NimoJS is designed to run untrusted JavaScript/TypeScript (for example
LLM-generated CodeMode scripts or third-party plugins). The intended defaults:

- Built-in prototypes are frozen unless `mutableIntrinsics: true`.
- `codeModeOptions()` / `defaultCodeModeOptions()` disable dynamic code,
  freeze intrinsics, and apply memory/stack/time limits.
- `Options.memoryLimit`, `maxStackBytes` and `timeoutMs` bound execution;
  `interrupt()` is thread-safe; timed-out/OOM runtimes are tainted and
  discarded by `RuntimePool`.
- `installWebApi`: `fetch` is disabled unless a host `fetchHandler` is provided
  or `enableDefaultHttp` is explicitly enabled; combine with `allowUrl` and
  response limits for untrusted code.
- `installNode`: all built-in Node module paths are canonicalized and confined
  to `rootDir` (including symlink/reparse-point checks and Windows reserved
  device names); writes require `allowWrite: true`; host env vars are not
  inherited.
- `nimojs/loader`: module file resolution is opt-in and confined to `rootDir`.
- QuickJS bytecode (`evalBytecode` / `loadModuleBytecode`) must only be loaded
  from trusted sources; QuickJS documents that hostile bytecode can corrupt
  engine memory.
- TypeScript stripping rejects runtime-affecting constructs (`enum`,
  `namespace`, parameter properties, `import = require`, `export =`) with
  `SyntaxError`.

Limitations to be aware of when embedding:

- The built-in `node:*` shim is a sandboxed subset, not a full Node runtime.
- Native host classes receive raw pointers from trusted Nim/C code; native code
  fixes the policy.
- Host callbacks (Nim/Python/C) execute with host privileges by definition.

## Supported versions

Security fixes are applied to the latest released minor series (currently
0.3.x).
