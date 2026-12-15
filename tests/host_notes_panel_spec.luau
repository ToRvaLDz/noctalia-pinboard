--!nonstrict
-- The Note tab of the real pinboard/panel.luau against the real service through
-- the fake host: the Bacheca (columns, long grids, the limit), the edit view
-- (answers, autosave timing, every way out, colour, the caps) and the blocked
-- and empty states. Run it through tests/run.sh, which hands the entry sources in.
local T = require("./assert")
local FakeHost = require("./fake_host")
local Json = require("./fake_json")
local FakeUi = require("./fake_ui")
local notes = require("../pinboard/lib/notes")

local BASE = FakeHost.args(...)

local A = "1a-00000001"
local B = "1b-00000002"
local NOTES_KEY = "pinboard.notes"
local BODY_KEY = "pinboard.note_body"
local SAVE_KEY = "pinboard.note_save"
local CMD_KEY = "pinboard.cmd"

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
-- order they were made. The panel is open on the Note tab.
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

-- The Bacheca ---------------------------------------------------------------

T.test("grid: three columns without a history column, a short last row is filled", function()
  local _, _, pnl = boot(many(7))
  T.eq(#pnl:keys("nrow:"), 3)
  for i = 1, 3 do
    T.eq(#pnl:find("nrow:" .. i).children, 3)
  end
  local last = pnl:find("nrow:3").children
  T.eq({ last[1].type, last[2].type, last[3].type }, { "drop_zone", "box", "box" })
  T.eq(#pnl:keys("card:"), 7)
end)

T.test("grid: two columns when the history column takes space", function()
  local src = BASE.panel.src
  local patched, n = src:gsub(
    "local function historyColumn%(%): any%?\n  return nil\nend",
    'local function historyColumn(): any?\n  return ui.label({ text = "history" })\nend'
  )
  T.eq(n, 1, "the history hook was found")
  local _, _, pnl = boot(many(5), nil, patched)
  T.eq(#pnl:keys("nrow:"), 3)
  T.eq(#pnl:find("nrow:1").children, 2)
  T.eq(#pnl:find("nrow:3").children, 2)
  T.truthy(has(pnl:texts(), "history"))
end)

T.test("grid: a card shows its title, or a muted Untitled, and a three line preview", function()
  local _, _, pnl = boot({ card(A, { title = "Shopping", body = "milk and eggs" }), card(B, { title = "", body = "no title" }) })
  local face = pnl:find("card:" .. A).children[1]
  T.eq(face.children[1].props.text, "Shopping")
  T.eq(face.children[1].props.fontWeight, "semibold")
  T.eq(face.children[2].props.text, "milk and eggs")
  T.eq(face.children[2].props.maxLines, 3)
  local untitled = pnl:find("card:" .. B).children[1].children[1]
  T.eq(untitled.props.text, "panel.untitled")
  T.eq(untitled.props.color, "on_surface_variant")
end)

T.test("grid: the card colour is the preset over the surface", function()
  local _, _, pnl = boot({ card(A, { color = "pink" }) })
  T.eq(pnl:find("drop:" .. A).props.fill, "surface_container")
  T.eq(pnl:find("face:" .. A).props.fill, "#F28DB238")
end)

T.test("header: the count, with the plural form", function()
  local _, _, pnl = boot(many(2))
  T.eq(pnl:find("notes-count").props.text, "panel.note_count")
  local call = nil
  for _, c in ipairs(pnl.trCalls) do
    if c.key == "panel.note_count" then
      call = c
    end
  end
  T.eq({ call.plural, call.count }, { true, 2 })
end)

T.test("empty: no cards shows the empty state and no count, and Export all is off", function()
  local _, _, pnl = boot({})
  T.truthy(has(pnl:texts(), "panel.notes_empty_title"))
  T.truthy(has(pnl:texts(), "panel.notes_empty_hint"))
  T.eq(pnl:find("notes-count").props.text, "")
  T.eq(#pnl:keys("card:"), 0)
  T.eq(pnl:find("note-export-all").props.onClick, nil)
  T.truthy(type(pnl:find("note-new").props.onClick) == "function")
end)

T.test("loading: before the service has published the notes the tab says so", function()
  local h = FakeHost.new(entries())
  local pnl = h:start("panel")
  pnl:open("notes")
  h:drain()
  T.truthy(has(pnl:texts(), "panel.notes_loading"))
  T.eq(has(pnl:texts(), "panel.notes_empty_title"), false)
end)

T.test("blocked: an unreadable notes folder shows the error state, not the empty state", function()
  local _, _, pnl = boot(nil, function(h)
    h.nc.failOn("list", "/notes")
  end)
  T.truthy(has(pnl:texts(), "panel.notes_blocked_title"))
  T.eq(has(pnl:texts(), "panel.notes_empty_title"), false)
  T.eq(pnl:find("note-new").props.onClick, nil)
  T.eq(pnl:find("note-export-all").props.onClick, nil)
end)

T.test("blocked with cards: they stay listed, read-only", function()
  local _, _, pnl = boot({ card(A), card(B) }, function(h)
    h.nc.failOn("list", "/notes")
  end)
  T.eq(#pnl:keys("card:"), 2)
  T.eq(pnl:find("notes-count").props.text, "panel.notes_read_only")
  T.eq(pnl:find("note-new").props.onClick, nil)
end)

-- The limit (B13) ---------------------------------------------------------

T.test("B13: New is enabled at 299 cards and disabled with the reason at 300", function()
  local _, _, at299 = boot(many(299))
  T.truthy(type(at299:find("note-new").props.onClick) == "function")
  T.eq(at299:find("notes-count").props.text, "panel.note_count")
  local _, _, at300 = boot(many(300))
  T.eq(at300:find("note-new").props.onClick, nil)
  T.eq(at300:find("notes-count").props.text, "panel.note_count_limited")
  local _, _, over = boot(many(305))
  T.eq(over:find("note-new").props.onClick, nil)
  T.eq(#over:keys("card:"), 305)
end)

T.test("B13: a New refused in a race opens no edit view and says why", function()
  local h, _, pnl, probe = boot(many(299))
  -- another writer fills the last place; the panel has not seen it yet
  probe.nc.state.set(SAVE_KEY, {
    id = gen(900),
    title = "x",
    body = "y",
    color = "blue",
    create = true,
    seq = 1,
    src = "other",
  })
  pnl:click("note-new")
  h:drain()
  T.eq(pnl:find("note-card"), nil)
  T.eq(pnl:find("note-back"), nil)
  T.eq(pnl:find("notes-count").props.text, "panel.notes_limit")
end)

-- Open and the answers ------------------------------------------------------

T.test("open: a click on a card shows loading, then the edit view with the title, body and colour", function()
  local h, _, pnl = boot({ card(A, { title = "Hello", body = "World", color = "blue" }) })
  pnl:click("card:" .. A)
  T.eq(pnl:find("note-card"), nil)
  pnl:_runOne()
  T.truthy(pnl:find("note-back"), "loading shows Back at once")
  T.truthy(has(pnl:texts(), "panel.note_loading"))
  h:drain()
  T.truthy(pnl:find("note-card"))
  T.eq(pnl:find(titleKey(pnl)).props.value, "Hello")
  T.eq(pnl:find(bodyKey(pnl)).props.value, "World")
  T.eq(pnl:find("note-card-fill").props.fill, "#7B9CFF38")
  T.eq(pnl:find("swatch:blue").props.borderWidth, 2, "the current colour is ringed")
  T.truthy(pnl:find("tab:notes"), "the tab bar stays")
end)

T.test("open: the right click on the card's button opens the menu, whose Open opens the card", function()
  local h, _, pnl = boot({ card(A) })
  pnl:rightClick("menu:" .. A)
  h:drain()
  T.eq(
    pnl.menuRequest.items,
    { { id = "open", label = "panel.open" }, { id = "export", label = "panel.export_txt" }, { id = "delete", label = "panel.delete" } }
  )
  pnl:menu("open")
  h:drain()
  T.truthy(pnl:find("note-card"))
end)

T.test("open: the left click on the card's button opens the card", function()
  local h, _, pnl = boot({ card(A) })
  pnl:click("menu:" .. A)
  h:drain()
  T.truthy(pnl:find("note-card"))
end)

T.test("open: a card opened, Back, opened again: only the newest answer seeds the inputs", function()
  local h, _, pnl, probe = boot({ card(A, { body = "real body" }) })
  openCard(h, pnl, A)
  local first = pnl.nc.state.get(CMD_KEY)
  T.eq(first.action, "note-open")
  pnl:click("note-back")
  h:drain()
  T.eq(pnl:find("note-card"), nil)
  -- the second open is sent, then an answer to the first one arrives, then the right one
  pnl:click("card:" .. A)
  pnl:_runOne()
  probe.nc.state.set(BODY_KEY, { id = A, src = "panel", req = first.seq, body = "STALE", seq = 0 })
  h:drain()
  T.eq(pnl:find(bodyKey(pnl)).props.value, "real body")
  T.eq(bodyKey(pnl), "note-body:2:1", "the second answer made the second seed")
end)

T.test("open: an answer that is not for the panel's latest request seeds nothing", function()
  local h, _, pnl, probe = boot({ card(A), card(B) })
  pnl:click("card:" .. A)
  pnl:_runOne()
  local req = pnl.nc.state.get(CMD_KEY).seq
  probe.nc.state.set(BODY_KEY, { id = B, src = "panel", req = req, body = "WRONG ID", seq = 0 })
  probe.nc.state.set(BODY_KEY, { id = A, src = "widget", req = req, body = "WRONG SRC", seq = 0 })
  probe.nc.state.set(BODY_KEY, { id = A, src = "panel", req = req + 5, body = "WRONG REQ", seq = 0 })
  pnl:_runOne()
  pnl:_runOne()
  pnl:_runOne()
  T.eq(pnl:find("note-card"), nil, "still loading")
  h:drain()
  T.eq(pnl:find(bodyKey(pnl)).props.value, "body " .. A)
end)

T.test("open: a card deleted elsewhere is answered missing and the Bacheca stays", function()
  local h, _, pnl = boot({ card(A), card(B) })
  pnl:click("card:" .. A)
  pnl:_runOne()
  -- the card is deleted before the service opens it
  pnl.nc.state.set(CMD_KEY, { action = "note-delete", id = A, seq = 99, src = "other" })
  h:drain()
  T.eq(pnl:find("note-card"), nil)
  T.eq(pnl:find("note-back"), nil)
  T.eq(#pnl:keys("card:"), 1)
end)

T.test("edit: a card that disappears while it is open returns to the Bacheca", function()
  local h, _, pnl, probe = boot({ card(A), card(B) })
  openCard(h, pnl, A)
  T.truthy(pnl:find("note-card"))
  probe.nc.state.set(CMD_KEY, { action = "note-delete", id = A, seq = 1, src = "other" })
  h:drain()
  T.eq(pnl:find("note-card"), nil)
  T.eq(#pnl:keys("card:"), 1)
end)

-- New -----------------------------------------------------------------------

T.test("new: New asks the service, opens an empty card on the default colour, and writes nothing yet", function()
  local h, _, pnl, probe = boot({ card(A) })
  pnl:click("note-new")
  h:drain()
  local cmd = pnl.nc.state.get(CMD_KEY)
  T.eq(cmd.action, "note-new")
  T.truthy(pnl:find("note-card"))
  T.eq(pnl:find(titleKey(pnl)).props.value, "")
  T.eq(pnl:find(titleKey(pnl)).props.placeholder, "panel.note_title")
  T.eq(pnl:find(titleKey(pnl)).props.focus, true)
  T.eq(pnl:find(bodyKey(pnl)).props.placeholder, "panel.note_body")
  T.eq(pnl:find("swatch:yellow").props.borderWidth, 2)
  T.eq(#saves(probe), 0)
  pnl:click("note-back")
  h:drain()
  T.eq(#saves(probe), 0, "Back on an untouched new card writes nothing")
  T.eq(publishedIds(h), { A })
  T.eq(pnl:find("note-card"), nil)
end)

T.test("new: the first accepted change creates the card at the top", function()
  local h, _, pnl, probe = boot({ card(A) })
  pnl:click("note-new")
  h:drain()
  pnl:type(titleKey(pnl), "Fresh")
  h:drain()
  waitAndTick(h, pnl, 800)
  local sent = saves(probe)
  T.eq(#sent, 1)
  T.eq({ sent[1].title, sent[1].create, sent[1].src }, { "Fresh", true, "panel" })
  T.eq(published(h).notes[1].title, "Fresh")
  T.eq(published(h).notes[2].id, A)
end)

T.test("new: create stays true until the id is published, and Saved shows only on the echo", function()
  local h, _, pnl, probe = boot({})
  pnl:click("note-new")
  h:drain()
  local id = pnl.nc.state.get(CMD_KEY).id
  h.nc.failOn("write", id .. ".json.tmp")
  pnl:type(titleKey(pnl), "One")
  h:drain()
  waitAndTick(h, pnl, 800)
  T.eq(published(h).count, 0, "the create failed")
  T.eq(pnl:find("note-saved"), nil)
  pnl:type(bodyKey(pnl), "more")
  h:drain()
  waitAndTick(h, pnl, 800)
  local sent = saves(probe)
  T.eq({ #sent, sent[1].create, sent[2].create }, { 2, true, true })
  h.nc.clearFailures()
  pnl:click("note-back")
  h:drain()
  sent = saves(probe)
  T.eq(#sent, 3, "a way out resends what was never confirmed")
  T.eq(sent[3].create, true)
  T.eq(published(h).count, 1)
  openCard(h, pnl, id)
  pnl:type(titleKey(pnl), "Two")
  h:drain()
  waitAndTick(h, pnl, 800)
  sent = saves(probe)
  T.eq(sent[#sent].create, false, "an existing card is saved as an update")
  T.truthy(pnl:find("note-saved"))
end)

T.test("edit: Saved shows on a card just opened, and not while a change waits", function()
  local h, _, pnl = boot({ card(A) })
  openCard(h, pnl, A)
  T.truthy(pnl:find("note-saved"))
  pnl:type(titleKey(pnl), "Changed")
  h:drain()
  T.eq(pnl:find("note-saved"), nil)
  waitAndTick(h, pnl, 800)
  T.truthy(pnl:find("note-saved"), "the echo of the seq brought it back")
end)

-- Autosave ------------------------------------------------------------------

T.test("autosave: nothing is saved at 799 ms, one save at 800 ms, and ticks stop after it", function()
  local h, _, pnl, probe = boot({ card(A) })
  openCard(h, pnl, A)
  T.falsy(pnl.needsFrameTick)
  pnl:type(titleKey(pnl), "Typed")
  h:drain()
  T.eq(pnl.needsFrameTick, true)
  waitAndTick(h, pnl, 799)
  T.eq(#saves(probe), 0)
  waitAndTick(h, pnl, 1)
  T.eq(#saves(probe), 1)
  T.eq(saves(probe)[1].title, "Typed")
  T.falsy(pnl.needsFrameTick)
  waitAndTick(h, pnl, 5000)
  T.eq(#saves(probe), 1)
end)

T.test("autosave: every accepted change restarts the 800 ms wait", function()
  local h, _, pnl, probe = boot({ card(A) })
  openCard(h, pnl, A)
  pnl:type(titleKey(pnl), "a")
  h:drain()
  h:advance(500)
  pnl:type(titleKey(pnl), "ab")
  h:drain()
  waitAndTick(h, pnl, 500)
  T.eq(#saves(probe), 0)
  waitAndTick(h, pnl, 300)
  T.eq(#saves(probe), 1)
  T.eq(saves(probe)[1].title, "ab")
end)

T.test("autosave: Back flushes a pending change once", function()
  local h, _, pnl, probe = boot({ card(A) })
  openCard(h, pnl, A)
  pnl:type(bodyKey(pnl), "edited")
  h:drain()
  pnl:click("note-back")
  h:drain()
  T.eq(#saves(probe), 1)
  T.eq(saves(probe)[1].body, "edited")
  waitAndTick(h, pnl, 5000)
  T.eq(#saves(probe), 1)
  T.falsy(pnl.needsFrameTick)
end)

T.test("autosave: a tab switch flushes a pending change once and leaves the edit view", function()
  local h, _, pnl, probe = boot({ card(A) })
  openCard(h, pnl, A)
  pnl:type(titleKey(pnl), "switch")
  h:drain()
  pnl:click("tab:pins")
  h:drain()
  T.eq(#saves(probe), 1)
  T.eq(saves(probe)[1].title, "switch")
  pnl:click("tab:notes")
  h:drain()
  T.eq(pnl:find("note-card"), nil, "back on the Bacheca")
  T.eq(#saves(probe), 1)
end)

T.test("autosave: closing the panel flushes a pending change once", function()
  local h, _, pnl, probe = boot({ card(A) })
  openCard(h, pnl, A)
  pnl:type(titleKey(pnl), "closing")
  h:drain()
  pnl:dismiss()
  h:drain()
  T.eq(#saves(probe), 1)
  T.eq(saves(probe)[1].title, "closing")
  T.falsy(pnl.needsFrameTick)
  pnl:open("notes")
  h:drain()
  T.eq(pnl:find("note-card"), nil, "reopened on the Bacheca")
  T.eq(#saves(probe), 1)
  T.eq(published(h).notes[1].title, "closing")
end)

T.test("autosave: Back then Delete sends the save before note-delete", function()
  local h, _, pnl, probe = boot({ card(A), card(B) })
  openCard(h, pnl, A)
  pnl:type(titleKey(pnl), "last words")
  h:drain()
  pnl:click("note-back")
  h:drain()
  pnl:rightClick("menu:" .. A)
  h:drain()
  pnl:menu("delete")
  h:drain()
  local order = {}
  for _, entry in ipairs(probe.log) do
    table.insert(order, entry.key == "cmd" and entry.value.action or entry.key)
  end
  T.eq(order, { "note-open", "save", "note-delete" })
  T.eq(publishedIds(h), { B })
  local trash = h.nc.fs[h.dataDir .. "/trash/note-" .. A .. ".json"]
  T.truthy(trash ~= nil and trash:find("last words", 1, true) ~= nil, "the trash file holds the new text")
end)

-- Colour (N9) ---------------------------------------------------------------

T.test("N9: a swatch click saves at 800 ms", function()
  local h, _, pnl, probe = boot({ card(A, { color = "green" }) })
  openCard(h, pnl, A)
  pnl:click("swatch:teal")
  h:drain()
  T.eq(pnl:find("note-card-fill").props.fill, "#56CCF238")
  T.eq(pnl:find("swatch:teal").props.borderWidth, 2)
  waitAndTick(h, pnl, 799)
  T.eq(#saves(probe), 0)
  waitAndTick(h, pnl, 1)
  T.eq(#saves(probe), 1)
  T.eq(saves(probe)[1].color, "teal")
  T.eq(published(h).notes[1].color, "teal")
end)

T.test("N9: a swatch click is flushed by Back, a tab switch and close", function()
  local h, _, pnl, probe = boot({ card(A, { color = "green" }) })
  openCard(h, pnl, A)
  pnl:click("swatch:pink")
  h:drain()
  pnl:click("note-back")
  h:drain()
  T.eq(saves(probe)[1].color, "pink")
  openCard(h, pnl, A)
  pnl:click("swatch:blue")
  h:drain()
  pnl:click("tab:pins")
  h:drain()
  T.eq(saves(probe)[2].color, "blue")
  pnl:click("tab:notes")
  h:drain()
  openCard(h, pnl, A)
  pnl:click("swatch:purple")
  h:drain()
  pnl:dismiss()
  h:drain()
  T.eq(saves(probe)[3].color, "purple")
  T.eq(#saves(probe), 3)
end)

T.test("N9: on a new card a colour click alone creates the card", function()
  local h, _, pnl, probe = boot({})
  pnl:click("note-new")
  h:drain()
  pnl:click("swatch:purple")
  h:drain()
  waitAndTick(h, pnl, 800)
  local sent = saves(probe)
  T.eq({ #sent, sent[1].create, sent[1].color, sent[1].title }, { 1, true, "purple", "" })
  T.eq(published(h).count, 1)
end)

T.test("N9: clicking the current colour sends nothing", function()
  local h, _, pnl, probe = boot({ card(A, { color = "green" }) })
  openCard(h, pnl, A)
  pnl:click("swatch:green")
  h:drain()
  T.falsy(pnl.needsFrameTick)
  pnl:click("note-back")
  h:drain()
  T.eq(#saves(probe), 0)
end)

-- The caps ------------------------------------------------------------------

T.test("caps: an over-cap body goes back to the accepted text, with the message and a notification", function()
  local h, _, pnl, probe = boot({ card(A) })
  openCard(h, pnl, A)
  pnl:type(bodyKey(pnl), "accepted text")
  h:drain()
  local oldKey = bodyKey(pnl)
  local late = pnl:find(oldKey).props.onChange
  pnl:type(bodyKey(pnl), string.rep("x", notes.MAX_BODY_BYTES + 1))
  h:drain()
  T.truthy(bodyKey(pnl) ~= oldKey, "the field was replaced")
  T.eq(pnl:find(bodyKey(pnl)).props.value, "accepted text")
  T.eq(pnl:find(bodyKey(pnl)).props.focus, true)
  T.eq(pnl:find("note-message").props.text, "panel.note_too_long")
  local told = nil
  for _, note in ipairs(h.notes) do
    if note.body == "panel.note_too_long" then
      told = note
    end
  end
  T.truthy(told, "and raised as a notification")
  T.eq(told.kind, "error")
  -- the replaced input's late event is ignored
  pnl:post(function()
    late("late text")
  end)
  h:drain()
  T.eq(pnl:find("note-saved"), nil)
  pnl:click("note-back")
  h:drain()
  T.eq(saves(probe)[1].body, "accepted text")
  T.eq(#saves(probe), 1)
end)

T.test("caps: an over-cap title is refused the same way, and every way out saves the accepted text", function()
  local h, _, pnl, probe = boot({ card(A, { title = "Kept" }) })
  openCard(h, pnl, A)
  local oldKey = titleKey(pnl)
  pnl:type(titleKey(pnl), string.rep("t", notes.MAX_TITLE_BYTES + 1))
  h:drain()
  T.truthy(titleKey(pnl) ~= oldKey)
  T.eq(pnl:find(titleKey(pnl)).props.value, "Kept")
  T.eq(pnl:find("note-message").props.text, "panel.note_too_long")
  T.falsy(pnl.needsFrameTick, "a refused change starts no save")
  -- exactly at the cap is accepted
  pnl:type(titleKey(pnl), string.rep("t", notes.MAX_TITLE_BYTES))
  h:drain()
  T.eq(pnl:find("note-message"), nil)
  pnl:dismiss()
  h:drain()
  T.eq(#saves(probe), 1)
  T.eq(#saves(probe)[1].title, notes.MAX_TITLE_BYTES)
end)

T.test("caps: an over-cap change after a save leaves the draft and sends nothing new", function()
  local h, _, pnl, probe = boot({ card(A) })
  openCard(h, pnl, A)
  pnl:type(bodyKey(pnl), string.rep("x", notes.MAX_BODY_BYTES + 1))
  h:drain()
  pnl:click("tab:pins")
  h:drain()
  T.eq(#saves(probe), 0)
end)

-- The menu ------------------------------------------------------------------

T.test("menu: Export .txt and Delete send their commands for the card", function()
  local h, _, pnl, probe = boot({ card(A, { title = "Out" }), card(B) })
  pnl:rightClick("menu:" .. A)
  h:drain()
  pnl:menu("export")
  h:drain()
  local cmd = pnl.nc.state.get(CMD_KEY)
  T.eq({ cmd.action, cmd.id }, { "note-export", A })
  T.eq(h.nc.fs[h.home .. "/Documents/Pinboard/Out.txt"], "Out\n\nbody " .. A)
  pnl:rightClick("menu:" .. B)
  h:drain()
  pnl:menu("delete")
  h:drain()
  T.eq(publishedIds(h), { A })
  T.eq(probe.log[#probe.log].value.action, "note-delete")
end)

T.test("menu: a menu item for a card that is gone does nothing", function()
  local h, _, pnl, probe = boot({ card(A), card(B) })
  pnl:rightClick("menu:" .. A)
  h:drain()
  pnl.nc.state.set(CMD_KEY, { action = "note-delete", id = A, seq = 50, src = "other" })
  h:drain()
  local before = #probe.log
  pnl:menu("delete")
  h:drain()
  T.eq(#probe.log, before)
end)

T.test("Export all sends note-export-all", function()
  local h, _, pnl = boot(many(2))
  pnl:click("note-export-all")
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY).action, "note-export-all")
end)

-- Props -----------------------------------------------------------------------

T.test("props: every node of every Note screen uses props the host knows", function()
  local h, _, pnl = boot({ card(A), card(B, { title = "" }) })
  T.eq(FakeUi.unknownProps(pnl.ui), {}, "the Bacheca")
  pnl:click("card:" .. A)
  pnl:_runOne()
  T.eq(FakeUi.unknownProps(pnl.ui), {}, "loading")
  h:drain()
  T.eq(FakeUi.unknownProps(pnl.ui), {}, "the edit view")
  pnl:type(bodyKey(pnl), string.rep("x", notes.MAX_BODY_BYTES + 1))
  h:drain()
  T.eq(FakeUi.unknownProps(pnl.ui), {}, "the too long message")
  local _, _, empty = boot({})
  T.eq(FakeUi.unknownProps(empty.ui), {}, "empty")
  local _, _, blocked = boot(nil, function(host)
    host.nc.failOn("list", "/notes")
  end)
  T.eq(FakeUi.unknownProps(blocked.ui), {}, "blocked")
  local _, _, long = boot(many(300))
  T.eq(FakeUi.unknownProps(long.ui), {}, "the limit")
end)

-- Long grids ------------------------------------------------------------------

local function maxChildren(node)
  local most = #node.children
  for _, child in ipairs(node.children) do
    most = math.max(most, maxChildren(child))
  end
  return most
end

T.test("long grid: 769 cards in 3 columns keep every node under 256 children, in published order", function()
  local list = many(769)
  local h, _, pnl = boot(list)
  T.eq(published(h).count, 769)
  T.eq(pnl.ui.dropped, 0)
  T.truthy(maxChildren(pnl.ui.root) <= 256)
  T.eq(#pnl:keys("nrow:"), 257)
  local shown = {}
  for i, key in ipairs(pnl:keys("card:")) do
    shown[i] = key:sub(6)
  end
  T.eq(shown, publishedIds(h))
  -- card 769 is in the second group
  T.truthy(pnl:find("ngrp:2") ~= nil)
  T.eq(pnl:find("ngrp:2").children[1].props.key, "nrow:257")
  -- the same spacing on every row, and no gap on the groups or the scroll
  local first = pnl:find("nrow:1").props
  for _, key in ipairs(pnl:keys("nrow:")) do
    local props = pnl:find(key).props
    T.eq({ props.height, props.gap, props.align, props.paddingV }, { first.height, first.gap, first.align, first.paddingV })
  end
  T.eq(pnl:find("notes-list").props.gap, nil)
  for _, key in ipairs(pnl:keys("ngrp")) do
    T.eq(pnl:find(key).props.gap, nil)
  end
end)

T.test("long grid: dropping card 1 on card 769 moves it after it", function()
  local list = many(769)
  local h, _, pnl = boot(list)
  pnl:drag("card:" .. list[1].id, "drop:" .. list[769].id)
  h:drain()
  local cmd = pnl.nc.state.get(CMD_KEY)
  T.eq({ cmd.action, cmd.id, cmd.arg }, { "note-move", list[1].id, "after:" .. list[769].id })
  T.eq(publishedIds(h)[769], list[1].id)
end)

T.test("long grid: dropping card 769 on card 1 moves it before it", function()
  local list = many(769)
  local h, _, pnl = boot(list)
  pnl:drag("card:" .. list[769].id, "drop:" .. list[1].id)
  h:drain()
  local cmd = pnl.nc.state.get(CMD_KEY)
  T.eq({ cmd.action, cmd.id, cmd.arg }, { "note-move", list[769].id, "before:" .. list[1].id })
  T.eq(publishedIds(h)[1], list[769].id)
end)

T.test("drag: dropping a card on itself sends nothing", function()
  local h, _, pnl, probe = boot(many(3))
  pnl:drag("card:" .. gen(2), "drop:" .. gen(2))
  h:drain()
  T.eq(#probe.log, 0)
end)

T.finish()
