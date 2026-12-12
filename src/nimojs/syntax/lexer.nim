## Lexer for ECMAScript 2024+ and TypeScript.

import std/[strutils, unicode]
import ./token

type
  LexerState* = object
    offset*: int
    line*: int
    col*: int

  Lexer* = object
    file*: string
    src*: string
    offset*: int
    line*: int
    col*: int
    allowHtmlComment*: bool

proc positionAtByte(src: string, bytePos: int): tuple[line, col: int] =
  ## 1-based line/column for a byte offset, using the same CR/LF rules as `advance`.
  result = (1, 1)
  var i = 0
  if src.len >= 3 and src[0] == '\xEF' and src[1] == '\xBB' and src[2] == '\xBF':
    i = 3  # initLexer skips the BOM without advancing the column
  while i < bytePos and i < src.len:
    if src[i] == '\n':
      inc result.line
      result.col = 1
      inc i
    elif src[i] == '\r':
      inc result.line
      result.col = 1
      inc i
      if i < src.len and src[i] == '\n': inc i
    else:
      inc result.col
      inc i

proc initLexer*(file, src: string, allowHtmlComment = false): Lexer =
  # Source text is UTF-8. Reject malformed input up front so scanners never slice
  # past a truncated multi-byte sequence (fuzz regression: IndexDefect in identifiers).
  let badByte = validateUtf8(src)
  if badByte >= 0:
    let pos = positionAtByte(src, badByte)
    raise newSyntaxError(file, pos.line, pos.col, "Invalid UTF-8 byte sequence")
  result = Lexer(
    file: file,
    src: src,
    offset: 0,
    line: 1,
    col: 1,
    allowHtmlComment: allowHtmlComment
  )
  # Skip UTF-8 BOM if present
  if src.len >= 3 and src[0] == '\xEF' and src[1] == '\xBB' and src[2] == '\xBF':
    result.offset = 3
  # Skip hashbang #! at start of file
  if result.offset + 1 < src.len and src[result.offset] == '#' and src[result.offset + 1] == '!':
    while result.offset < src.len and src[result.offset] != '\n' and src[result.offset] != '\r':
      inc result.offset
      inc result.col

proc saveState*(L: Lexer): LexerState {.inline.} =
  LexerState(offset: L.offset, line: L.line, col: L.col)

proc restoreState*(L: var Lexer, st: LexerState) {.inline.} =
  L.offset = st.offset
  L.line = st.line
  L.col = st.col

proc curPos*(L: Lexer): SourcePos {.inline.} =
  SourcePos(offset: L.offset, line: L.line, col: L.col)

proc peek(L: Lexer, delta = 0): char {.inline.} =
  let i = L.offset + delta
  if i < L.src.len: L.src[i] else: '\0'

proc advance(L: var Lexer): char {.inline.} =
  if L.offset >= L.src.len:
    return '\0'
  result = L.src[L.offset]
  inc L.offset
  if result == '\n':
    inc L.line
    L.col = 1
  elif result == '\r':
    if L.offset < L.src.len and L.src[L.offset] == '\n':
      inc L.offset
    inc L.line
    L.col = 1
  else:
    inc L.col

proc isHexDigit(c: char): bool {.inline.} =
  c in {'0'..'9', 'a'..'f', 'A'..'F'}

proc hexVal(c: char): int {.inline.} =
  if c in '0'..'9': ord(c) - ord('0')
  elif c in 'a'..'f': ord(c) - ord('a') + 10
  elif c in 'A'..'F': ord(c) - ord('A') + 10
  else: -1

proc isIdentStartByte(c: char): bool {.inline.} =
  c in {'a'..'z', 'A'..'Z', '_', '$'} or ord(c) >= 0x80

proc isIdentPartByte(c: char): bool {.inline.} =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '$'} or ord(c) >= 0x80

