## Pure-Nim arbitrary-precision signed BigInt for JavaScript BigInt support.

import std/[strutils, algorithm]

type
  BigInt* = object
    neg*: bool
    limbs*: seq[uint32] # base 2^32, little-endian (limbs[0] is least significant)

const
  Base = 0x1_0000_0000'u64

proc normalize(a: var BigInt) =
  while a.limbs.len > 0 and a.limbs[^1] == 0'u32:
    discard a.limbs.pop()
  if a.limbs.len == 0:
    a.neg = false

proc isZero*(a: BigInt): bool {.inline.} =
  a.limbs.len == 0

proc bigZero*(): BigInt = BigInt(neg: false, limbs: @[])

proc bigFromInt64*(v: int64): BigInt =
  if v == 0: return bigZero()
  var neg = v < 0
  var mag: uint64 =
    if v == low(int64): 0x8000_0000_0000_0000'u64
    elif neg: uint64(-v)
    else: uint64(v)
  result.neg = neg
  while mag > 0:
    result.limbs.add(uint32(mag and 0xFFFF_FFFF'u64))
    mag = mag shr 32

proc bigFromUInt64*(v: uint64): BigInt =
  if v == 0: return bigZero()
  var mag = v
  while mag > 0:
    result.limbs.add(uint32(mag and 0xFFFF_FFFF'u64))
    mag = mag shr 32

proc cmpAbs*(a, b: BigInt): int =
  if a.limbs.len != b.limbs.len:
    return if a.limbs.len < b.limbs.len: -1 else: 1
  for i in countdown(a.limbs.high, 0):
    if a.limbs[i] != b.limbs[i]:
      return if a.limbs[i] < b.limbs[i]: -1 else: 1
  0

proc cmp*(a, b: BigInt): int =
  if a.isZero() and b.isZero(): return 0
  if a.neg != b.neg:
    return if a.neg: -1 else: 1
  let c = cmpAbs(a, b)
  if a.neg: -c else: c

proc `==`*(a, b: BigInt): bool = cmp(a, b) == 0
proc `<`*(a, b: BigInt): bool = cmp(a, b) < 0
proc `<=`*(a, b: BigInt): bool = cmp(a, b) <= 0

proc neg*(a: BigInt): BigInt =
  result = a
  if not result.isZero():
    result.neg = not result.neg

proc addAbs(a, b: BigInt): BigInt =
  let n = max(a.limbs.len, b.limbs.len)
  result.limbs = newSeq[uint32](n)
  var carry: uint64 = 0
  for i in 0..<n:
    let av = if i < a.limbs.len: uint64(a.limbs[i]) else: 0'u64
    let bv = if i < b.limbs.len: uint64(b.limbs[i]) else: 0'u64
    let sum = av + bv + carry
    result.limbs[i] = uint32(sum and 0xFFFF_FFFF'u64)
    carry = sum shr 32
  if carry > 0:
    result.limbs.add(uint32(carry))
  result.normalize()

proc subAbs(a, b: BigInt): BigInt =
  ## Assumes |a| >= |b|
  result.limbs = newSeq[uint32](a.limbs.len)
  var borrow: int64 = 0
  for i in 0..<a.limbs.len:
    let av = int64(a.limbs[i])
    let bv = if i < b.limbs.len: int64(b.limbs[i]) else: 0'i64
    var diff = av - bv - borrow
    if diff < 0:
      diff += int64(Base)
      borrow = 1
    else:
      borrow = 0
    result.limbs[i] = uint32(diff)
  result.normalize()

proc `+`*(a, b: BigInt): BigInt =
  if a.neg == b.neg:
    result = addAbs(a, b)
    result.neg = a.neg
  else:
    let c = cmpAbs(a, b)
    if c == 0: return bigZero()
    elif c > 0:
      result = subAbs(a, b)
      result.neg = a.neg
    else:
      result = subAbs(b, a)
      result.neg = b.neg
  result.normalize()

proc `-`*(a, b: BigInt): BigInt =
  a + b.neg()

proc `*`*(a, b: BigInt): BigInt =
  if a.isZero() or b.isZero(): return bigZero()
  result.limbs = newSeq[uint32](a.limbs.len + b.limbs.len)
  for i in 0..<a.limbs.len:
    var carry: uint64 = 0
    let av = uint64(a.limbs[i])
    for j in 0..<b.limbs.len:
      let cur = uint64(result.limbs[i + j]) + av * uint64(b.limbs[j]) + carry
      result.limbs[i + j] = uint32(cur and 0xFFFF_FFFF'u64)
      carry = cur shr 32
    result.limbs[i + b.limbs.len] = uint32(uint64(result.limbs[i + b.limbs.len]) + carry)
  result.neg = a.neg != b.neg
  result.normalize()

proc shlBits*(a: BigInt, bits: int): BigInt =
  if a.isZero() or bits == 0: return a
  let limbShift = bits div 32
  let bitShift = bits mod 32
  result.neg = a.neg
  result.limbs = newSeq[uint32](a.limbs.len + limbShift + 1)
  var carry: uint64 = 0
  for i in 0..<a.limbs.len:
    let v = (uint64(a.limbs[i]) shl bitShift) or carry
    result.limbs[i + limbShift] = uint32(v and 0xFFFF_FFFF'u64)
    carry = v shr 32
  if carry > 0:
    result.limbs[a.limbs.len + limbShift] = uint32(carry)
  result.normalize()

proc shrBitsAbs(a: BigInt, bits: int): BigInt =
  if a.isZero() or bits == 0: return BigInt(limbs: a.limbs)
  let limbShift = bits div 32
  let bitShift = bits mod 32
  if limbShift >= a.limbs.len:
    return bigZero()
  result.limbs = newSeq[uint32](a.limbs.len - limbShift)
  for i in 0..<result.limbs.len:
    var v = uint64(a.limbs[i + limbShift]) shr bitShift
    if bitShift > 0 and i + limbShift + 1 < a.limbs.len:
      v = v or (uint64(a.limbs[i + limbShift + 1]) shl (32 - bitShift))
    result.limbs[i] = uint32(v and 0xFFFF_FFFF'u64)
  result.normalize()

proc bitLength*(a: BigInt): int =
  if a.isZero(): return 0
  let top = a.limbs[^1]
  result = (a.limbs.len - 1) * 32
  var v = top
  while v > 0:
    inc result
    v = v shr 1

proc divModAbs(a, b: BigInt): tuple[q, r: BigInt] =
  if b.isZero():
    raise newException(DivByZeroDefect, "Division by zero")
  let c = cmpAbs(a, b)
  if c < 0:
    return (bigZero(), BigInt(limbs: a.limbs))
  if c == 0:
    return (bigFromInt64(1), bigZero())
  # Single-limb fast path
  if b.limbs.len == 1:
    let d = uint64(b.limbs[0])
    var q: BigInt
    q.limbs = newSeq[uint32](a.limbs.len)
    var rem: uint64 = 0
    for i in countdown(a.limbs.high, 0):
      let cur = (rem shl 32) or uint64(a.limbs[i])
      q.limbs[i] = uint32(cur div d)
      rem = cur mod d
    q.normalize()
    return (q, bigFromUInt64(rem))

  # Binary long division
  var q = bigZero()
  var r = bigZero()
  let nbits = a.bitLength()
  for bit in countdown(nbits - 1, 0):
    r = r.shlBits(1)
    let limbIdx = bit div 32
    let bitIdx = bit mod 32
    if ((a.limbs[limbIdx] shr bitIdx) and 1'u32) != 0:
      if r.limbs.len == 0: r.limbs.add(1'u32)
      else: r.limbs[0] = r.limbs[0] or 1'u32
    if cmpAbs(r, b) >= 0:
      r = subAbs(r, b)
      if q.limbs.len <= limbIdx:
        q.limbs.setLen(limbIdx + 1)
      q.limbs[limbIdx] = q.limbs[limbIdx] or (1'u32 shl bitIdx)
  q.normalize()
  r.normalize()
  (q, r)

proc `div`*(a, b: BigInt): BigInt =
  let (q, _) = divModAbs(a, b)
  result = q
  result.neg = (a.neg != b.neg) and not result.isZero()

proc `mod`*(a, b: BigInt): BigInt =
  let (_, r) = divModAbs(a, b)
  result = r
  result.neg = a.neg and not result.isZero()

proc pow*(base, exp: BigInt): BigInt =
  if exp.neg:
    raise newException(RangeDefect, "Exponent must be positive")
  if exp.isZero(): return bigFromInt64(1)
  result = bigFromInt64(1)
  var b = base
  let nbits = exp.bitLength()
  for bit in 0..<nbits:
    let limbIdx = bit div 32
    let bitIdx = bit mod 32
    if ((exp.limbs[limbIdx] shr bitIdx) and 1'u32) != 0:
      result = result * b
    if bit + 1 < nbits:
      b = b * b

proc toTwosComp(a: BigInt, widthLimbs: int): seq[uint32] =
  result = newSeq[uint32](widthLimbs)
  for i in 0..<min(a.limbs.len, widthLimbs):
    result[i] = a.limbs[i]
  if a.neg:
    var carry: uint64 = 1
    for i in 0..<widthLimbs:
      let inv = uint64(not result[i]) + carry
      result[i] = uint32(inv and 0xFFFF_FFFF'u64)
      carry = inv shr 32

proc fromTwosComp(limbs: seq[uint32], isNeg: bool): BigInt =
  result.limbs = limbs
  if isNeg:
    result.neg = true
    var carry: uint64 = 1
    for i in 0..<result.limbs.len:
      let inv = uint64(not result.limbs[i]) + carry
      result.limbs[i] = uint32(inv and 0xFFFF_FFFF'u64)
      carry = inv shr 32
  result.normalize()

proc bitAnd*(a, b: BigInt): BigInt =
  let w = max(a.limbs.len, b.limbs.len) + 1
  let ta = toTwosComp(a, w)
  let tb = toTwosComp(b, w)
  var res = newSeq[uint32](w)
  for i in 0..<w: res[i] = ta[i] and tb[i]
  fromTwosComp(res, a.neg and b.neg)

proc bitOr*(a, b: BigInt): BigInt =
  let w = max(a.limbs.len, b.limbs.len) + 1
  let ta = toTwosComp(a, w)
  let tb = toTwosComp(b, w)
  var res = newSeq[uint32](w)
  for i in 0..<w: res[i] = ta[i] or tb[i]
  fromTwosComp(res, a.neg or b.neg)

proc bitXor*(a, b: BigInt): BigInt =
  let w = max(a.limbs.len, b.limbs.len) + 1
  let ta = toTwosComp(a, w)
  let tb = toTwosComp(b, w)
  var res = newSeq[uint32](w)
  for i in 0..<w: res[i] = ta[i] xor tb[i]
  fromTwosComp(res, a.neg xor b.neg)

proc bitNot*(a: BigInt): BigInt =
  # ~x == -(x + 1)
  (a + bigFromInt64(1)).neg()

proc bitShr*(a: BigInt, bits: int): BigInt =
  if bits == 0: return a
  if bits < 0: return a.shlBits(-bits)
  if not a.neg:
    return shrBitsAbs(a, bits)
  # Arithmetic right shift for negative numbers: floor(a / 2^bits)
  let absShifted = shrBitsAbs(a, bits)
  # Check if any shifted-out bit was 1
  var hadOne = false
  let fullLimbs = min(bits div 32, a.limbs.len)
  for i in 0..<fullLimbs:
    if a.limbs[i] != 0: hadOne = true; break
  if not hadOne and (bits div 32) < a.limbs.len and (bits mod 32) > 0:
    let mask = (1'u32 shl (bits mod 32)) - 1'u32
    if (a.limbs[bits div 32] and mask) != 0: hadOne = true
  result = absShifted
  if hadOne:
    result = addAbs(result, bigFromInt64(1))
  result.neg = not result.isZero()

proc bitShl*(a: BigInt, bits: int): BigInt =
  if bits == 0: return a
  if bits < 0: return bitShr(a, -bits)
  a.shlBits(bits)

proc toFloat64*(a: BigInt): float64 =
  if a.isZero(): return 0.0
  var res = 0.0
  var factor = 1.0
  for limb in a.limbs:
    res += float64(limb) * factor
    factor *= 4294967296.0
  if a.neg: -res else: res

proc toInt64*(a: BigInt): int64 =
  if a.isZero(): return 0
  var mag: uint64 = uint64(a.limbs[0])
  if a.limbs.len > 1:
    mag = mag or (uint64(a.limbs[1]) shl 32)
  if a.neg: -int64(mag) else: int64(mag)

proc toString*(a: BigInt, radix = 10): string =
  if a.isZero(): return "0"
  const digits = "0123456789abcdefghijklmnopqrstuvwxyz"
  var cur = BigInt(limbs: a.limbs)
  let rBig = bigFromInt64(int64(radix))
  var chars = ""
  while not cur.isZero():
    let (q, rem) = divModAbs(cur, rBig)
    let d = if rem.isZero(): 0 else: int(rem.limbs[0])
    chars.add(digits[d])
    cur = q
  if a.neg: chars.add('-')
  chars.reverse()
  chars

proc parseBigInt*(s: string): tuple[ok: bool, val: BigInt] =
  let trimmed = s.strip()
  if trimmed.len == 0:
    return (true, bigZero())
  var idx = 0
  var neg = false
  if trimmed[0] == '+': inc idx
  elif trimmed[0] == '-':
    neg = true
    inc idx
  if idx >= trimmed.len:
    return (false, bigZero())
  var radix = 10
  if idx + 1 < trimmed.len and trimmed[idx] == '0':
    case trimmed[idx + 1]
    of 'x', 'X': radix = 16; idx += 2
    of 'b', 'B': radix = 2; idx += 2
    of 'o', 'O': radix = 8; idx += 2
    else: discard
  if idx >= trimmed.len:
    return (false, bigZero())
  var acc = bigZero()
  let rBig = bigFromInt64(int64(radix))
  for i in idx..<trimmed.len:
    let c = trimmed[i]
    let d =
      if c in '0'..'9': ord(c) - ord('0')
      elif c in 'a'..'z': ord(c) - ord('a') + 10
      elif c in 'A'..'Z': ord(c) - ord('A') + 10
      else: -1
    if d < 0 or d >= radix:
      return (false, bigZero())
    acc = acc * rBig + bigFromInt64(int64(d))
  if neg and not acc.isZero():
    acc.neg = true
  (true, acc)
