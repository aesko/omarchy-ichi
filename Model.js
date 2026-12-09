// Pure logic for the shell side of Ichi. No Qt, no I/O, so
// tests/model.test.mjs can run it under plain node.
.pragma library

var PLUGIN_ID = "io.github.aesko.ichi"
var LOADER_MARK = "-- " + PLUGIN_ID + ": loads Ichi's Hyprland-side logic if installed."
var LOADER_LINE = LOADER_MARK + "\n" +
  'do local p = (os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") .. "/.config")) .. ' +
  '"/omarchy/plugins/' + PLUGIN_ID + '/ichi.lua"; ' +
  'local f = io.open(p, "r"); if f then f:close(); dofile(p) end end\n'

// Every size is clamped between these; mirrors ichi.lua's M.limits.
var LIMITS = { min: 10, max: 100 }
// The largest pixel cap; mirrors ichi.lua's M.max_cap.
var MAX_CAP = 100000

// How much of a name the panel and the bar show, in characters. Names are
// stored whole and commands take them whole; only what is drawn is cut, with
// an ellipsis. A preset typed into the panel is held to PRESET_NAME, and one
// saved from the command line or a hand-edit can be any length.
var DISPLAY = { name: 32, label: 24, action: 80, keys: 48 }
var PRESET_NAME = 32
// The most Ichi keybindings the settings page lists, and the most of
// `hyprctl binds` it reads to find them: about 14 times what Omarchy's own
// 260 bindings print.
var MAX_SHORTCUTS = 64
var BINDS_OUTPUT_LIMIT = 512 * 1024

// Characters, not UTF-16 units, so a name is never cut through an emoji.
function chars(text) {
  return Array.from(String(text === undefined || text === null ? "" : text))
}

function clip(text, max) {
  var all = chars(text)
  return all.length <= max ? all.join("") : all.slice(0, Math.max(0, max - 1)).join("") + "\u2026"
}

