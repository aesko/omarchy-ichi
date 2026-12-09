-- Ichi: the Hyprland side of the io.github.aesko.ichi plugin.
--
-- On an opted-in workspace holding one tiled window (or up to
-- settings.max_windows of them), widen that workspace's outer gaps so the
-- window occupies a percentage of the usable area (size mode) or a box of a
-- given aspect ratio, at a percentage of the largest that fits (aspect mode).
-- One tiled window more than that restores normal gaps. A tabbed group
-- counts as one, since it occupies one tile however many windows it holds.
-- Floating windows are neither counted nor touched. Nothing here floats or
-- moves a window: a tiled window reflows on its own after a monitor teardown,
-- which is the point.
--
-- Loaded by a guarded dofile line in ~/.config/hypr/hyprland.lua that the
-- shell plugin installs. Everything hangs off the global `ichi` table so
-- keybinds and `hyprctl eval` can drive it. Lua is the only writer of the
-- state file; the shell plugin reads it.

ichi = ichi or {}
local M = ichi

local HOME = os.getenv("HOME") or ""
local CONFIG_DIR = os.getenv("XDG_CONFIG_HOME") or (HOME .. "/.config")

-- The state file. To keep it somewhere else, set this after the dofile line
-- and call ichi.load().
M.config_path = CONFIG_DIR .. "/ichi/ichi.json"
-- Where it lived before 0.7, under Omarchy's directory. While nothing exists
-- at config_path, a file here is read and written where it is, never moved,
-- so a link into a dotfiles repo keeps working.
M.previous_config_path = CONFIG_DIR .. "/omarchy/ichi.json"

-- Omarchy's own workspace state, read and never written, so Ichi can talk
-- about a workspace the way Omarchy's bar does. Without Omarchy neither path
-- exists and nothing changes.
local STATE_HOME = os.getenv("XDG_STATE_HOME")
if STATE_HOME == nil or STATE_HOME == "" then
  STATE_HOME = HOME .. "/.local/state"
end
M.monitor_workspaces_path = STATE_HOME .. "/omarchy/monitor-workspaces"
M.workspace_layouts_dir = STATE_HOME .. "/omarchy/workspace-layouts"

-- Every size is clamped between these, in percent of the usable area. The
-- floor was a setting, min_percent, until 0.7; lowering it later breaks
-- nothing, raising it would clamp sizes people have stored.
M.limits = { min = 10, max = 100 }
-- The largest pixel cap, max_width or max_height, that a setting or the file
-- can hold: far past any display, and small enough to stay an integer, so a
-- hand-edited 1e20 cannot stop the file being saved.
M.max_cap = 100000
-- Hyprland's own layouts. Anything else is a plugin-registered layout that
-- owns how its workspace tiles, and Ichi yields to it.
M.builtin_layouts = { dwindle = true, master = true, scrolling = true, monocle = true }

-- Notification levels: "never" is silent, "changes" reports toggles, resets
-- and setting changes, "always" also reports every arrow-key nudge.
M.notify_levels = { never = 0, changes = 1, always = 2 }

local function default_config()
  return {
    settings = { step = 5, fine_step = 1, notify = "changes", all_workspaces = false, max_windows = 1, paused = false },
    defaults = { width = 70, height = 80, max_width = 0, max_height = 0, align_x = 50, align_y = 50 },
    -- Ordered, first match wins: { key = "desc:..." or "DP-1", width?, height?, max_width?, max_height?, align_x?, align_y? }
    monitors = {},
    -- Ordered, for cycling: { name = "reading", entry = <normalized entry> }
    presets = {},
    workspaces = {},
  }
end

M.config = default_config()

-- Workspaces enabled at some point this session, so disabling one still gets
-- its gaps reset instead of keeping the last inset that was applied.
local touched = {}
local warned = { builtin = false, layouts = {} }

-- ------------------------------------------------------------------ pure --

local function clamp(value, lo, hi)
  return math.max(lo, math.min(hi, value))
end

-- Entry shapes: { mode = "default" } follows the defaults (JSON `true`),
-- "size" is a share of the usable area, "aspect" a ratio at a scale: the
-- percent of the largest box of that ratio, 100 when the file leaves it out.
function M.normalize_entry(entry, defaults)
  defaults = defaults or M.config.defaults
  if entry == true then
    return { mode = "default" }
  end
  if type(entry) ~= "table" then
    return nil
  end

  if entry.mode == "default" then
    return { mode = "default" }
  end

  if entry.mode == "aspect" then
    local rw, rh = tonumber(entry.ratio_w), tonumber(entry.ratio_h)
    if not rw or not rh or rw <= 0 or rh <= 0 then
      return nil
    end
    local scale = clamp(math.floor(tonumber(entry.scale) or 100), M.limits.min, M.limits.max)
    return { mode = "aspect", ratio_w = rw, ratio_h = rh, scale = scale }
  end

  return {
    mode = "size",
    width = clamp(math.floor(tonumber(entry.width) or defaults.width), M.limits.min, M.limits.max),
    height = clamp(math.floor(tonumber(entry.height) or defaults.height), M.limits.min, M.limits.max),
  }
end

-- A monitor block matches by connector name exactly, or, with a "desc:"
-- prefix, by any part of the description Hyprland reports. Names change when
-- a dock is replugged; descriptions do not.
function M.monitor_block(mon)
  if mon == nil then
    return nil
  end
  for _, block in ipairs(M.config.monitors) do
    local desc = block.key:match("^desc:(.*)$")
    if desc then
      if desc ~= "" and (mon.description or ""):find(desc, 1, true) then
        return block
      end
    elseif block.key == mon.name then
      return block
    end
  end
  return nil
end

-- Whether Ichi runs on a display at all. A monitor Hyprland has not named
-- yet is not a display anyone has switched off, so it counts as on.
function M.monitor_enabled(mon)
  local block = M.monitor_block(mon)
  return not (block and block.enabled == false)
end

-- The defaults as seen from one monitor: its block overrides field by field.
function M.defaults_for(mon)
  local out = {}
  for k, v in pairs(M.config.defaults) do
    out[k] = v
  end
  local block = M.monitor_block(mon)
  if block then
    for _, k in ipairs({ "width", "height", "max_width", "max_height", "align_x", "align_y" }) do
      if block[k] ~= nil then
        out[k] = block[k]
      end
    end
  end
  return out
end

-- The concrete size or aspect an entry stands for on a monitor, plus the pixel
-- caps that apply to it: a default entry becomes whatever the defaults, and
-- the monitor's overrides, say right now.
function M.resolve(entry, mon)
  if entry == nil then
    return nil
  end
  local defaults = M.defaults_for(mon)
  local out
  if entry.mode == "default" then
    out = M.normalize_entry({ mode = "size" }, defaults)
  else
    out = {}
    for k, v in pairs(entry) do
      out[k] = v
    end
  end
  out.max_width = defaults.max_width or 0
  out.max_height = defaults.max_height or 0
  out.align_x = defaults.align_x or 50
  out.align_y = defaults.align_y or 50
  return out
end

-- A monitor's size in the units gaps are laid out in. Hyprland reports width
-- and height as the mode's pixels, before the scale divides them and before a
-- quarter turn swaps them; the reserved area and gaps are already scaled.
function M.logical_size(mon)
  local scale = tonumber(mon.scale) or 1
  if scale <= 0 then
    scale = 1
  end
  local w, h = mon.width / scale, mon.height / scale
  if (tonumber(mon.transform) or 0) % 2 == 1 then
    w, h = h, w
  end
  return w, h
end

