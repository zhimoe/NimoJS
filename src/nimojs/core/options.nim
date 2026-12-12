## Option presets for the two main trust levels.

import ./types

proc codeModeOptions*(): Options =
  ## Strict defaults for untrusted, LLM-generated code (one-shot runtimes).
  Options(memoryLimit: 32 * 1024 * 1024, maxStackBytes: 512 * 1024, timeoutMs: 5000,
          disableDynamicCode: true)

proc pluginOptions*(): Options =
  ## Defaults for installed (semi-trusted) plugins: intrinsics frozen, bounded hooks.
  Options(memoryLimit: 64 * 1024 * 1024, timeoutMs: 2000)