proc isLineTerminatorAt(L: Lexer): bool {.inline.} =
  if L.offset >= L.src.len: return false
  let c = L.src[L.offset]
  if c == '\n' or c == '\r': return true
  # U+2028 (E2 80 A8) and U+2029 (E2 80 A9)
  if c == '\xE2' and L.offset + 2 < L.src.len and L.src[L.offset + 1] == '\x80' and
     (L.src[L.offset + 2] == '\xA8' or L.src[L.offset + 2] == '\xA9'):
    return true
  false

proc advanceLineTerminator(L: var Lexer) =
  let c = L.src[L.offset]
  if c == '\r' or c == '\n':
    discard L.advance()
  elif c == '\xE2' and L.offset + 2 < L.src.len and L.src[L.offset + 1] == '\x80' and
       (L.src[L.offset + 2] == '\xA8' or L.src[L.offset + 2] == '\xA9'):
    L.offset += 3
    inc L.line
    L.col = 1

proc encodeCodePoint(cp: int): string =
  if cp < 0 or cp > 0x10FFFF:
    return "\uFFFD"
  result = Rune(cp).toUTF8()

proc skipWhitespaceAndComments(L: var Lexer): bool =
  ## Returns true if any line terminator was crossed.
  result = false
  while L.offset < L.src.len:
    let c = L.src[L.offset]
    case c
    of ' ', '\t', '\v', '\f':
      discard L.advance()
    of '\n', '\r':
      discard L.advance()
      result = true
    of '\xC2':
      # U+00A0 NBSP
      if L.offset + 1 < L.src.len and L.src[L.offset + 1] == '\xA0':
        L.offset += 2
        inc L.col
      else:
        break
    of '\xEF':
      # U+FEFF BOM / ZWNBSP
      if L.offset + 2 < L.src.len and L.src[L.offset + 1] == '\xBB' and L.src[L.offset + 2] == '\xBF':
        L.offset += 3
        inc L.col
      else:
        break
    of '\xE2':
      if L.offset + 2 < L.src.len and L.src[L.offset + 1] == '\x80' and
         (L.src[L.offset + 2] == '\xA8' or L.src[L.offset + 2] == '\xA9'):
        L.offset += 3
        inc L.line
        L.col = 1
        result = true
      elif L.offset + 2 < L.src.len and L.src[L.offset + 1] == '\x80' and
           ord(L.src[L.offset + 2]) in {0x80..0x8A, 0xAF}:
        L.offset += 3
        inc L.col
      else:
        break
    of '\xE3':
      # U+3000 Ideographic Space
      if L.offset + 2 < L.src.len and L.src[L.offset + 1] == '\x80' and L.src[L.offset + 2] == '\x80':
        L.offset += 3
        inc L.col
      else:
        break
    of '/':
      if L.offset + 1 < L.src.len and L.src[L.offset + 1] == '/':
        L.offset += 2
        L.col += 2
        while L.offset < L.src.len and not L.isLineTerminatorAt():
          discard L.advance()
      elif L.offset + 1 < L.src.len and L.src[L.offset + 1] == '*':
        let startPos = L.curPos()
        L.offset += 2
        L.col += 2
        var closed = false
        while L.offset < L.src.len:
          if L.src[L.offset] == '*' and L.offset + 1 < L.src.len and L.src[L.offset + 1] == '/':
            L.offset += 2
            L.col += 2
            closed = true
            break
          if L.isLineTerminatorAt():
            L.advanceLineTerminator()
            result = true
          else:
            discard L.advance()
        if not closed:
          raise newSyntaxError(L.file, startPos.line, startPos.col, "Unterminated multi-line comment")
      else:
        break
    of '<':
      if L.allowHtmlComment and L.offset + 3 < L.src.len and
         L.src[L.offset + 1] == '!' and L.src[L.offset + 2] == '-' and L.src[L.offset + 3] == '-':
        while L.offset < L.src.len and not L.isLineTerminatorAt():
          discard L.advance()
      else:
        break
    of '-':
      if L.allowHtmlComment and result and L.offset + 2 < L.src.len and
         L.src[L.offset + 1] == '-' and L.src[L.offset + 2] == '>':
        while L.offset < L.src.len and not L.isLineTerminatorAt():
          discard L.advance()
      else:
        break
    else:
      break

