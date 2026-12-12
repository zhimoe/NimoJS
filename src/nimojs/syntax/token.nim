## Token definitions for the moejs JavaScript / TypeScript lexer and parser.

type
  TokenKind* = enum
    tkEof
    tkInvalid

    # Literals & Identifiers
    tkIdent
    tkPrivateIdent   # #foo
    tkNumber         # 123, 3.14, 0xff
    tkBigInt         # 123n
    tkString         # "abc", 'abc'
    tkTemplateNoSub  # `abc`
    tkTemplateHead   # `abc${
    tkTemplateMid    # }abc${
    tkTemplateTail   # }abc`
    tkRegex          # /pattern/flags

    # Punctuators
    tkLParen         # (
    tkRParen         # )
    tkLBrace         # {
    tkRBrace         # }
    tkLBracket       # [
    tkRBracket       # ]
    tkDot            # .
    tkEllipsis       # ...
    tkSemicolon      # ;
    tkComma          # ,
    tkColon          # :
    tkQuestion       # ?
    tkQuestionDot    # ?.
    tkNullish        # ??
    tkArrow          # =>

    # Operators
    tkPlus           # +
    tkMinus          # -
    tkStar           # *
    tkStarStar       # **
    tkSlash          # /
    tkPercent        # %
    tkPlusPlus       # ++
    tkMinusMinus     # --
    tkLt             # <
    tkGt             # >
    tkLe             # <=
    tkGe             # >=
    tkEqEq           # ==
    tkBangEq         # !=
    tkEqEqEq         # ===
    tkBangEqEq       # !==
    tkShl            # <<
    tkShr            # >>
    tkUShr           # >>>
    tkBitAnd         # &
    tkBitOr          # |
    tkBitXor         # ^
    tkBitNot         # ~
    tkBang           # !
    tkAndAnd         # &&
    tkOrOr           # ||

    # Assignment operators
    tkAssign         # =
    tkPlusAssign     # +=
    tkMinusAssign    # -=
    tkStarAssign     # *=
    tkStarStarAssign # **=
    tkSlashAssign    # /=
    tkPercentAssign  # %=
    tkShlAssign      # <<=
    tkShrAssign      # >>=
    tkUShrAssign     # >>>=
    tkBitAndAssign   # &=
    tkBitOrAssign    # |=
    tkBitXorAssign   # ^=
    tkAndAndAssign   # &&=
    tkOrOrAssign     # ||=
    tkNullishAssign  # ??=

    # Keywords
    tkBreak
    tkCase
    tkCatch
    tkClass
    tkConst
    tkContinue
    tkDebugger
    tkDefault
    tkDelete
    tkDo
    tkElse
    tkEnum
    tkExport
    tkExtends
    tkFalse
    tkFinally
    tkFor
    tkFunction
    tkIf
    tkImport
    tkIn
    tkInstanceof
    tkNew
    tkNull
    tkReturn
    tkSuper
    tkSwitch
    tkThis
    tkThrow
    tkTrue
    tkTry
    tkTypeof
    tkVar
    tkVoid
    tkWhile
    tkWith
    tkYield

  SourcePos* = object
    offset*: int
    line*: int   # 1-based
    col*: int    # 1-based

  Token* = object
    kind*: TokenKind
    val*: string       # Cooked value for strings/idents/numbers/regex pattern
    raw*: string       # Raw text (for template raw strings / regex flags)
    flags*: string     # Regex flags when kind == tkRegex
    pos*: SourcePos
    endPos*: SourcePos
    lineBefore*: bool  # True if a line terminator preceded this token
    hasEscape*: bool   # True if identifier or string contained escape sequences

  SyntaxError* = object of CatchableError
    file*: string
    line*: int
    col*: int
    detail*: string

proc newSyntaxError*(file: string, line, col: int, msg: string): ref SyntaxError =
  result = newException(SyntaxError, file & ":" & $line & ":" & $col & ": SyntaxError: " & msg)
  result.file = file
  result.line = line
  result.col = col
  result.detail = msg

proc lookupKeyword*(s: string): TokenKind =
  case s
  of "break": tkBreak
  of "case": tkCase
  of "catch": tkCatch
  of "class": tkClass
  of "const": tkConst
  of "continue": tkContinue
  of "debugger": tkDebugger
  of "default": tkDefault
  of "delete": tkDelete
  of "do": tkDo
  of "else": tkElse
  of "enum": tkEnum
  of "export": tkExport
  of "extends": tkExtends
  of "false": tkFalse
  of "finally": tkFinally
  of "for": tkFor
  of "function": tkFunction
  of "if": tkIf
  of "import": tkImport
  of "in": tkIn
  of "instanceof": tkInstanceof
  of "new": tkNew
  of "null": tkNull
  of "return": tkReturn
  of "super": tkSuper
  of "switch": tkSwitch
  of "this": tkThis
  of "throw": tkThrow
  of "true": tkTrue
  of "try": tkTry
  of "typeof": tkTypeof
  of "var": tkVar
  of "void": tkVoid
  of "while": tkWhile
  of "with": tkWith
  of "yield": tkYield
  else: tkIdent

proc isKeywordToken*(k: TokenKind): bool {.inline.} =
  k >= tkBreak and k <= tkYield

proc isAssignmentOp*(k: TokenKind): bool {.inline.} =
  k >= tkAssign and k <= tkNullishAssign
