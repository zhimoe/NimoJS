import std/unittest
import nimojs
import nimojs/webapi/webapi

suite "NimoJS ECMAScript Standard Library Builtins":
  test "Object, Array, String, Math, Symbol":
    let rt = newRuntime()
    check rt.eval("Object.entries({a: 1, b: 2}).map(([k, v]) => k + v).join(',')").strVal == "a1,b2"
    check rt.eval("Object.fromEntries([['x', 10], ['y', 20]]).y").numVal == 20.0
    check rt.eval("Object.is(NaN, NaN) && !Object.is(+0, -0)").boolVal == true
    check rt.eval("[3, 1, 4, 1, 5].toSorted((a, b) => a - b).join(',')").strVal == "1,1,3,4,5"
    check rt.eval("[1, [2, [3, 4]]].flat(2).reduce((a, b) => a + b, 0)").numVal == 10.0
    check rt.eval("[10, 20, 30].at(-1)").numVal == 30.0
    check rt.eval("[1, 2, 3].with(1, 99).join(',')").strVal == "1,99,3"
    check rt.eval("'  hello world  '.trim().replaceAll('l', 'L').padStart(13, '_')").strVal == "__heLLo worLd"
    check rt.eval("Math.sumPrecise([1e20, 1, -1e20])").numVal == 1.0
    check rt.eval("Symbol.keyFor(Symbol.for('niya'))").strVal == "niya"

  test "RegExp with flags, captures, named groups, lookahead/lookbehind":
    let rt = newRuntime()
    check rt.eval("/(?<year>\\d{4})-(?<month>\\d{2})/.exec('2026-12').groups.year").strVal == "2026"
    check rt.eval("'foo1 bar2 baz3'.match(/\\w+\\d/g).join(',')").strVal == "foo1,bar2,baz3"
    check rt.eval("'a1 b2'.replace(/(\\w)(\\d)/g, '$2$1')").strVal == "1a 2b"
    check rt.eval("/(?<=\\$)\\d+/.exec('price $99')[0]").strVal == "99"
    check rt.eval("/foo(?!bar)/.test('foobaz') && !/foo(?!bar)/.test('foobar')").boolVal == true

  test "Map, Set (ES2025 methods), WeakMap, WeakSet, WeakRef":
    let rt = newRuntime()
    let r = rt.eval("""
      const m = new Map([['a', 1], ['b', 2]]);
      m.set('c', 3);
      const s1 = new Set([1, 2, 3]);
      const s2 = new Set([2, 3, 4]);
      const u = [...s1.union(s2)].join(',');
      const inter = [...s1.intersection(s2)].join(',');
      const diff = [...s1.difference(s2)].join(',');
      const key = {};
      const wm = new WeakMap();
      wm.set(key, "ok");
      const wr = new WeakRef(key);
      `${m.size}|${m.get('b')}|${u}|${inter}|${diff}|${wm.get(key)}|${wr.deref() === key}`;
    """)
    check r.strVal == "3|2|1,2,3,4|2,3|1|ok|true"

  test "JSON parse/stringify with reviver, replacer, toJSON, cycle detection":
    let rt = newRuntime()
    check rt.eval("""JSON.parse('{"a":1,"b":2}', (k, v) => typeof v === 'number' ? v * 10 : v).b""").numVal == 20.0
    check rt.eval("""JSON.stringify({a: 1, b: 2, c: 3}, ['a', 'c'])""").strVal == """{"a":1,"c":3}"""
    expect JsException:
      discard rt.eval("const o = {}; o.self = o; JSON.stringify(o);")

  test "ArrayBuffer (resizable), TypedArrays, Float16Array, DataView, TextEncoder/Decoder":
    let rt = newRuntime()
    installWebApi(rt)
    let r = rt.eval("""
      const ab = new ArrayBuffer(4, { maxByteLength: 16 });
      ab.resize(8);
      const dv = new DataView(ab);
      dv.setInt32(0, 0x12345678, true);
      const u8 = new TextEncoder().encode("hello niya");
      const dec = new TextDecoder().decode(u8);
      const b64 = u8.toBase64();
      const rtU8 = Uint8Array.fromBase64(b64);
      const f16 = new Float16Array([1.5, 2.25]);
      `${ab.byteLength}|${dv.getInt32(0, true) === 0x12345678}|${dec}|${new TextDecoder().decode(rtU8)}|${f16[0]}`;
    """)
    check r.strVal == "8|true|hello niya|hello niya|1.5"

  test "Date, Proxy, Reflect, structuredClone, atob/btoa":
    let rt = newRuntime()
    installWebApi(rt)
    let r = rt.eval("""
      const d = new Date("2026-12-12T08:30:00.000Z");
      const target = { a: 10 };
      const px = new Proxy(target, {
        get(t, k) { return k in t ? t[k] * 2 : -1; }
      });
      const cloned = structuredClone({ arr: [1, 2], nested: { ok: true } });
      cloned.arr.push(3);
      const b64 = btoa("niya");
      `${d.toISOString()}|${px.a}|${px.missing}|${Reflect.has(target, 'a')}|${cloned.arr.length}|${atob(b64)}`;
    """)
    check r.strVal == "2026-12-12T08:30:00.000Z|20|-1|true|3|niya"

  test "ES2024/2025 extras: Object.groupBy, Error.isError, AggregateError, URI, parseInt, BigInt64Array, Set relations":
    let rt = newRuntime()
    let r = rt.eval("""
      const grp = Object.groupBy([1, 2, 3, 4, 5], x => x % 2 === 0 ? "even" : "odd");
      const isErr = Error.isError(new TypeError("x")) && !Error.isError({});
      const agg = new AggregateError([new Error("e1"), new Error("e2")], "multi");
      const enc = encodeURIComponent("a b&c=1");
      const dec = decodeURIComponent(enc);
      const bi64 = new BigInt64Array([10n, -20n]);
      const ab = new ArrayBuffer(4);
      new Uint8Array(ab).set([1, 2, 3, 4]);
      const ab2 = ab.transfer(6);
      const s1 = new Set([1, 2]);
      const s2 = new Set([1, 2, 3]);
      const s3 = new Set([4, 5]);
      const setChecks = s1.isSubsetOf(s2) && s2.isSupersetOf(s1) && s1.isDisjointFrom(s3);
      const symDiff = [...new Set([1, 2, 3]).symmetricDifference(new Set([2, 3, 4]))].join(',');
      `${grp.even.join(',')}|${isErr}|${agg.errors.length}|${dec}|${bi64[1]}|${ab.detached}|${ab2.byteLength}|${setChecks}|${symDiff}|${parseInt("0x2a")}|${Number.isSafeInteger(9007199254740991)}`;
    """)
    check r.strVal == "2,4|true|2|a b&c=1|-20|true|6|true|1,4|42|true"
