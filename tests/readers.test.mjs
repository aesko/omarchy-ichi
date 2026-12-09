// The config file has two readers: ichi.lua, which applies it and saves it,
// and Model.js, which the panel shows. This checks that they agree, and that
// what ichi.lua saves reads back as it was. Needs lua and node.
// Run: node tests/readers.test.mjs
import { readFileSync } from "node:fs"
import { execFileSync } from "node:child_process"
import { fileURLToPath } from "node:url"
import { dirname, join } from "node:path"
import assert from "node:assert/strict"

const repo = join(dirname(fileURLToPath(import.meta.url)), "..")
const source = readFileSync(join(repo, "Model.js"), "utf8").replace(/^\.pragma library\s*$/m, "")
const Model = new Function(source + "\nreturn { parseConfig }")()

let passed = 0
function test(name, fn) {
  try {
    fn()
    passed++
    console.log("ok   " + name)
  } catch (error) {
    console.log("FAIL " + name + ": " + error.message)
    process.exitCode = 1
  }
}

// What ichi.lua makes of each document, through tests/dump_config.lua.
function lua(docs) {
  const out = execFileSync("lua", [join(repo, "tests/dump_config.lua"), join(repo, "ichi.lua")], {
    input: docs.join("\0\n"),
    maxBuffer: 1 << 28,
  })
  return out.toString().trim().split("\n").map(line => JSON.parse(line))
}

// JSON.parse lists an object's integer keys ("2", "10") first, in numeric
// order, so the panel shows a preset or monitor block named that way before
// the others, while ichi.lua keeps file order. Only the panel's list order
// differs; the canonical forms are compared in JSON.parse's order.
const integerKey = k => /^(0|[1-9][0-9]*)$/.test(k) && Number(k) < 4294967295
const jsOrder = (list, key) => [...list.filter(x => integerKey(key(x))).sort((a, b) => key(a) - key(b)),
  ...list.filter(x => !integerKey(key(x)))]

function fromLua(c) {
  return { ...c, presets: jsOrder(c.presets, p => p[0]), monitors: jsOrder(c.monitors, m => m.key) }
}

// Model.js's config in dump_config.lua's canonical form.
function fromPanel(c) {
  const entry = v => v === false ? false
    : v.mode === "default" ? { mode: "default" }
    : v.mode === "aspect" ? { mode: "aspect", rw: v.ratio[0], rh: v.ratio[1], scale: v.scale }
    : { mode: "size", w: v.width, h: v.height }
  const n = v => v === undefined ? null : v
  const d = c.defaults, s = c.settings
  return {
    settings: { step: s.step, fine_step: s.fine_step, notify: s.notify, all: s.all_workspaces, max_windows: s.max_windows, paused: s.paused },
    defaults: { w: d.width, h: d.height, mw: d.max_width || 0, mh: d.max_height || 0, ax: d.align_x ?? 50, ay: d.align_y ?? 50 },
    monitors: c.monitors.map(b => ({ key: b.key, w: n(b.width), h: n(b.height), mw: n(b.max_width), mh: n(b.max_height), ax: n(b.align_x), ay: n(b.align_y), enabled: b.enabled !== false })),
    presets: c.presets.map(p => [p.name, entry(p.entry)]),
    workspaces: Object.fromEntries(Object.entries(c.workspaces).map(([k, v]) => [k, entry(v)])),
  }
}

// Workspace keys in one order on both sides, so only content is compared.
function sorted(c) {
  const keys = Object.keys(c.workspaces).sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)))
  return JSON.stringify({ ...c, workspaces: keys.map(k => [k, c.workspaces[k]]) })
}