// What a keypress does to the preset-name field. The field is drawn from
// plain Text and key events rather than a native text input, so it never
// reads the clipboard: typing appends, Backspace removes the last character,
// and nothing else changes it. `typed` is the key event's text. Control
// characters are refused, and so are quotes and backslashes, which
// ichi.save_preset would strip anyway. Returns the new text, or null when
// the key leaves the field alone.
function nameAfterKey(current, typed, backspace, max) {
  var now = chars(current)
  if (backspace) return now.length === 0 ? null : now.slice(0, -1).join("")
  var add = chars(typed)
  if (add.length === 0) return null
  for (var i = 0; i < add.length; i++) {
    if (/[\u0000-\u001f\u007f-\u009f"\\]/.test(add[i])) return null
  }
  if (now.length + add.length > max) return null
  return now.concat(add).join("")
}

// `hyprctl binds` read only up to BINDS_OUTPUT_LIMIT ends partway through a
// record, which would parse as a binding with half a description. Records
// are separated by a blank line, so cut back to the last one.
function wholeRecords(text, truncated) {
  text = String(text || "")
  if (!truncated) return text
  var end = text.lastIndexOf("\n\n")
  return end === -1 ? "" : text.slice(0, end + 1)
}

var NOTIFY_LEVELS = ["never", "changes", "always"]

// The keys `ichi set` takes, by their place in the file, and the kind of
// value each one reads. Mirrors the parse functions in ichi.lua's
// M.settable, and a test holds the two together; ranges are left to
// ichi.lua, which clamps.
var SETTING_KINDS = {
  "settings.step": "number", "settings.fine_step": "number", "settings.notify": "level",
  "settings.all_workspaces": "switch", "settings.max_windows": "number", "settings.paused": "switch",
  "defaults.width": "number", "defaults.height": "number",
  "defaults.max_width": "number", "defaults.max_height": "number",
  "defaults.align_x": "number", "defaults.align_y": "number",
}
var SETTABLE = Object.keys(SETTING_KINDS)

// Why `set key value` would be refused, or "" when ichi.lua can take it.
function settingProblem(key, value) {
  var kind = SETTING_KINDS[key]
  var text = String(value)
  if (!kind) return "there is no setting called " + key + ". Settings: " + SETTABLE.join(", ")
  // Number() rather than a pattern, so +5, 2e3 and 0x10 pass as ichi.lua's
  // tonumber takes them; the range is ichi.lua's to clamp.
  if (kind === "number" && (text.trim() === "" || !isFinite(Number(text)))) return key + " takes a number"
  if (kind === "switch" && ["on", "off", "true", "false"].indexOf(text) === -1) return key + " takes on or off"
  if (kind === "level" && NOTIFY_LEVELS.indexOf(text) === -1) return key + " takes " + NOTIFY_LEVELS.join(", ")
  return ""
}

// What `ichi help` prints. A test holds
// this, IchiIpc.qml and the commands in docs/reference.md together.
var HELP_TEXT = [
  "Usage: omarchy-shell ichi <command> [args]",
  "",
  "This workspace:",
  "  toggle                    turn Ichi on or off here",
  "  reset                     back to the defaults",
  "  size <w> <h>              an absolute size, in percent",
  "  aspect <w> <h>            a ratio instead, e.g. 4 3",
  "  nudge <dw> <dh>           steps wider or taller, e.g. -1 0",
  "  nudge_fine <dw> <dh>      the same, in fine steps",
  "  scale <percent>           a ratio's size, in percent of the largest",
  "  scale_nudge <d>           a step bigger (1) or smaller (-1), keeping the ratio",
  "  scale_nudge_fine <d>      the same, in fine steps",
  "",
  "This monitor:",
  "  monitor on|off            whether Ichi runs on this monitor at all",
  "  monitor_toggle            switch this monitor on or off",
  "",
  "Presets:",
  "  preset <name>             give this workspace a preset",
  "  cycle                     the next preset",
  "  cycle_back                the previous preset",
  "  save_preset <name>        keep this workspace's size as a preset",
  "  remove_preset <name>      delete a preset",
  "",
  "Defaults and settings:",
  "  adopt                     this workspace's size becomes the default",
  "  adopt_monitor             the same, for this monitor only",
  "  set <key> <value>         any setting, e.g. set settings.step 10",
  "  pause on|off              suspend every inset",
  "  pause_toggle              pause or resume",
  "",
  "State:",
  "  status                    this workspace and the settings, as text",
  "  status_json               the same, as JSON",
  "  enabled                   whether Ichi is on here: true | false",
  "  paused                    whether Ichi is paused: true | false",
  "  monitor_enabled           whether Ichi runs on this monitor: true | false",
  "  refresh                   re-read the config and re-apply",
  "  sync                      re-check the loader line in hyprland.lua",
  "  help                      show this help",
  "",
  "The panel is its own target: omarchy-shell ichi.panel toggle",
  "Keys for set and the Lua API:",
  "https://github.com/aesko/omarchy-ichi/blob/master/docs/reference.md",
].join("\n")

function defaultConfig() {
  return {
    settings: { step: 5, fine_step: 1, notify: "changes", all_workspaces: false, max_windows: 1, paused: false },
    defaults: { width: 70, height: 80 },
    monitors: [],
    presets: [],
    workspaces: {},
  }
}

function clamp(value, lo, hi) {
  return Math.max(lo, Math.min(hi, value))
}

// A field's value when it is a finite JSON number, as ichi.lua reads it: a
// string, null, true or an array where a number belongs means the field is
// not set, rather than whatever Number() would make of it.
function num(value) {
  return typeof value === "number" && isFinite(value) ? value : undefined
}

// An object to read fields from: an array, or any other value, has none.
function fieldsOf(value) {
  return value && typeof value === "object" && !Array.isArray(value) ? value : {}
}

// `true` (or mode "default") follows the defaults; "size" and "aspect" are
// fixed for that workspace. An aspect entry's scale is the percent of the
// largest box of its ratio, 100 when the file leaves it out.
function normalizeEntry(entry, defaults, min) {
  if (entry === true) return { mode: "default" }
  if (entry === false) return false
  if (!entry || typeof entry !== "object" || Array.isArray(entry)) return null
  if (entry.mode === "default") return { mode: "default" }
  if (entry.mode === "aspect") {
    var ratio = Array.isArray(entry.ratio) ? entry.ratio : []
    var rw = num(ratio[0]), rh = num(ratio[1])
    if (!(rw > 0) || !(rh > 0)) return null
    var scale = num(entry.scale)
    scale = clamp(Math.floor(scale !== undefined ? scale : 100), min, LIMITS.max)
    return { mode: "aspect", ratio: [rw, rh], scale: scale }
  }
  var width = num(entry.width), height = num(entry.height)
  return {
    mode: "size",
    width: clamp(Math.floor(width !== undefined ? width : defaults.width), min, LIMITS.max),
    height: clamp(Math.floor(height !== undefined ? height : defaults.height), min, LIMITS.max),
  }
}

// Mirrors ichi.lua's parser: a bad entry is dropped, never the file.
function normalizeConfig(document) {
  var config = defaultConfig()
  if (!document || typeof document !== "object") return config

  var defaults = fieldsOf(document.defaults)
  var settings = fieldsOf(document.settings)
  var min = LIMITS.min
  // Each field is set only when the file holds a number there; floor, then
  // clamp, as ichi.lua does.
  function set(target, key, value, lo, hi) {
    if (value !== undefined) target[key] = clamp(Math.floor(value), lo, hi)
  }
  set(config.defaults, "width", num(defaults.width), min, LIMITS.max)
  set(config.defaults, "height", num(defaults.height), min, LIMITS.max)
  if (num(defaults.max_width) > 0) set(config.defaults, "max_width", defaults.max_width, 0, MAX_CAP)
  if (num(defaults.max_height) > 0) set(config.defaults, "max_height", defaults.max_height, 0, MAX_CAP)
  set(config.defaults, "align_x", num(defaults.align_x), 0, 100)
  set(config.defaults, "align_y", num(defaults.align_y), 0, 100)
  set(config.settings, "step", num(settings.step), 1, 25)
  set(config.settings, "fine_step", num(settings.fine_step), 1, 25)
  if (NOTIFY_LEVELS.indexOf(settings.notify) !== -1) config.settings.notify = settings.notify
  config.settings.all_workspaces = settings.all_workspaces === true
  config.settings.paused = settings.paused === true
  set(config.settings, "max_windows", num(settings.max_windows), 1, 10)

  var monitors = fieldsOf(document.monitors)
  for (var mkey in monitors) {
    var raw = monitors[mkey]
    if (!mkey || !raw || typeof raw !== "object" || Array.isArray(raw)) continue
    var block = { key: mkey }
    set(block, "width", num(raw.width), min, LIMITS.max)
    set(block, "height", num(raw.height), min, LIMITS.max)
    set(block, "max_width", num(raw.max_width), 0, MAX_CAP)
    set(block, "max_height", num(raw.max_height), 0, MAX_CAP)
    set(block, "align_x", num(raw.align_x), 0, 100)
    set(block, "align_y", num(raw.align_y), 0, 100)
    // Only a literal false switches a monitor off, as in ichi.lua: a veto
    // should have to be asked for rather than arrived at by a typo.
    if (raw.enabled === false) block.enabled = false
    config.monitors.push(block)
  }

  var presets = fieldsOf(document.presets)
  for (var name in presets) {
    if (!name) continue
    var preset = normalizeEntry(presets[name], config.defaults, min)
    if (preset) config.presets.push({ name: name, entry: preset })
  }

  var workspaces = fieldsOf(document.workspaces)
  for (var key in workspaces) {
    // Keys are workspace names. Hyprland names a numeric workspace by its
    // number, so "2" still means workspace 2.
    if (!key) continue
    var entry = normalizeEntry(workspaces[key], config.defaults, min)
    if (entry !== null && entry !== undefined) config.workspaces[key] = entry
  }
  return config
}

function parseConfig(text) {
  try {
    return normalizeConfig(JSON.parse(String(text || "")))
  } catch (error) {
    return null
  }
}

// What one watch of a state file found: `outcome` is "missing", "unreadable"
// or "text". A file that cannot be read or does not parse is still there, and
// keeps the last good config its watch had, so the panel does not drop to
// the defaults halfway through an edit.
function readState(last, outcome, text) {
  if (outcome === "missing") return { present: false, config: null, problem: null }
  var kept = last && last.config ? last.config : null
  if (outcome === "unreadable") return { present: true, config: kept, problem: "cannot be read" }
  var parsed = parseConfig(text)
  if (parsed) return { present: true, config: parsed, problem: null }
  // Not strict JSON. ichi.lua still reads and saves a file that is well
  // formed, one with a trailing comma say, so only a file that is not says
  // saving is blocked. Either way the last good config stays on show.
  return { present: true, config: kept, problem: wellFormed(text) ? null : "does not parse" }
}

// Mirrors ichi.lua's M.well_formed: an object whose braces and brackets pair
// up, outside strings, to close exactly at the end. It is what decides
// whether ichi.lua blocks saving, so the shell reports that by the same test.
function wellFormed(text) {
  var s = String(text === undefined || text === null ? "" : text)
  var i = s.search(/\S/)
  if (i === -1 || s[i] !== "{") return false
  var stack = []
  for (; i < s.length; i++) {
    var c = s[i]
    if (c === '"') {
      // Skip the string, escapes included, so a brace in a name is not counted.
      for (i++; i < s.length && s[i] !== '"'; i++) {
        if (s[i] === "\\") i++
      }
      if (i >= s.length) return false
    } else if (c === "{" || c === "[") {
      stack.push(c === "{" ? "}" : "]")
    } else if (c === "}" || c === "]") {
      if (stack.pop() !== c) return false
      if (stack.length === 0) return /^\s*$/.test(s.slice(i + 1))
    }
  }
  return false
}

// Which state file is in use, by ichi.lua's rule: the new path when anything
// is there, else the pre-0.7 path when anything is there, else the new path.
// A read is null until its watch has reported.
function chooseState(current, previous) {
  var useCurrent = !!(current && current.present) || !(previous && previous.present)
  var read = useCurrent ? current : previous
  return {
    previous: !useCurrent,
    config: read && read.config ? read.config : defaultConfig(),
    problem: read ? read.problem : null,
  }
}

function needsLoader(hyprlandLua) {
  return String(hyprlandLua || "").indexOf(LOADER_MARK) === -1
}

function withLoader(hyprlandLua) {
  var text = String(hyprlandLua || "")
  if (!needsLoader(text)) return text
  if (text.length > 0 && text[text.length - 1] !== "\n") text += "\n"
  return text + "\n" + LOADER_LINE
}

function hyprctlEvalArgs(lua) {
  return ["hyprctl", "eval", "do\n" + String(lua) + "\nend"]
}

// Mirrors ichi.lua: exact connector name, or "desc:" matching any part of the
// description; first block wins. `monitor` is { name, description } or null.
function monitorBlock(config, monitor) {
  if (!monitor) return null
  for (var i = 0; i < config.monitors.length; i++) {
    var block = config.monitors[i]
    if (block.key.indexOf("desc:") === 0) {
      var desc = block.key.slice(5)
      if (desc !== "" && String(monitor.description || "").indexOf(desc) !== -1) return block
    } else if (block.key === monitor.name) {
      return block
    }
  }
  return null
}

// Whether Ichi runs on a monitor at all. A monitor with no block, and one
// whose block says nothing about it, is on.
function monitorEnabled(config, monitor) {
  var block = monitorBlock(config, monitor)
  return !(block && block.enabled === false)
}

function defaultsFor(config, monitor) {
  var out = {}
  for (var k in config.defaults) out[k] = config.defaults[k]
  var block = monitorBlock(config, monitor)
  if (block) {
    ["width", "height", "max_width", "max_height", "align_x", "align_y"].forEach(function (field) {
      if (block[field] !== undefined) out[field] = block[field]
    })
  }
  return out
}

// A default entry is shown with what it currently amounts to on this monitor.
// The width and height the panel's sliders show. A size entry has its own;
// anything else shows what touching one gives, the defaults for this monitor.
// An aspect ratio shows its scale instead, on a slider of its own.
function sliderSize(resolved, config, monitor) {
  if (resolved && resolved.mode === "size") return { width: resolved.width, height: resolved.height }
  var d = defaultsFor(config, monitor)
  return { width: d.width, height: d.height }
}

function resolve(entry, config, monitor) {
  if (entry && entry.mode === "default") {
    var d = defaultsFor(config, monitor)
    return { mode: "size", width: d.width, height: d.height }
  }
  return entry
}

function describe(entry, config, monitor) {
  if (!entry) return "off"
  var suffix = entry.mode === "default" ? " (default)" : ""
  entry = resolve(entry, config, monitor)
  if (entry.mode === "aspect") return entry.ratio[0] + ":" + entry.ratio[1] + (entry.scale < 100 ? ", " + entry.scale + "%" : "")
  return entry.width + "% x " + entry.height + "%" + suffix
}

function sameEntry(a, b) {
  if (!a || !b || a.mode !== b.mode) return false
  if (a.mode === "aspect") return a.ratio[0] === b.ratio[0] && a.ratio[1] === b.ratio[1] && a.scale === b.scale
  return a.mode === "default" || (a.width === b.width && a.height === b.height)
}

// The name of the preset the entry matches, if any.
function presetName(config, entry) {
  for (var i = 0; i < config.presets.length; i++) {
    if (sameEntry(config.presets[i].entry, entry)) return config.presets[i].name
  }
  return null
}

// Mirrors ichi.lua's entry_for: false is off, absent follows the defaults
// when all_workspaces is on.
function entryFor(config, key) {
  var entry = config.workspaces[key]
  if (entry === false) return null
  if (entry === undefined && config.settings.all_workspaces) return { mode: "default" }
  return entry || null
}

// Mirrors ichi.lua's workspace_label: with Omarchy numbering workspaces per
// monitor, in blocks of ten, a workspace is shown by its place in its block,
// as Omarchy's bar shows it. `perMonitor` says whether Omarchy's file that
// records the blocks exists. The key itself is never changed.
function workspaceLabel(key, perMonitor) {
  if (key === null || key === undefined) return null
  key = String(key)
  if (!perMonitor || !/^\d+$/.test(key) || Number(key) < 1) return key
  return String((Number(key) - 1) % 10 + 1)
}

// Hyprland's modifier bitmask. Rendered in the order Omarchy's own
// keybindings menu uses, so a shortcut reads the same in both places.
var MOD_BITS = [[64, "SUPER"], [1, "SHIFT"], [4, "CTRL"], [8, "ALT"],
  [2, "CAPS"], [16, "MOD2"], [32, "MOD3"], [128, "MOD5"]]

function modifierNames(modmask) {
  var mask = Number(modmask) || 0
  var names = []
  for (var i = 0; i < MOD_BITS.length; i++) {
    if (mask & MOD_BITS[i][0]) names.push(MOD_BITS[i][1])
  }
  return names
}

// The shortcuts list, from `hyprctl binds`. Only binds whose description the
// user wrote as "Ichi: ..." are ours: a Lua bind reports its dispatcher as
// "__lua" with an opaque arg, so nothing else in the record links a key to an
// Ichi action, and guessing from the arg would misattribute silently.
//
// Parsed from the plain text rather than `-j`, which Hyprland 0.56.0 emits as
// invalid JSON; Omarchy's keybindings menu avoids it for the same reason.
function ichiBinds(text) {
  var rows = []
  var current = null

  // A record is complete at the next `bind` line, a blank line, or the end of
  // the output, so every one of those flushes rather than just the blank.
  function flush() {
    if (!current) return
    var record = current
    current = null
    if (!record.description || record.description.indexOf("Ichi:") !== 0) return
    // A Lua bind reports its whole display key ("SUPER + code:20"); the
    // modifiers are carried by modmask already.
    var key = String(record.key || "")
    var plus = key.lastIndexOf(" + ")
    if (plus !== -1) key = key.slice(plus + 3)
    if (key === "" && record.keycode && record.keycode !== "0") key = "code:" + record.keycode
    if (key === "") return
    var mods = modifierNames(record.modmask).join(" ")
    rows.push({
      mods: mods,
      key: key,
      keys: mods !== "" ? mods + " + " + key : key,
      action: record.description.slice(5).trim(),
    })
  }

  var lines = String(text || "").split("\n")
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i]
    if (line.indexOf("bind") === 0) {
      flush()
      current = {}
      continue
    }
    if (!current) continue
    var match = /^\t([a-z]+): ?(.*)$/.exec(line)
    if (match) current[match[1]] = match[2]
    else flush()
  }
  flush()
  return collapseArrows(rows).slice(0, MAX_SHORTCUTS).map(function (row) {
    return { keys: clip(row.keys, DISPLAY.keys), action: clip(row.action, DISPLAY.action) }
  })
}

