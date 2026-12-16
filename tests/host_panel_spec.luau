--!nonstrict
-- The real pinboard/panel.luau and pinboard/service.luau talking to each other
-- through the fake host (tests/fake_host.luau): what the panel renders for each
-- state, and what a click, a right click, a drag or a keystroke does all the
-- way to the saved pins.json. Run it through tests/run.sh, which hands the
-- entry sources in.
local T = require("./assert")
local FakeHost = require("./fake_host")

local ENTRIES = FakeHost.args(...)

local A = "1a-00000001"
local B = "1b-00000002"
local C = "1c-00000003"
local CMD_KEY = "pinboard.cmd"

local function text(id, body)
  return FakeHost.textPin(id, body or ("text " .. id))
end

-- Both entries started and idle; the panel is not open yet.
local function boot(list, prepare)
  local h = FakeHost.new(ENTRIES)
  if list ~= nil then
    h:seedPins(list)
  end
  if prepare ~= nil then
    prepare(h)
  end
  local svc = h:start("service")
  local pnl = h:start("panel")
  h:drain()
  return h, svc, pnl
end

local function bootOpen(list, prepare)
  local h, svc, pnl = boot(list, prepare)
  pnl:open()
  h:drain()
  return h, svc, pnl
end

-- The ids of the rows in tree order.
local function rowIds(pnl)
  local out = {}
  for i, key in ipairs(pnl:keys("row:")) do
    out[i] = key:sub(5)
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

-- A runner for `pin`: the clipboard offers text/plain and holds `body`.
local function clipboardRunner(body)
  return function(cmd)
    if type(cmd) == "table" then
      return { stdout = "text/plain\n" }
    end
    local path = cmd:match("> '([^']+)'$")
    return {
      effects = function(fs)
        fs.fs[path] = body
      end,
    }
  end
end

-- States ----------------------------------------------------------------

T.test("state: loading before the service has published, then the list", function()
  local h = FakeHost.new(ENTRIES)
  h:seedPins({ text(A), text(B) })
  local pnl = h:start("panel")
  pnl:open()
  h:drain()
  T.truthy(has(pnl:texts(), "panel.loading"))
  T.eq(#pnl:keys("row:"), 0)
  T.truthy(pnl:find("pin-current"), "the button is drawn")
  T.eq(pnl:find("pin-current").props.onClick, nil, "but it does nothing yet")
  h:start("service")
  h:drain()
  T.eq(has(pnl:texts(), "panel.loading"), false)
  T.eq(rowIds(pnl), { A, B })
  T.truthy(type(pnl:find("pin-current").props.onClick) == "function")
end)

T.test("state: the list shows one row per pin, top pin first", function()
  local _, _, pnl = bootOpen({ text(A), text(B), text(C) })
  T.eq(rowIds(pnl), { A, B, C })
  T.eq(#pnl:keys("gap:"), 4, "a drop zone around every row")
  T.eq(pnl:find("gap:before:" .. A) ~= nil, true)
  T.eq(pnl:find("gap:after:" .. C) ~= nil, true)
end)

T.test("state: a store that cannot be read says so, and nothing can be pinned or searched", function()
  local h = FakeHost.new(ENTRIES)
  h:putFile(h.dataDir .. "/pins.json", string.rep("x", 70000))
  h:start("service")
  local pnl = h:start("panel")
  h:drain()
  pnl:open()
  h:drain()
  local texts = pnl:texts()
  T.truthy(has(texts, "panel.pins_blocked_title"))
  T.truthy(has(texts, "notify.store_unreadable"))
  T.falsy(has(texts, "panel.empty_title"))
  T.eq(pnl:find("pin-current").props.onClick, nil)
  T.eq(pnl:find(pnl:keys("search:")[1]).props.enabled, false)
end)

T.test("state: an empty board shows the empty state", function()
  local _, _, pnl = bootOpen({})
  local texts = pnl:texts()
  T.truthy(has(texts, "panel.empty_title"))
  T.truthy(has(texts, "panel.empty_hint"))
  T.eq(#pnl:keys("row:"), 0)
end)

T.test("state: the banner shows when wl-copy is missing and not otherwise", function()
  local _, _, without = bootOpen({ text(A) }, function(h)
    h.nc.commands["wl-copy"] = nil
  end)
  T.truthy(without:find("banner"))
  T.truthy(has(without:texts(), "panel.no_wl_clipboard"))
  local _, _, with = bootOpen({ text(A) })
  T.eq(with:find("banner"), nil)
end)

T.test("state: an image pin renders a thumbnail from the plugin data dir", function()
  local h, _, pnl = bootOpen({ FakeHost.imagePin(A) })
  local row = pnl:find("row:" .. A)
  T.truthy(row)
  local image = row.children[1].children[1]
  T.eq(image.type, "image")
  T.eq(image.props.path, h.dataDir .. "/images/" .. A .. ".png")
end)

-- Commands from the UI ----------------------------------------------------

T.test("click pin-current sends a pin command with seq 1 from the panel, and the service pins", function()
  local h, svc, pnl = bootOpen({})
  h.runner = clipboardRunner("clip text")
  pnl:click("pin-current")
  T.eq(pnl.nc.state.get(CMD_KEY), nil, "a click is only enqueued")
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY), { action = "pin", seq = 1, src = "panel" })
  T.eq(h:storedTexts()[1], "clip text")
  T.eq(#rowIds(pnl), 1, "the panel re-rendered the new pin")
  T.eq(h:storedIds(), { h:snapshot().pins[1].id })
  T.eq(svc.pending, 0)
end)

T.test("click on a row copies the pin and closes the panel, and onClose follows", function()
  local h, _, pnl = bootOpen({ text(A, "alpha"), text(B, "beta") })
  pnl:click("drag:" .. B)
  T.eq(pnl.isOpen, true, "the close is only requested")
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY), { action = "copy", id = B, seq = 1, src = "panel" })
  T.eq(h.copies, { { text = "beta", mime = "text/plain" } })
  T.eq(pnl.isOpen, false)
end)

