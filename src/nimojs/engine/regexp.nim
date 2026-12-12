## Pure-Nim JavaScript RegExp engine (ECMAScript flags g, i, m, s, u, y, d, v).

import std/[strutils, tables]

type
  ReNodeKind = enum
    rnEmpty
    rnSeq
    rnAlt
    rnLiteral      # single char
    rnDot          # .
    rnCharClass    # [...] or \d \w \s etc.
    rnAnchorStart  # ^
    rnAnchorEnd    # $
    rnWordBound    # \b / \B
    rnGroup        # (...) / (?:...) / (?<name>...)
    rnQuant        # *, +, ?, {m,n} (greedy / lazy)
    rnBackRef      # \1, \k<name>
    rnLookAhead    # (?=...) / (?!...)
    rnLookBehind   # (?<=...) / (?<!...)

  CharRange = object
    lo: int
    hi: int

  ReNode = ref object
    kind: ReNodeKind
    ch: int
    negated: bool
    ranges: seq[CharRange]
    children: seq[ReNode]
    child: ReNode
    groupIdx: int          # 0 for non-capturing, >= 1 for capturing
    groupName: string
    minRep: int
    maxRep: int            # -1 = infinity
    greedy: bool

  CompiledRegExp* = ref object
    pattern*: string
    flags*: string
    global*: bool
    ignoreCase*: bool
    multiline*: bool
    dotAll*: bool
    unicode*: bool
    sticky*: bool
    hasIndices*: bool
    groupCount*: int
    groupNames*: Table[string, int]
    root: ReNode

  ReMatch* = object
    matched*: bool
    startIdx*: int
    endIdx*: int
    groups*: seq[tuple[matched: bool, startIdx, endIdx: int]]
    namedGroups*: Table[string, tuple[matched: bool, startIdx, endIdx: int]]

proc isWordChar(c: char): bool {.inline.} =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}

proc isSpaceChar(c: char): bool {.inline.} =
  c in {' ', '\t', '\n', '\r', '\f', '\v'}

proc isLineTerm(c: char): bool {.inline.} =
  c == '\n' or c == '\r'

proc toLowerAsciiInt(c: int): int {.inline.} =
  if c >= ord('A') and c <= ord('Z'): c + 32 else: c

type
  ReParser = object
    pat: string
    pos: int
    groupCount: int
    groupNames: Table[string, int]

proc peek(p: ReParser, d = 0): char {.inline.} =
  let i = p.pos + d
  if i < p.pat.len: p.pat[i] else: '\0'

proc adv(p: var ReParser): char {.inline.} =
  if p.pos < p.pat.len:
    result = p.pat[p.pos]
    inc p.pos
  else:
    return '\0'

proc parseAlt(p: var ReParser): ReNode

proc addEscapeRanges(c: char, ranges: var seq[CharRange], negateClass: var bool): bool =
  case c
  of 'd':
    ranges.add(CharRange(lo: ord('0'), hi: ord('9')))
    return true
  of 'D':
    ranges.add(CharRange(lo: 0, hi: ord('0') - 1))
    ranges.add(CharRange(lo: ord('9') + 1, hi: 0x10FFFF))
    return true
  of 'w':
    ranges.add(CharRange(lo: ord('a'), hi: ord('z')))
    ranges.add(CharRange(lo: ord('A'), hi: ord('Z')))
    ranges.add(CharRange(lo: ord('0'), hi: ord('9')))
    ranges.add(CharRange(lo: ord('_'), hi: ord('_')))
    return true
  of 'W':
    negateClass = true
    ranges.add(CharRange(lo: ord('a'), hi: ord('z')))
    ranges.add(CharRange(lo: ord('A'), hi: ord('Z')))
    ranges.add(CharRange(lo: ord('0'), hi: ord('9')))
    ranges.add(CharRange(lo: ord('_'), hi: ord('_')))
    return true
  of 's':
    for ch in [' ', '\t', '\n', '\r', '\f', '\v']:
      ranges.add(CharRange(lo: ord(ch), hi: ord(ch)))
    return true
  of 'S':
    negateClass = true
    for ch in [' ', '\t', '\n', '\r', '\f', '\v']:
      ranges.add(CharRange(lo: ord(ch), hi: ord(ch)))
    return true
  else:
    return false