var ARROW_KEYS = ["LEFT", "RIGHT", "UP", "DOWN"]
var DIRECTION_WORDS = /\b(left|right|up|down|narrower|wider|taller|shorter|nudge|resize)\b/gi

// A description is about resizing if it names a size change outright, or pairs
// "nudge" or "resize" with a direction. "align left" names a direction too, and
// must not be relabelled as a resize.
function describesResize(action) {
  return /\b(narrower|wider|taller|shorter)\b/i.test(action)
    || (/\b(nudge|resize)\b/i.test(action) && /\b(left|right|up|down)\b/i.test(action))
}

// Four arrows under one set of modifiers, described alike but for the
// direction, are one row: "resize" on "<mods> + arrows". The direction words
// of both the old "nudge left" descriptions and the newer "narrower" ones are
// ignored, so either set collapses. A partial or differently described set
// keeps its own rows, since merging those would hide what a key does.
function collapseArrows(rows) {
  var groups = {}
  for (var i = 0; i < rows.length; i++) {
    if (ARROW_KEYS.indexOf(rows[i].key.toUpperCase()) === -1) continue
    var mods = rows[i].mods
    if (!groups[mods]) groups[mods] = []
    groups[mods].push(rows[i])
  }

  function remainder(action) {
    return action.replace(DIRECTION_WORDS, "").replace(/\s+/g, " ").trim()
  }

  var merged = {}
  for (var m in groups) {
    var group = groups[m]
    var keys = group.map(function (row) { return row.key.toUpperCase() }).sort().join()
    var rest = remainder(group[0].action)
    var alike = group.every(function (row) {
      return describesResize(row.action) && remainder(row.action) === rest
    })
    if (group.length === 4 && keys === ARROW_KEYS.slice().sort().join() && alike) merged[m] = rest
  }

  var out = []
  var placed = {}
  for (var j = 0; j < rows.length; j++) {
    var row = rows[j]
    var isArrow = ARROW_KEYS.indexOf(row.key.toUpperCase()) !== -1
    if (!isArrow || merged[row.mods] === undefined) {
      out.push(row)
      continue
    }
    if (placed[row.mods]) continue
    placed[row.mods] = true
    out.push({
      mods: row.mods,
      key: "arrows",
      keys: row.mods !== "" ? row.mods + " + arrows" : "arrows",
      action: merged[row.mods] !== "" ? "resize " + merged[row.mods] : "resize",
    })
  }
  return out
}