-- The box an entry asks for in a usable area, in the same units. A positive
-- max_width or max_height caps it in pixels; an aspect box is the largest of
-- its ratio that fits, at its scale, and a cap shrinks it on both sides to
-- keep the ratio.
function M.box_for(usable_w, usable_h, entry)
  local box_w, box_h
  local max_w, max_h = entry.max_width or 0, entry.max_height or 0
  if entry.mode == "aspect" then
    if usable_w * entry.ratio_h > usable_h * entry.ratio_w then
      box_h = usable_h
      box_w = usable_h * entry.ratio_w / entry.ratio_h
    else
      box_w = usable_w
      box_h = usable_w * entry.ratio_h / entry.ratio_w
    end
    local shrink = (entry.scale or 100) / 100
    if max_w > 0 then
      shrink = math.min(shrink, max_w / box_w)
    end
    if max_h > 0 then
      shrink = math.min(shrink, max_h / box_h)
    end
    box_w, box_h = box_w * shrink, box_h * shrink
  else
    box_w = usable_w * entry.width / 100
    box_h = usable_h * entry.height / 100
    if max_w > 0 then
      box_w = math.min(box_w, max_w)
    end
    if max_h > 0 then
      box_h = math.min(box_h, max_h)
    end
  end
  return box_w, box_h
end

-- A monitor's area less what bars and panels reserve, in the units gaps are
-- laid out in.
function M.usable_size(mon)
  local reserved = mon.reserved or {}
  local logical_w, logical_h = M.logical_size(mon)
  return logical_w - (reserved.left or 0) - (reserved.right or 0),
    logical_h - (reserved.top or 0) - (reserved.bottom or 0)
end

-- Outer gaps that leave the entry's box in a usable area, centred unless
-- align_x or align_y on the entry say otherwise (0 is the left or top edge,
-- 100 the right or bottom). Never smaller than the base gaps, so an inset of
-- 100% is exactly normal.
function M.gaps_for(usable_w, usable_h, entry, base)
  local box_w, box_h = M.box_for(usable_w, usable_h, entry)

  local slack_w, slack_h = usable_w - box_w, usable_h - box_h
  local left = math.floor(slack_w * (entry.align_x or 50) / 100)
  local top = math.floor(slack_h * (entry.align_y or 50) / 100)
  return {
    left = math.max(left, base.left or 0),
    right = math.max(math.floor(slack_w) - left, base.right or 0),
    top = math.max(top, base.top or 0),
    bottom = math.max(math.floor(slack_h) - top, base.bottom or 0),
  }
end

-- The config is a fixed, flat shape, so this reads JSON only as far as it
-- needs to: a hand-edit that gets something wrong loses that entry, not the
-- file. Within that, every value is read the way the panel's JSON.parse reads
-- it, so the two never show and apply different settings. Keys are read as
-- real JSON strings. A workspace key is the live
-- workspace's name, which M.json_string escapes rather than rewrites, so a
-- reader that took the text between two quotes would never find a name with
-- a quote or backslash in it again, and one with a brace in it would end its
-- block early.

