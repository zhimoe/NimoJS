## Error types for NimoJS (matching MoeForge/moejs error taxonomy).

type
  NimoJsError* = object of CatchableError

  InterruptedError* = object of NimoJsError
    reason*: string
    jsStack*: string

  MemoryLimitError* = object of InterruptedError
    limitBytes*: int64
    usedBytes*: int64

  ResolveError* = object of NimoJsError
    file*: string
    line*: int
    col*: int
    specifier*: string

  HookNotFoundError* = object of NimoJsError
  NotCallableError* = object of NimoJsError
  ForeignObjectError* = object of NimoJsError
  ModulePendingError* = object of NimoJsError
  TooDeepError* = object of NimoJsError
  TooLargeError* = object of NimoJsError
  InternalError* = object of NimoJsError

const
  MaxJsonDepth* = 10000

proc newInterruptedError*(reason: string, jsStack = ""): ref InterruptedError =
  result = newException(InterruptedError, "nimojs: interrupted: " & reason)
  result.reason = reason
  result.jsStack = jsStack

proc newMemoryLimitError*(limitBytes, usedBytes: int64, jsStack = ""): ref MemoryLimitError =
  result = newException(MemoryLimitError,
    "nimojs: memory limit exceeded (" & $usedBytes & " > " & $limitBytes & " bytes)")
  result.reason = "memory limit exceeded"
  result.limitBytes = limitBytes
  result.usedBytes = usedBytes
  result.jsStack = jsStack

proc newResolveError*(file: string, line, col: int, specifier, detail: string): ref ResolveError =
  result = newException(ResolveError,
    file & ":" & $line & ":" & $col & ": cannot resolve module \"" & specifier & "\": " & detail)
  result.file = file
  result.line = line
  result.col = col
  result.specifier = specifier