function padRight(text, width) {
  var out = String(text)
  while (out.length < width) out += " "
  return out
}

function sizeText(width, height) {
  return width + "% x " + height + "%"
}

// What a monitor block overrides, as prose. Only the fields it sets, since a
// block may carry a single one.
function monitorLine(block) {
  var parts = []
  if (block.width !== undefined && block.height !== undefined) parts.push(sizeText(block.width, block.height))
  else if (block.width !== undefined) parts.push("width " + block.width + "%")
  else if (block.height !== undefined) parts.push("height " + block.height + "%")
  if (block.max_width > 0) parts.push("max width " + block.max_width + "px")
  if (block.max_height > 0) parts.push("max height " + block.max_height + "px")
  if (block.align_x !== undefined || block.align_y !== undefined) {
    parts.push("align " + (block.align_x === undefined ? 50 : block.align_x) + "/" + (block.align_y === undefined ? 50 : block.align_y))
  }
  // First, because it decides whether the rest of the block does anything.
  if (block.enabled === false) parts.unshift("Ichi off")
  return parts.length > 0 ? block.key + ": " + parts.join(", ") : block.key
}

// status() as plain text, which is what `ichi status` prints. Scripts want
// statusJson() instead. Rows that carry nothing are left out rather than
// printed empty, so a stock setup stays short.
function statusText(s, lastError) {
  var rows = [["Workspace", s.workspace === null ? "none focused"
    : s.label && s.label !== s.workspace ? s.label + " (Hyprland's " + s.workspace + ")"
    : s.workspace]]
  if (s.problem) rows.push(["Saving", "blocked: " + s.problem])
  // The last action that did not reach Hyprland. Not in status_json, whose
  // document is promised; cleared by the next one that does.
  if (lastError) rows.push(["Last error", lastError])
  rows.push(["Inset", s.paused ? s.summary + " (paused)"
    : s.monitorEnabled === false ? s.summary + " (this monitor is off)"
    : s.summary])
  if (s.preset) rows.push(["Preset", s.preset])
  rows.push(["Default", sizeText(s.defaults.width, s.defaults.height)])
  if (s.defaults.max_width > 0 || s.defaults.max_height > 0) {
    var caps = []
    if (s.defaults.max_width > 0) caps.push("width " + s.defaults.max_width + "px")
    if (s.defaults.max_height > 0) caps.push("height " + s.defaults.max_height + "px")
    rows.push(["Max", caps.join(", ")])
  }
  if (s.defaults.align_x !== undefined || s.defaults.align_y !== undefined) {
    rows.push(["Align", (s.defaults.align_x === undefined ? 50 : s.defaults.align_x) + " across, "
      + (s.defaults.align_y === undefined ? 50 : s.defaults.align_y) + " down"])
  }
  if (s.monitor) rows.push(["Monitor", monitorLine(s.monitor)])
  if (s.presets.length > 0) rows.push(["Presets", s.presets.join(", ")])
  rows.push(["On", s.settings.all_workspaces ? "every workspace, unless it opts out"
    : (s.workspaces.length > 0 ? s.workspaces.join(", ") : "no workspace yet")])
  rows.push(["Step", s.settings.step + ", fine " + s.settings.fine_step])
  if (s.settings.max_windows > 1) rows.push(["Windows", "up to " + s.settings.max_windows])
  rows.push(["Notify", s.settings.notify])
  return rows.map(function (row) { return padRight(row[0], 12) + row[1] }).join("\n")
}