proc parseEscapedChar(p: var ReParser): int =
  let c = p.adv()
  case c
  of 'n': ord('\n')
  of 'r': ord('\r')
  of 't': ord('\t')
  of 'f': ord('\f')
  of 'v': ord('\v')
  of '0': 0
  of 'x':
    if p.pos + 2 <= p.pat.len:
      try:
        let v = parseHexInt(p.pat[p.pos ..< p.pos + 2])
        p.pos += 2
        return v
      except ValueError: discard
    ord('x')
  of 'u':
    if p.peek() == '{':
      discard p.adv()
      var hex = ""
      while p.pos < p.pat.len and p.peek() != '}':
        hex.add(p.adv())
      if p.peek() == '}': discard p.adv()
      try: return parseHexInt(hex)
      except ValueError: return ord('u')
    elif p.pos + 4 <= p.pat.len:
      try:
        let v = parseHexInt(p.pat[p.pos ..< p.pos + 4])
        p.pos += 4
        return v
      except ValueError: discard
    ord('u')
  else:
    ord(c)

proc parseCharClass(p: var ReParser): ReNode =
  discard p.adv() # '['
  var negated = false
  if p.peek() == '^':
    negated = true
    discard p.adv()
  var ranges: seq[CharRange] = @[]
  while p.pos < p.pat.len and p.peek() != ']':
    var lo = 0
    if p.peek() == '\\':
      discard p.adv()
      let ec = p.peek()
      if ec in {'d', 'D', 'w', 's'}:
        discard p.adv()
        var dummy = false
        discard addEscapeRanges(ec, ranges, dummy)
        continue
      lo = p.parseEscapedChar()
    else:
      lo = ord(p.adv())

    if p.peek() == '-' and p.peek(1) != ']' and p.pos + 1 < p.pat.len:
      discard p.adv() # '-'
      var hi = 0
      if p.peek() == '\\':
        discard p.adv()
        hi = p.parseEscapedChar()
      else:
        hi = ord(p.adv())
      ranges.add(CharRange(lo: lo, hi: hi))
    else:
      ranges.add(CharRange(lo: lo, hi: lo))
  if p.peek() == ']':
    discard p.adv()
  ReNode(kind: rnCharClass, negated: negated, ranges: ranges)

