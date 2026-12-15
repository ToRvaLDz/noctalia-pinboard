--!nonstrict
-- The real pinboard/widget.luau against the fake host (tests/fake_host.luau),
-- with the real service and panel: what the bar shows, what a left and a right
-- click do, and the optional counter. Run it through tests/run.sh, which hands
-- the entry sources in.
local T = require("./assert")
local FakeHost = require("./fake_host")

local ENTRIES = FakeHost.args(...)

local A = "1a-00000001"
local B = "1b-00000002"
local C = "1c-00000003"
local CMD_KEY = "pinboard.cmd"
local SNAPSHOT_KEY = "pinboard.snapshot"
local COUNT_KEY = "pinboard.count"

local function text(id, body)
  return FakeHost.textPin(id, body or ("text " .. id))
end

-- The service, the panel and one bar widget, started and idle. `config` is the
-- widget instance's own settings.
local function boot(list, config)
  local h = FakeHost.new(ENTRIES)
  if list ~= nil then
    h:seedPins(list)
  end
  local svc = h:start("service")
  local pnl = h:start("panel")
  h:drain()
  local widget = h:start("widget", { config = config })
  h:drain()
  return h, svc, pnl, widget
end

local function bodies(h)
  local out = {}
  for i, note in ipairs(h.notes) do
    out[i] = note.body
  end
  return out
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

local function has(list, value)
  for _, v in ipairs(list) do
    if v == value then
      return true
    end
  end
  return false
end

-- What the bar shows ------------------------------------------------------------

T.test("the widget shows the pin glyph and a two-row tooltip, and no text", function()
  local _, _, _, widget = boot({ text(A), text(B) })
  T.eq(widget.shown.glyph, "pin")
  T.eq(widget.shown.text, "")
  T.eq(widget.shown.tooltip, {
    { key = "widget.tooltip_click", value = "widget.tooltip_click_action" },
    { key = "widget.tooltip_right_click", value = "widget.tooltip_right_click_action" },
  })
end)