T.test("a closed panel does not re-render on a new snapshot", function()
  local h, svc, pnl = bootOpen({ text(A), text(B) })
  pnl:click("drag:" .. A)
  h:drain()
  T.eq(pnl.isOpen, false)
  local renders = pnl.renders
  svc:ipc("delete", B)
  h:drain()
  T.eq(pnl.renders, renders)
end)

T.test("drag A onto the gap after C moves it: saved through tmp and rename, published, re-rendered", function()
  local h, svc, pnl = bootOpen({ text(A), text(B), text(C) })
  local pins, tmp = h.dataDir .. "/pins.json", h.dataDir .. "/pins.json.tmp"
  h:resetOps()
  pnl:drag("drag:" .. A, "gap:after:" .. C)
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY), { action = "move", id = A, arg = "after:" .. C, seq = 1, src = "panel" })
  T.eq(h.fileOps, {
    { op = "write", path = tmp, ok = true },
    { op = "rename", path = tmp, to = pins, ok = true },
  })
  T.eq(h:storedIds(), { B, C, A })
  T.eq(rowIds(pnl), { B, C, A })
  T.eq(svc.pending, 0)
end)

T.test("drag A onto the gap before B (its own place) changes nothing and saves nothing", function()
  local h, _, pnl = bootOpen({ text(A), text(B) })
  h:resetOps()
  pnl:drag("drag:" .. A, "gap:before:" .. B)
  h:drain()
  T.eq(h.fileOps, {})
  T.eq(rowIds(pnl), { A, B })
end)

T.test("a drag whose save fails leaves the rendered order unchanged and says so", function()
  local h, _, pnl = bootOpen({ text(A), text(B), text(C) })
  h.nc.failOn("rename", "pins.json.tmp")
  pnl:drag("drag:" .. A, "gap:after:" .. C)
  h:drain()
  T.eq(rowIds(pnl), { A, B, C })
  T.eq(h:storedIds(), { A, B, C })
  T.eq(#h.notes, 1)
  T.eq(h.notes[1].body, "notify.save_failed")
  h.nc.clearFailures()
end)

T.test("click on the trash button deletes the pin, and Undo puts it back", function()
  local h, _, pnl = bootOpen({ text(A), text(B), text(C) })
  pnl:click("trash:" .. B)
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY), { action = "delete", id = B, seq = 1, src = "panel" })
  T.eq(rowIds(pnl), { A, C })
  T.eq(#h.notes, 1)
  T.eq(h.notes[1].options.actions[1].id, "undo")
  h:action(h.notes[1], "undo")
  h:drain()
  T.eq(rowIds(pnl), { A, B, C })
  T.eq(h:storedIds(), { A, B, C })
end)