proc parseAtom(p: var ReParser): ReNode =
  let c = p.peek()
  case c
  of '^':
    discard p.adv()
    return ReNode(kind: rnAnchorStart)
  of '$':
    discard p.adv()
    return ReNode(kind: rnAnchorEnd)
  of '.':
    discard p.adv()
    return ReNode(kind: rnDot)
  of '[':
    return p.parseCharClass()
  of '(':
    discard p.adv()
    if p.peek() == '?':
      discard p.adv()
      let q = p.peek()
      if q == ':':
        discard p.adv()
        let inner = p.parseAlt()
        if p.peek() == ')': discard p.adv()
        return ReNode(kind: rnGroup, groupIdx: 0, child: inner)
      elif q == '=' or q == '!':
        discard p.adv()
        let inner = p.parseAlt()
        if p.peek() == ')': discard p.adv()
        return ReNode(kind: rnLookAhead, negated: (q == '!'), child: inner)
      elif q == '<' and (p.peek(1) == '=' or p.peek(1) == '!'):
        discard p.adv()
        let neg = (p.adv() == '!')
        let inner = p.parseAlt()
        if p.peek() == ')': discard p.adv()
        return ReNode(kind: rnLookBehind, negated: neg, child: inner)
      elif q == '<':
        discard p.adv()
        var gname = ""
        while p.pos < p.pat.len and p.peek() != '>':
          gname.add(p.adv())
        if p.peek() == '>': discard p.adv()
        inc p.groupCount
        let idx = p.groupCount
        p.groupNames[gname] = idx
        let inner = p.parseAlt()
        if p.peek() == ')': discard p.adv()
        return ReNode(kind: rnGroup, groupIdx: idx, groupName: gname, child: inner)
    inc p.groupCount
    let idx = p.groupCount
    let inner = p.parseAlt()
    if p.peek() == ')': discard p.adv()
    return ReNode(kind: rnGroup, groupIdx: idx, child: inner)
  of '\\':
    discard p.adv()
    let ec = p.peek()
    if ec == 'b' or ec == 'B':
      discard p.adv()
      return ReNode(kind: rnWordBound, negated: (ec == 'B'))
    if ec in {'d', 'D', 'w', 'W', 's', 'S'}:
      discard p.adv()
      var ranges: seq[CharRange] = @[]
      var neg = false
      discard addEscapeRanges(ec, ranges, neg)
      return ReNode(kind: rnCharClass, negated: neg, ranges: ranges)
    if ec in {'1'..'9'}:
      var num = 0
      while p.peek() in {'0'..'9'}:
        num = num * 10 + (ord(p.adv()) - ord('0'))
      return ReNode(kind: rnBackRef, groupIdx: num)
    if ec == 'k' and p.peek(1) == '<':
      discard p.adv()
      discard p.adv()
      var gname = ""
      while p.pos < p.pat.len and p.peek() != '>':
        gname.add(p.adv())
      if p.peek() == '>': discard p.adv()
      return ReNode(kind: rnBackRef, groupName: gname)
    let ch = p.parseEscapedChar()
    return ReNode(kind: rnLiteral, ch: ch)
  else:
    return ReNode(kind: rnLiteral, ch: ord(p.adv()))

proc parseQuantified(p: var ReParser): ReNode =
  result = p.parseAtom()
  if result.kind in {rnAnchorStart, rnAnchorEnd, rnWordBound}:
    return
  let c = p.peek()
  var minR = 0
  var maxR = 0
  var hasQuant = false
  case c
  of '*':
    discard p.adv(); minR = 0; maxR = -1; hasQuant = true
  of '+':
    discard p.adv(); minR = 1; maxR = -1; hasQuant = true
  of '?':
    discard p.adv(); minR = 0; maxR = 1; hasQuant = true
  of '{':
    let saved = p.pos
    discard p.adv()
    var numStr = ""
    while p.peek() in {'0'..'9'}: numStr.add(p.adv())
    if numStr.len > 0:
      minR = parseInt(numStr)
      if p.peek() == '}':
        discard p.adv()
        maxR = minR
        hasQuant = true
      elif p.peek() == ',':
        discard p.adv()
        var maxStr = ""
        while p.peek() in {'0'..'9'}: maxStr.add(p.adv())
        if p.peek() == '}':
          discard p.adv()
          maxR = if maxStr.len > 0: parseInt(maxStr) else: -1
          hasQuant = true
    if not hasQuant:
      p.pos = saved
  else:
    discard
  if hasQuant:
    var greedy = true
    if p.peek() == '?':
      discard p.adv()
      greedy = false
    result = ReNode(kind: rnQuant, child: result, minRep: minR, maxRep: maxR, greedy: greedy)

proc parseSeq(p: var ReParser): ReNode =
  var items: seq[ReNode] = @[]
  while p.pos < p.pat.len and p.peek() notin {'|', ')'}:
    items.add(p.parseQuantified())
  if items.len == 0: return ReNode(kind: rnEmpty)
  if items.len == 1: return items[0]
  ReNode(kind: rnSeq, children: items)

proc parseAlt(p: var ReParser): ReNode =
  var branches: seq[ReNode] = @[p.parseSeq()]
  while p.peek() == '|':
    discard p.adv()
    branches.add(p.parseSeq())
  if branches.len == 1: return branches[0]
  ReNode(kind: rnAlt, children: branches)

