-- For tests/readers.test.mjs: reads documents from stdin, separated by a
-- "\0\n" line, and prints one JSON line for each, with what ichi.lua makes of
-- it in a canonical form the test builds from Model.js too:
--   {"parsed": ..., "encoded": "<what a save writes>", "reparsed": ...,
--    "stable": <whether a second save writes the same>}
-- Run: lua tests/dump_config.lua ichi.lua < documents
hl = nil
local M = dofile(arg[1])

local str = M.json_string
local function num(v)
  return v == nil and "null" or string.format("%.17g", v)
end

local function entry(v)
  if v == false then
    return "false"
  elseif v.mode == "default" then
    return '{"mode":"default"}'
  elseif v.mode == "aspect" then
    return string.format('{"mode":"aspect","rw":%s,"rh":%s,"scale":%d}', num(v.ratio_w), num(v.ratio_h), v.scale)
  end
  return string.format('{"mode":"size","w":%d,"h":%d}', v.width, v.height)
end

local function canonical(c)
  local s, d = c.settings, c.defaults
  local parts = {
    string.format('"settings":{"step":%d,"fine_step":%d,"notify":%s,"all":%s,"max_windows":%d,"paused":%s}',
      s.step, s.fine_step, str(s.notify), tostring(s.all_workspaces), s.max_windows, tostring(s.paused)),
    string.format('"defaults":{"w":%d,"h":%d,"mw":%d,"mh":%d,"ax":%d,"ay":%d}',
      d.width, d.height, d.max_width, d.max_height, d.align_x, d.align_y),
  }
  local monitors = {}
  for _, b in ipairs(c.monitors) do
    monitors[#monitors + 1] = string.format('{"key":%s,"w":%s,"h":%s,"mw":%s,"mh":%s,"ax":%s,"ay":%s,"enabled":%s}',
      str(b.key), num(b.width), num(b.height), num(b.max_width), num(b.max_height), num(b.align_x), num(b.align_y),
      tostring(b.enabled ~= false))
  end
  parts[#parts + 1] = '"monitors":[' .. table.concat(monitors, ",") .. "]"
  local presets = {}
  for _, p in ipairs(c.presets) do
    presets[#presets + 1] = "[" .. str(p.name) .. "," .. entry(p.entry) .. "]"
  end
  parts[#parts + 1] = '"presets":[' .. table.concat(presets, ",") .. "]"
  local workspaces = {}
  for k, v in pairs(c.workspaces) do
    workspaces[#workspaces + 1] = str(k) .. ":" .. entry(v)
  end
  parts[#parts + 1] = '"workspaces":{' .. table.concat(workspaces, ",") .. "}"
  return "{" .. table.concat(parts, ",") .. "}"
end

local all = io.read("*a")
for doc in (all .. "\0\n"):gmatch("(.-)\0\n") do
  local ok, line = pcall(function()
    local parsed = M.parse_config(doc)
    local encoded = M.encode_config(parsed)
    local reparsed = M.parse_config(encoded)
    return string.format('{"parsed":%s,"encoded":%s,"reparsed":%s,"stable":%s}', canonical(parsed), str(encoded),
      canonical(reparsed), tostring(M.encode_config(reparsed) == encoded))
  end)
  print(ok and line or ('{"error":' .. str(tostring(line)) .. "}"))
end