T.test("trash A then trash B before a drain deletes both", function()
  local h, _, pnl = bootOpen({ text(A), text(B), text(C) })
  pnl:click("trash:" .. A)
  pnl:click("trash:" .. B)
  h:drain()
  T.eq(rowIds(pnl), { C })
  T.eq(h:storedIds(), { C })
  T.eq(#h.notes, 2)
  T.eq(pnl.nc.state.get(CMD_KEY).seq, 2)
end)

T.test("a row label shows no line or paragraph separator, whatever the text", function()
  local lines = {}
  for i = 1, 20 do
    lines[i] = "line " .. i
  end
  local bodies = {
    table.concat(lines, "\n"),
    table.concat(lines, "\r\n"),
    table.concat(lines, "\r"),
    table.concat(lines, "\u{2028}"),
    table.concat(lines, "\u{2029}"),
  }
  local list = {}
  for i, body in ipairs(bodies) do
    list[i] = text(string.format("%x-%08x", 0x1a, i), body)
  end
  local _, _, pnl = bootOpen(list)
  local shown = 0
  for _, label in ipairs(pnl:texts()) do
    if label:find("line 1", 1, true) ~= nil then
      shown += 1
      T.eq(label:find("[\r\n]") == nil, true, "no CR or LF in " .. string.format("%q", label))
      T.eq(label:find("\u{2028}", 1, true) == nil and label:find("\u{2029}", 1, true) == nil, true, "no LS or PS")
    end
  end
  T.eq(shown, #bodies, "every row was checked")
end)

T.test("the no-match title shows a multi-line query on one line", function()
  local h, _, pnl = bootOpen({ text(A, "alpha") })
  pnl:type(pnl:keys("search:")[1], "zz\nyy\r\nxx")
  h:drain()
  local last
  for _, call in ipairs(pnl.trCalls) do
    if call.key == "panel.no_match" then
      last = call
    end
  end
  T.eq(last.subst, { query = "zz yy xx" })
end)

-- Context menu --------------------------------------------------------------

T.test("right click on trash opens the copy and delete menu with the pin id as context", function()
  local h, _, pnl = bootOpen({ text(A), text(B) })
  pnl:rightClick("trash:" .. B)
  h:drain()
  T.eq(pnl.menuRequest.items, { { id = "copy", label = "panel.copy" }, { id = "delete", label = "panel.delete" } })
  T.eq(pnl.menuRequest.onActivate, "onPinMenu")
  T.eq(pnl.menuRequest.context, B)
end)

T.test("menu delete deletes the pin", function()
  local h, _, pnl = bootOpen({ text(A), text(B) })
  pnl:rightClick("trash:" .. A)
  h:drain()
  pnl:menu("delete")
  h:drain()
  T.eq(rowIds(pnl), { B })
  T.eq(h:storedIds(), { B })
end)

T.test("menu copy copies the pin and closes the panel", function()
  local h, _, pnl = bootOpen({ text(A, "alpha") })
  pnl:rightClick("trash:" .. A)
  h:drain()
  pnl:menu("copy")
  h:drain()
  T.eq(h.copies, { { text = "alpha", mime = "text/plain" } })
  T.eq(pnl.isOpen, false)
end)

T.test("a menu whose pin has already gone sends nothing", function()
  local h, svc, pnl = bootOpen({ text(A), text(B) })
  pnl:rightClick("trash:" .. A)
  h:drain()
  svc:ipc("delete", A)
  h:drain()
  T.eq(rowIds(pnl), { B })
  local sent = pnl.nc.state.get(CMD_KEY)
  local notes = #h.notes
  pnl:menu("delete")
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY), sent, "no command was sent")
  T.eq(#h.notes, notes)
end)

T.test("a menu is ignored once the panel closed and opened again", function()
  local h, _, pnl = bootOpen({ text(A), text(B) })
  pnl:rightClick("trash:" .. A)
  h:drain()
  pnl.env.panel.close()
  h:drain()
  pnl:open()
  h:drain()
  pnl:menu("delete")
  h:drain()
  T.eq(h:storedIds(), { A, B })
end)

-- Search ----------------------------------------------------------------------

T.test("a query filters text pins case-insensitively and hides image pins and drop zones", function()
  local h, _, pnl = bootOpen({ text(A, "Alpha one"), text(B, "beta"), FakeHost.imagePin(C) })
  T.eq(rowIds(pnl), { A, B, C })
  pnl:type(pnl:keys("search:")[1], "ALPHA")
  h:drain()
  T.eq(rowIds(pnl), { A })
  T.eq(#pnl:keys("gap:"), 0, "no drop zones while searching")
  T.truthy(pnl:find("body:" .. A), "rows are plain, not draggable")
  T.eq(pnl:find("drag:" .. A), nil)
  pnl:type(pnl:keys("search:")[1], "")
  h:drain()
  T.eq(rowIds(pnl), { A, B, C })
  T.eq(#pnl:keys("gap:"), 4)
end)

T.test("a query that matches nothing shows the no-match state", function()
  local h, _, pnl = bootOpen({ text(A, "alpha") })
  pnl:type(pnl:keys("search:")[1], "zzz")
  h:drain()
  T.eq(#pnl:keys("row:"), 0)
  T.truthy(has(pnl:texts(), "panel.no_match"))
  T.truthy(has(pnl:texts(), "panel.no_match_hint"))
  local last
  for _, call in ipairs(pnl.trCalls) do
    if call.key == "panel.no_match" then
      last = call
    end
  end
  T.eq(last.subst, { query = "zzz" })
end)

T.test("a click on a searched row copies it too", function()
  local h, _, pnl = bootOpen({ text(A, "alpha"), text(B, "beta") })
  pnl:type(pnl:keys("search:")[1], "beta")
  h:drain()
  pnl:click("body:" .. B)
  h:drain()
  T.eq(h.copies, { { text = "beta", mime = "text/plain" } })
end)

-- Seq across a reload -------------------------------------------------------

T.test("after a reload of the panel the seq continues from the stored command", function()
  local h, _, pnl = bootOpen({ text(A), text(B), text(C) })
  pnl:click("trash:" .. A)
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY).seq, 1)
  h:reload("panel")
  h:drain()
  T.eq(pnl.isOpen, true, "an open panel is opened again by the reload")
  pnl:click("trash:" .. B)
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY).seq, 2)
  T.eq(h:storedIds(), { C }, "the service ran it")
end)