T.test("every string of the widget is translated", function()
  local _, _, _, widget = boot({})
  local keys = {}
  for _, call in ipairs(widget.trCalls) do
    keys[#keys + 1] = call.key
  end
  T.eq(keys, {
    "widget.tooltip_click",
    "widget.tooltip_click_action",
    "widget.tooltip_right_click",
    "widget.tooltip_right_click_action",
  })
end)

-- Left click ---------------------------------------------------------------------

T.test("a left click opens the panel, a second one closes it", function()
  local h, _, pnl, widget = boot({ text(A) })
  widget:tap("left")
  h:drain()
  T.eq(pnl.isOpen, true)
  T.truthy(pnl:find("tab-pins"), "on the Fissati tab")
  widget:tap("left")
  h:drain()
  T.eq(pnl.isOpen, false)
end)

T.test("a left click sends no command and pins nothing", function()
  local h, _, _, widget = boot({ text(A) })
  widget:tap("left")
  h:drain()
  T.eq(widget.nc.state.get(CMD_KEY), nil)
  T.eq(#h.notes, 0)
  T.eq(h:storedIds(), { A })
end)

-- Right click --------------------------------------------------------------------

T.test("a right click pins the clipboard from the widget, with one notification", function()
  local h, _, _, widget = boot({ text(A) })
  h.runner = clipboardRunner("from the bar")
  widget:tap("right")
  h:drain()
  T.eq(widget.nc.state.get(CMD_KEY), { action = "pin", src = "widget" }, "no seq: the widget expects no answer")
  T.eq(h:snapshot().pins[1].text, "from the bar")
  T.eq(h:snapshot().count, 2)
  T.eq(bodies(h), { "notify.pinned" })
end)

T.test("two right clicks in a row both pin", function()
  local h, _, _, widget = boot({})
  h.runner = clipboardRunner("one")
  widget:tap("right")
  h:drain()
  h.runner = clipboardRunner("two")
  widget:tap("right")
  h:drain()
  T.eq(h:snapshot().count, 2)
  T.eq(bodies(h), { "notify.pinned", "notify.pinned" })
end)

T.test("a right click with an empty clipboard gives only the existing message", function()
  local h, _, _, widget = boot({})
  h.runner = function()
    return { exitCode = 1, stderr = "Nothing is copied" }
  end
  widget:tap("right")
  h:drain()
  T.eq(bodies(h), { "notify.empty" })
  T.eq(h:snapshot().count, 0)
end)

-- The counter ----------------------------------------------------------------------

T.test("the counter is off by default: no text, no watch of the count, no read of the snapshot", function()
  local h, _, _, widget = boot({ text(A), text(B) })
  T.eq(widget.shown.text, "")
  h.runner = clipboardRunner("more")
  widget:tap("right")
  h:drain()
  T.eq(widget.shown.text, "", "a pin changes nothing on the bar")
  T.eq(widget.reads, {}, "nothing was read from the state store")
  for key, list in pairs(h.watchers) do
    for _, watcher in ipairs(list) do
      T.truthy(watcher.rt ~= widget, "the widget watches " .. key)
    end
  end
end)

T.test("with the counter on the text starts at the count and follows pin and delete", function()
  local h, svc, _, widget = boot({ text(A), text(B) }, { show_count = true })
  T.eq(widget.shown.text, "2")
  h.runner = clipboardRunner("third")
  widget:tap("right")
  h:drain()
  T.eq(widget.shown.text, "3")
  svc:ipc("delete", A)
  h:drain()
  T.eq(widget.shown.text, "2")
end)

T.test("with the counter on the text is empty at 0 and while nothing was published", function()
  local h, svc, _, widget = boot({ text(A) }, { show_count = true })
  T.eq(widget.shown.text, "1")
  svc:ipc("delete", A)
  h:drain()
  T.eq(widget.shown.text, "", "no 0 on the bar")
  local fresh = FakeHost.new(ENTRIES)
  local lone = fresh:start("widget", { config = { show_count = true } })
  fresh:drain()
  T.eq(lone.shown.text, "", "no count key yet")
  lone.nc.state.set(COUNT_KEY, "x")
  fresh:drain()
  T.eq(lone.shown.text, "", "a value that is not a number is ignored")
  T.eq(fresh:takeViolations(), {})
  lone.nc.state.set(COUNT_KEY, 4)
  fresh:drain()
  T.eq(lone.shown.text, "4")
end)

T.test("with the counter on the widget reads the count key and never the snapshot", function()
  local h, _, _, widget = boot({ text(A) }, { show_count = true })
  h.runner = clipboardRunner("more")
  widget:tap("right")
  h:drain()
  T.eq(widget.reads, { COUNT_KEY })
  for _, watcher in ipairs(h.watchers[SNAPSHOT_KEY] or {}) do
    T.truthy(watcher.rt ~= widget, "the widget watches the snapshot")
  end
  T.eq(has(widget.reads, SNAPSHOT_KEY), false)
end)

T.test("two widget instances differ: only the one with the counter shows it", function()
  local h = FakeHost.new(ENTRIES)
  h:seedPins({ text(A), text(B), text(C) })
  h:start("service")
  h:start("panel")
  local plain = h:start("widget", { as = "plain" })
  local counted = h:start("widget", { as = "counted", config = { show_count = true } })
  h:drain()
  T.eq(plain.shown.text, "")
  T.eq(counted.shown.text, "3")
  h.runner = clipboardRunner("fourth")
  plain:tap("right")
  h:drain()
  T.eq(plain.shown.text, "")
  T.eq(counted.shown.text, "4")
  T.eq(#h.notes, 1, "one pin, one notification")
end)

T.test("a service reload keeps the number on the bar until the new service is ready", function()
  local h, _, _, widget = boot({ text(A), text(B) }, { show_count = true })
  h:reload("service")
  h:drain()
  T.eq(widget.shown.text, "2")
  T.eq(h:snapshot().ready, true)
end)

T.finish()
