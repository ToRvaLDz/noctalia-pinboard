--!nonstrict
-- The real pinboard/tile.luau against the fake host, with the real service and
-- panel: what the control-center tile shows, and that a click opens the panel
-- on the Pinned tab whatever tab it was left on. Run it through tests/run.sh,
-- which hands the entry sources in.
local T = require("./assert")
local FakeHost = require("./fake_host")
local Fixture = require("./notes_panel_fixture")

local X = Fixture.new(FakeHost.args(...))
local card, boot, saves = X.card, X.boot, X.saves
local titleKey, openCard = X.titleKey, X.openCard
local A = Fixture.A
local CMD_KEY = Fixture.CMD_KEY
local TAB_KEY = "pinboard.open_tab"

-- The panel is open on the Notes tab (the fixture's boot); the tile is started.
local function bootTile(list)
  local h, svc, pnl, probe = boot(list)
  local tile = h:start("tile")
  h:drain()
  return h, svc, pnl, probe, tile
end

T.test("the tile is labelled Pinboard with the pin icon and is inactive", function()
  local _, _, _, _, tile = bootTile({ card(A) })
  T.eq(tile.shown, { label = "shortcut.label", iconOn = "pin", iconOff = "pin", active = false, enabled = true })
end)

T.test("a click opens the closed panel on the Pinned tab and sends no command", function()
  local h, _, pnl, _, tile = bootTile({ card(A) })
  pnl:dismiss()
  h:drain()
  T.eq(pnl.isOpen, false)
  tile:tap("left")
  h:drain()
  T.eq(pnl.isOpen, true)
  T.truthy(pnl:find("tab-pins"))
  T.eq(pnl:find("tab-notes"), nil)
  T.eq(pnl.nc.state.get(TAB_KEY), "", "the panel consumed the key")
  T.eq(pnl.nc.state.get(CMD_KEY), nil, "the tile writes no command")
end)

T.test("a click after leaving the panel on Notes with an open draft lands on Pinned and the draft is saved", function()
  local h, _, pnl, probe, tile = bootTile({ card(A) })
  openCard(h, pnl, A)
  pnl:type(titleKey(pnl), "my draft")
  h:drain()
  T.truthy(pnl:find("note-card"), "editing a card on the Notes tab")
  -- the control center opens: the panel shares its slot and is closed
  pnl:dismiss()
  h:drain()
  T.eq(#saves(probe), 1, "onClose flushed the draft")
  T.eq(saves(probe)[1].title, "my draft")
  tile:tap("left")
  h:drain()
  T.eq(pnl.isOpen, true)
  T.truthy(pnl:find("tab-pins"), "Pinned, not the Notes tab")
  T.eq(pnl:find("note-card"), nil)
  T.eq(X.published(h).notes[1].title, "my draft")
end)

T.test("a leftover notes key does not win over the tile", function()
  local h, _, pnl, _, tile = bootTile({ card(A) })
  pnl:dismiss()
  h:drain()
  pnl.nc.state.set(TAB_KEY, "notes")
  tile:tap("left")
  h:drain()
  T.truthy(pnl:find("tab-pins"))
  T.eq(pnl:find("tab-notes"), nil)
end)

T.test("after a tile click the next plain open is also Pinned", function()
  local h, _, pnl, _, tile = bootTile({ card(A) })
  pnl:dismiss()
  h:drain()
  tile:tap("left")
  h:drain()
  pnl:dismiss()
  h:drain()
  pnl:open()
  h:drain()
  T.truthy(pnl:find("tab-pins"))
  T.eq(pnl.nc.state.get(TAB_KEY), "")
end)

T.test("the tile does not change the tab of a panel that opens with the Notes context", function()
  local h, _, pnl, _, tile = bootTile({ card(A) })
  pnl:dismiss()
  h:drain()
  tile:tap("left")
  h:drain()
  pnl:dismiss()
  h:drain()
  pnl:open("notes")
  h:drain()
  T.truthy(pnl:find("tab-notes"), "an IPC context still opens Notes")
end)

T.test("a right click on the tile does nothing", function()
  local h, _, pnl, _, tile = bootTile({ card(A) })
  pnl:dismiss()
  h:drain()
  tile:tap("right")
  h:drain()
  T.eq(pnl.isOpen, false)
  T.eq(pnl.nc.state.get(CMD_KEY), nil)
end)

T.finish()