proc compileRegExp*(pattern, flags: string): CompiledRegExp =
  result = CompiledRegExp(pattern: pattern, flags: flags)
  for f in flags:
    case f
    of 'g': result.global = true
    of 'i': result.ignoreCase = true
    of 'm': result.multiline = true
    of 's': result.dotAll = true
    of 'u': result.unicode = true
    of 'y': result.sticky = true
    of 'd': result.hasIndices = true
    of 'v': result.unicode = true
    else:
      raise newException(ValueError, "Invalid regular expression flags: " & flags)
  var parser = ReParser(pat: pattern, pos: 0, groupCount: 0)
  result.root = parser.parseAlt()
  result.groupCount = parser.groupCount
  result.groupNames = parser.groupNames

# Backtracking matcher with continuation stack (supports full JS semantics)
type
  MatchState = ref object
    text: string
    re: CompiledRegExp
    captures: seq[tuple[matched: bool, startIdx, endIdx: int]]
    steps: int

const MaxReSteps = 500_000

proc charMatches(re: CompiledRegExp, a, b: int): bool {.inline.} =
  if a == b: return true
  if re.ignoreCase:
    return toLowerAsciiInt(a) == toLowerAsciiInt(b)
  false

proc classMatches(re: CompiledRegExp, node: ReNode, ch: int): bool =
  let c = if re.ignoreCase: toLowerAsciiInt(ch) else: ch
  var found = false
  for r in node.ranges:
    if re.ignoreCase:
      let lo = toLowerAsciiInt(r.lo)
      let hi = toLowerAsciiInt(r.hi)
      if (c >= lo and c <= hi) or (ch >= r.lo and ch <= r.hi):
        found = true
        break
    else:
      if ch >= r.lo and ch <= r.hi:
        found = true
        break
  if node.negated: not found else: found

type
  Cont = proc(pos: int): int {.closure.}

proc matchNode(st: MatchState, node: ReNode, pos: int, cont: Cont): int

proc matchSeq(st: MatchState, children: seq[ReNode], idx: int, pos: int, cont: Cont): int =
  if idx >= children.len:
    return cont(pos)
  let nextIdx = idx + 1
  st.matchNode(children[idx], pos, proc(p2: int): int =
    st.matchSeq(children, nextIdx, p2, cont)
  )

proc matchQuant(st: MatchState, node: ReNode, count: int, pos: int, cont: Cont): int =
  inc st.steps
  if st.steps > MaxReSteps: return -1
  if count < node.minRep:
    return st.matchNode(node.child, pos, proc(p2: int): int =
      st.matchQuant(node, count + 1, p2, cont)
    )
  if node.maxRep >= 0 and count >= node.maxRep:
    return cont(pos)
  if node.greedy:
    let saved = st.captures
    let r = st.matchNode(node.child, pos, proc(p2: int): int =
      if p2 == pos: return cont(p2) # prevent infinite zero-width loop
      st.matchQuant(node, count + 1, p2, cont)
    )
    if r >= 0: return r
    st.captures = saved
    return cont(pos)
  else:
    let saved = st.captures
    let r = cont(pos)
    if r >= 0: return r
    st.captures = saved
    return st.matchNode(node.child, pos, proc(p2: int): int =
      if p2 == pos: return -1
      st.matchQuant(node, count + 1, p2, cont)
    )

