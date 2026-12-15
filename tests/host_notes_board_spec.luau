--!nonstrict
-- The Bacheca of the Note tab against the real service through the fake host:
-- columns, the card, the header and the limit, the empty, loading and blocked
-- states, the card menu, drag and drop, long grids, and the props the host knows.
-- Run it through tests/run.sh, which hands the entry sources in.
local T = require("./assert")
local FakeHost = require("./fake_host")
local FakeUi = require("./fake_ui")
local Fixture = require("./notes_panel_fixture")
local notes = require("../pinboard/lib/notes")

local BASE = FakeHost.args(...)
local X = Fixture.new(BASE)
local entries = X.entries
local card, gen, many, boot = X.card, X.gen, X.many, X.boot
local published, publishedIds, has = X.published, X.publishedIds, X.has
local bodyKey = X.bodyKey
local A, B = Fixture.A, Fixture.B
local SAVE_KEY, CMD_KEY = Fixture.SAVE_KEY, Fixture.CMD_KEY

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