// Random documents from a fixed seed. "saved" ones hold only what Ichi itself
// writes; "edited" ones add what a hand-edit or another tool might: numbers
// as strings, null, arrays, exponents, fractions, fields Ichi does not know,
// a key given twice. Names are made of the pieces most likely to break a
// reader: quotes, backslashes, braces, control characters, block names.
function documents(count, seed, edited) {
  const next = () => (seed = (seed * 16807) % 2147483647) / 2147483647
  const pick = list => list[Math.floor(next() * list.length)]
  const int = (lo, hi) => lo + Math.floor(next() * (hi - lo + 1))
  const maybe = (p, list) => next() < p ? list : []
  const s = JSON.stringify
  const PIECES = ["a", "code", "1", "2", "10", "07", "-1", " ", '"', "\\", "{", "}", "[", "]", ":", ",", "\n", "\t",
    "é", "\u{1F600}", "/", "workspaces", "presets", "monitors", "defaults", "settings", "width", "mode", "true", "desc:LG"]
  const name = () => Array.from({ length: int(1, 3) }, () => pick(PIECES)).join("")
  const space = () => pick(["", " ", "\n  ", "\t"])
  const object = pairs => "{" + space() + pairs.map(([k, v]) => s(k) + space() + ":" + space() + v).join("," + space()) + space() + "}"
  const number = (lo, hi) => !edited ? s(int(lo, hi))
    : pick([s(int(lo, hi)), s(int(lo, hi)), `${int(lo, hi)}.5`, `${int(1, 9)}e1`, `"${int(lo, hi)}"`, "null", "true",
      `[${int(lo, hi)}]`, `-${int(1, 50)}`, `${int(lo, hi)}.0`, "1e999", "1e20"])
  function entry() {
    const kind = pick(["true", "false", "size", "aspect", "default", ...(edited ? ["null", "junk"] : [])])
    if (kind === "true" || kind === "false" || kind === "null") return kind
    if (kind === "junk") return pick(["1", '"x"', "[1,2]", "{}"])
    if (kind === "default") return object([["mode", s("default")]])
    if (kind === "size") {
      const fields = [["mode", s("size")], ["width", number(5, 110)], ["height", number(5, 110)],
        ...maybe(edited ? 0.3 : 0, [["note", s(name())], ["extra", object([["width", "20"]])]])]
      return object(edited ? fields.sort(() => next() - 0.5) : fields)
    }
    return object([["mode", s("aspect")], ["ratio", `[${number(1, 21)}, ${number(1, 21)}]`], ...maybe(0.5, [["scale", number(5, 110)]])])
  }
  function monitor() {
    const fields = []
    for (const [k, lo, hi] of [["width", 5, 110], ["height", 5, 110], ["max_width", 0, 3000], ["max_height", 0, 3000], ["align_x", -5, 105], ["align_y", -5, 105]]) {
      if (next() < 0.4) fields.push([k, number(lo, hi)])
    }
    if (next() < 0.3) fields.push(["enabled", pick(["false", "true", edited ? '"no"' : "false"])])
    if (edited && next() < 0.2) fields.push(["extra", object([["enabled", "false"], ["width", "20"]])])
    return object(fields)
  }
  // A key given twice: JSON.parse keeps its first place and its last value.
  const twice = pairs => edited && pairs.length && next() < 0.3 ? [...pairs, [pairs[0][0], pairs[0][1]()]] : pairs
  const build = pairs => object(pairs.map(([k, v]) => [k, typeof v === "function" ? v() : v]))
  function doc() {
    const top = [
      ["settings", object([["step", number(0, 30)], ["fine_step", number(0, 30)], ["notify", s(pick(["never", "changes", "always", "loud"]))],
        ["all_workspaces", pick(["true", "false", ...(edited ? ['"true"'] : [])])], ["max_windows", number(0, 12)], ["paused", pick(["true", "false"])]])],
      ["defaults", object([["width", number(5, 110)], ["height", number(5, 110)], ...maybe(0.5, [["max_width", number(0, 3000)]]), ...maybe(0.5, [["align_x", number(-5, 105)]])])],
    ]
    if (next() < 0.7) top.push(["monitors", build(twice(Array.from({ length: int(0, 3) }, () => [next() < 0.5 ? "desc:" + name() : name(), monitor])))])
    if (next() < 0.7) top.push(["presets", build(twice(Array.from({ length: int(0, 4) }, () => [name(), entry])))])
    top.push(["workspaces", build(twice(Array.from({ length: int(0, 6) }, () => [name(), entry])))])
    if (next() < 0.5) top.sort(() => next() - 0.5)
    return object(top)
  }
  return Array.from({ length: count }, doc)
}

for (const [label, edited] of [["saved by Ichi", false], ["edited by hand", true]]) {
  const docs = documents(1500, edited ? 7 : 11, edited)
  const results = lua(docs)
  const failures = { error: [], reload: [], stable: [], json: [], written: [], original: [] }
  results.forEach((r, i) => {
    if (r.error) return failures.error.push(i)
    if (sorted(r.parsed) !== sorted(r.reparsed)) failures.reload.push(i)
    if (!r.stable) failures.stable.push(i)
    const written = Model.parseConfig(r.encoded)
    if (!written) return failures.json.push(i)
    if (sorted(fromPanel(written)) !== sorted(fromLua(r.reparsed))) failures.written.push(i)
    const original = Model.parseConfig(docs[i])
    if (original && sorted(fromPanel(original)) !== sorted(fromLua(r.parsed))) failures.original.push(i)
  })
  const first = list => list.length ? ` (${list.length}, first: ${JSON.stringify(docs[list[0]])})` : ""
  test(`${label}: ichi.lua reads every document`, () => assert.deepEqual(failures.error, [], first(failures.error)))
  test(`${label}: a save reloads as the same config`, () => assert.deepEqual(failures.reload, [], first(failures.reload)))
  test(`${label}: a second save writes the same file`, () => assert.deepEqual(failures.stable, [], first(failures.stable)))
  test(`${label}: what ichi.lua saves is JSON`, () => assert.deepEqual(failures.json, [], first(failures.json)))
  test(`${label}: the panel reads a saved file as ichi.lua does`, () => assert.deepEqual(failures.written, [], first(failures.written)))
  test(`${label}: the panel reads the document as ichi.lua does`, () => assert.deepEqual(failures.original, [], first(failures.original)))
}