proc readUnicodeEscape(L: var Lexer): int =
  ## Assumes `\u` has already been consumed.
  let pos = L.curPos()
  if L.peek() == '{':
    discard L.advance()
    var cp = 0
    var digits = 0
    while L.offset < L.src.len and L.peek() != '}':
      let hv = hexVal(L.peek())
      if hv < 0:
        raise newSyntaxError(L.file, pos.line, pos.col, "Invalid Unicode escape sequence")
      cp = (cp shl 4) or hv
      if cp > 0x10FFFF:
        raise newSyntaxError(L.file, pos.line, pos.col, "Undefined Unicode code-point")
      discard L.advance()
      inc digits
    if digits == 0 or L.peek() != '}':
      raise newSyntaxError(L.file, pos.line, pos.col, "Invalid Unicode escape sequence")
    discard L.advance()
    return cp
  else:
    var cp = 0
    for _ in 0..<4:
      let hv = hexVal(L.peek())
      if hv < 0:
        raise newSyntaxError(L.file, pos.line, pos.col, "Invalid Unicode escape sequence")
      cp = (cp shl 4) or hv
      discard L.advance()
    return cp

proc scanIdentifier(L: var Lexer, startPos: SourcePos, isPrivate = false): Token =
  var val = ""
  var hasEsc = false
  while L.offset < L.src.len:
    let c = L.src[L.offset]
    if isIdentPartByte(c):
      if ord(c) < 0x80:
        val.add(c)
        inc L.offset
        inc L.col
      else:
        # Read one UTF-8 rune. `initLexer` validates the source, but keep a bounds
        # guard here so direct Lexer users cannot trigger an out-of-range slice.
        let byteLen = runeLenAt(L.src, L.offset)
        if byteLen <= 0 or L.offset + byteLen > L.src.len:
          raise newSyntaxError(L.file, startPos.line, startPos.col, "Invalid UTF-8 sequence")
        var r: Rune
        fastRuneAt(L.src, L.offset, r, doInc = false)
        let cp = int(r)
        # Stop on Unicode whitespace / line terminators
        if cp == 0x00A0 or cp == 0xFEFF or cp == 0x2028 or cp == 0x2029 or cp == 0x3000 or
           (cp >= 0x2000 and cp <= 0x200A) or cp == 0x202F:
          break
        val.add(L.src[L.offset ..< L.offset + byteLen])
        L.offset += byteLen
        inc L.col
    elif c == '\\' and L.peek(1) == 'u':
      hasEsc = true
      L.offset += 2
      L.col += 2
      let cp = L.readUnicodeEscape()
      val.add(encodeCodePoint(cp))
    else:
      break

  if val.len == 0:
    raise newSyntaxError(L.file, startPos.line, startPos.col, "Invalid identifier")

  result = Token(
    val: val,
    pos: startPos,
    endPos: L.curPos(),
    hasEscape: hasEsc
  )
  if isPrivate:
    result.kind = tkPrivateIdent
  elif hasEsc:
    result.kind = tkIdent
  else:
    result.kind = lookupKeyword(val)

