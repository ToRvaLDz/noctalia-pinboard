--!nonstrict
-- The notes board of the Notes tab against the real service through the fake host:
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

-- The notes board ---------------------------------------------------------------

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
  local _, _, pnl = boot(many(5), function(h)
    h:setHistory({ { id = "e1", text = "history" } })
  end)
  T.eq(#pnl:keys("nrow:"), 3)
  T.eq(#pnl:find("nrow:1").children, 2)
  T.eq(#pnl:find("nrow:3").children, 2)
  T.truthy(has(pnl:texts(), "history"))
end)

T.test("grid: a card shows its title, or a muted Untitled, and a five line preview", function()
  local _, _, pnl = boot({ card(A, { title = "Shopping", body = "milk and eggs" }), card(B, { title = "", body = "no title" }) })
  local face = pnl:find("card:" .. A).children[1]
  T.eq(face.children[1].props.text, "Shopping")
  T.eq(face.children[1].props.fontWeight, "semibold")
  T.eq(face.children[2].props.text, "milk and eggs")
  T.eq(face.children[2].props.maxLines, 5)
  local untitled = pnl:find("card:" .. B).children[1].children[1]
  T.eq(untitled.props.text, "panel.untitled")
  T.eq(untitled.props.color, "on_surface_variant")
end)

T.test("grid: the line breaks of a body do not reach the preview", function()
  local _, _, pnl = boot({ card(A, { body = "a\nb\nc\n\nd\ne" }) })
  T.eq(pnl:find("card:" .. A).children[1].children[2].props.text, "a b c d e")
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

T.test("B13: New is enabled at 149 cards and disabled with the reason at 150", function()
  local _, _, at149 = boot(many(149))
  T.truthy(type(at149:find("note-new").props.onClick) == "function")
  T.eq(at149:find("notes-count").props.text, "panel.note_count")
  local _, _, at150 = boot(many(150))
  T.eq(at150:find("note-new").props.onClick, nil)
  T.eq(at150:find("notes-count").props.text, "panel.note_count_limited")
  local _, _, over = boot(many(305))
  T.eq(over:find("note-new").props.onClick, nil)
  T.eq(#over:keys("card:"), 305)
end)

T.test("B13: a New refused in a race opens no edit view and says why", function()
  local h, _, pnl, probe = boot(many(149))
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

local function hasKey(pnl, key)
  return pnl:find(key) ~= nil
end

local function menuIsOpen(pnl, id)
  return hasKey(pnl, "menu-open:" .. id)
end

T.test("menu: the left click on the dots opens it inside the card, which keeps its size and colour", function()
  local h, _, pnl = boot({ card(A, { title = "Shopping", body = "milk", color = "pink" }), card(B) })
  T.eq(menuIsOpen(pnl, A), false)
  pnl:click("menu:" .. A)
  h:drain()
  T.eq(menuIsOpen(pnl, A), true)
  T.eq(pnl:find("drop:" .. A).props.height, 140)
  T.eq(pnl:find("face:" .. A).props.height, 140)
  T.eq(pnl:find("face:" .. A).props.fill, "#F28DB238")
  T.eq(has(pnl:texts(), "Shopping"), false, "the title is replaced")
  T.eq(has(pnl:texts(), "milk"), false, "and so is the preview")
  T.eq(menuIsOpen(pnl, B), false, "the other card is untouched")
  T.truthy(has(pnl:texts(), "Title " .. B))
end)

T.test("menu: the right click on the dots opens the same menu", function()
  local h, _, pnl = boot({ card(A), card(B) })
  pnl:rightClick("menu:" .. A)
  h:drain()
  T.eq(menuIsOpen(pnl, A), true)
  T.eq(menuIsOpen(pnl, B), false)
end)

T.test("menu: three rows of 28 px with their glyphs, and Delete in the error colour", function()
  local h, _, pnl = boot({ card(A) })
  pnl:click("menu:" .. A)
  h:drain()
  local expect = {
    { key = "menu-open:" .. A, glyph = "pencil", text = "panel.open", color = "on_surface" },
    { key = "menu-export:" .. A, glyph = "arrow-bar-to-down", text = "panel.export_txt", color = "on_surface" },
    { key = "menu-delete:" .. A, glyph = "trash", text = "panel.delete", color = "error" },
  }
  for _, want in ipairs(expect) do
    local row = pnl:find(want.key)
    T.eq(row.props.height, 28, want.key)
    T.eq(row.props.radius, 7)
    T.eq(row.props.paddingH, 8)
    T.eq(row.children[1].props.name, want.glyph)
    T.eq(row.children[1].props.color, want.color)
    T.eq(row.children[2].props.text, want.text)
    T.eq(row.children[2].props.color, want.color)
    T.truthy(type(row.props.onClick) == "function", want.key)
  end
end)

T.test("menu: it has its own opaque, outlined surface inside the card", function()
  local h, _, pnl = boot({ card(A) })
  T.eq(hasKey(pnl, "menu-surface:" .. A), false)
  pnl:click("menu:" .. A)
  h:drain()
  local surface, face = pnl:find("menu-surface:" .. A), pnl:find("face:" .. A)
  T.eq(surface.props.fill, "surface_container_high")
  T.eq(surface.props.border, "outline_variant")
  T.eq(surface.props.borderWidth, 1)
  T.eq(surface.props.height, 132)
  T.eq(face.props.paddingH, 4, "the card's colour shows around it")
  T.eq(face.props.paddingV, 4)
  T.eq(#surface.children, 2, "the rows and the X")
end)

T.test("menu: the dots button becomes an X that closes it, and neither has a tooltip", function()
  local h, _, pnl = boot({ card(A), card(B) })
  T.eq(pnl:find("menu:" .. A).props.glyph, "dots-vertical")
  T.eq(pnl:find("menu:" .. A).props.tooltip, nil)
  pnl:click("menu:" .. A)
  h:drain()
  T.eq(hasKey(pnl, "menu:" .. A), false)
  local close = pnl:find("close:" .. A)
  T.eq(close.props.glyph, "x")
  T.eq(close.props.tooltip, nil)
  T.eq(pnl:find("menu:" .. B).props.glyph, "dots-vertical")
  pnl:click("close:" .. A)
  h:drain()
  T.eq(menuIsOpen(pnl, A), false)
  T.eq(pnl:find("menu:" .. A).props.glyph, "dots-vertical")
  T.eq(pnl:find("card:" .. A) ~= nil, true, "the title and preview are back")
  T.truthy(has(pnl:texts(), "Title " .. A))
end)

T.test("menu: only one is open at a time", function()
  local h, _, pnl = boot({ card(A), card(B) })
  pnl:click("menu:" .. A)
  h:drain()
  pnl:rightClick("menu:" .. B)
  h:drain()
  T.eq(menuIsOpen(pnl, A), false)
  T.eq(menuIsOpen(pnl, B), true)
  T.eq(pnl:find("menu:" .. A).props.glyph, "dots-vertical")
  -- a hover that was never closed does not carry over to the new menu
  pnl:hover("menu-export:" .. B, true)
  h:drain()
  pnl:click("menu:" .. A)
  h:drain()
  T.eq(pnl:find("menu-export:" .. A).props.fill, nil)
end)

T.test("menu: Open opens the card and closes the menu", function()
  local h, _, pnl = boot({ card(A, { body = "World" }) })
  pnl:click("menu:" .. A)
  h:drain()
  pnl:click("menu-open:" .. A)
  h:drain()
  T.truthy(pnl:find("note-card"))
  T.eq(pnl:find(bodyKey(pnl)).props.value, "World")
  pnl:click("note-back")
  h:drain()
  T.eq(menuIsOpen(pnl, A), false)
end)

T.test("menu: Export .txt and Delete send their commands for the card and close the menu", function()
  local h, _, pnl, probe = boot({ card(A, { title = "Out" }), card(B) })
  pnl:click("menu:" .. A)
  h:drain()
  pnl:click("menu-export:" .. A)
  h:drain()
  local cmd = pnl.nc.state.get(CMD_KEY)
  T.eq({ cmd.action, cmd.id }, { "note-export", A })
  T.eq(h.nc.fs[h.home .. "/Documents/Pinboard/Out.txt"], "Out\n\nbody " .. A)
  T.eq(menuIsOpen(pnl, A), false)
  pnl:rightClick("menu:" .. B)
  h:drain()
  pnl:click("menu-delete:" .. B)
  h:drain()
  T.eq(publishedIds(h), { A })
  T.eq(probe.log[#probe.log].value.action, "note-delete")
  T.eq(menuIsOpen(pnl, B), false)
end)

T.test("menu: a stale action for a card that is gone does nothing", function()
  local h, _, pnl, probe = boot({ card(A), card(B) })
  pnl:click("menu:" .. A)
  h:drain()
  local stale = pnl:find("menu-delete:" .. A).props.onClick
  pnl.nc.state.set(CMD_KEY, { action = "note-delete", id = A, seq = 50, src = "other" })
  h:drain()
  local before = #probe.log
  pnl:post(function()
    stale()
  end)
  h:drain()
  T.eq(#probe.log, before)
  T.eq(publishedIds(h), { B })
end)

T.test("menu: the X, New, opening a card, leaving the tab and closing the panel all close it", function()
  local h, _, pnl = boot({ card(A), card(B) })
  pnl:click("menu:" .. A)
  h:drain()
  pnl:click("close:" .. A)
  h:drain()
  T.eq(menuIsOpen(pnl, A), false, "X")
  pnl:click("menu:" .. A)
  h:drain()
  pnl:click("note-new")
  h:drain()
  pnl:click("note-back")
  h:drain()
  T.eq(menuIsOpen(pnl, A), false, "New")
  pnl:click("menu:" .. A)
  h:drain()
  pnl:click("card:" .. B)
  h:drain()
  pnl:click("note-back")
  h:drain()
  T.eq(menuIsOpen(pnl, A), false, "opening another card")
  pnl:click("menu:" .. A)
  h:drain()
  pnl:click("tab:pins")
  h:drain()
  pnl:click("tab:notes")
  h:drain()
  T.eq(menuIsOpen(pnl, A), false, "leaving the tab")
  pnl:click("menu:" .. A)
  h:drain()
  pnl:dismiss()
  h:drain()
  pnl:open("notes")
  h:drain()
  T.eq(menuIsOpen(pnl, A), false, "closing the panel")
end)

T.test("menu: it closes when its card leaves the published list, another card's menu stays", function()
  local h, _, pnl = boot({ card(A), card(B) })
  pnl:click("menu:" .. B)
  h:drain()
  pnl.nc.state.set(CMD_KEY, { action = "note-delete", id = A, seq = 50, src = "other" })
  h:drain()
  T.eq(menuIsOpen(pnl, B), true, "a card that stays keeps its menu")
  pnl.nc.state.set(CMD_KEY, { action = "note-delete", id = B, seq = 51, src = "other" })
  h:drain()
  T.eq(publishedIds(h), {})
  T.eq(menuIsOpen(pnl, B), false, "the card left the list")
  -- the card comes back (Undo): its menu does not come back with it
  pnl.nc.state.set(CMD_KEY, { action = "note-restore", id = B, seq = 52, src = "other" })
  h:drain()
  T.eq(publishedIds(h), { B })
  T.eq(menuIsOpen(pnl, B), false, "a restored card has no menu")
  T.eq(pnl:find("menu:" .. B).props.glyph, "dots-vertical")
end)

T.test("menu: opening a card that turns out to be gone leaves no menu open", function()
  local h, _, pnl = boot({ card(A), card(B) })
  pnl:click("menu:" .. B)
  h:drain()
  pnl:click("face:" .. A)
  pnl:_runOne()
  pnl.nc.state.set(CMD_KEY, { action = "note-delete", id = A, seq = 99, src = "other" })
  h:drain()
  T.eq(pnl:find("note-card"), nil, "the notes board stays")
  T.eq(menuIsOpen(pnl, B), false)
end)

T.test("menu: a New that is refused leaves no menu open", function()
  local h, _, pnl = boot(many(149))
  local first = gen(1)
  pnl:click("menu:" .. first)
  h:drain()
  pnl.nc.state.set(SAVE_KEY, {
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
  T.eq(pnl:find("note-card"), nil, "the notes board stays")
  T.eq(menuIsOpen(pnl, first), false)
end)

T.test("menu: a click on the padding of a card with its menu open does not open the card", function()
  local h, _, pnl = boot({ card(A), card(B) })
  T.truthy(type(pnl:find("face:" .. A).props.onClick) == "function", "a closed card opens on a click")
  pnl:click("menu:" .. A)
  h:drain()
  T.eq(pnl:find("face:" .. A).props.onClick, nil)
  T.eq(hasKey(pnl, "card:" .. A), false, "no drag source under the rows")
  T.truthy(type(pnl:find("face:" .. B).props.onClick) == "function", "the other card still opens")
end)

T.test("menu: another card can still be dropped on a card with its menu open", function()
  local h, _, pnl = boot({ card(A), card(B) })
  pnl:click("menu:" .. A)
  h:drain()
  pnl:drag("card:" .. B, "drop:" .. A)
  h:drain()
  local cmd = pnl.nc.state.get(CMD_KEY)
  T.eq({ cmd.action, cmd.id, cmd.arg }, { "note-move", B, "before:" .. A })
  T.eq(publishedIds(h), { B, A })
end)

T.test("pin: the pin icon pins the card to the top, and again unpins it", function()
  local h, _, pnl = boot({ card(A), card(B) })
  T.eq(pnl:find("pin:" .. B).children[1].props.name, "pin")
  pnl:click("pin:" .. B)
  h:drain()
  local cmd = pnl.nc.state.get(CMD_KEY)
  T.eq({ cmd.action, cmd.id }, { "note-pin", B })
  T.eq(publishedIds(h), { B, A })
  T.eq(pnl:find("pin:" .. B).children[1].props.name, "pinned-filled")
  T.eq(pnl:find("pin:" .. B).children[1].props.color, "primary")
  pnl:click("pin:" .. B)
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY).action, "note-unpin")
  T.eq(publishedIds(h), { A, B })
end)

T.test("hide: a hidden card shows its title and a mask, never its text", function()
  local h, _, pnl = boot({ card(A, { title = "Secret", body = "the password" }) })
  pnl:click("hide:" .. A)
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY).action, "note-hide")
  T.truthy(has(pnl:texts(), "Secret"))
  T.truthy(has(pnl:texts(), "panel.note_hidden"))
  T.eq(has(pnl:texts(), "the password"), false)
  T.eq(pnl:find("hide:" .. A).children[1].props.name, "eye-off")
  T.eq(pnl:find("card:" .. A).props.previewAncestor, 3, "the drag preview is still the whole card")
  pnl:click("hidden:" .. A)
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY).action, "note-show", "a click on the mask reveals the card")
  T.truthy(has(pnl:texts(), "the password"))
  pnl:click("hide:" .. A)
  h:drain()
  T.eq(has(pnl:texts(), "the password"), false)
  pnl:click("hide:" .. A)
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY).action, "note-show")
  T.truthy(has(pnl:texts(), "the password"))
end)

T.test("menu: the hovered row gets a fill, and only while the pointer is on it", function()
  local h, _, pnl = boot({ card(A), card(B) })
  pnl:click("menu:" .. A)
  h:drain()
  for _, key in ipairs({ "menu-open:", "menu-export:", "menu-delete:" }) do
    T.eq(pnl:find(key .. A).props.fill, nil, key)
  end
  pnl:hover("menu-open:" .. A, true)
  h:drain()
  T.eq(pnl:find("menu-open:" .. A).props.fill, "on_surface/0.12")
  T.eq(pnl:find("menu-export:" .. A).props.fill, nil)
  pnl:hover("menu-open:" .. A, false)
  pnl:hover("menu-delete:" .. A, true)
  h:drain()
  T.eq(pnl:find("menu-open:" .. A).props.fill, nil)
  T.eq(pnl:find("menu-delete:" .. A).props.fill, "on_surface/0.12")
  pnl:hover("menu-delete:" .. A, false)
  h:drain()
  T.eq(pnl:find("menu-delete:" .. A).props.fill, nil)
end)

T.test("menu: a hover left over from a closed menu does not show on the next one", function()
  local h, _, pnl = boot({ card(A) })
  pnl:click("menu:" .. A)
  h:drain()
  pnl:hover("menu-export:" .. A, true)
  h:drain()
  pnl:click("close:" .. A)
  h:drain()
  pnl:click("menu:" .. A)
  h:drain()
  T.eq(pnl:find("menu-export:" .. A).props.fill, nil)
end)

T.test("Export all sends note-export-all", function()
  local h, _, pnl = boot(many(2))
  pnl:click("note-export-all")
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY).action, "note-export-all")
end)

-- Props -----------------------------------------------------------------------

T.test("props: every node of every Notes screen uses props the host knows", function()
  local h, _, pnl = boot({ card(A), card(B, { title = "" }) })
  T.eq(FakeUi.unknownProps(pnl.ui), {}, "the notes board")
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
  local _, _, long = boot(many(150))
  T.eq(FakeUi.unknownProps(long.ui), {}, "the limit")
  local hh, _, menu = boot({ card(A), card(B) })
  menu:click("menu:" .. A)
  hh:drain()
  menu:hover("menu-export:" .. A, true)
  hh:drain()
  T.eq(FakeUi.unknownProps(menu.ui), {}, "a card with its menu open")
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
