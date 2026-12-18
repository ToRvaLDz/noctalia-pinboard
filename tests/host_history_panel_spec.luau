--!nonstrict
-- The history column of the real panel.luau through the fake host: detection,
-- the read on open and on each second tick, what is drawn for each state, and
-- what stops on close. The history rules of the fake cite the API branch
-- (e0863556c), see tests/fake_host.luau. Run it through tests/run.sh, which
-- hands the entry sources in.
local T = require("./assert")
local FakeHost = require("./fake_host")
local FakeUi = require("./fake_ui")
local Fixture = require("./notes_panel_fixture")
local pins = require("../pinboard/lib/pins")

local ENTRIES = FakeHost.args(...)

local A = "1a-00000001"
local B = "1b-00000002"
local NOW = 1765700000000 -- 2025-12-14 08:13:20 UTC

-- The panel starts after `prepare`, which sets the history: the panel detects
-- the API once, at load. Not open yet.
local function boot(prepare, list)
  local h = FakeHost.new(ENTRIES)
  h:seedPins(list or {})
  if prepare ~= nil then
    prepare(h)
  end
  local svc = h:start("service")
  local pnl = h:start("panel")
  h:drain()
  return h, svc, pnl
end

local function bootOpen(prepare, list)
  local h, svc, pnl = boot(prepare, list)
  pnl:open()
  h:drain()
  return h, svc, pnl
end

-- Counts the panel's reads of the history from now on.
local function countReads(pnl)
  local reads = { n = 0 }
  local real = pnl.nc.clipboardHistory
  pnl.nc.clipboardHistory = function()
    reads.n += 1
    return real()
  end
  return reads
end

local function text(id, body, opts)
  local entry = { id = id, text = body or ("text " .. id) }
  for k, v in pairs(opts or {}) do
    entry[k] = v
  end
  return entry
end

local function many(prefix, n, opts)
  local out = {}
  for i = 1, n do
    out[i] = text(prefix .. i, nil, opts)
  end
  return out
end

local function concat(...)
  local out = {}
  for _, list in ipairs({ ... }) do
    for _, entry in ipairs(list) do
      table.insert(out, entry)
    end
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

-- The ids of the drawn rows (text and image) in tree order.
local function shownIds(pnl)
  local out = {}
  for _, key in ipairs(pnl:keys("h")) do
    local id = key:match("^hrow:(.+)$") or key:match("^himage:(.+)$")
    if id ~= nil then
      table.insert(out, id)
    end
  end
  return out
end