proc scanNumber(L: var Lexer, startPos: SourcePos): Token =
  let startOff = L.offset
  var isBigInt = false
  var isFloat = false
  var val = ""

  if L.peek() == '0' and L.offset + 1 < L.src.len:
    let next = L.peek(1)
    if next in {'x', 'X'}:
      val.add("0x")
      L.offset += 2
      L.col += 2
      var digits = 0
      while L.offset < L.src.len:
        let c = L.peek()
        if isHexDigit(c):
          val.add(c)
          discard L.advance()
          inc digits
        elif c == '_' and digits > 0 and isHexDigit(L.peek(1)):
          discard L.advance()
        else:
          break
      if digits == 0:
        raise newSyntaxError(L.file, startPos.line, startPos.col, "Invalid hex number literal")
      if L.peek() == 'n':
        discard L.advance()
        isBigInt = true
      return Token(
        kind: if isBigInt: tkBigInt else: tkNumber,
        val: val,
        raw: L.src[startOff ..< L.offset],
        pos: startPos,
        endPos: L.curPos()
      )
    elif next in {'b', 'B'}:
      val.add("0b")
      L.offset += 2
      L.col += 2
      var digits = 0
      while L.offset < L.src.len:
        let c = L.peek()
        if c in {'0', '1'}:
          val.add(c)
          discard L.advance()
          inc digits
        elif c == '_' and digits > 0 and L.peek(1) in {'0', '1'}:
          discard L.advance()
        else:
          break
      if digits == 0:
        raise newSyntaxError(L.file, startPos.line, startPos.col, "Invalid binary number literal")
      if L.peek() == 'n':
        discard L.advance()
        isBigInt = true
      return Token(
        kind: if isBigInt: tkBigInt else: tkNumber,
        val: val,
        raw: L.src[startOff ..< L.offset],
        pos: startPos,
        endPos: L.curPos()
      )
    elif next in {'o', 'O'}:
      val.add("0o")
      L.offset += 2
      L.col += 2
      var digits = 0
      while L.offset < L.src.len:
        let c = L.peek()
        if c in {'0'..'7'}:
          val.add(c)
          discard L.advance()
          inc digits
        elif c == '_' and digits > 0 and L.peek(1) in {'0'..'7'}:
          discard L.advance()
        else:
          break
      if digits == 0:
        raise newSyntaxError(L.file, startPos.line, startPos.col, "Invalid octal number literal")
      if L.peek() == 'n':
        discard L.advance()
        isBigInt = true
      return Token(
        kind: if isBigInt: tkBigInt else: tkNumber,
        val: val,
        raw: L.src[startOff ..< L.offset],
        pos: startPos,
        endPos: L.curPos()
      )

  # Decimal integer or float
  while L.offset < L.src.len:
    let c = L.peek()
    if c in {'0'..'9'}:
      val.add(c)
      discard L.advance()
    elif c == '_' and val.len > 0 and L.peek(1) in {'0'..'9'}:
      discard L.advance()
    else:
      break

  if L.peek() == '.':
    isFloat = true
    val.add('.')
    discard L.advance()
    while L.offset < L.src.len:
      let c = L.peek()
      if c in {'0'..'9'}:
        val.add(c)
        discard L.advance()
      elif c == '_' and L.peek(1) in {'0'..'9'}:
        discard L.advance()
      else:
        break

  if L.peek() in {'e', 'E'}:
    isFloat = true
    val.add('e')
    discard L.advance()
    if L.peek() in {'+', '-'}:
      val.add(L.advance())
    var expDigits = 0
    while L.offset < L.src.len:
      let c = L.peek()
      if c in {'0'..'9'}:
        val.add(c)
        discard L.advance()
        inc expDigits
      elif c == '_' and expDigits > 0 and L.peek(1) in {'0'..'9'}:
        discard L.advance()
      else:
        break
    if expDigits == 0:
      raise newSyntaxError(L.file, startPos.line, startPos.col, "Invalid exponent in number literal")

  if not isFloat and L.peek() == 'n':
    discard L.advance()
    isBigInt = true

  result = Token(
    kind: if isBigInt: tkBigInt else: tkNumber,
    val: val,
    raw: L.src[startOff ..< L.offset],
    pos: startPos,
    endPos: L.curPos()
  )

