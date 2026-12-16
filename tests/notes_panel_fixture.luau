--!nonstrict
-- Shared by the Notes tab host specs: the entries (service, panel, a probe that
-- logs what the panel writes), a booted host with cards on disk, and small
-- readers of what the panel and the service published.
local FakeHost = require("./fake_host")
local Json = require("./fake_json")
local notes = require("../pinboard/lib/notes")

local F = {}

F.A = "1a-00000001"
F.B = "1b-00000002"
F.NOTES_KEY = "pinboard.notes"
F.BODY_KEY = "pinboard.note_body"
F.SAVE_KEY = "pinboard.note_save"
F.CMD_KEY = "pinboard.cmd"
local NOTES_KEY, SAVE_KEY, CMD_KEY = F.NOTES_KEY, F.SAVE_KEY, F.CMD_KEY

-- base: the entries FakeHost.args(...) gave the spec.
function F.new(BASE)
local function card(id, over)
  local c = { id = id, title = "Title " .. id, body = "body " .. id, color = "green", created = 100, updated = 200 }
  for k, v in pairs(over or {}) do
    c[k] = v
  end
  return c
end

local function gen(n)
  return string.format("%x-%08x", 4096 + n, n)
end

local function many(n)
  local list = {}
  for i = 1, n do
    list[i] = card(gen(i), { title = "T" .. i, body = "b" .. i })
  end
  return list
end

local function seedNotes(h, list)
  local order = {}
  for i, c in ipairs(list) do
    h:putFile(h.dataDir .. "/notes/" .. c.id .. ".json", Json.encode(notes.encodeCard(c)))
    order[i] = c.id
  end
  h:putFile(h.dataDir .. "/notes-order.json", Json.encode(notes.encodeOrder(order)))
  h.nc.dirs[h.dataDir .. "/notes"] = true
  h.nc.dirs[h.dataDir .. "/trash"] = true
end

local function entries(panelSrc)
  local out = {}
  for name, entry in pairs(BASE) do
    out[name] = entry
  end
  if panelSrc ~= nil then
    out.panel = { src = panelSrc, kind = "panel", chunk = BASE.panel.chunk }
  end
  out.probe = { src = "", kind = "service", chunk = "@inline/probe.luau" }
  return out
end

-- Service, panel and a probe runtime that logs the writes of the panel in the
-- order they were made. The panel is open on the Notes tab.
local function boot(list, prepare, panelSrc)
  local h = FakeHost.new(entries(panelSrc))
  if list ~= nil then
    seedNotes(h, list)
  end
  if prepare ~= nil then
    prepare(h)
  end
  local svc = h:start("service")
  local pnl = h:start("panel")
  local probe = h:start("probe")
  probe.log = {}
  probe.nc.state.watch(SAVE_KEY, function(value)
    table.insert(probe.log, { key = "save", value = value })
  end)
  probe.nc.state.watch(CMD_KEY, function(value)
    table.insert(probe.log, { key = "cmd", value = value })
  end)
  h:drain()
  pnl:open("notes")
  h:drain()
  return h, svc, pnl, probe
end

local function saves(probe)
  local out = {}
  for _, entry in ipairs(probe.log) do
    if entry.key == "save" then
      table.insert(out, entry.value)
    end
  end
  return out
end

local function published(h)
  local json = h.state[NOTES_KEY]
  return json ~= nil and (Json.decode(json)) or nil
end

local function publishedIds(h)
  local out = {}
  for i, summary in ipairs(published(h).notes) do
    out[i] = summary.id
  end
  return out
end

local function has(list, value)
  for _, v in ipairs(list) do
    if v == value then
      return true
    end
  end
  return false
end

local function titleKey(pnl)
  return pnl:keys("note-title:")[1]
end

local function bodyKey(pnl)
  return pnl:keys("note-body:")[1]
end

local function openCard(h, pnl, id)
  pnl:click("card:" .. id)
  h:drain()
end

-- A change waits 800 ms: the clock moves, a frame arrives, the panel saves.
local function waitAndTick(h, pnl, ms)
  h:advance(ms)
  pnl:frame(16)
  h:drain()
end

  return {
    card = card, gen = gen, many = many, seedNotes = seedNotes, entries = entries, boot = boot, saves = saves,
    published = published, publishedIds = publishedIds, has = has, titleKey = titleKey, bodyKey = bodyKey,
    openCard = openCard, waitAndTick = waitAndTick,
  }
end

return F