T.test("a lone reload of the panel after another writer took the key does not drop its next click", function()
  local h, svc, pnl = bootOpen({ text(A), text(B), text(C) })
  pnl:click("trash:" .. A)
  pnl:click("trash:" .. B)
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY).seq, 2)
  svc.nc.state.set(CMD_KEY, { action = "dump", seq = 1, src = "widget" })
  h:drain()
  h:reload("panel")
  h:drain()
  pnl:click("trash:" .. C)
  h:drain()
  T.eq(pnl.nc.state.get(CMD_KEY).seq, 1, "the panel starts over: the stored command is another writer's")
  T.eq(h:storedIds(), {}, "and the click still runs")
end)

-- Tab hand-off ------------------------------------------------------------

T.test("the open_tab state key opens the Notes tab and is cleared", function()
  local h, _, pnl = boot({ text(A) })
  pnl.nc.state.set("pinboard.open_tab", "notes")
  pnl:open()
  h:drain()
  T.truthy(pnl:find("tab-notes"))
  T.eq(pnl:find("tab-pins"), nil)
  T.eq(pnl.nc.state.get("pinboard.open_tab"), "")
  pnl.env.panel.close()
  h:drain()
  pnl:open()
  h:drain()
  T.truthy(pnl:find("tab-pins"), "the next open starts on the pins tab")
end)

T.test("an opening context of notes wins over the state key and leaves it alone", function()
  local h, _, pnl = boot({ text(A) })
  pnl.nc.state.set("pinboard.open_tab", "pins")
  pnl:open("notes")
  h:drain()
  T.truthy(pnl:find("tab-notes"))
  T.eq(pnl.nc.state.get("pinboard.open_tab"), "pins")
end)

T.test("the tab buttons switch tabs", function()
  local h, _, pnl = bootOpen({ text(A) })
  pnl:click("tab:notes")
  h:drain()
  T.truthy(pnl:find("tab-notes"))
  T.truthy(has(pnl:texts(), "panel.notes_empty_title"))
  pnl:click("tab:pins")
  h:drain()
  T.truthy(pnl:find("tab-pins"))
end)

-- Long list ---------------------------------------------------------------

T.test("with 300 pins every row is reachable through the capped tree", function()
  local list = {}
  for i = 1, 300 do
    list[i] = text(string.format("%x-%08x", 0x1a, i), "pin " .. i)
  end
  local _, _, pnl = bootOpen(list)
  T.eq(pnl.ui.dropped, 0, "nothing is dropped by the host's 256 cap")
  T.eq(#pnl:keys("row:"), 300)
  T.truthy(pnl:find("row:" .. list[300].id))
  T.truthy(pnl:find("row:" .. list[1].id))
  T.truthy(pnl:find("gap:after:" .. list[300].id))
end)

T.finish()