proc readEscapeChar(L: var Lexer, isTemplate: bool): string =
  ## Assumes leading `\` has been consumed.
  let pos = L.curPos()
  if L.offset >= L.src.len:
    raise newSyntaxError(L.file, pos.line, pos.col, "Unterminated escape sequence")
  let c = L.peek()
  case c
  of '\n', '\r':
    discard L.advance()
    return ""
  of '\xE2':
    if L.isLineTerminatorAt():
      L.advanceLineTerminator()
      return ""
    discard L.advance()
    return $c
  of 'n':
    discard L.advance()
    return "\n"
  of 'r':
    discard L.advance()
    return "\r"
  of 't':
    discard L.advance()
    return "\t"
  of 'b':
    discard L.advance()
    return "\b"
  of 'f':
    discard L.advance()
    return "\f"
  of 'v':
    discard L.advance()
    return "\v"
  of '\\':
    discard L.advance()
    return "\\"
  of '\'':
    discard L.advance()
    return "'"
  of '"':
    discard L.advance()
    return "\""
  of '`':
    discard L.advance()
    return "`"
  of '$':
    discard L.advance()
    return "$"
  of '0':
    discard L.advance()
    if L.peek() in {'0'..'7'} and not isTemplate:
      # Legacy octal escape
      var code = 0
      while L.peek() in {'0'..'7'} and code * 8 + (ord(L.peek()) - ord('0')) <= 255:
        code = code * 8 + (ord(L.advance()) - ord('0'))
      return encodeCodePoint(code)
    return "\0"
  of '1'..'7':
    if not isTemplate:
      var code = ord(L.advance()) - ord('0')
      for _ in 0..<2:
        if L.peek() in {'0'..'7'} and code * 8 + (ord(L.peek()) - ord('0')) <= 255:
          code = code * 8 + (ord(L.advance()) - ord('0'))
        else:
          break
      return encodeCodePoint(code)
    else:
      return $L.advance()
  of 'x':
    discard L.advance()
    let h1 = hexVal(L.peek())
    let h2 = hexVal(L.peek(1))
    if h1 < 0 or h2 < 0:
      raise newSyntaxError(L.file, pos.line, pos.col, "Invalid hexadecimal escape sequence")
    discard L.advance()
    discard L.advance()
    return encodeCodePoint((h1 shl 4) or h2)
  of 'u':
    discard L.advance()
    let cp = L.readUnicodeEscape()
    # Check for UTF-16 surrogate pair \uD800..\uDBFF followed by \uDC00..\uDFFF
    if cp >= 0xD800 and cp <= 0xDBFF and L.peek() == '\\' and L.peek(1) == 'u':
      let saved = L.saveState()
      L.offset += 2
      L.col += 2
      if L.peek() != '{':
        var ok = true
        var low = 0
        for _ in 0..<4:
          let hv = hexVal(L.peek())
          if hv < 0:
            ok = false
            break
          low = (low shl 4) or hv
          discard L.advance()
        if ok and low >= 0xDC00 and low <= 0xDFFF:
          let combined = 0x10000 + ((cp - 0xD800) shl 10) + (low - 0xDC00)
          return encodeCodePoint(combined)
      L.restoreState(saved)
    return encodeCodePoint(cp)
  else:
    return $L.advance()

proc scanString(L: var Lexer, startPos: SourcePos): Token =
  let quote = L.advance()
  var val = ""
  var hasEsc = false
  let startOff = startPos.offset
  while L.offset < L.src.len:
    let c = L.peek()
    if c == quote:
      discard L.advance()
      return Token(
        kind: tkString,
        val: val,
        raw: L.src[startOff ..< L.offset],
        pos: startPos,
        endPos: L.curPos(),
        hasEscape: hasEsc
      )
    elif c == '\n' or c == '\r':
      raise newSyntaxError(L.file, startPos.line, startPos.col, "Unterminated string literal")
    elif c == '\\':
      hasEsc = true
      discard L.advance()
      val.add(L.readEscapeChar(isTemplate = false))
    else:
      val.add(L.advance())
  raise newSyntaxError(L.file, startPos.line, startPos.col, "Unterminated string literal")