proc matchNode(st: MatchState, node: ReNode, pos: int, cont: Cont): int =
  inc st.steps
  if st.steps > MaxReSteps: return -1
  case node.kind
  of rnEmpty:
    return cont(pos)
  of rnSeq:
    return st.matchSeq(node.children, 0, pos, cont)
  of rnAlt:
    for br in node.children:
      let saved = st.captures
      let r = st.matchNode(br, pos, cont)
      if r >= 0: return r
      st.captures = saved
    return -1
  of rnLiteral:
    if pos < st.text.len and charMatches(st.re, ord(st.text[pos]), node.ch):
      return cont(pos + 1)
    return -1
  of rnDot:
    if pos < st.text.len and (st.re.dotAll or not isLineTerm(st.text[pos])):
      return cont(pos + 1)
    return -1
  of rnCharClass:
    if pos < st.text.len and classMatches(st.re, node, ord(st.text[pos])):
      return cont(pos + 1)
    return -1
  of rnAnchorStart:
    if pos == 0 or (st.re.multiline and pos > 0 and isLineTerm(st.text[pos - 1])):
      return cont(pos)
    return -1
  of rnAnchorEnd:
    if pos == st.text.len or (st.re.multiline and pos < st.text.len and isLineTerm(st.text[pos])):
      return cont(pos)
    return -1
  of rnWordBound:
    let before = pos > 0 and isWordChar(st.text[pos - 1])
    let after = pos < st.text.len and isWordChar(st.text[pos])
    let isBound = before != after
    if (if node.negated: not isBound else: isBound):
      return cont(pos)
    return -1
  of rnGroup:
    if node.groupIdx == 0:
      return st.matchNode(node.child, pos, cont)
    let gidx = node.groupIdx - 1
    let oldCap = st.captures[gidx]
    let r = st.matchNode(node.child, pos, proc(p2: int): int =
      st.captures[gidx] = (true, pos, p2)
      cont(p2)
    )
    if r < 0:
      st.captures[gidx] = oldCap
    return r
  of rnQuant:
    return st.matchQuant(node, 0, pos, cont)
  of rnBackRef:
    var gidx = node.groupIdx - 1
    if node.groupName.len > 0 and node.groupName in st.re.groupNames:
      gidx = st.re.groupNames[node.groupName] - 1
    if gidx < 0 or gidx >= st.captures.len or not st.captures[gidx].matched:
      return cont(pos)
    let cap = st.captures[gidx]
    let subLen = cap.endIdx - cap.startIdx
    if pos + subLen > st.text.len: return -1
    for i in 0..<subLen:
      if not charMatches(st.re, ord(st.text[pos + i]), ord(st.text[cap.startIdx + i])):
        return -1
    return cont(pos + subLen)
  of rnLookAhead:
    let saved = st.captures
    let r = st.matchNode(node.child, pos, proc(p2: int): int = p2)
    if node.negated:
      st.captures = saved
      if r < 0: return cont(pos)
      return -1
    else:
      if r >= 0: return cont(pos)
      st.captures = saved
      return -1
  of rnLookBehind:
    let saved = st.captures
    var found = false
    for startP in countdown(pos, 0):
      let r = st.matchNode(node.child, startP, proc(p2: int): int =
        if p2 == pos: pos else: -1
      )
      if r == pos:
        found = true
        break
      st.captures = saved
    if node.negated:
      st.captures = saved
      if not found: return cont(pos)
      return -1
    else:
      if found: return cont(pos)
      st.captures = saved
      return -1

proc execRegExp*(re: CompiledRegExp, text: string, startIndex = 0): ReMatch =
  let start = max(0, startIndex)
  if start > text.len:
    return ReMatch(matched: false)
  let maxStart = if re.sticky: start else: text.len
  for pos in start..maxStart:
    let st = MatchState(
      text: text,
      re: re,
      captures: newSeq[tuple[matched: bool, startIdx, endIdx: int]](re.groupCount),
      steps: 0
    )
    let endP = st.matchNode(re.root, pos, proc(p2: int): int = p2)
    if endP >= 0:
      result.matched = true
      result.startIdx = pos
      result.endIdx = endP
      result.groups = st.captures
      for name, gidx in re.groupNames:
        if gidx - 1 >= 0 and gidx - 1 < st.captures.len:
          result.namedGroups[name] = st.captures[gidx - 1]
      return result
  ReMatch(matched: false)