// `activeWorkspace` is the focused workspace's name, which is its number on a
// numeric workspace. `problem` says why saving is blocked, if it is.
// `perMonitor` is workspaceLabel's.
function status(config, activeWorkspaceId, monitor, problem, perMonitor) {
  var key = activeWorkspaceId === null || activeWorkspaceId === undefined ? null : String(activeWorkspaceId)
  var entry = key !== null ? entryFor(config, key) : null
  return {
    workspace: key,
    // How the workspace is shown: the bar's number for it. Commands and the
    // config take `workspace`.
    label: workspaceLabel(key, perMonitor),
    problem: problem || null,
    enabled: entry !== null,
    entry: entry,
    summary: describe(entry, config, monitor),
    // The size this workspace has, or would have if switched on, so a caller
    // does not re-derive what "follows the defaults" means on this monitor.
    // Never null while a workspace is focused: the panel shows live controls
    // on a workspace that is off, and they need something to show.
    resolved: key === null ? null : resolve(entry || { mode: "default" }, config, monitor),
    settings: config.settings,
    defaults: config.defaults,
    paused: config.settings.paused,
    monitor: monitorBlock(config, monitor),
    // Whether Ichi runs on this workspace's monitor. Separate from `enabled`,
    // which is about the workspace: a workspace can be on while the monitor
    // it sits on is off, and gets its inset back when the monitor comes on.
    monitorEnabled: monitorEnabled(config, monitor),
    preset: presetName(config, entry),
    presets: config.presets.map(function (p) { return p.name }),
    workspaces: Object.keys(config.workspaces).filter(function (k) { return config.workspaces[k] !== false })
      .sort(function (a, b) {
        var na = Number(a), nb = Number(b)
        if (isFinite(na) && isFinite(nb)) return na - nb
        if (isFinite(na)) return -1
        if (isFinite(nb)) return 1
        return a < b ? -1 : a > b ? 1 : 0
      }),
  }
}