proc scanTemplatePart(L: var Lexer, startPos: SourcePos, isHead: bool): Token =
  var cooked = ""
  var raw = ""
  while L.offset < L.src.len:
    let c = L.peek()
    if c == '`':
      discard L.advance()
      return Token(
        kind: if isHead: tkTemplateNoSub else: tkTemplateTail,
        val: cooked,
        raw: raw,
        pos: startPos,
        endPos: L.curPos()
      )
    elif c == '$' and L.peek(1) == '{':
      discard L.advance()
      discard L.advance()
      return Token(
        kind: if isHead: tkTemplateHead else: tkTemplateMid,
        val: cooked,
        raw: raw,
        pos: startPos,
        endPos: L.curPos()
      )
    elif c == '\\':
      let escStart = L.offset
      discard L.advance()
      if L.peek() == '\r':
        discard L.advance()
        raw.add("\\\n")
      else:
        let ch = L.readEscapeChar(isTemplate = true)
        cooked.add(ch)
        raw.add(L.src[escStart ..< L.offset].replace("\r\n", "\n").replace("\r", "\n"))
    elif c == '\r':
      discard L.advance()
      cooked.add('\n')
      raw.add('\n')
    else:
      let ch = L.advance()
      cooked.add(ch)
      raw.add(ch)
  raise newSyntaxError(L.file, startPos.line, startPos.col, "Unterminated template literal")

proc scanTemplateTail*(L: var Lexer): Token =
  ## Called by parser after matching the `}` of `${expr}` in a template literal.
  let startPos = L.curPos()
  scanTemplatePart(L, startPos, isHead = false)

proc scanRegex*(L: var Lexer, startToken: Token): Token =
  ## Re-scans starting from a `/` or `/=` token as a RegExp literal.
  L.offset = startToken.pos.offset
  L.line = startToken.pos.line
  L.col = startToken.pos.col
  let startPos = startToken.pos
  discard L.advance() # consume '/'

  var pattern = ""
  var inClass = false
  var closed = false
  while L.offset < L.src.len:
    let c = L.peek()
    if c == '\n' or c == '\r' or L.isLineTerminatorAt():
      raise newSyntaxError(L.file, startPos.line, startPos.col, "Unterminated regular expression literal")
    elif c == '\\':
      pattern.add(L.advance())
      if L.offset >= L.src.len or L.peek() == '\n' or L.peek() == '\r':
        raise newSyntaxError(L.file, startPos.line, startPos.col, "Unterminated regular expression literal")
      pattern.add(L.advance())
    elif c == '[':
      inClass = true
      pattern.add(L.advance())
    elif c == ']':
      inClass = false
      pattern.add(L.advance())
    elif c == '/' and not inClass:
      discard L.advance()
      closed = true
      break
    else:
      pattern.add(L.advance())

  if not closed:
    raise newSyntaxError(L.file, startPos.line, startPos.col, "Unterminated regular expression literal")

  var flags = ""
  while L.offset < L.src.len and isIdentPartByte(L.peek()):
    flags.add(L.advance())

  result = Token(
    kind: tkRegex,
    val: pattern,
    flags: flags,
    raw: L.src[startPos.offset ..< L.offset],
    pos: startPos,
    endPos: L.curPos(),
    lineBefore: startToken.lineBefore
  )