-- A code point as UTF-8. Arithmetic rather than bit operators, which Lua 5.1
-- and LuaJIT cannot even parse.
local function utf8_bytes(code)
  if code < 0x80 then
    return string.char(code)
  elseif code < 0x800 then
    return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
  elseif code < 0x10000 then
    return string.char(0xE0 + math.floor(code / 0x1000), 0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
  end
  return string.char(0xF0 + math.floor(code / 0x40000), 0x80 + math.floor(code / 0x1000) % 0x40,
    0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
end

local ESCAPES = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }

-- The JSON string whose opening quote is at `pos`: its decoded text, and
-- where what follows the closing quote starts. Nil when it does not close or
-- holds an escape JSON does not have.
local function read_string(text, pos)
  local out, i = {}, pos + 1
  while true do
    local stop = text:find('[\\"]', i)
    if stop == nil then
      return nil
    end
    out[#out + 1] = text:sub(i, stop - 1)
    if text:sub(stop, stop) == '"' then
      return table.concat(out), stop + 1
    end
    local e = text:sub(stop + 1, stop + 1)
    if e == "u" then
      local hex = text:match("^%x%x%x%x", stop + 2)
      if hex == nil then
        return nil
      end
      local code = tonumber(hex, 16)
      i = stop + 6
      -- A character past the first plane comes as a pair of surrogates.
      local low = code >= 0xD800 and code < 0xDC00 and text:match("^\\u([dD][c-fC-F]%x%x)", i)
      if low then
        code = 0x10000 + (code - 0xD800) * 0x400 + (tonumber(low, 16) - 0xDC00)
        i = i + 6
      end
      out[#out + 1] = utf8_bytes(code)
    elseif ESCAPES[e] then
      out[#out + 1] = ESCAPES[e]
      i = stop + 2
    else
      return nil
    end
  end
end

-- Where the string opening at `pos` ends, whatever its escapes say: the
-- position after its closing quote, or nil when it has none.
local function skip_string(text, pos)
  repeat
    pos = text:find('[\\"]', pos + 1)
    if pos == nil then
      return nil
    end
    local escape = text:sub(pos, pos) == "\\"
    if escape then
      pos = pos + 1
    end
  until not escape
  return pos + 1
end

-- Where the object or array opening at `open` closes, with strings skipped so
-- a brace in a name is not counted; nil when it does not close.
local function closing(text, open)
  local depth, pos = 0, open
  while true do
    pos = text:find('[{}%[%]"]', pos)
    if pos == nil then
      return nil
    end
    local c = text:sub(pos, pos)
    if c == '"' then
      pos = skip_string(text, pos)
      if pos == nil then
        return nil
      end
    else
      depth = depth + ((c == "{" or c == "[") and 1 or -1)
      if depth == 0 then
        return pos
      end
      pos = pos + 1
    end
  end
end

-- The JSON value at `pos`, as a kind, a value and where it ends. An object or
-- array comes back as the text between its brackets, a string decoded, a
-- number as a number. Anything else, a typo or a number too large to be
-- finite, is "unusable", as the shell side's JSON.parse and isFinite would
-- make it; the kind is nil only when nothing after it can be found.
local function read_value(text, pos)
  local c = text:sub(pos, pos)
  if c == "{" or c == "[" then
    local close = closing(text, pos)
    if close == nil then
      return nil
    end
    return c == "{" and "object" or "array", text:sub(pos + 1, close - 1), close + 1
  elseif c == '"' then
    local s, after = read_string(text, pos)
    if s then
      return "string", s, after
    end
    after = skip_string(text, pos)
    if after == nil then
      return nil
    end
    return "unusable", nil, after
  end
  local word = text:match("^%a+", pos)
  if word == "true" or word == "false" then
    return "boolean", word == "true", pos + #word
  elseif word == "null" then
    return "null", nil, pos + 4
  end
  -- JSON's number grammar: a fraction and an exponent are both allowed, so
  -- 6.5e1 is 65 here as it is in the panel.
  local stop = text:match("^-?%d+()", pos)
  if stop == nil then
    return "unusable", nil, pos
  end
  stop = text:match("^%.%d+()", stop) or stop
  stop = text:match("^[eE][+-]?%d+()", stop) or stop
  local n = tonumber(text:sub(pos, stop - 1))
  if n == nil or n ~= n or n == math.huge or n == -math.huge then
    return "unusable", nil, stop
  end
  return "number", n, stop
end

-- The members of an object's body, in file order, as { key, kind, value }
-- (see read_value). Only the object's own members: what is inside a nested
-- object, an array or a string is passed over with it. A key given twice
-- keeps its first place and takes its last value, as JSON.parse does, and a
-- key that is empty or does not decode is left out.
local function members(body)
  local list, index, pos = {}, {}, 1
  while true do
    local quote = body:find('"', pos, true)
    if quote == nil then
      return list
    end
    local key, after = read_string(body, quote)
    if after == nil then
      key, after = nil, skip_string(body, quote)
      if after == nil then
        return list
      end
    end
    pos = after
    local at = body:match("^%s*:%s*()", after)
    if at then
      local kind, value, stop = read_value(body, at)
      if kind == nil then
        return list
      end
      pos = stop
      if key ~= nil and key ~= "" then
        local i = index[key]
        if i then
          list[i].kind, list[i].value = kind, value
        else
          list[#list + 1] = { key = key, kind = kind, value = value }
          index[key] = #list
        end
      end
    end
  end
end

-- An object's members by key.
local function fields(body)
  local by_key = {}
  for _, m in ipairs(members(body or "")) do
    by_key[m.key] = m
  end
  return by_key
end

-- A field's value when it is of that kind, else nil: "65", null, true or
-- [65] where a number belongs mean the field is not set, not 65 or 0.
local function field(f, key, kind)
  local m = f[key]
  if m and m.kind == kind then
    return m.value
  end
  return nil
end

-- The values of an array's body, in order, as { kind, value }.
local function elements(body)
  local list, pos = {}, 1
  while true do
    pos = body:match("^[%s,]*()", pos)
    if pos > #body then
      return list
    end
    local kind, value, stop = read_value(body, pos)
    if kind == nil or stop == pos then
      return list
    end
    list[#list + 1] = { kind = kind, value = value }
    pos = stop
  end
end

-- The document's own blocks by name: only its top-level members count, so a
-- preset or workspace named "workspaces" is not taken for the block itself.
local function blocks(text)
  local found = {}
  local open = text:find("{", 1, true)
  local close = open and closing(text, open)
  if close then
    for _, m in ipairs(members(text:sub(open + 1, close - 1))) do
      if m.kind == "object" then
        found[m.key] = m.value
      end
    end
  end
  return found
end

-- One "{ ... }" entry body, or nil when it does not describe anything usable.
local function parse_entry(body, defaults)
  local f = fields(body)
  local ratio = elements(field(f, "ratio", "array") or "")
  local function number_at(i)
    return ratio[i] and ratio[i].kind == "number" and ratio[i].value or nil
  end
  return M.normalize_entry({
    mode = field(f, "mode", "string"),
    width = field(f, "width", "number"),
    height = field(f, "height", "number"),
    ratio_w = number_at(1),
    ratio_h = number_at(2),
    scale = field(f, "scale", "number"),
  }, defaults)
end

function M.parse_config(text)
  local cfg = default_config()
  if type(text) ~= "string" then
    return cfg
  end

  local top = blocks(text)
  local defaults = fields(top.defaults)
  local settings = fields(top.settings)
  local min = M.limits.min
  local function number(f, key, fallback)
    return math.floor(field(f, key, "number") or fallback)
  end
  cfg.defaults.width = clamp(number(defaults, "width", 70), min, M.limits.max)
  cfg.defaults.height = clamp(number(defaults, "height", 80), min, M.limits.max)
  cfg.defaults.max_width = clamp(number(defaults, "max_width", 0), 0, M.max_cap)
  cfg.defaults.max_height = clamp(number(defaults, "max_height", 0), 0, M.max_cap)
  cfg.defaults.align_x = clamp(number(defaults, "align_x", 50), 0, 100)
  cfg.defaults.align_y = clamp(number(defaults, "align_y", 50), 0, 100)
  cfg.settings.step = clamp(number(settings, "step", 5), 1, 25)
  cfg.settings.fine_step = clamp(number(settings, "fine_step", 1), 1, 25)
  local notify = field(settings, "notify", "string")
  if M.notify_levels[notify] then
    cfg.settings.notify = notify
  end
  cfg.settings.all_workspaces = field(settings, "all_workspaces", "boolean") == true
  cfg.settings.paused = field(settings, "paused", "boolean") == true
  cfg.settings.max_windows = clamp(number(settings, "max_windows", 1), 1, 10)

  for _, m in ipairs(members(top.monitors or "")) do
    if m.kind == "object" then
      local f = fields(m.value)
      local block = { key = m.key }
      for _, key in ipairs({ "width", "height" }) do
        local v = field(f, key, "number")
        if v then
          block[key] = clamp(math.floor(v), min, M.limits.max)
        end
      end
      for _, key in ipairs({ "max_width", "max_height" }) do
        local v = field(f, key, "number")
        if v then
          block[key] = clamp(math.floor(v), 0, M.max_cap)
        end
      end
      for _, key in ipairs({ "align_x", "align_y" }) do
        local v = field(f, key, "number")
        if v then
          block[key] = clamp(math.floor(v), 0, 100)
        end
      end
      -- Only a literal false switches a display off. An absent field, and
      -- anything that is not a boolean, leave it on: a veto should have to be
      -- asked for, not arrived at by a typo.
      if field(f, "enabled", "boolean") == false then
        block.enabled = false
      end
      cfg.monitors[#cfg.monitors + 1] = block
    end
  end

  -- Presets keep file order, which is the cycling order.
  for _, m in ipairs(members(top.presets or "")) do
    local entry
    if m.value == true then
      entry = { mode = "default" }
    elseif m.kind == "object" then
      entry = parse_entry(m.value, cfg.defaults)
    end
    if entry then
      cfg.presets[#cfg.presets + 1] = { name = m.key, entry = entry }
    end
  end

  -- Keys are workspace names. Hyprland names a numeric workspace by its
  -- number, so "2" keeps meaning workspace 2 and a 0.3 config still loads.
  -- An explicit false is an off, which only means something with
  -- all_workspaces on.
  for _, m in ipairs(members(top.workspaces or "")) do
    if m.value == true then
      cfg.workspaces[m.key] = { mode = "default" }
    elseif m.value == false then
      cfg.workspaces[m.key] = false
    elseif m.kind == "object" then
      cfg.workspaces[m.key] = parse_entry(m.value, cfg.defaults)
    end
  end

  return cfg
end

-- Every string this file writes into the document goes through here. Preset
-- names have the two characters that would end a JSON string taken out of
-- them when they are set, but a workspace key is the live workspace's name,
-- and a monitor key part of what the display reports, and neither can be
-- rewritten without losing what it points at, so they are escaped instead and
-- parse_config decodes them. Control characters go too: a raw newline
-- inside a string is invalid JSON, and one such key used to cost the whole
-- document -- the shell side drops a file it cannot parse and sits on the last
-- good one, so the widget quietly stops following along.
function M.json_string(value)
  local escaped = tostring(value)
    :gsub('[\\"]', "\\%0")
    :gsub("%c", function(c) return string.format("\\u%04x", c:byte()) end)
  return '"' .. escaped .. '"'
end

-- The fields of a defaults-like table: width and height when present, caps
-- only when set, alignment only off the centre, since that is what an absent
-- field means in the defaults. A monitor block (`layered`) is different: an
-- absent field there means "as the defaults say", so a cap of 0 or an
-- alignment of 50 is an override like any other and is written as it is.
function M.encode_size(d, layered)
  local parts = {}
  for _, k in ipairs({ "width", "height" }) do
    if d[k] ~= nil then
      parts[#parts + 1] = string.format('"%s": %d', k, d[k])
    end
  end
  for _, k in ipairs({ "max_width", "max_height" }) do
    if d[k] ~= nil and (layered or d[k] > 0) then
      parts[#parts + 1] = string.format('"%s": %d', k, d[k])
    end
  end
  for _, k in ipairs({ "align_x", "align_y" }) do
    if d[k] ~= nil and (layered or d[k] ~= 50) then
      parts[#parts + 1] = string.format('"%s": %d', k, d[k])
    end
  end
  return table.concat(parts, ", ")
end

local function encode_monitors(monitors)
  if #monitors == 0 then
    return ""
  end
  local lines = {}
  for _, block in ipairs(monitors) do
    -- encode_size covers the fields defaults and presets share; `enabled` is
    -- a monitor's alone, and would be dropped on the next save without this.
    local body = M.encode_size(block, true)
    if block.enabled == false then
      body = body == "" and '"enabled": false' or (body .. ', "enabled": false')
    end
    lines[#lines + 1] = string.format('    %s: { %s }', M.json_string(block.key), body)
  end
  return '  "monitors": {\n' .. table.concat(lines, ",\n") .. "\n  },\n"
end

function M.encode_entry(e)
  if e == false then
    return "false"
  elseif e.mode == "default" then
    return "true"
  elseif e.mode == "aspect" then
    -- Left out at 100, so a file from before 1.1 is written back unchanged.
    if (e.scale or 100) == 100 then
      return string.format('{ "mode": "aspect", "ratio": [%g, %g] }', e.ratio_w, e.ratio_h)
    end
    return string.format('{ "mode": "aspect", "ratio": [%g, %g], "scale": %d }', e.ratio_w, e.ratio_h, e.scale)
  end
  return string.format('{ "mode": "size", "width": %d, "height": %d }', e.width, e.height)
end

local function encode_presets(presets)
  if #presets == 0 then
    return ""
  end
  local lines = {}
  for _, p in ipairs(presets) do
    lines[#lines + 1] = string.format('    %s: %s', M.json_string(p.name), M.encode_entry(p.entry))
  end
  return '  "presets": {\n' .. table.concat(lines, ",\n") .. "\n  },\n"
end

function M.encode_config(cfg)
  local ids = {}
  for id in pairs(cfg.workspaces) do
    ids[#ids + 1] = id
  end
  -- Numeric workspaces in numeric order, then named ones alphabetically, so
  -- the file reads the way a person would write it. Only digits make a
  -- number here: tonumber would read "2 " and "0x2" as 2 too, and two keys
  -- that tie come out in whatever order the table held them, so the same
  -- config could be written two ways. Equal numbers, "7" and "07", go by
  -- their text.
  local function numeric(key)
    return key:match("^%-?%d+$") and tonumber(key)
  end
  table.sort(ids, function(a, b)
    local na, nb = numeric(a), numeric(b)
    if na and nb and na ~= nb then
      return na < nb
    elseif na and nb then
      return a < b
    elseif na then
      return true
    elseif nb then
      return false
    end
    return a < b
  end)

  local lines = {}
  for _, id in ipairs(ids) do
    lines[#lines + 1] = string.format('    %s: %s', M.json_string(id), M.encode_entry(cfg.workspaces[id]))
  end

  return string.format(
    '{\n  "settings": { "step": %d, "fine_step": %d, "notify": %s, "all_workspaces": %s, "max_windows": %d, "paused": %s },\n  "defaults": { %s },\n%s%s  "workspaces": {\n%s\n  }\n}\n',
    cfg.settings.step,
    cfg.settings.fine_step,
    M.json_string(cfg.settings.notify),
    tostring(cfg.settings.all_workspaces),
    cfg.settings.max_windows,
    tostring(cfg.settings.paused),
    M.encode_size(cfg.defaults),
    encode_monitors(cfg.monitors),
    encode_presets(cfg.presets),
    table.concat(lines, ",\n")
  )
end

-- ----------------------------------------------------------------- files --

local ENOENT = 2

-- A file's text, or nil and why: "missing" when nothing is there, or
-- "unreadable" when something is but cannot be read, such as a file whose
-- permissions changed or a directory in its place. Only "missing" means
-- there is nothing to lose.
local function read_file(path)
  local file, _, code = io.open(path, "r")
  if not file then
    return nil, code == ENOENT and "missing" or "unreadable"
  end
  local text = file:read("*a")
  file:close()
  if text == nil then
    return nil, "unreadable"
  end
  return text
end

-- Whether anything is at a path, readable or not.
local function present(path)
  local file, _, code = io.open(path, "r")
  if file then
    file:close()
    return true
  end
  return code ~= ENOENT
end

local function shell_quote(value)
  return "'" .. (tostring(value):gsub("'", "'\\''")) .. "'"
end

local function shown(path)
  if HOME ~= "" and path:sub(1, #HOME + 1) == HOME .. "/" then
    return "~" .. path:sub(#HOME + 1)
  end
  return path
end

-- Where a path really points once every link is followed, even to a file or
-- directory that does not exist yet. Nil when that cannot be worked out, and
-- then a save must not rename over the path, which may be a link.
local function real_path(path)
  local pipe = io.popen and io.popen("readlink -m -- " .. shell_quote(path) .. " 2>/dev/null")
  if not pipe then
    return nil
  end
  local out = pipe:read("*l")
  pipe:close()
  if out == nil or out == "" then
    return nil
  end
  return out
end

-- Six random bytes from /dev/urandom, hex-encoded, or nil if it cannot be
-- read. A fixed name here would let a symlink planted ahead of time catch
-- the write the way install-hyprland-loader.sh's old fallback did; this
-- makes the name unpredictable instead of checking it right before opening
-- it, which is a race the check can lose. `io.open` still has no O_EXCL, so
-- a suffix that happened to already exist would still be opened through --
-- unlike the loader script's `mktemp`, Lua's stdlib has no way to refuse
-- that. 48 bits of randomness is what stands in for it here.
local function random_suffix()
  local f = io.open("/dev/urandom", "rb")
  if not f then
    return nil
  end
  local bytes = f:read(6)
  f:close()
  if not bytes or #bytes < 6 then
    return nil
  end
  return (bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

-- Replace the file whole: write a sibling with an unpredictable name, then
-- rename it over, so a crash or a full disk mid-write leaves the previous
-- file. `path` has its links resolved already, so a link into a dotfiles
-- repo survives. When the sibling cannot be named, written or moved, the
-- file is left exactly as it was.
local function replace_file(path, text)
  local suffix = random_suffix()
  if not suffix then
    return false
  end
  local tmp = path .. ".tmp-" .. suffix
  local file = io.open(tmp, "w")
  if not file then
    return false
  end
  local written = file:write(text)
  local closed = file:close()
  if written and closed and os.rename(tmp, path) then
    return true
  end
  os.remove(tmp)
  return false
end

-- Write through the path, following any link. Only for a path whose links
-- could not be resolved, where a rename might turn a link into a file.
local function write_in_place(path, text)
  local file = io.open(path, "w")
  if not file then
    return false
  end
  local written = file:write(text)
  local closed = file:close()
  return written ~= nil and closed == true
end

-- For a change that did not reach the file. Shown whatever settings.notify
-- says, and from the panel too: a change that only looks saved is worse than
-- a notification.
local function alert(message)
  if hl and hl.exec_cmd then
    hl.exec_cmd(M.notify_command(message))
  end
end

-- Whether text is shaped like a whole JSON object: it opens with a brace, and
-- its braces and brackets pair up, outside strings, to close exactly at the
-- end. parse_config forgives a bad entry, which is right for a typo, but a
-- file cut short reads as a block with nothing in it, and saving that would
-- delete every workspace the lost half held.
function M.well_formed(text)
  local pos = text:match("^%s*(){")
  if pos == nil then
    return false
  end
  local closer = { ["{"] = "}", ["["] = "]" }
  local stack = {}
  while true do
    pos = text:find('[{}%[%]"]', pos)
    if pos == nil then
      return false
    end
    local c = text:sub(pos, pos)
    if c == '"' then
      -- Skip the string, escapes included, so a brace in a name is not counted.
      repeat
        pos = text:find('[\\"]', pos + 1)
        if pos == nil then
          return false
        end
        local escape = text:sub(pos, pos) == "\\"
        if escape then
          pos = pos + 1
        end
      until not escape
    elseif closer[c] then
      stack[#stack + 1] = closer[c]
    elseif table.remove(stack) ~= c then
      return false
    elseif #stack == 0 then
      return text:find("^%s*$", pos + 1) ~= nil
    end
    pos = pos + 1
  end
end

-- Why saving is blocked, or nil while it is not: "does not parse" or "cannot
-- be read". Ichi keeps running on the last good settings and writes nothing
-- while that lasts, so what is in the file, a hand-edit in progress or a
-- write cut short, is still there to fix.
M.blocked = nil

-- What has been said about the current trouble: at load, when a refused save
-- first happens, and when a save first fails. Each is said once until the
-- trouble clears, so a held arrow key does not raise a notification a step.
local told = { load = false, refused = false, failed = false }

-- The file in use: config_path, unless nothing is there and a file from
-- before 0.7 is.
function M.state_path()
  if M.previous_config_path and not present(M.config_path) and present(M.previous_config_path) then
    return M.previous_config_path
  end
  return M.config_path
end

-- The file load() and save() last agreed on: its path, the text it holds, and
-- where the path really points, which save() works out when it first needs it
-- (false when it cannot). The shell asks for a load after every save, so an
-- unchanged file costs a comparison rather than a parse.
local in_use = { path = nil, text = nil, target = nil }

function M.save()
  if in_use.path == nil then
    in_use.path = M.state_path()
  end
  if M.blocked then
    if not told.refused then
      told.refused = true
      alert(string.format("Ichi: not saved, because %s %s. Fix it, or delete it to start over.", shown(in_use.path), M.blocked))
    end
    return false
  end
  if in_use.target == nil then
    in_use.target = real_path(in_use.path) or false
  end

  local text = M.encode_config(M.config)
  local saved
  if in_use.target then
    if not present(in_use.target) then
      -- The first save, or the file was deleted: make sure its directory exists.
      local dir = in_use.target:match("^(.*)/")
      if dir then
        os.execute("mkdir -p " .. shell_quote(dir))
      end
    end
    saved = replace_file(in_use.target, text)
  else
    saved = write_in_place(in_use.path, text)
  end

  if saved then
    in_use.text = text
    told.failed = false
  elseif not told.failed then
    told.failed = true
    alert(string.format("Ichi: could not save %s, so this change lasts only until Hyprland reloads", shown(in_use.path)))
  end
  return saved
end

function M.load()
  local path = M.state_path()
  local text, why = read_file(path)
  if text ~= nil and text == in_use.text and path == in_use.path and not M.blocked then
    return
  end
  in_use.path, in_use.text, in_use.target = path, nil, nil

  local problem = nil
  if why == "unreadable" then
    problem = "cannot be read"
  elseif text ~= nil and not M.well_formed(text) then
    problem = "does not parse"
  end
  if problem then
    if M.blocked ~= problem then
      told.load, told.refused = false, false
    end
    M.blocked = problem
    -- An empty file is most often an editor between emptying it and writing
    -- it again, so that says nothing unless a save is refused meanwhile.
    local emptied = text ~= nil and text:match("^%s*$") ~= nil
    if not told.load and not emptied then
      told.load = true
      alert(string.format("Ichi: %s %s, so nothing is saved until that changes. Fix it, or delete it to start over.", shown(path), problem))
    end
    return
  end

  M.blocked = nil
  told.load, told.refused = false, false
  if text == nil then
    M.config = M.parse_config("")
    return
  end
  in_use.text = text
  M.config = M.parse_config(text)
end

-- -------------------------------------------------------------- hyprland --

-- Omarchy's notifier when it is installed, libnotify when it is not, so this
-- file runs on a plain Hyprland session. Resolved per call rather than once at
-- load: nothing here is hot, and a session that gains either one is covered.
function M.notify_command(message)
  local quoted = shell_quote(message)
  return "if command -v omarchy-notification-send >/dev/null 2>&1; then"
    .. " omarchy-notification-send -u low " .. quoted .. ";"
    .. " else notify-send -u low -a Ichi " .. quoted .. "; fi"
end

-- `level` is the least chatty setting that still shows this message.
local function notify(message, level)
  if not (hl and hl.exec_cmd) or M.quiet then
    return
  end
  local wanted = M.notify_levels[level or "changes"] or 1
  if (M.notify_levels[M.config.settings.notify] or 2) < wanted then
    return
  end
  hl.exec_cmd(M.notify_command(message))
end

local function base_gaps()
  local gaps = hl.get_config("general.gaps_out")
  if type(gaps) == "table" then
    return gaps
  end
  return { top = 10, right = 10, bottom = 10, left = 10 }
end

local function builtin_aspect_active()
  local value = hl.get_config("layout.single_window_aspect_ratio")
  if type(value) ~= "table" then
    return false
  end
  local x = tonumber(value.x or value[1]) or 0
  local y = tonumber(value.y or value[2]) or 0
  return x > 0 and y > 0
end

-- What a workspace is set to once all_workspaces is taken into account: an
-- explicit entry wins, false is off, and with nothing written the workspace
-- follows the defaults when all_workspaces is on.
function M.entry_for(id)
  if id == nil then
    return nil
  end
  -- Callers may hand this a number; keys are strings.
  local entry = M.config.workspaces[tostring(id)]
  if entry == false then
    return nil
  end
  if entry == nil and M.config.settings.all_workspaces then
    return { mode = "default" }
  end
  return entry
end

-- The live workspace a config key names. Keys are names, because a named
-- workspace's id is a negative pseudo-id that says nothing about which
-- workspace it is; its name is the stable handle, and a numeric workspace's
-- name is its number.
local function workspace_for(key)
  if not (hl and hl.get_workspaces) then
    return nil
  end
  for _, ws in ipairs(hl.get_workspaces() or {}) do
    if not ws.special and tostring(ws.name) == key then
      return ws
    end
  end
  return nil
end

local function workspace_monitor(key)
  local ws = workspace_for(key)
  return ws and ws.monitor or nil
end

local function read_file(path)
  local file = io.open(path, "r")
  if not file then
    return nil
  end
  local text = file:read("a")
  file:close()
  return text
end

local function numbered(key)
  return key:match("^%d+$") ~= nil and tonumber(key) >= 1
end

-- How a workspace is named to the person using it. Omarchy can give every
-- monitor workspaces 1-10 of its own, which Hyprland numbers in blocks of ten,
-- so the second monitor's 3 is workspace 13. While Omarchy keeps the file that
-- records the blocks, its bar shows a workspace's place in its block, and so
-- does every message here. Config keys and commands keep Hyprland's number.
function M.workspace_label(key)
  key = tostring(key)
  if not numbered(key) then
    return key
  end
  local file = io.open(M.monitor_workspaces_path, "r")
  if not file then
    return key
  end
  file:close()
  return tostring((tonumber(key) - 1) % 10 + 1)
end

-- Whether Omarchy's floating mode is on for a workspace. The mode floats every
-- window there, which leaves Ichi no tiled window to inset. Omarchy saves a
-- workspace's mode in a file of its own and otherwise falls back to a saved
-- default; this is the same lookup omarchy-hyprland-workspace-layout-current
-- makes.
function M.floating_workspace(key)
  key = tostring(key)
  if not numbered(key) then
    return false
  end
  local own = read_file(M.workspace_layouts_dir .. "/" .. key .. ".lua")
  local mode = own and own:match('mode = "(%l+)"')
  if mode then
    return mode == "floating"
  end
  local fallback = read_file(M.workspace_layouts_dir .. "/default.lua")
  return (fallback and fallback:match('default = "(%l+)"')) == "floating"
end

local function describe(id, entry)
  local suffix = entry.mode == "default" and " (default)" or ""
  entry = M.resolve(entry, workspace_monitor(id))
  local label = M.workspace_label(id)
  if entry.mode == "aspect" then
    local scale = (entry.scale or 100) == 100 and "" or string.format(", %d%%", entry.scale)
    return string.format("Ichi: workspace %s at %g:%g%s%s", label, entry.ratio_w, entry.ratio_h, scale, suffix)
  end
  return string.format("Ichi: workspace %s at %d%% x %d%%%s", label, entry.width, entry.height, suffix)
end

-- A tabbed group occupies one tile however many windows it holds, so Ichi
-- counts it once. Every member reports the same `current` window, which makes
-- that window's address a stable name for the group. Returns nil for a window
-- that is in no group.
local function group_key(w)
  local group = w.group
  if group == nil then
    return nil
  end
  if group.current then
    return group.current.address
  end
  -- A group with no current window is not something Hyprland normally
  -- reports; fall back to its first member so the group still counts once.
  local members = group.members
  if type(members) == "table" and members[1] then
    return members[1].address
  end
  return w.address
end

function M.apply(id)
  local ws = workspace_for(id)
  if ws == nil then
    return
  end
  -- config_name is the selector the compositor understands: the number for a
  -- numeric workspace, "name:foo" for a named one.
  local selector = tostring(ws.config_name or ws.name)

  local base = base_gaps()
  local entry = M.entry_for(id)
  local function plain()
    hl.workspace_rule({ workspace = selector, gaps_out = base })
  end

  -- Paused is a runtime veto, not a config change: every workspace goes back
  -- to normal gaps and keeps its entry, so resuming restores the lot.
  if M.config.settings.paused then
    plain()
    return
  end

  -- A display switched off is the same kind of veto, narrowed to one monitor.
  -- Workspaces there keep their entries and get them back when it comes on,
  -- which is what makes this different from turning each of them off: a
  -- workspace's entry says how it should look, and the display says whether
  -- Ichi runs there at all.
  if not M.monitor_enabled(ws.monitor) then
    plain()
    return
  end

  if entry == nil then
    plain()
    return
  end

  local layout = ws.tiled_layout or ""
  if not M.builtin_layouts[layout] then
    if not warned.layouts[id] then
      warned.layouts[id] = true
      notify(string.format("Ichi: yielding to the '%s' layout on workspace %s", layout, M.workspace_label(id)))
    end
    plain()
    return
  end

  local tiled, count = nil, 0
  local seen_groups = {}
  for _, w in ipairs(hl.get_workspace_windows(ws.id) or {}) do
    if not w.floating then
      local key = group_key(w)
      if key == nil then
        count = count + 1
        tiled = w
      elseif not seen_groups[key] then
        -- First member of this group: the group is one window from here on.
        seen_groups[key] = true
        count = count + 1
        tiled = w
      end
    end
  end
  if count == 0 or count > M.config.settings.max_windows or tiled.monitor == nil then
    plain()
    return
  end

  if builtin_aspect_active() and not warned.builtin then
    warned.builtin = true
    notify("Ichi: Hyprland's 1-Window Ratio is also on and the two compound. Turn it off and use Ichi's aspect mode instead.")
  end

  -- Percentages are of the usable area, so the bar's reserved strip does not
  -- push the window off-centre and the proportion holds on any monitor.
  local mon = tiled.monitor
  local usable_w, usable_h = M.usable_size(mon)

  -- Named keys are mandatory here: a positional array is silently misparsed.
  hl.workspace_rule({ workspace = selector, gaps_out = M.gaps_for(usable_w, usable_h, M.resolve(entry, mon), base) })
end

function M.refresh()
  for id in pairs(M.config.workspaces) do
    touched[id] = true
  end
  -- With all_workspaces on, every workspace is Ichi's to manage; they stay in
  -- `touched` afterwards so turning the setting off resets their gaps.
  if M.config.settings.all_workspaces and hl.get_workspaces then
    for _, ws in ipairs(hl.get_workspaces() or {}) do
      if not ws.special then
        touched[tostring(ws.name)] = true
      end
    end
  end
  for id in pairs(touched) do
    M.apply(id)
  end
end

-- The focused workspace's key, or nil when there is nothing to act on.
local function current_id()
  local ws = hl.get_active_workspace()
  if ws == nil or ws.special then
    return nil
  end
  return tostring(ws.name)
end

-- Callers may pass a number, a name, or nothing at all. Keys are strings.
local function key_of(id)
  if id == nil then
    return current_id()
  end
  return tostring(id)
end

local function commit(id, entry, message, level)
  M.config.workspaces[id] = entry
  M.save()
  M.refresh()
  -- On but with nothing tiled to inset, which would otherwise look like the
  -- change did not take.
  if M.entry_for(id) and M.floating_workspace(id) then
    message = message .. ", once it stops floating"
  end
  notify(message, level)
end

-- Without an explicit entry the workspace follows the defaults, now and
-- whenever they change. With all_workspaces on that is what an absent entry
-- already means, so the file stays clean.
function M.enable(id, entry)
  id = key_of(id)
  if id == nil then
    return
  end
  entry = M.normalize_entry(entry)
  local message = describe(id, entry or { mode = "default" })
  if entry == nil and not M.config.settings.all_workspaces then
    entry = { mode = "default" }
  end
  commit(id, entry, message)
end

-- Off; written as false when all_workspaces would otherwise turn it on.
function M.disable(id)
  id = key_of(id)
  if id == nil then
    return
  end
  local entry = nil
  if M.config.settings.all_workspaces then
    entry = false
  end
  commit(id, entry, string.format("Ichi: workspace %s off", M.workspace_label(id)))
end

function M.toggle(id)
  id = key_of(id)
  if id == nil then
    return
  end
  if M.entry_for(id) then
    M.disable(id)
  else
    M.enable(id)
  end
end

-- The size entry a nudge starts from. A size entry is its own. An aspect
-- ratio becomes the share of the screen its box has now, so the first press
-- is one step from what is on screen; the ratio itself is left behind. A
-- workspace that is off, or an aspect workspace whose monitor is not known,
-- starts from the defaults.
local function size_to_nudge(id)
  local mon = workspace_monitor(id)
  local entry = M.resolve(M.entry_for(id), mon)
  if entry ~= nil and entry.mode == "size" then
    return entry
  end
  local out = M.resolve({ mode = "default" }, mon)
  if entry ~= nil and entry.mode == "aspect" and mon ~= nil then
    local usable_w, usable_h = M.usable_size(mon)
    if usable_w > 0 and usable_h > 0 then
      local box_w, box_h = M.box_for(usable_w, usable_h, entry)
      out.width = clamp(math.floor(box_w / usable_w * 100 + 0.5), M.limits.min, M.limits.max)
      out.height = clamp(math.floor(box_h / usable_h * 100 + 0.5), M.limits.min, M.limits.max)
    end
  end
  return out
end

-- What nudge does, in points. Nudging an aspect-mode or disabled workspace
-- turns it into size mode, so the arrow keys always do something visible.
local function adjust(delta_width, delta_height, id)
  id = key_of(id)
  if id == nil then
    return
  end
  local entry = size_to_nudge(id)
  entry.width = clamp(entry.width + (delta_width or 0), M.limits.min, M.limits.max)
  entry.height = clamp(entry.height + (delta_height or 0), M.limits.min, M.limits.max)
  commit(id, entry, describe(id, entry), "always")
end

-- Set a workspace's size outright. The arrows work in deltas, but a slider
-- knows the number it wants, and rounding a delta from a moving value drifts.
function M.set_size(width, height, id)
  id = key_of(id)
  if id == nil then
    return
  end
  local mon = workspace_monitor(id)
  local entry = M.resolve(M.entry_for(id), mon)
  if entry == nil or entry.mode ~= "size" then
    entry = M.resolve({ mode = "default" }, mon)
  end
  entry.width = clamp(math.floor(tonumber(width) or entry.width), M.limits.min, M.limits.max)
  entry.height = clamp(math.floor(tonumber(height) or entry.height), M.limits.min, M.limits.max)
  commit(id, M.normalize_entry(entry), describe(id, entry), "always")
end

-- What a binding calls: directions as -1, 0 or 1, scaled by the configured
-- step, or by the fine step when `fine` is set.
function M.nudge(dir_width, dir_height, fine, id)
  local step = fine and M.config.settings.fine_step or M.config.settings.step
  adjust((dir_width or 0) * step, (dir_height or 0) * step, id)
end

-- A workspace that already has a ratio keeps its scale, so switching between
-- ratios does not reset the size.
function M.set_aspect(ratio_w, ratio_h, id)
  id = key_of(id)
  if id == nil then
    return
  end
  local current = M.entry_for(id)
  local scale = current and current.mode == "aspect" and current.scale or 100
  local entry = M.normalize_entry({ mode = "aspect", ratio_w = ratio_w, ratio_h = ratio_h, scale = scale })
  if entry == nil then
    return
  end
  commit(id, entry, describe(id, entry))
end

-- An aspect workspace's scale: the percent of the largest box of its ratio.
-- Anything else has no ratio to scale, and hears so rather than being
-- switched to one.
local function change_scale(id, to)
  id = key_of(id)
  if id == nil then
    return
  end
  local current = M.entry_for(id)
  if current == nil or current.mode ~= "aspect" then
    notify(string.format("Ichi: workspace %s is not an aspect ratio, so it has no scale", M.workspace_label(id)))
    return
  end
  local entry = M.normalize_entry({ mode = "aspect", ratio_w = current.ratio_w, ratio_h = current.ratio_h,
    scale = clamp(math.floor(to(current.scale or 100)), M.limits.min, M.limits.max) })
  commit(id, entry, describe(id, entry), "always")
end

function M.set_scale(percent, id)
  change_scale(id, function(current) return tonumber(percent) or current end)
end

-- Directions as -1 or 1, scaled by the step, or the fine step when `fine` is
-- set, as nudge does.
function M.nudge_scale(dir, fine, id)
  local step = fine and M.config.settings.fine_step or M.config.settings.step
  change_scale(id, function(current) return current + (tonumber(dir) or 0) * step end)
end

-- Back to following the defaults. Unlike reset(), this works on a workspace
-- that is off, turning it on: the panel offers "Default" as one of the sizes
-- whether or not Ichi is running there.
function M.reset(id)
  id = key_of(id)
  if id == nil or M.entry_for(id) == nil then
    return
  end
  local entry = { mode = "default" }
  local written = entry
  if M.config.settings.all_workspaces then
    written = nil
  end
  commit(id, written, describe(id, entry))
end

-- --------------------------------------------------------------- settings --

local function parse_bool(value)
  if value == true or value == "true" or value == "on" then
    return true
  elseif value == false or value == "false" or value == "off" then
    return false
  end
  return nil
end

-- A whole number clamped to a range, as the file's own values are when read.
local function parse_int(lo, hi)
  return function(value)
    local n = tonumber(value)
    if n == nil or n ~= n or math.abs(n) == math.huge then
      return nil
    end
    return clamp(math.floor(n), lo, hi)
  end
end

local percent = string.format("a percentage from %d to %d", M.limits.min, M.limits.max)

-- Everything `ichi set` can change, keyed by its place in the file. `about`
-- is what a bad value is told; `apply` marks the ones that move a window.
M.settable = {
  ["settings.step"] = { parse = parse_int(1, 25), about = "a number of points from 1 to 25" },
  ["settings.fine_step"] = { parse = parse_int(1, 25), about = "a number of points from 1 to 25" },
  ["settings.notify"] = {
    parse = function(v)
      return M.notify_levels[v] and v or nil
    end,
    about = "never, changes or always",
  },
  ["settings.all_workspaces"] = { parse = parse_bool, about = "on or off", apply = true },
  ["settings.max_windows"] = { parse = parse_int(1, 10), about = "a number of windows from 1 to 10", apply = true },
  ["settings.paused"] = { parse = parse_bool, about = "on or off", apply = true },
  ["defaults.width"] = { parse = parse_int(M.limits.min, M.limits.max), about = percent, apply = true },
  ["defaults.height"] = { parse = parse_int(M.limits.min, M.limits.max), about = percent, apply = true },
  ["defaults.max_width"] = { parse = parse_int(0, M.max_cap), about = "a number of pixels, 0 for no cap", apply = true },
  ["defaults.max_height"] = { parse = parse_int(0, M.max_cap), about = "a number of pixels, 0 for no cap", apply = true },
  ["defaults.align_x"] = { parse = parse_int(0, 100), about = "0 to 100, with 50 the centre", apply = true },
  ["defaults.align_y"] = { parse = parse_int(0, 100), about = "0 to 100, with 50 the centre", apply = true },
}

-- Store one setting without saving or saying anything. Nil when the key is
-- unknown or the value does not fit it.
local function assign(key, value)
  local spec = M.settable[key]
  local parsed = spec and spec.parse(value)
  if parsed == nil then
    return nil
  end
  local section, field = key:match("^(%a+)%.(.+)$")
  M.config[section][field] = parsed
  return parsed
end

-- Change one setting by its place in the file: set("settings.step", 10),
-- set("defaults.width", "65"). Values may be strings, as they arrive from the
-- command line. Returns true when the setting took the value.
function M.set(key, value)
  local spec = M.settable[key]
  if spec == nil then
    notify(string.format("Ichi: there is no setting called '%s'", tostring(key)))
    return false
  end
  local parsed = assign(key, value)
  if parsed == nil then
    notify(string.format("Ichi: %s takes %s", key, spec.about))
    return false
  end
  M.save()
  if spec.apply then
    M.refresh()
  end
  notify(string.format("Ichi: %s is %s", key, tostring(parsed)))
  return true
end

-- Save, re-apply and say what changed.
local function settle(message)
  M.save()
  M.refresh()
  notify(message)
end

-- Save and announce new default sizes, which adopt_defaults makes too.
local function settle_defaults()
  settle(string.format("Ichi: defaults %d%% x %d%%", M.config.defaults.width, M.config.defaults.height))
end

-- Run something without notifying, whatever the configured level. For a
-- caller that already shows what it did: the bar widget's panel sits in the
-- same corner as the notifications, so its own messages cover it up.
M.quiet = false

function M.silently(fn)
  local was = M.quiet
  M.quiet = true
  local ok, err = pcall(fn)
  M.quiet = was
  if not ok then
    error(err, 0)
  end
end

-- Suspend Ichi everywhere without touching a single workspace entry, for
-- screen sharing or a presentation. Resuming puts every inset back.
function M.set_paused(on)
  assign("settings.paused", parse_bool(on) == true)
  settle(M.config.settings.paused and "Ichi: paused everywhere" or "Ichi: resumed")
end

function M.toggle_pause()
  M.set_paused(not M.config.settings.paused)
end

-- ---------------------------------------------------------------- presets --

local function same_entry(a, b)
  if a == nil or b == nil or a.mode ~= b.mode then
    return false
  end
  if a.mode == "aspect" then
    return a.ratio_w == b.ratio_w and a.ratio_h == b.ratio_h and (a.scale or 100) == (b.scale or 100)
  end
  return a.mode == "default" or (a.width == b.width and a.height == b.height)
end

local function preset_index(name_or_entry)
  for i, p in ipairs(M.config.presets) do
    if p.name == name_or_entry or same_entry(p.entry, name_or_entry) then
      return i
    end
  end
  return nil
end

local function apply_preset(id, preset)
  local entry = M.normalize_entry(preset.entry)
  commit(id, entry, describe(id, entry) .. string.format(" (%s)", preset.name))
end

-- Give the workspace a preset by name.
function M.preset(name, id)
  id = key_of(id)
  local i = id and preset_index(name)
  if i == nil then
    notify(string.format("Ichi: no preset called '%s'", tostring(name)))
    return
  end
  apply_preset(id, M.config.presets[i])
end

-- Step through the presets in file order; a workspace on none of them starts
-- at the first (or, going backwards, the last).
function M.cycle(delta, id)
  id = key_of(id)
  if id == nil then
    return
  end
  local n = #M.config.presets
  if n == 0 then
    notify("Ichi: no presets yet; save one with ichi.save_preset('name')")
    return
  end
  delta = tonumber(delta) or 1
  local i = preset_index(M.entry_for(id))
  if i == nil then
    i = delta < 0 and n or 1
  else
    i = (i - 1 + delta) % n + 1
  end
  apply_preset(id, M.config.presets[i])
end

-- Keep the workspace's current entry as a preset, replacing one of that name.
function M.save_preset(name, id)
  id = key_of(id)
  local entry = id and M.entry_for(id)
  name = tostring(name or ""):gsub('[\\"]', "")
  if entry == nil or name == "" then
    return
  end
  local i = preset_index(name)
  local preset = { name = name, entry = M.normalize_entry(entry) }
  if i then
    M.config.presets[i] = preset
  else
    M.config.presets[#M.config.presets + 1] = preset
  end
  M.save()
  notify(string.format("Ichi: preset '%s' saved", name))
end

function M.remove_preset(name)
  local i = preset_index(name)
  if i == nil then
    return
  end
  table.remove(M.config.presets, i)
  M.save()
  notify(string.format("Ichi: preset '%s' removed", tostring(name)))
end

-- The key a monitor gets in the monitors block: its description when it has
-- one, since that survives replugging, else its connector name. A quote or
-- backslash in the description is kept: json_string escapes it and
-- parse_config decodes it, and taking it out would leave a key that is no
-- longer part of the description, which monitor_block would never match.
local function monitor_key(mon)
  local desc = mon.description or ""
  if desc ~= "" then
    return "desc:" .. desc
  end
  return mon.name
end

-- Switch Ichi off, or back on, for a whole display: the monitor the given
-- workspace is on, or the focused workspace's when none is given. Every
-- workspace on that display keeps its entry either way.
function M.set_monitor_enabled(on, id)
  id = key_of(id)
  local mon = id and workspace_monitor(id)
  if mon == nil then
    notify("Ichi: no display to switch")
    return
  end
  on = on and true or false
  local block = M.monitor_block(mon)
  if on then
    if block == nil then
      return
    end
    block.enabled = nil
    -- A block that only ever existed to hold the veto is noise once the veto
    -- is lifted, and the state file is meant to be read.
    if M.encode_size(block, true) == "" then
      for i, b in ipairs(M.config.monitors) do
        if b == block then
          table.remove(M.config.monitors, i)
          break
        end
      end
    end
  else
    if block == nil then
      block = { key = monitor_key(mon) }
      M.config.monitors[#M.config.monitors + 1] = block
    end
    block.enabled = false
  end
  M.save()
  M.refresh()
  notify(string.format("Ichi: %s on %s", on and "on" or "off", monitor_key(mon)))
end

function M.toggle_monitor(id)
  id = key_of(id)
  local mon = id and workspace_monitor(id)
  if mon == nil then
    notify("Ichi: no display to switch")
    return
  end
  M.set_monitor_enabled(not M.monitor_enabled(mon), id)
end

-- Tune a workspace with the arrows, then make that the default for the rest.
-- The workspace itself goes back to following the defaults, so a later
-- change to them reaches it too. With scope "monitor" the size goes into the
-- block for the workspace's monitor instead, and only displays matching it
-- follow.
function M.adopt_defaults(id, scope)
  id = key_of(id)
  if id == nil then
    return
  end
  -- Adopt copies a concrete size out of a workspace, so there has to be one.
  -- Reachable from a key and a menu row now, where silence reads as broken.
  local entry = M.entry_for(id)
  if entry == nil then
    notify(string.format("Ichi: workspace %s is off, so there is no size to adopt", M.workspace_label(id)))
    return
  elseif entry.mode == "default" then
    notify(string.format("Ichi: workspace %s already follows the defaults; nudge it first", M.workspace_label(id)))
    return
  elseif entry.mode ~= "size" then
    notify(string.format("Ichi: workspace %s is an aspect ratio, and adopt takes a size", M.workspace_label(id)))
    return
  end
  if scope == "monitor" then
    local mon = workspace_monitor(id)
    if mon == nil then
      return
    end
    local block = M.monitor_block(mon)
    if block == nil then
      block = { key = monitor_key(mon) }
      M.config.monitors[#M.config.monitors + 1] = block
    end
    block.width, block.height = entry.width, entry.height
    M.config.workspaces[id] = { mode = "default" }
    M.save()
    M.refresh()
    notify(string.format("Ichi: %s at %d%% x %d%%", block.key, entry.width, entry.height))
    return
  end
  M.config.workspaces[id] = { mode = "default" }
  assign("defaults.width", entry.width)
  assign("defaults.height", entry.height)
  settle_defaults()
end

-- Tests load this file with a fake `hl`; only wire events into a real one.
if hl and hl.on then
  M.load()

  hl.on("hyprland.start", function()
    M.refresh()
  end)
  hl.on("config.reloaded", function()
    M.load()
    M.refresh()
  end)
  hl.on("window.open", function()
    M.refresh()
  end)
  hl.on("workspace.created", function()
    M.refresh()
  end)
  hl.on("window.destroy", function()
    M.refresh()
  end)
  hl.on("window.move_to_workspace", function()
    M.refresh()
  end)
  -- There is no float/tile event; rules are re-evaluated when `floating`
  -- changes, so this catches a window being tiled or floated by hand.
  hl.on("window.update_rules", function()
    M.refresh()
  end)
  -- A workspace's monitor decides which overrides apply, so follow moves.
  for _, event in ipairs({ "monitor.layout_changed", "monitor.added", "monitor.removed", "workspace.move_to_monitor" }) do
    hl.on(event, function()
      M.refresh()
    end)
  end
end

return M