// Hand-edits with a known meaning, each read by both: what it should be, and
// a function from the canonical config to the value in question.
const width = c => c.defaults.w
const capOf = c => c.monitors[0]?.mw ?? null
const ws3 = c => c.workspaces["3"] ?? null
const cases = [
  ["a width in exponent form is a number", '{"defaults":{"width":6.5e1}}', width, 65],
  ["a fractional width is floored", '{"defaults":{"width":65.7}}', width, 65],
  ["a width given as a string is not set", '{"defaults":{"width":"65"}}', width, 70],
  ["a null width is not set", '{"defaults":{"width":null}}', width, 70],
  ["a true width is not set", '{"defaults":{"width":true}}', width, 70],
  ["a width in an array is not set", '{"defaults":{"width":[65]}}', width, 70],
  ["an infinite width is not set", '{"defaults":{"width":1e999}}', width, 70],
  ["a step given as a string is not set", '{"settings":{"step":"20"}}', c => c.settings.step, 5],
  ["all_workspaces as a string is off", '{"settings":{"all_workspaces":"true"}}', c => c.settings.all, false],
  ["a monitor's cap given as a string is not set", '{"monitors":{"DP-1":{"max_width":"65"}}}', capOf, null],
  ["a monitor's cap of 0 is kept", '{"monitors":{"DP-1":{"max_width":0}}}', capOf, 0],
  ["a huge cap is held to the largest", '{"monitors":{"DP-1":{"max_width":1e20}}}', capOf, 100000],
  ["a huge default cap is held to the largest", '{"defaults":{"max_width":99999999999999999999}}', c => c.defaults.mw, 100000],
  ["a ratio side given as a string drops the entry", '{"workspaces":{"3":{"mode":"aspect","ratio":["16",9]}}}', ws3, null],
  ["a ratio side in exponent form is a number", '{"workspaces":{"3":{"mode":"aspect","ratio":[1.6e1,9]}}}', c => ws3(c)?.rw, 16],
  ["a scale given as a string is not set", '{"workspaces":{"3":{"mode":"aspect","ratio":[16,9],"scale":"65"}}}', c => ws3(c)?.scale, 100],
  ["a width inside a nested object is not the entry's", '{"workspaces":{"3":{"mode":"size","extra":{"width":20},"width":60,"height":50}}}', c => ws3(c)?.w, 60],
  ["a width inside a string is not the entry's", '{"workspaces":{"3":{"mode":"size","note":"\\"width\\": 20","width":60,"height":50}}}', c => ws3(c)?.w, 60],
  ["an enabled inside a nested object does not switch a display off", '{"monitors":{"DP-1":{"x":{"enabled":false}}}}', c => c.monitors[0].enabled, true],
  ["a workspace given twice takes its last value", '{"workspaces":{"3":{"mode":"size","width":60,"height":50},"3":true}}', c => ws3(c)?.mode, "default"],
  ["a workspace whose last value is null is not set", '{"workspaces":{"3":true,"3":null}}', ws3, null],
  ["a monitor given twice is one block, with its last value", '{"monitors":{"DP-1":{"width":50},"DP-1":{"width":60}}}', c => c.monitors.map(m => m.w), [60]],
  ["a preset given twice keeps its first place", '{"presets":{"a":true,"b":true,"a":{"mode":"size","width":60,"height":50}}}', c => c.presets.map(p => p[0] + ":" + p[1].mode), ["a:size", "b:default"]],
  ["a block given twice takes its last value", '{"defaults":{"width":60},"defaults":5}', width, 70],
  ["an array entry is dropped", '{"workspaces":{"3":[1,2]}}', ws3, null],
  ["monitors given as an array hold no blocks", '{"monitors":[{"width":50}]}', c => c.monitors.length, 0],
  ["an empty preset name is dropped", '{"presets":{"":true}}', c => c.presets.length, 0],
]
const caseResults = lua(cases.map(c => c[1]))
cases.forEach(([name, doc, get, expected], i) => {
  test(name, () => {
    const panel = Model.parseConfig(doc)
    assert.ok(panel, "JSON.parse refused it")
    assert.deepEqual(get(fromLua(caseResults[i].parsed)), expected, "ichi.lua")
    assert.deepEqual(get(fromPanel(panel)), expected, "the panel")
  })
})

console.log(passed + " passed")