proc nextToken*(L: var Lexer): Token =
  let lineBefore = L.skipWhitespaceAndComments()
  let startPos = L.curPos()
  if L.offset >= L.src.len:
    return Token(kind: tkEof, pos: startPos, endPos: startPos, lineBefore: lineBefore)

  let c = L.peek()
  if isIdentStartByte(c) or (c == '\\' and L.peek(1) == 'u'):
    result = L.scanIdentifier(startPos)
    result.lineBefore = lineBefore
    return

  if c in {'0'..'9'} or (c == '.' and L.peek(1) in {'0'..'9'}):
    result = L.scanNumber(startPos)
    result.lineBefore = lineBefore
    return

  if c == '"' or c == '\'':
    result = L.scanString(startPos)
    result.lineBefore = lineBefore
    return

  if c == '`':
    discard L.advance()
    result = L.scanTemplatePart(startPos, isHead = true)
    result.lineBefore = lineBefore
    return

  if c == '#':
    discard L.advance()
    result = L.scanIdentifier(startPos, isPrivate = true)
    result.lineBefore = lineBefore
    return

  var kind = tkInvalid
  discard L.advance()
  case c
  of '(': kind = tkLParen
  of ')': kind = tkRParen
  of '{': kind = tkLBrace
  of '}': kind = tkRBrace
  of '[': kind = tkLBracket
  of ']': kind = tkRBracket
  of ';': kind = tkSemicolon
  of ',': kind = tkComma
  of ':': kind = tkColon
  of '~': kind = tkBitNot
  of '.':
    if L.peek() == '.' and L.peek(1) == '.':
      discard L.advance()
      discard L.advance()
      kind = tkEllipsis
    else:
      kind = tkDot
  of '?':
    if L.peek() == '.' and L.peek(1) notin {'0'..'9'}:
      discard L.advance()
      kind = tkQuestionDot
    elif L.peek() == '?':
      discard L.advance()
      if L.peek() == '=':
        discard L.advance()
        kind = tkNullishAssign
      else:
        kind = tkNullish
    else:
      kind = tkQuestion
  of '+':
    if L.peek() == '+':
      discard L.advance()
      kind = tkPlusPlus
    elif L.peek() == '=':
      discard L.advance()
      kind = tkPlusAssign
    else:
      kind = tkPlus
  of '-':
    if L.peek() == '-':
      discard L.advance()
      kind = tkMinusMinus
    elif L.peek() == '=':
      discard L.advance()
      kind = tkMinusAssign
    else:
      kind = tkMinus
  of '*':
    if L.peek() == '*':
      discard L.advance()
      if L.peek() == '=':
        discard L.advance()
        kind = tkStarStarAssign
      else:
        kind = tkStarStar
    elif L.peek() == '=':
      discard L.advance()
      kind = tkStarAssign
    else:
      kind = tkStar
  of '/':
    if L.peek() == '=':
      discard L.advance()
      kind = tkSlashAssign
    else:
      kind = tkSlash
  of '%':
    if L.peek() == '=':
      discard L.advance()
      kind = tkPercentAssign
    else:
      kind = tkPercent
  of '=':
    if L.peek() == '=':
      discard L.advance()
      if L.peek() == '=':
        discard L.advance()
        kind = tkEqEqEq
      else:
        kind = tkEqEq
    elif L.peek() == '>':
      discard L.advance()
      kind = tkArrow
    else:
      kind = tkAssign
  of '!':
    if L.peek() == '=':
      discard L.advance()
      if L.peek() == '=':
        discard L.advance()
        kind = tkBangEqEq
      else:
        kind = tkBangEq
    else:
      kind = tkBang
  of '<':
    if L.peek() == '<':
      discard L.advance()
      if L.peek() == '=':
        discard L.advance()
        kind = tkShlAssign
      else:
        kind = tkShl
    elif L.peek() == '=':
      discard L.advance()
      kind = tkLe
    else:
      kind = tkLt
  of '>':
    if L.peek() == '>':
      discard L.advance()
      if L.peek() == '>':
        discard L.advance()
        if L.peek() == '=':
          discard L.advance()
          kind = tkUShrAssign
        else:
          kind = tkUShr
      elif L.peek() == '=':
        discard L.advance()
        kind = tkShrAssign
      else:
        kind = tkShr
    elif L.peek() == '=':
      discard L.advance()
      kind = tkGe
    else:
      kind = tkGt
  of '&':
    if L.peek() == '&':
      discard L.advance()
      if L.peek() == '=':
        discard L.advance()
        kind = tkAndAndAssign
      else:
        kind = tkAndAnd
    elif L.peek() == '=':
      discard L.advance()
      kind = tkBitAndAssign
    else:
      kind = tkBitAnd
  of '|':
    if L.peek() == '|':
      discard L.advance()
      if L.peek() == '=':
        discard L.advance()
        kind = tkOrOrAssign
      else:
        kind = tkOrOr
    elif L.peek() == '=':
      discard L.advance()
      kind = tkBitOrAssign
    else:
      kind = tkBitOr
  of '^':
    if L.peek() == '=':
      discard L.advance()
      kind = tkBitXorAssign
    else:
      kind = tkBitXor
  else:
    raise newSyntaxError(L.file, startPos.line, startPos.col, "Unexpected character '" & $c & "'")

  result = Token(
    kind: kind,
    raw: L.src[startPos.offset ..< L.offset],
    pos: startPos,
    endPos: L.curPos(),
    lineBefore: lineBefore
  )