-- The last translation call of `key` (the fake's tr returns the key itself).
local function lastCall(pnl, key)
  for i = #pnl.trCalls, 1, -1 do
    if pnl.trCalls[i].key == key then
      return pnl.trCalls[i]
    end
  end
  return nil
end

-- The pane root's children: the history column's holder, when there is one,
-- and the tabs.
local function panes(pnl)
  return pnl.ui.root.children
end

-- Detection and availability ---------------------------------------------------

T.test("missing API: no column, no message, the tabs span the whole panel, and no tick runs", function()
  local h, _, pnl = bootOpen(nil, { FakeHost.textPin(A, "a") })
  T.eq(pnl.wantsSecondTicks, false, "the flag is not set without the API")
  T.eq(#panes(pnl), 1)
  T.eq(pnl:find("history"), nil)
  T.eq(pnl:keys("h-"), {})
  local renders = pnl.renders
  h:advance(5000)
  T.eq(pnl.renders, renders)
end)

T.test("disabled history (nil) is unavailable, not empty: no column, and it comes back with a list", function()
  local h, _, pnl = bootOpen(function(host)
    host:historyDisabled()
  end)
  T.eq(pnl.wantsSecondTicks, true, "the API is there, so the panel ticks")
  T.eq(#panes(pnl), 1)
  T.eq(has(pnl:texts(), "panel.history_empty_title"), false)
  h:setHistory({ text("e1", "hello") })
  h:advance(1000)
  T.eq(#panes(pnl), 2, "the column appears on the next tick")
  T.truthy(pnl:find("hrow:e1"))
  h:historyDisabled()
  h:advance(1000)
  T.eq(#panes(pnl), 1, "a nil read takes the column away again")
  T.eq(pnl:find("history"), nil)
end)

T.test("an empty history is the empty state, with the header", function()
  local _, _, pnl = bootOpen(function(host)
    host:setHistory({})
  end)
  T.eq(#panes(pnl), 2)
  T.truthy(pnl:find("h-header"))
  T.truthy(has(pnl:texts(), "panel.history_title"))
  T.truthy(has(pnl:texts(), "panel.history_empty_title"))
  T.truthy(has(pnl:texts(), "panel.history_empty_hint"))
  T.eq(shownIds(pnl), {})
  T.eq(pnl:find("h-list"), nil)
end)

-- The rows ---------------------------------------------------------------------

T.test("rows follow the API order, and the column is 300 px beside the tabs", function()
  local _, _, pnl = bootOpen(function(host)
    host:setHistory({ text("p1", "locked one", { pinned = true }), text("e1"), text("e2") })
  end)
  T.eq(shownIds(pnl), { "p1", "e1", "e2" })
  T.eq(panes(pnl)[1].props.width, 300)
  T.truthy(panes(pnl)[2].props.flexGrow, "the tabs take the rest")
  T.truthy(pnl:find("tab-pins"), "the Pinned tab is beside it")
end)

T.test("a text row: a two-line preview, the time, a click to copy and a pin button with its tooltip", function()
  local _, _, pnl = bootOpen(function(host)
    host:setHistory({ text("e1", "line one\nline two", { at = NOW - 60000 }), text("e2", "older", { at = NOW - 86400000 }) })
  end)
  local body = pnl:find("hbody:e1")
  T.truthy(body and type(body.props.onClick) == "function", "the row copies on click")
  T.eq(body.children[1].props.text, "line one line two")
  T.eq(body.children[1].props.maxLines, 2)
  T.eq(pnl:find("htime:e1").children[1].props.text, "08:12", "today shows the clock")
  T.eq(pnl:find("htime:e2").children[1].props.text, "13 Dec", "another day shows the date")
  local pin = pnl:find("hpin:e1")
  T.eq(pin.type, "button")
  T.eq(pin.props.glyph, "pin")
  T.eq(pin.props.tooltip, "panel.history_pin")
  T.eq(pnl:find("hlock:e1"), nil, "no lock on a recent copy")
end)

T.test("a locked row has a lock glyph with its tooltip, in the same row", function()
  local _, _, pnl = bootOpen(function(host)
    host:setHistory({ text("p1", "keep", { pinned = true }), text("e1") })
  end)
  local lock = pnl:find("hlock:p1")
  T.eq(lock.props.tooltip, "panel.history_locked")
  T.eq(lock.children[1].props.name, "lock")
  T.truthy(type(lock.props.onClick) == "function", "a click on the lock still copies")
  T.truthy(pnl:find("hpin:p1"), "a locked entry can still be pinned")
end)

T.test("without clipboardCopyEntry an image row is grey and inert: size and time, the hint as a tooltip, no click, no pin button", function()
  local _, _, pnl = bootOpen(function(host)
    host:setHistory({ { id = "i1", image = true, size = 1258291, at = NOW - 120000 }, text("e1") })
  end)
  local row = pnl:find("himage:i1")
  T.eq(row.props.tooltip, "panel.history_image_hint")
  T.eq(row.props.onClick, nil)
  T.eq(pnl:find("hpin:i1"), nil)
  T.eq(pnl:find("hbody:i1"), nil)
  T.eq(lastCall(pnl, "panel.history_image").subst, { size = "1.2 MB" })
  T.eq(pnl:find("htime:i1").children[1].props.text, "08:11")
  T.eq(pnl:find("hlock:i1"), nil, "an image that is not locked has no lock")
  T.eq(row.children[1].props.name, "photo")
  T.truthy(pnl:find("hpin:e1"), "the text row beside it is still active")
end)

T.test("with clipboardCopyEntry an image row shows the shell's thumbnail and a click copies it, then closes", function()
  local h, _, pnl = bootOpen(function(host)
    host:withHistoryImages()
    host:setHistory({ { id = "i1", image = true, size = 1258291, at = NOW - 120000 }, text("e1") })
  end)
  local row = pnl:find("himage:i1")
  T.eq(row.children[1].type, "image")
  T.eq(row.children[1].props.clipboardEntry, "i1", "the shell draws the entry itself")
  T.eq(pnl:find("hpin:i1"), nil, "an image is still pinned through the clipboard")
  pnl:click("himage:i1")
  h:drain()
  T.eq(h.entryCopies, { "i1" })
  T.eq(h.copies, {}, "the image never passes through the plugin")
  T.eq(pnl.isOpen, false)
  T.eq(#h.notes, 0)
end)

T.test("an image click drops the answer of a text click still being read", function()
  local h, _, pnl = bootOpen(function(host)
    host:withHistoryImages()
    host:setHistory({ { id = "i1", image = true, size = 10 }, text("e1", "older") })
  end)
  h:holdEntryReads()
  pnl:click("hbody:e1")
  pnl:click("himage:i1")
  h:releaseEntryReads()
  h:drain()
  T.eq(h.entryCopies, { "i1" })
  T.eq(h.copies, {}, "the late text does not replace the image")
end)

T.test("a locked image entry shows the lock too, and is still inert", function()
  local _, _, pnl = bootOpen(function(host)
    host:setHistory({ { id = "i1", image = true, size = 10, pinned = true } })
  end)
  local lock = pnl:find("hlock:i1")
  T.eq(lock.props.tooltip, "panel.history_locked")
  T.eq(lock.props.onClick, nil)
  T.eq(pnl:find("himage:i1").props.onClick, nil)
  T.eq(pnl:find("hpin:i1"), nil)
end)

-- The cap and its footer ------------------------------------------------------

T.test("a history over 50 entries shows the first 50 and counts the rest, one or many", function()
  local _, _, pnl = bootOpen(function(host)
    host:setHistory(many("r", 60))
  end)
  T.eq(#shownIds(pnl), 50)
  T.eq(shownIds(pnl)[50], "r50")
  local call = lastCall(pnl, "panel.history_more")
  T.eq({ call.plural, call.count }, { true, 10 })
  T.truthy(pnl:find("h-footer"))
  local _, _, one = bootOpen(function(host)
    host:setHistory(many("r", 51))
  end)
  T.eq(lastCall(one, "panel.history_more").count, 1)
  local _, _, exact = bootOpen(function(host)
    host:setHistory(many("r", 50))
  end)
  T.eq(exact:find("h-footer"), nil, "nothing hidden, no footer")
end)

T.test("50 or more locked entries keep the API order and say recent copies are not shown", function()
  local _, _, pnl = bootOpen(function(host)
    host:setHistory(concat(many("p", 60, { pinned = true }), many("r", 5)))
  end)
  T.eq(#shownIds(pnl), 50)
  T.eq(shownIds(pnl)[1], "p1")
  T.eq(#pnl:keys("hlock:"), 50, "every shown row is locked")
  T.truthy(has(pnl:texts(), "panel.history_locked_full"))
  T.eq(lastCall(pnl, "panel.history_more"), nil)
  local _, _, plain = bootOpen(function(host)
    host:setHistory(many("p", 53, { pinned = true }))
  end)
  T.eq(has(plain:texts(), "panel.history_locked_full"), false, "only locked entries are hidden: no recent copy is lost")
  T.eq(lastCall(plain, "panel.history_more").count, 3)
end)

-- Reading and redrawing -------------------------------------------------------

T.test("the panel reads on open and on each second tick, and draws only when the column changed", function()
  local h = FakeHost.new(ENTRIES)
  h:seedPins({})
  h:setHistory({ text("e1"), text("e2") })
  h:start("service")
  local pnl = h:start("panel")
  h:drain()
  local reads = countReads(pnl)
  pnl:open()
  h:drain()
  T.eq(reads.n, 1, "one read on open, before the first render")
  T.eq(pnl.renders >= 1, true)
  local renders = pnl.renders
  h:advance(3000)
  T.eq(reads.n, 4, "one read per second")
  T.eq(pnl.renders, renders, "no render while nothing changed")
  h:setHistory({ text("e0"), text("e1"), text("e2") })
  h:advance(1000)
  T.eq(pnl.renders, renders + 1, "one render for a change")
  T.eq(shownIds(pnl), { "e0", "e1", "e2" })
  h:advance(2000)
  T.eq(pnl.renders, renders + 1)
end)

T.test("a change the column does not draw does not redraw it", function()
  local h = FakeHost.new(ENTRIES)
  h:seedPins({})
  h:setHistory(many("r", 55))
  h:start("service")
  local pnl = h:start("panel")
  h:drain()
  pnl:open()
  h:drain()
  local renders = pnl.renders
  local swapped = many("r", 55)
  swapped[55] = text("other-below-the-cap")
  h:setHistory(swapped)
  h:advance(1000)
  T.eq(pnl.renders, renders, "the 55th entry is not drawn and the count is the same")
  h:setHistory(many("r", 56))
  h:advance(1000)
  T.eq(pnl.renders, renders + 1, "one more hidden entry is drawn in the footer")
end)

T.test("a closed panel reads nothing and ticks nothing; reopening reads again", function()
  local h = FakeHost.new(ENTRIES)
  h:seedPins({})
  h:setHistory({ text("e1") })
  h:start("service")
  local pnl = h:start("panel")
  h:drain()
  local reads = countReads(pnl)
  pnl:open()
  h:drain()
  h:advance(2000)
  T.eq(reads.n, 3)
  pnl:dismiss()
  h:drain()
  local renders = pnl.renders
  h:advance(5000)
  T.eq(reads.n, 3, "no read after close")
  T.eq(pnl.renders, renders)
  pnl:call("update") -- an update the host queued just before the close
  T.eq(reads.n, 3, "a late update reads nothing either")
  T.eq(pnl.renders, renders)
  h:setHistory({ text("e9") })
  pnl:open()
  h:drain()
  T.eq(reads.n, 4)
  T.eq(shownIds(pnl), { "e9" }, "the column was read again, not kept from before")
end)

T.test("typing in the search field reads no history", function()
  local h = FakeHost.new(ENTRIES)
  h:seedPins({ FakeHost.textPin(A, "alpha") })
  h:setHistory({ text("e1") })
  h:start("service")
  local pnl = h:start("panel")
  h:drain()
  pnl:open()
  h:drain()
  local reads = countReads(pnl)
  pnl:type(pnl:keys("search:")[1], "alp")
  h:drain()
  T.eq(reads.n, 0)
  T.truthy(pnl:find("hrow:e1"), "the column is still there")
end)

T.test("the history is never published into state", function()
  local h = bootOpen(function(host)
    host:setHistory({ text("e1", "a secret preview"), text("e2", "another one") })
  end)
  for key, json in pairs(h.state) do
    T.falsy(json:find("secret", 1, true) or json:find("another one", 1, true), "state key " .. key)
  end
end)

T.test("every state of the column uses only props the host knows", function()
  local cases = {
    function(host)
      host:setHistory({})
    end,
    function(host)
      host:setHistory(concat({ text("p1", "x", { pinned = true }), { id = "i1", image = true, size = 9 } }, many("r", 60)))
    end,
    function(host)
      host:setHistory(many("p", 60, { pinned = true }))
    end,
  }
  for i, prepare in ipairs(cases) do
    local _, _, pnl = bootOpen(prepare)
    T.eq(FakeUi.unknownProps(pnl.ui), {}, "case " .. i)
  end
end)

-- Row click: copy the full text, then close -----------------------------------

local LONG = string.rep("long text ", 30) .. "\nlast line" -- past the 200-byte preview

-- A booted, open panel whose history answers are held until released.
local function openHeld(entries)
  local h, _, pnl = bootOpen(function(host)
    host:setHistory(entries)
    host:holdEntryReads(true)
  end)
  return h, pnl
end

local function release(h)
  h:releaseEntryReads()
  h:drain()
end

local function errors(h)
  local out = {}
  for _, note in ipairs(h.notes) do
    table.insert(out, note.kind .. ":" .. note.body)
  end
  return out
end

T.test("a row click copies the full text, not the preview, then closes the panel", function()
  local h, _, pnl = bootOpen(function(host)
    host:setHistory({ text("e1", LONG), text("e2") })
  end)
  pnl:click("hbody:e1")
  h:drain()
  T.eq(h.copies, { { text = LONG, mime = "text/plain" } })
  T.eq(pnl.isOpen, false)
  T.eq(#h.notes, 0)
end)

T.test("a click on the lock of a locked row copies too", function()
  local h, _, pnl = bootOpen(function(host)
    host:setHistory({ text("p1", "locked text", { pinned = true }) })
  end)
  pnl:click("hlock:p1")
  h:drain()
  T.eq(h.copies, { { text = "locked text", mime = "text/plain" } })
  T.eq(pnl.isOpen, false)
end)

T.test("a read that fails notifies and leaves the panel open", function()
  local h, _, pnl = bootOpen(function(host)
    host:setHistory({ text("e1", "x", { unreadable = true }) })
  end)
  pnl:click("hbody:e1")
  h:drain()
  T.eq(errors(h), { "error:notify.history_copy_failed" })
  T.eq(h.copies, {})
  T.eq(pnl.isOpen, true)
end)

T.test("a refused copy notifies and leaves the panel open", function()
  local h, _, pnl = bootOpen(function(host)
    host:setHistory({ text("e1", "x") })
    host.clipboardOk = false
  end)
  pnl:click("hbody:e1")
  h:drain()
  T.eq(errors(h), { "error:notify.history_copy_failed" })
  T.eq(pnl.isOpen, true)
end)

T.test("a full read queue (false) notifies at once, before any answer", function()
  local h, pnl = openHeld({ text("e1", "x") })
  for _ = 1, 4 do
    T.truthy(pnl.nc.clipboardEntryText("e1", function() end))
  end
  pnl:click("hbody:e1")
  pnl:_runOne()
  T.eq(errors(h), { "error:notify.history_copy_failed" })
  T.eq(h:heldEntryReads(), 4, "the refused read was never queued")
  T.eq(pnl.isOpen, true)
  release(h)
end)

-- The token: an answer that is not for the latest click or opening does nothing

T.test("token: click, close, reopen, release: nothing is copied and the new opening stays open", function()
  local h, pnl = openHeld({ text("e1", "old answer") })
  pnl:click("hbody:e1")
  h:drain()
  T.eq(h:heldEntryReads(), 1)
  pnl:dismiss()
  h:drain()
  pnl:open()
  h:drain()
  release(h)
  T.eq(h.copies, {})
  T.eq(pnl.isOpen, true)
  T.eq(#h.notes, 0)
end)

T.test("token: click, close, release: nothing is copied", function()
  local h, pnl = openHeld({ text("e1", "late answer") })
  pnl:click("hbody:e1")
  h:drain()
  pnl:dismiss()
  h:drain()
  release(h)
  T.eq(h.copies, {})
  T.eq(pnl.isOpen, false)
  T.eq(#h.notes, 0)
end)

T.test("token: click A, click B, release both: only B is copied, then the panel closes", function()
  local h, pnl = openHeld({ text("a", "text of A"), text("b", "text of B") })
  pnl:click("hbody:a")
  pnl:click("hbody:b")
  h:drain()
  T.eq(h:heldEntryReads(), 2)
  release(h)
  T.eq(h.copies, { { text = "text of B", mime = "text/plain" } })
  T.eq(pnl.isOpen, false)
end)

T.test("token: a stale answer that would fail notifies nothing", function()
  local h, pnl = openHeld({ text("e1", "x", { unreadable = true }) })
  pnl:click("hbody:e1")
  h:drain()
  pnl:dismiss()
  h:drain()
  release(h)
  T.eq(#h.notes, 0)
end)

T.test("token: a history change that redraws the column does not make the answer stale", function()
  local h, pnl = openHeld({ text("e1", "still wanted") })
  pnl:click("hbody:e1")
  h:drain()
  h:setHistory({ text("e0", "newer"), text("e1", "still wanted") })
  local renders = pnl.renders
  h:advance(1000)
  T.eq(pnl.renders, renders + 1, "the column was redrawn while the read was held")
  release(h)
  T.eq(h.copies, { { text = "still wanted", mime = "text/plain" } })
  T.eq(pnl.isOpen, false)
end)

-- The pin button and its check ---------------------------------------------------

local CMD_KEY = "pinboard.cmd"

local function isChecked(pnl, id)
  local node = pnl:find("hpin:" .. id)
  return node ~= nil and node.type == "row" and node.children[1].props.name == "check"
end

T.test("the pin button sends pin-history with the entry id only, and the pinned item is the full text", function()
  local h, svc, pnl = bootOpen(function(host)
    host:setHistory({ text("e1", LONG), text("e2", "other") })
  end, { FakeHost.textPin(A, "older") })
  pnl:click("hpin:e1")
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY), { action = "pin-history", id = "e1", seq = 1, src = "panel" })
  T.eq(h:storedTexts(), { LONG, "older" })
  T.eq(pnl.isOpen, true, "pinning does not close the panel")
  T.eq(#h.notes, 0)
end)

T.test("check: shown once the service pinned, only on that button, and gone after about a second", function()
  local h, _, pnl = bootOpen(function(host)
    host:setHistory({ text("e1", "alpha"), text("e2", "beta") })
  end)
  T.eq(pnl:find("hpin:e1").type, "button")
  h:advance(600)
  pnl:click("hpin:e1")
  h:drain()
  T.truthy(isChecked(pnl, "e1"), "the check replaces the pin")
  T.eq(pnl:find("hpin:e2").type, "button", "other rows keep their button")
  h:advance(500) -- the tick at 1000 ms is before the check's second is over
  T.truthy(isChecked(pnl, "e1"), "still there")
  h:advance(1000)
  T.eq(pnl:find("hpin:e1").type, "button", "the pin is back")
  T.eq(pnl:find("hpin:e1").props.glyph, "pin")
end)

T.test("check: not on the click alone, and a pin that fails shows none", function()
  local h, _, pnl = bootOpen(function(host)
    host:setHistory({ text("e1", "x", { unreadable = true }) })
  end)
  pnl:click("hpin:e1")
  pnl:_runOne()
  T.eq(pnl:find("hpin:e1").type, "button", "the click alone shows nothing")
  h:drain()
  T.eq(errors(h), { "error:notify.history_read_failed" })
  T.eq(pnl:find("hpin:e1").type, "button", "a failed pin shows no check")
  h:advance(3000)
  T.eq(pnl:find("hpin:e1").type, "button")
end)

T.test("check: another publish while a pin fails is not taken for the pin", function()
  local h, svc, pnl = bootOpen(function(host)
    host:setHistory({ text("e1", string.rep("x", 10), { unreadable = true }) })
  end, { FakeHost.textPin(A, "aaa"), FakeHost.textPin(B, "bbbbbb") })
  pnl:click("hpin:e1")
  svc:ipc("delete", B) -- a snapshot with a newer rev, queued behind the failing pin
  h:drain()
  T.eq(h:snapshot().count, 1, "the other publish happened")
  T.eq(pnl:find("hpin:e1").type, "button", "its top pinned item is not the entry's text")
end)

T.test("check: a pin that never answers is forgotten after a few seconds", function()
  local h, svc, pnl = bootOpen(function(host)
    host:setHistory({ text("e1", "abc", { unreadable = true }) })
  end, { FakeHost.textPin(A, "abc"), FakeHost.textPin(B, "zzzzzz") })
  pnl:click("hpin:e1")
  h:drain()
  h:advance(6000)
  svc:ipc("delete", B) -- a later publish whose top pinned item has the entry's size
  h:drain()
  T.eq(pnl:find("hpin:e1").type, "button")
end)

T.test("check: an entry that is already the top pinned item still shows it, and nothing is stored twice", function()
  local h, svc, pnl = bootOpen(function(host)
    host:setHistory({ text("e1", "same text") })
  end, { FakeHost.textPin(A, "same text"), FakeHost.textPin(B, "other") })
  pnl:click("hpin:e1")
  h:drain()
  T.eq(h:storedTexts(), { "same text", "other" })
  T.truthy(isChecked(pnl, "e1"))
end)

T.test("check: closing drops a pin that was waiting, and a reopened panel shows no check", function()
  local h, _, pnl = bootOpen(function(host)
    host:setHistory({ text("e1", "alpha") })
  end)
  pnl:click("hpin:e1")
  pnl:_runOne()
  pnl:dismiss()
  h:drain()
  pnl:open()
  h:drain()
  T.eq(pnl:find("hpin:e1").type, "button")
  T.eq(FakeUi.unknownProps(pnl.ui), {})
end)

-- With the Notes tab open and a NoteCard being edited

T.test("pinning beside an open NoteCard works, shows the check and loses no typed text", function()
  local X = Fixture.new(ENTRIES)
  local h, svc, pnl, probe = X.boot({ X.card(Fixture.A) }, function(host)
    host:setHistory({ text("e1", "from the history") })
  end)
  X.openCard(h, pnl, Fixture.A)
  local key = X.bodyKey(pnl)
  pnl:type(key, "typed before the pin")
  h:drain()
  pnl:click("hpin:e1")
  h:drain()
  T.eq(h:storedTexts(), { "from the history" })
  T.truthy(isChecked(pnl, "e1"), "the check shows beside the edit view")
  T.eq(X.bodyKey(pnl), key, "the input was not replaced")
  X.waitAndTick(h, pnl, 800)
  local saves = X.saves(probe)
  T.eq(#saves, 1)
  T.eq(saves[1].body, "typed before the pin")
  h:advance(1000)
  T.eq(pnl:find("hpin:e1").type, "button", "and the check goes away there too")
  T.eq(X.bodyKey(pnl), key)
end)

T.finish()
