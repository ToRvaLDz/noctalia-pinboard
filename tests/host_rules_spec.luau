--!nonstrict
-- Self-spec of the fake host (tests/fake_host.luau, tests/fake_ui.luau): every
-- host rule the fake imitates is asserted here, so the service and panel specs
-- can trust it. The entries are tiny inline chunks; most checks call the fake
-- `noctalia` table of a runtime directly (rt.nc).
local T = require("./assert")
local FakeHost = require("./fake_host")

local function mk(entries)
  local map = {}
  for name, e in pairs(entries) do
    if type(e) == "string" then
      e = { src = e }
    end
    map[name] = { src = e.src, kind = e.kind or "service", chunk = "@inline/" .. name .. ".luau" }
  end
  return FakeHost.new(map)
end

local function expectViolation(h, fn, pattern)
  local ok, err = pcall(fn)
  T.falsy(ok, "the call should raise")
  T.truthy(tostring(err):find(pattern, 1, true), "error text: " .. tostring(err))
  T.eq(#h:takeViolations(), 1, "one violation recorded")
end

local function copyMap(t)
  local out = {}
  for k, v in pairs(t) do
    out[k] = v
  end
  return out
end

-- Bare run: the real entries are missing, so the guard has to raise.
T.test("new without entry sources raises and points at run.sh", function()
  local ok, err = pcall(FakeHost.new, nil)
  T.falsy(ok)
  T.truthy(tostring(err):find("run tests/run.sh", 1, true), tostring(err))
  ok, err = pcall(FakeHost.args)
  T.falsy(ok)
  T.truthy(tostring(err):find("run tests/run.sh", 1, true), tostring(err))
end)

T.test("args builds the entries from the runner's name/source pairs", function()
  local entries = FakeHost.args("service", "x = 1", "panel", "y = 2")
  T.eq(entries.service.src, "x = 1")
  T.eq(entries.service.kind, "service")
  T.eq(entries.service.chunk, "@pinboard/service.luau")
  T.eq(entries.panel.kind, "panel")
  T.eq(entries.panel.chunk, "@pinboard/panel.luau")
end)

-- State (R1, R2) ----------------------------------------------------------

local WATCH = [[
noctalia.state.watch("k", function(v)
  noctalia.log("watch " .. tostring(v and v.n))
end)
function onExit(code, reason)
  noctalia.log("exit " .. code .. " " .. reason)
end
]]

T.test("state: two sets before a drain give two events with their own values, setter included", function()
  local h = mk({ a = WATCH, b = WATCH })
  local a, b = h:start("a"), h:start("b")
  a.nc.state.set("k", { n = 1 })
  a.nc.state.set("k", { n = 2 })
  T.eq(a.logs, {}, "nothing runs before a drain")
  T.eq(b.logs, {})
  h:drain()
  T.eq(a.logs, { "watch 1", "watch 2" })
  T.eq(b.logs, { "watch 1", "watch 2" })
end)

T.test("state: setting an equal value twice still gives two events", function()
  local h = mk({ a = WATCH })
  local a = h:start("a")
  a.nc.state.set("k", { n = 7 })
  a.nc.state.set("k", { n = 7 })
  h:drain()
  T.eq(a.logs, { "watch 7", "watch 7" })
end)

T.test("state: a table changed after set does not leak into the store", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  local value = { n = 1, list = { 1, 2 } }
  a.nc.state.set("k", value)
  value.n = 99
  value.list[1] = 99
  T.eq(a.nc.state.get("k"), { n = 1, list = { 1, 2 } })
end)

T.test("state: get returns a copy, or nil for an unknown key", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  T.eq(a.nc.state.get("missing"), nil)
  a.nc.state.set("k", { n = 1 })
  local got = a.nc.state.get("k")
  got.n = 5
  T.eq(a.nc.state.get("k").n, 1)
  T.truthy(got ~= a.nc.state.get("k"), "a fresh table per get")
end)

T.test("state: a watch callback gets a freshly decoded copy", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  local seen = {}
  a.nc.state.watch("k", function(v)
    table.insert(seen, v)
  end)
  local value = { n = 1 }
  a.nc.state.set("k", value)
  h:drain()
  T.eq(seen, { { n = 1 } })
  T.truthy(seen[1] ~= value)
end)

T.test("state: the store is shared by the runtimes of the plugin", function()
  local h = mk({ a = "", b = "" })
  local a, b = h:start("a"), h:start("b")
  a.nc.state.set("k", { n = 3 })
  T.eq(b.nc.state.get("k"), { n = 3 })
end)

-- Reload (R3) ---------------------------------------------------------------

T.test("reload: a queued watch event is dropped and the old watcher is gone", function()
  local h = mk({ a = WATCH })
  local a = h:start("a")
  a.nc.state.set("k", { n = 1 })
  local reloaded = h:reload("a")
  T.truthy(reloaded == a, "the runtime handle survives a reload")
  h:drain()
  T.eq(a.logs, { "exit 0 reload" }, "the queued event never reaches any VM")
  a.nc.state.set("k", { n = 2 })
  h:drain()
  T.eq(a.logs, { "exit 0 reload", "watch 2" }, "one watcher after the reload, not two")
end)

T.test("reload: onExit is called with (0, reload)", function()
  local h = mk({ a = WATCH })
  local a = h:start("a")
  h:reload("a")
  T.eq(a.logs, { "exit 0 reload" })
end)

T.test("reload: the new VM has a new hostId and a fresh env", function()
  local h = mk({ a = "x = 1" })
  local a = h:start("a")
  local oldEnv, oldId = a.env, a.hostId
  a.env.x = 2
  h:reload("a")
  T.truthy(a.env ~= oldEnv)
  T.truthy(a.hostId ~= oldId)
  T.eq(a.env.x, 1)
end)

T.test("reload: a held runAsync of the old VM runs no callback, but its effect applies and it frees the global count", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  h.runner = function()
    return "hold"
  end
  local fired = false
  T.truthy(a.nc.runAsync("wl-copy", function()
    fired = true
  end))
  T.eq(h.inflight, 1)
  h:reload("a")
  T.eq(h.inflight, 1, "the process outlives the VM")
  T.eq(a.pending, 0, "the new VM has its own slots")
  h:release({
    effects = function(fs)
      fs.fs["/tmp/effect"] = "done"
    end,
  })
  h:drain()
  T.falsy(fired, "no callback for a result of the old VM")
  T.eq(h.nc.fs["/tmp/effect"], "done")
  T.eq(h.inflight, 0)
end)

T.test("reload: a readFileAsync from before the reload is dropped", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  h:putFile("/data/x", "bytes")
  local fired = false
  T.truthy(a.nc.readFileAsync("/data/x", function()
    fired = true
  end))
  h:reload("a")
  h:drain()
  T.falsy(fired)
end)

T.test("reload: a notification of the old VM calls the global of the new VM", function()
  local h = mk({ a = [[function onAct(id) noctalia.log("act " .. id .. " " .. tostring(marker)) end]] })
  local a = h:start("a")
  a.env.marker = "old"
  a.nc.notify("t", "b", { actions = { { id = "undo", label = "Undo" } }, onAction = "onAct" })
  h:reload("a")
  a.env.marker = "new"
  h:action(h.notes[1], "undo")
  h:drain()
  T.eq(a.logs, { "act undo new" })
end)

T.test("reload: seeded runtimes are independent, the other one keeps its mailbox", function()
  local h = mk({ a = WATCH, b = WATCH })
  local a, b = h:start("a"), h:start("b")
  a.nc.state.set("k", { n = 1 })
  h:reload("a")
  h:drain()
  T.eq(b.logs, { "watch 1" })
  T.eq(a.logs, { "exit 0 reload" })
end)

-- runAsync (R4, R5) -------------------------------------------------------

local RESULT = { exitCode = 0, stdout = "", stderr = "", timedOut = false, stdoutTruncated = false, stderrTruncated = false }

T.test("runAsync: a string command is recorded as /bin/sh -c and delivered only on a drain", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  h.runner = function(cmd, _, timeoutMs)
    T.eq(cmd, "echo hi")
    T.eq(timeoutMs, 5000)
    return { stdout = "hi" }
  end
  local got
  T.truthy(a.nc.runAsync("echo hi", function(res)
    got = res
  end))
  T.eq(h.runs[1].argv, { "/bin/sh", "-c", "echo hi" })
  T.eq(got, nil, "never inline")
  h:drain()
  local expected = copyMap(RESULT)
  expected.stdout = "hi"
  T.eq(got, expected)
end)

T.test("runAsync: an argv table is recorded as given", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  T.truthy(a.nc.runAsync({ "wl-paste", "--list-types" }, function() end))
  T.eq(h.runs[1].argv, { "wl-paste", "--list-types" })
  h:drain()
end)

T.test("runAsync: the detached form returns true, never calls back and takes no slot", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  T.truthy(a.nc.runAsync({ "notify-send", "x" }))
  T.truthy(a.nc.runAsync("true"))
  T.eq(a.pending, 0)
  T.eq(h.inflight, 0)
  T.eq(h.runs[1].detached, true)
  h:drain()
end)

T.test("runAsync: a command that is neither string nor table is a violation", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  expectViolation(h, function()
    a.nc.runAsync(5, function() end)
  end, "expected a shell command string or argv table")
end)

T.test("runAsync: an empty command could not start", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  T.eq(a.nc.runAsync("", function() end), false)
  T.eq(a.nc.runAsync({}, function() end), false)
  T.eq(a.pending, 0)
end)

T.test("runAsync: the timeout is clamped to 50..60000 and defaults to 5000", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  for _, case in ipairs({ { 10, 50 }, { 99999, 60000 }, { 1234, 1234 }, { nil, 5000 } }) do
    h.runs = {}
    a.nc.runAsync("x", function() end, case[1])
    T.eq(h.runs[1].timeout, case[2], "timeout " .. tostring(case[1]))
    h:drain()
  end
end)

T.test("runAsync: a runner that returns false could not start and takes no slot", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  h.runner = function()
    return false
  end
  T.eq(a.nc.runAsync("x", function() end), false)
  T.eq(a.pending, 0)
  T.eq(h.inflight, 0)
end)

T.test("runAsync: the 9th held call of one runtime returns false, another runtime can still start one", function()
  local h = mk({ a = "", b = "" })
  local a, b = h:start("a"), h:start("b")
  h.runner = function()
    return "hold"
  end
  for _ = 1, 8 do
    T.truthy(a.nc.runAsync("x", function() end))
  end
  T.eq(a.nc.runAsync("x", function() end), false)
  T.truthy(b.nc.runAsync("x", function() end))
end)

T.test("runAsync: the 33rd call across runtimes returns false", function()
  local h = mk({ a = "", b = "", c = "", d = "", e = "" })
  h.runner = function()
    return "hold"
  end
  for _, name in ipairs({ "a", "b", "c", "d" }) do
    local rt = h:start(name)
    for _ = 1, 8 do
      T.truthy(rt.nc.runAsync("x", function() end))
    end
  end
  T.eq(h.inflight, 32)
  local e = h:start("e")
  T.eq(e.nc.runAsync("x", function() end), false, "past the process-wide cap")
  T.eq(e.pending, 0)
end)

T.test("runAsync: a slot frees only once its callback has run", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  h.runner = function()
    return "hold"
  end
  for _ = 1, 8 do
    a.nc.runAsync("x", function() end)
  end
  h:release({})
  h:settle()
  T.eq(h.inflight, 7, "the process has ended")
  T.eq(a.nc.runAsync("x", function() end), false, "its callback has not run yet")
  h:drain()
  T.eq(a.pending, 7)
  T.truthy(a.nc.runAsync("x", function() end))
end)

T.test("runAsync: a held call keeps its slot until the spec releases it", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  h.runner = function()
    return "hold"
  end
  local got
  a.nc.runAsync("x", function(res)
    got = res
  end)
  h:advance(120000)
  T.eq(got, nil, "a hold never times out")
  T.eq(h:held(), 1)
  h:release({ result = { exitCode = 3 } })
  h:drain()
  T.eq(got.exitCode, 3)
  T.eq(h:held(), 0)
end)

T.test("runAsync: a hang gives timedOut with exit 143, only once advance reaches the deadline", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  h.runner = function()
    return { hang = true }
  end
  local got
  a.nc.runAsync("wl-copy", function(res)
    got = res
  end, 2000)
  h:advance(1999)
  T.eq(got, nil)
  h:advance(1)
  local expected = copyMap(RESULT)
  expected.timedOut = true
  expected.exitCode = 143
  T.eq(got, expected)
  T.eq(h.inflight, 0)
end)

T.test("runAsync: a hang with effects applies them before the result arrives", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  h.runner = function()
    return {
      hang = true,
      effects = function(fs)
        fs.fs["/tmp/partial"] = "half"
      end,
    }
  end
  local seenAtCallback
  a.nc.runAsync("x", function()
    seenAtCallback = h.nc.fs["/tmp/partial"]
  end, 1000)
  h:advance(999)
  T.eq(h.nc.fs["/tmp/partial"], nil)
  h:advance(1)
  T.eq(seenAtCallback, "half")
end)

T.test("runAsync: a hang without effects changes no file", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  h:putFile("/data/keep", "1")
  local before = copyMap(h.nc.fs)
  h.runner = function()
    return { hang = true }
  end
  a.nc.runAsync("x", function() end, 500)
  h:advance(500)
  T.eq(h.nc.fs, before)
end)

-- Clock (R11) ---------------------------------------------------------------

local TICKER = [[
calls = {}
noctalia.setUpdateInterval(1000)
function update() table.insert(calls, noctalia.nowMs()) end
]]

T.test("clock: interval 1000 and advance(61000) call update 61 times, in order", function()
  local h = mk({ a = TICKER })
  local t0 = h.nc.time
  local a = h:start("a")
  h:advance(61000)
  T.eq(#a.env.calls, 61)
  T.eq(a.env.calls[1], t0 + 1000)
  T.eq(a.env.calls[2], t0 + 2000)
  T.eq(a.env.calls[61], t0 + 61000)
  T.eq(h.nc.time, t0 + 61000)
end)

T.test("clock: advance(999) gives no update, then advance(1) gives one", function()
  local h = mk({ a = TICKER })
  local a = h:start("a")
  h:advance(999)
  T.eq(#a.env.calls, 0)
  h:advance(1)
  T.eq(#a.env.calls, 1)
end)

T.test("clock: without an interval no update is enqueued", function()
  local h = mk({ a = "calls = 0 function update() calls += 1 end" })
  local a = h:start("a")
  h:advance(61000)
  T.eq(a.env.calls, 0)
end)

T.test("clock: two ticks without a drain queue one update", function()
  local h = mk({ a = TICKER })
  local a = h:start("a")
  h:tick("a")
  h:tick("a")
  T.eq(#a.mailbox, 1)
  h:drain()
  T.eq(#a.env.calls, 1)
  h:tick("a")
  h:drain()
  T.eq(#a.env.calls, 2, "the next tick queues again once the update ran")
end)

T.test("clock: a process deadline inside a jump fires at its own moment, between the right updates", function()
  local h = mk({ a = TICKER })
  local t0 = h.nc.time
  local a = h:start("a")
  h.runner = function()
    return { hang = true }
  end
  a.nc.runAsync("x", function()
    table.insert(a.env.calls, "proc@" .. (h.nc.time - t0))
  end, 2500)
  h:advance(4000)
  T.eq(a.env.calls, { t0 + 1000, t0 + 2000, "proc@2500", t0 + 3000, t0 + 4000 })
end)

T.test("clock: nowMs follows the clock and a reload restarts the interval", function()
  local h = mk({ a = TICKER })
  local a = h:start("a")
  h:advance(2500)
  T.eq(a.nc.nowMs(), h.nc.time)
  h:reload("a")
  T.eq(a.interval, 1000)
  h:advance(1000)
  T.eq(#a.env.calls, 1, "the new VM's own counter")
end)

-- UI and panel (step 2, R8) ----------------------------------------------

local PANEL = [[
opened = {}
closed = 0
function onOpen(ctx) table.insert(opened, ctx) end
function onClose() closed += 1 end
function onMenu(id, ctx) noctalia.log("menu " .. id .. " " .. tostring(ctx)) end
]]

T.test("ui: every prelude constructor returns the default shape", function()
  local h = mk({ p = { src = "", kind = "panel" } })
  local p = h:start("p")
  local ui = p.env.ui
  local names = {
    column = "column", row = "row", box = "box", label = "label", fillLabel = "fill_label", glyph = "glyph",
    image = "image", colorPicker = "color_picker", pixelStream = "pixel_stream", separator = "separator",
    spacer = "spacer", progress = "progress", ring = "ring", button = "button", graph = "graph", input = "input",
    markdown = "markdown", select = "select", segmented = "segmented", slider = "slider", toggle = "toggle",
    scroll = "scroll", dragSource = "drag_source", dropZone = "drop_zone",
  }
  local count = 0
  for fn, tag in pairs(names) do
    count += 1
    T.eq(ui[fn](), { type = tag, props = {}, children = {} }, fn)
  end
  T.eq(count, 24)
  T.eq(ui.label({ text = "x" }, { 1 }), { type = "label", props = { text = "x" }, children = { 1 } })
end)

T.test("ui: 300 children render 256 and report 44 dropped", function()
  local h = mk({ p = { src = PANEL, kind = "panel" } })
  local p = h:start("p")
  local kids = {}
  for i = 1, 300 do
    kids[i] = p.env.ui.box({ key = "c" .. i })
  end
  p.env.panel.render(p.env.ui.column({ key = "root" }, kids))
  T.eq(#p.ui.root.children, 256)
  T.eq(p.ui.dropped, 44)
  T.truthy(p:find("c256"))
  T.eq(p:find("c257"), nil, "a key past the cap is not reachable")
end)

T.test("ui: a tree deeper than 32 levels is cut at depth 33", function()
  local h = mk({ p = { src = "", kind = "panel" } })
  local p = h:start("p")
  local node = p.env.ui.box({ key = "leaf" })
  for _ = 1, 33 do
    node = p.env.ui.column({}, { node })
  end
  -- the root is depth 0; the leaf sits at depth 33
  p.env.panel.render(node)
  local depth, cur = 0, p.ui.root
  while #cur.children > 0 do
    cur = cur.children[1]
    depth += 1
  end
  T.eq(depth, 32)
  T.eq(p.ui.cut, 1)
  T.eq(p:find("leaf"), nil)
end)

T.test("ui: a callback prop may be a function or the name of a global", function()
  local h = mk({ p = { src = "function viaName() hit = (hit or 0) + 1 end", kind = "panel" } })
  local p = h:start("p")
  local ui = p.env.ui
  local fnHits = 0
  p.env.panel.render(ui.column({}, {
    ui.button({ key = "byFn", onClick = function() fnHits += 1 end }),
    ui.button({ key = "byName", onClick = "viaName" }),
  }))
  p:click("byFn")
  p:click("byName")
  T.eq(fnHits, 0, "nothing runs before a drain")
  h:drain()
  T.eq(fnHits, 1)
  T.eq(p.env.hit, 1)
end)

T.test("ui driver: click and right click call with no args, type with the value", function()
  local h = mk({ p = { src = "", kind = "panel" } })
  local p = h:start("p")
  local ui = p.env.ui
  local calls = {}
  local function record(tag)
    return function(...)
      table.insert(calls, { tag, select("#", ...), ... })
    end
  end
  p.env.panel.render(ui.column({}, {
    ui.button({ key = "r", onClick = record("click"), onRightClick = record("right") }),
    ui.dragSource({ key = "src", dragType = "t", payload = "P", onClick = record("srcclick") }),
    ui.input({ key = "in", onChange = record("change") }),
  }))
  p:click("r")
  p:rightClick("r")
  p:click("src")
  p:type("in", "hello")
  h:drain()
  T.eq(calls, { { "click", 0 }, { "right", 0 }, { "srcclick", 0 }, { "change", 1, "hello" } })
end)

T.test("ui driver: drag checks the accepted type and calls onDrop(payload, value)", function()
  local h = mk({ p = { src = "", kind = "panel" } })
  local p = h:start("p")
  local ui = p.env.ui
  local dropped
  p.env.panel.render(ui.column({}, {
    ui.dragSource({ key = "src", dragType = "pin", payload = "P1" }),
    ui.dropZone({ key = "ok", accepts = { "pin" }, value = "before:P2", onDrop = function(...)
      dropped = { ... }
    end }),
    ui.dropZone({ key = "no", accepts = { "other" }, value = "x", onDrop = function() end }),
  }))
  p:drag("src", "ok")
  h:drain()
  T.eq(dropped, { "P1", "before:P2" })
  local ok, err = pcall(p.drag, p, "src", "no")
  T.falsy(ok)
  T.truthy(tostring(err):find("does not accept", 1, true), tostring(err))
end)

T.test("ui driver: a key that is not in the tree, or has no handler, raises", function()
  local h = mk({ p = { src = "", kind = "panel" } })
  local p = h:start("p")
  p.env.panel.render(p.env.ui.column({}, { p.env.ui.box({ key = "plain" }) }))
  local ok, err = pcall(p.click, p, "nope")
  T.falsy(ok)
  T.truthy(tostring(err):find("no node with key", 1, true), tostring(err))
  ok, err = pcall(p.click, p, "plain")
  T.falsy(ok)
  T.truthy(tostring(err):find("no onClick", 1, true), tostring(err))
end)

T.test("panel: onOpen with no context gets an empty string, a context is passed on", function()
  local h = mk({ p = { src = PANEL, kind = "panel" } })
  local p = h:start("p")
  p:open()
  p:open("notes")
  h:drain()
  T.eq(p.env.opened, { "", "notes" })
end)

T.test("panel: close only requests a close, onClose follows", function()
  local h = mk({ p = { src = PANEL, kind = "panel" } })
  local p = h:start("p")
  p:open()
  h:drain()
  p.env.panel.close()
  T.eq(p.env.closed, 0)
  T.truthy(p.isOpen)
  h:drain()
  T.eq(p.env.closed, 1)
  T.falsy(p.isOpen)
end)

T.test("ui: a prop outside the host's list for its type is reported, a known or compositing one is not", function()
  local FakeUi = require("./fake_ui")
  local read = FakeUi.read({
    type = "column",
    props = { key = "root", gap = 4, rotation = 1, fontSize = 12 },
    children = {
      { type = "label", props = { text = "x", fontWeight = "bold", fontweight = "bold" }, children = {} },
      { type = "input", props = { value = "", fontWeight = "bold", frameVisible = false }, children = {} },
      { type = "mystery", props = { anything = 1 }, children = {} },
    },
  })
  T.eq(FakeUi.unknownProps(read), { "column.fontSize (root)", "label.fontweight (nil)", "input.fontWeight (nil)" })
end)

T.test("panel: a dismissed panel closes and onClose follows; a closed one is left alone", function()
  local h = mk({ p = { src = PANEL, kind = "panel" } })
  local p = h:start("p")
  p:open()
  h:drain()
  p:dismiss()
  T.falsy(p.isOpen)
  h:drain()
  T.eq(p.env.closed, 1)
  p:dismiss()
  h:drain()
  T.eq(p.env.closed, 1)
end)

local function menuRequest(count)
  local items = {}
  for i = 1, count do
    items[i] = { id = "i" .. i, label = "Item " .. i }
  end
  return { items = items, onActivate = "onMenu", context = "ctx" }
end

-- Opens the menu from inside a right click, as the host requires a pointer.
local function openMenu(h, p, request)
  local result
  p.env.panel.render(p.env.ui.column({}, {
    p.env.ui.button({ key = "b", onRightClick = function()
      result = p.env.panel.openContextMenu(request)
    end }),
  }))
  p:rightClick("b")
  h:drain()
  return result
end

T.test("panel: a menu item calls the onActivate global with (id, context)", function()
  local h = mk({ p = { src = PANEL, kind = "panel" } })
  local p = h:start("p")
  p:open()
  T.eq(openMenu(h, p, menuRequest(2)), true)
  p:menu("i2")
  h:drain()
  T.eq(p.logs, { "menu i2 ctx" })
end)

T.test("panel: a menu without a context calls onActivate with the id only", function()
  local h = mk({ p = { src = "function onMenu(...) noctalia.log(select('#', ...)) end", kind = "panel" } })
  local p = h:start("p")
  p:open()
  local request = menuRequest(1)
  request.context = nil
  openMenu(h, p, request)
  p:menu("i1")
  h:drain()
  T.eq(p.logs, { "1" })
end)

T.test("panel: openContextMenu outside a pointer event returns false", function()
  local h = mk({ p = { src = PANEL, kind = "panel" } })
  local p = h:start("p")
  p:open()
  T.eq(p.env.panel.openContextMenu(menuRequest(1)), false)
end)

T.test("panel: a menu item is ignored after the panel closed and reopened", function()
  local h = mk({ p = { src = PANEL, kind = "panel" } })
  local p = h:start("p")
  p:open()
  openMenu(h, p, menuRequest(2))
  p.env.panel.close()
  h:drain()
  p:open()
  h:drain()
  p:menu("i1")
  h:drain()
  T.eq(p.logs, {})
end)

T.test("panel: a menu item is ignored while the panel is closed", function()
  local h = mk({ p = { src = PANEL, kind = "panel" } })
  local p = h:start("p")
  p:open()
  openMenu(h, p, menuRequest(1))
  p.env.panel.close()
  h:drain()
  p:menu("i1")
  h:drain()
  T.eq(p.logs, {})
end)

T.test("panel: a menu with 64 items is fine, with 65 it raises", function()
  local h = mk({ p = { src = PANEL, kind = "panel" } })
  local p = h:start("p")
  p:open()
  T.eq(openMenu(h, p, menuRequest(64)), true)
  local ok, err = pcall(openMenu, h, p, menuRequest(65))
  T.falsy(ok)
  T.truthy(tostring(err):find("items must contain 1..64 entries", 1, true), tostring(err))
  h:takeViolations()
end)

T.test("panel: a menu needs onActivate and a valid context type", function()
  local h = mk({ p = { src = PANEL, kind = "panel" } })
  local p = h:start("p")
  p:open()
  local noHandler = menuRequest(1)
  noHandler.onActivate = nil
  expectViolation(h, function()
    p.env.panel.openContextMenu(noHandler)
  end, "onActivate must be a string")
  local badContext = menuRequest(1)
  badContext.context = {}
  expectViolation(h, function()
    p.env.panel.openContextMenu(badContext)
  end, "context must be a string, number, boolean, or nil")
end)

T.test("panel: a reload while open re-sends onOpen with the opening context", function()
  local h = mk({ p = { src = PANEL, kind = "panel" } })
  local p = h:start("p")
  p:open("notes")
  h:drain()
  h:reload("p")
  h:drain()
  T.eq(p.env.opened, { "notes" }, "the new VM got the onOpen of the open panel")
end)

T.test("panel: a closed panel gets no onOpen after a reload", function()
  local h = mk({ p = { src = PANEL, kind = "panel" } })
  local p = h:start("p")
  h:reload("p")
  h:drain()
  T.eq(p.env.opened, {})
end)

T.test("panel: the service kind has no panel global", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  T.eq(a.env.panel, nil)
  T.truthy(a.env.ui, "ui is given to every entry")
end)

-- notify (R6) --------------------------------------------------------------

local function action(id)
  return { id = id, label = "Label " .. id }
end

local NOTIFY_ENTRY = "function onAct(...) noctalia.log(select('#', ...) .. ':' .. table.concat({...}, ',')) end"

T.test("notify: an action click calls the global with (actionId, context)", function()
  local h = mk({ a = NOTIFY_ENTRY })
  local a = h:start("a")
  a.nc.notify("T", "B", { actions = { action("undo") }, onAction = "onAct", context = "pin-1" })
  T.eq(h.notes[1].title, "T")
  T.eq(h.notes[1].body, "B")
  T.eq(h.notes[1].kind, "info")
  h:action(h.notes[1], "undo")
  T.eq(a.logs, {}, "nothing before a drain")
  h:drain()
  T.eq(a.logs, { "2:undo,pin-1" })
end)

T.test("notify: no context means the global gets the action id alone", function()
  local h = mk({ a = NOTIFY_ENTRY })
  local a = h:start("a")
  a.nc.notifyError("T", "B", { actions = { action("undo") }, onAction = "onAct" })
  T.eq(h.notes[1].kind, "error")
  h:action(1, "undo")
  h:drain()
  T.eq(a.logs, { "1:undo" })
end)

T.test("notify: a plain notification (no options) is recorded and has no actions", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  a.nc.notify("T", "B")
  T.eq(h.notes[1].options, nil)
  local ok = pcall(h.action, h, h.notes[1], "undo")
  T.falsy(ok, "no such action")
end)

T.test("notify: a click on an unknown action id raises", function()
  local h = mk({ a = NOTIFY_ENTRY })
  local a = h:start("a")
  a.nc.notify("T", "B", { actions = { action("undo") }, onAction = "onAct" })
  local ok, err = pcall(h.action, h, h.notes[1], "other")
  T.falsy(ok)
  T.truthy(tostring(err):find("no action", 1, true), tostring(err))
end)

T.test("notify: option tables the host rejects raise", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  local seven = {}
  for i = 1, 7 do
    seven[i] = action("a" .. i)
  end
  local six = {}
  for i = 1, 6 do
    six[i] = action("a" .. i)
  end
  expectViolation(h, function()
    a.nc.notify("T", "B", { actions = seven, onAction = "onAct" })
  end, "options.actions must be an array of 1..6 actions")
  expectViolation(h, function()
    a.nc.notify("T", "B", { actions = {}, onAction = "onAct" })
  end, "options.actions must be an array of 1..6 actions")
  expectViolation(h, function()
    a.nc.notify("T", "B", { actions = { action("inline-reply") }, onAction = "onAct" })
  end, "is reserved")
  expectViolation(h, function()
    a.nc.notify("T", "B", { actions = { action("x"), action("x") }, onAction = "onAct" })
  end, "duplicate action id")
  expectViolation(h, function()
    a.nc.notify("T", "B", { actions = { action("x") } })
  end, "options.onAction")
  expectViolation(h, function()
    a.nc.notify("T", "B", { actions = { { id = "x", label = "" } }, onAction = "onAct" })
  end, "label")
  expectViolation(h, function()
    a.nc.notify("T", "B", { actions = { { id = string.rep("x", 129), label = "L" } }, onAction = "onAct" })
  end, "actions[1].id")
  expectViolation(h, function()
    a.nc.notifyError("T", "B", { actions = { action("x") }, onAction = string.rep("g", 129) })
  end, "options.onAction")
  expectViolation(h, function()
    a.nc.notify("T", "B", { actions = { action("x") }, onAction = "onAct", context = {} })
  end, "options.context must be a string, number, boolean, or nil")
  T.eq(#h.notes, 0, "a rejected notification is never shown")
  a.nc.notify("T", "B", { actions = six, onAction = "onAct", context = 5 })
  a.nc.notify("T", "B", { actions = six, onAction = "onAct", context = false })
  T.eq(#h.notes, 2)
end)

-- copyToClipboard (R7) ------------------------------------------------------

T.test("copyToClipboard: empty text or an empty mime is false, a valid copy is recorded", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  T.eq(a.nc.copyToClipboard("", "text/plain"), false)
  T.eq(a.nc.copyToClipboard("x", ""), false)
  T.eq(#h.copies, 0)
  T.eq(a.nc.copyToClipboard("hello", "text/plain"), true)
  T.eq(h.copies, { { text = "hello", mime = "text/plain" } })
  h.clipboardOk = false
  T.eq(a.nc.copyToClipboard("again", "text/plain"), false)
  T.eq(#h.copies, 1, "a refused copy is not recorded")
end)

-- require (R9) ------------------------------------------------------------

T.test("require: a relative path with .luau loads the lib, anything else raises", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  T.eq(type(a.env.require("./lib/pins.luau").isValidId), "function")
  expectViolation(h, function()
    a.env.require("./lib/pins")
  end, "require path must be relative and end in .luau")
  expectViolation(h, function()
    a.env.require("lib/pins.luau")
  end, "require path must be relative and end in .luau")
  expectViolation(h, function()
    a.env.require("./lib/nothing.luau")
  end, "nothing")
end)

-- Files (R10) ---------------------------------------------------------------

T.test("files: each call returns the value, and the error pair when it fails", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  T.eq(nc.mkdirAll("/d/sub"), true)
  T.eq(nc.fileExists("/d"), true, "every ancestor exists")
  T.eq(nc.writeFile("/d/sub/f", "abc"), true)
  T.eq(nc.readFile("/d/sub/f"), "abc")
  T.eq(nc.fileInfo("/d/sub/f").size, 3)
  T.eq(nc.fileExists("/d/sub/f"), true)
  T.eq(nc.listDir("/d/sub"), { "f" })
  T.eq(nc.renameFile("/d/sub/f", "/d/sub/g"), true)
  T.eq(nc.fileExists("/d/sub/f"), false)
  T.eq(nc.removeFile("/d/sub/g"), true)
  local v, err = nc.readFile("/d/sub/g")
  T.eq(v, nil)
  T.truthy(err)
  local ok
  ok, err = nc.removeFile("/d/sub/g")
  T.eq(ok, false)
  T.truthy(err)
  v, err = nc.fileInfo("/d/sub/g")
  T.eq(v, nil)
  T.truthy(err)
  v, err = nc.listDir("/nope")
  T.eq(v, nil)
  T.truthy(err)
end)

T.test("files: injected failures give (false|nil, err)", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  nc.mkdirAll("/d")
  nc.writeFile("/d/f", "x")
  h.nc.failOn("write", "/d/w")
  h.nc.failOn("rename", "/d/f")
  h.nc.failOn("remove", "/d/f")
  h.nc.failOn("mkdir", "/bad")
  local ok, err = nc.writeFile("/d/w", "y")
  T.eq(ok, false)
  T.truthy(err)
  ok, err = nc.renameFile("/d/f", "/d/g")
  T.eq(ok, false)
  T.truthy(err)
  ok, err = nc.removeFile("/d/f")
  T.eq(ok, false)
  T.truthy(err)
  ok, err = nc.mkdirAll("/bad")
  T.eq(ok, false)
  T.truthy(err)
  T.eq(nc.fileExists("/bad"), false)
end)

T.test("files: injected read, info and list failures give (nil, err)", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  nc.mkdirAll("/d")
  nc.writeFile("/d/f", "x")
  h.nc.failOn("read", "/d/f")
  h.nc.failOn("info", "/d/f")
  h.nc.failOn("list", "/d")
  local v, err = nc.readFile("/d/f")
  T.eq(v, nil)
  T.truthy(err)
  v, err = nc.fileInfo("/d/f")
  T.eq(v, nil)
  T.truthy(err)
  v, err = nc.listDir("/d")
  T.eq(v, nil)
  T.truthy(err)
  h.nc.clearFailures()
  T.eq(nc.readFile("/d/f"), "x")
end)

T.test("files: writeFile does not create directories", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  local ok, err = nc.writeFile("/missing/f", "x")
  T.eq(ok, false)
  T.truthy(err)
  T.eq(h.nc.fs["/missing/f"], nil)
end)

T.test("files: fileOps records every mutating call, successes and failures, in order", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  nc.mkdirAll("/d")
  nc.writeFile("/d/t", "x")
  nc.renameFile("/d/t", "/d/f")
  nc.writeFile("/nodir/x", "x")
  nc.removeFile("/d/zzz")
  nc.readFile("/d/f")
  nc.fileExists("/d/f")
  T.eq(h.fileOps, {
    { op = "mkdir", path = "/d", ok = true },
    { op = "write", path = "/d/t", ok = true },
    { op = "rename", path = "/d/t", to = "/d/f", ok = true },
    { op = "write", path = "/nodir/x", ok = false },
    { op = "remove", path = "/d/zzz", ok = false },
  })
  h:resetOps()
  T.eq(h.fileOps, {})
end)

T.test("files: readFileAsync delivers only on a drain, with (contents, nil) or (nil, err)", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  h:putFile("/d/f", "bytes")
  local got = {}
  T.truthy(nc.readFileAsync("/d/f", function(c, e)
    table.insert(got, { c, e })
  end))
  T.truthy(nc.readFileAsync("/d/none", function(c, e)
    table.insert(got, { c, e and "err" })
  end))
  T.eq(got, {})
  h:drain()
  T.eq(got, { { "bytes" }, { nil, "err" } })
end)

T.test("files: pluginDataDir returns a directory that exists", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  local dir = nc.pluginDataDir()
  T.eq(type(dir), "string")
  T.eq(nc.fileExists(dir), true)
  T.eq(nc.writeFile(dir .. "/f", "x"), true)
end)

-- Other bindings (R11) ------------------------------------------------------

T.test("getConfig: a declared key gives the manifest default or the set value, an undeclared one nil plus a warning", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  T.eq(nc.getConfig("max_image_mb"), 10)
  h:setConfig("max_image_mb", 3)
  T.eq(nc.getConfig("max_image_mb"), 3)
  T.eq(h.warnings, {})
  T.eq(nc.getConfig("nope"), nil)
  T.eq(#h.warnings, 1)
  T.truthy(h.warnings[1]:find("nope", 1, true))
end)

T.test("log: lines are kept per runtime", function()
  local h = mk({ a = "", b = "" })
  local a, b = h:start("a"), h:start("b")
  a.nc.log("one")
  b.nc.log("two")
  a.nc.log("three")
  T.eq(a.logs, { "one", "three" })
  T.eq(b.logs, { "two" })
end)

T.test("tr: returns the key and records the substitution table", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  T.eq(a.nc.tr("panel.no_match", { query = "q" }), "panel.no_match")
  T.eq(a.nc.tr("panel.copy"), "panel.copy")
  T.eq(a.trCalls, { { key = "panel.no_match", subst = { query = "q" } }, { key = "panel.copy" } })
end)

T.test("the small bindings: commandExists, clipboardText, nowMs, json", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  T.eq(nc.commandExists("wl-paste"), true)
  T.eq(nc.commandExists("nothing-here"), false)
  h.nc.commands["wl-copy"] = true
  T.eq(nc.commandExists("wl-copy"), true)
  T.eq(nc.clipboardText(), nil)
  h.nc.clipboard = "clip"
  T.eq(nc.clipboardText(), "clip")
  T.eq(nc.nowMs(), h.nc.time)
  T.eq(nc.json.decode(nc.json.encode({ a = { 1, 2 }, b = "x" })), { a = { 1, 2 }, b = "x" })
  local v, err = nc.json.decode("{")
  T.eq(v, nil)
  T.truthy(err)
end)

T.test("an unknown member raises, except the history API which reads as nil while missing", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  T.eq(nc.clipboardHistory, nil)
  T.eq(nc.clipboardEntryText, nil)
  expectViolation(h, function()
    return nc.notAHostMember
  end, "unfaked host call noctalia.notAHostMember")
end)

T.test("a violation swallowed inside an entry is raised by the next drain", function()
  local h = mk({ a = [[
    function boom() pcall(noctalia.runAsync, 5, function() end) end
  ]] })
  local a = h:start("a")
  a:call("boom")
  local ok, err = pcall(h.drain, h)
  T.falsy(ok)
  T.truthy(tostring(err):find("expected a shell command string or argv table", 1, true), tostring(err))
  T.eq(#h:takeViolations(), 0, "the drain consumed them")
end)

T.test("an error escaping a callback is re-raised to the spec", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  a.nc.state.watch("k", function()
    error("callback broke")
  end)
  a.nc.state.set("k", { n = 1 })
  local ok, err = pcall(h.drain, h)
  T.falsy(ok)
  T.truthy(tostring(err):find("callback broke", 1, true), tostring(err))
end)

T.test("drain raises on a ping-pong loop instead of hanging", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  a.nc.state.watch("k", function()
    a.nc.state.set("k", { again = true })
  end)
  a.nc.state.set("k", { n = 1 })
  local ok, err = pcall(h.drain, h)
  T.falsy(ok)
  T.truthy(tostring(err):find("did not settle", 1, true), tostring(err))
end)

T.test("drain is round-robin and FIFO per runtime", function()
  local h = mk({ a = "", b = "" })
  local a, b = h:start("a"), h:start("b")
  local order = {}
  for _, rt in ipairs({ a, b }) do
    rt.nc.state.watch("k", function(v)
      table.insert(order, rt.name .. v.n)
    end)
  end
  a.nc.state.set("k", { n = 1 })
  a.nc.state.set("k", { n = 2 })
  h:drain()
  T.eq(order, { "a1", "b1", "a2", "b2" })
end)

-- Paths and plurals (expandPath, trp) -------------------------------------------

-- luau_host.cpp:1102-1108 over FileUtils::expandUserPath (lib/util/file_utils.h:47-60):
-- only a leading "~" or "~/" is replaced, by $HOME; "~user", environment
-- variables and anything else are left as they are, and an unset or empty
-- HOME leaves the path unchanged.
T.test("expandPath: a leading ~ and ~/ become the home directory", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  T.eq(nc.expandPath("~"), h.home)
  T.eq(nc.expandPath("~/Documents/Pinboard"), h.home .. "/Documents/Pinboard")
end)

T.test("expandPath: ~user, environment variables and plain paths are left alone", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  for _, path in ipairs({ "~other/x", "$HOME/x", "/abs/~/x", "rel/x", "", "x~" }) do
    T.eq(nc.expandPath(path), path)
  end
end)

T.test("expandPath: without a home directory the path is unchanged", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  h.home = ""
  T.eq(nc.expandPath("~/x"), "~/x")
  h.home = nil
  T.eq(nc.expandPath("~"), "~")
end)

T.test("expandPath: a non-string argument is an error", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  expectViolation(h, function()
    nc.expandPath({})
  end, "expandPath")
end)

-- luau_host.cpp:1678-1696: the count joins the substitutions as text (a whole
-- number without decimals); the key picks <key>.one or <key>.other when the
-- translations have them. The fake has no translations: it returns the key.
T.test("trp: returns the key and records the count among the substitutions", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  T.eq(a.nc.trp("panel.notes_count", 3), "panel.notes_count")
  T.eq(a.nc.trp("panel.notes_count", 1, { dir = "/x", n = 4, on = true }), "panel.notes_count")
  T.eq(a.trCalls, {
    { key = "panel.notes_count", plural = true, count = 3, subst = { count = "3" } },
    { key = "panel.notes_count", plural = true, count = 1, subst = { dir = "/x", n = "4", on = "true", count = "1" } },
  })
end)

T.test("trp: a count that is not a number is an error", function()
  local h = mk({ a = "" })
  local a = h:start("a")
  expectViolation(h, function()
    a.nc.trp("panel.notes_count", "many")
  end, "trp")
  expectViolation(h, function()
    a.nc.trp("panel.notes_count")
  end, "trp")
end)

T.test("settings: export_dir defaults to ~/Documents/Pinboard, as plugin.toml declares", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  T.eq(nc.getConfig("export_dir"), "~/Documents/Pinboard")
  T.eq(h.warnings, {})
  h:setConfig("export_dir", "/tmp/out")
  T.eq(nc.getConfig("export_dir"), "/tmp/out")
end)

-- Bar widget and control-center tile ------------------------------------------

T.test("args: widget is a bar widget entry and tile a shortcut entry", function()
  local entries = FakeHost.args("service", "a", "widget", "b", "tile", "c")
  T.eq(entries.widget.kind, "widget")
  T.eq(entries.widget.chunk, "@pinboard/widget.luau")
  T.eq(entries.tile.kind, "shortcut")
  T.eq(entries.tile.chunk, "@pinboard/tile.luau")
  T.eq(entries.service.kind, "service")
end)

-- manifest.mdx "Settings schema" and plugin_manifest.cpp:474-523: a widget's
-- [[widget.setting]] is its own and per instance; the plugin-level settings are
-- seeded into every entry. luau_getConfig (plugin_bindings.cpp:903-925) warns
-- and returns nil for a key the entry does not declare.
T.test("settings: show_count is a widget setting, off by default, and an undeclared key elsewhere", function()
  local h = mk({ w = { src = "", kind = "widget" }, s = "", t = { src = "", kind = "shortcut" } })
  T.eq(h:start("w").nc.getConfig("show_count"), false)
  T.eq(h.warnings, {})
  T.eq(h:start("s").nc.getConfig("show_count"), nil)
  T.eq(#h.warnings, 1)
  T.truthy(h.warnings[1]:find("show_count", 1, true))
  T.eq(h:start("t").nc.getConfig("show_count"), nil)
  T.eq(#h.warnings, 2)
end)

-- plugin_manifest.cpp:944-958, 1109-1120: an instance's override reaches only
-- the entry's own settings, a plugin override only the plugin-level ones.
T.test("settings: an instance override reaches only entry settings, a plugin override only plugin ones", function()
  local h = mk({ w = { src = "", kind = "widget" } })
  local w = h:start("w", { config = { show_count = true, max_image_mb = 99 } })
  T.eq(w.nc.getConfig("show_count"), true)
  T.eq(w.nc.getConfig("max_image_mb"), 10, "an instance value of a plugin setting is ignored")
  h:setConfig("show_count", true)
  h:setConfig("max_image_mb", 4)
  local other = h:start("w", { as = "other" })
  T.eq(other.nc.getConfig("show_count"), false, "a plugin value of a widget setting is ignored")
  T.eq(other.nc.getConfig("max_image_mb"), 4)
  T.eq(h.warnings, {})
end)

T.test("settings: two instances of one entry keep their own values and share the plugin's", function()
  local h = mk({ w = { src = "", kind = "widget" } })
  local one = h:start("w", { as = "one", config = { show_count = true } })
  local two = h:start("w", { as = "two" })
  T.eq(one.nc.getConfig("show_count"), true)
  T.eq(two.nc.getConfig("show_count"), false)
  h:setConfig("max_image_mb", 4)
  T.eq({ one.nc.getConfig("max_image_mb"), two.nc.getConfig("max_image_mb") }, { 4, 4 })
  T.eq(one.name, "one")
  T.truthy(h.runtimes.two == two)
  local ok, err = pcall(h.start, h, "w", { as = "one" })
  T.falsy(ok)
  T.truthy(tostring(err):find("already running", 1, true), tostring(err))
end)

-- plugin_bindings.cpp:254-270 (barWidget.*), plugin_widget.cpp:418-453, 495-516.
T.test("barWidget: setGlyph, setText and setTooltip are recorded, empty text and an empty tooltip clear", function()
  local h = mk({ w = { src = "", kind = "widget" } })
  local w = h:start("w")
  T.eq(w.shown, { text = "" })
  w.env.barWidget.setGlyph("pin")
  w.env.barWidget.setText("3")
  w.env.barWidget.setTooltip({ { "Click", "Open" }, { key = "Right click", value = "Pin" } })
  T.eq(w.shown, { glyph = "pin", text = "3", tooltip = { { key = "Click", value = "Open" }, { key = "Right click", value = "Pin" } } })
  w.env.barWidget.setText("")
  w.env.barWidget.setTooltip("plain")
  T.eq(w.shown.text, "")
  T.eq(w.shown.tooltip, "plain")
  w.env.barWidget.setTooltip("")
  T.eq(w.shown.tooltip, nil)
  w.env.barWidget.setTooltip({ { "a", "b" } })
  w.env.barWidget.clearTooltip()
  T.eq(w.shown.tooltip, nil)
end)

T.test("barWidget: a member that is not faked raises, a wrong argument is a violation", function()
  local h = mk({ w = { src = "", kind = "widget" } })
  local w = h:start("w")
  expectViolation(h, function()
    w.env.barWidget.render({})
  end, "unfaked host call barWidget.render")
  expectViolation(h, function()
    w.env.barWidget.setImage("/x.png")
  end, "unfaked host call barWidget.setImage")
  expectViolation(h, function()
    w.env.barWidget.setText(3)
  end, "setText")
  expectViolation(h, function()
    w.env.barWidget.setTooltip(3)
  end, "setTooltip")
end)

T.test("barWidget: a script reload clears the glyph and the label and keeps the tooltip", function()
  local h = mk({ w = { src = "", kind = "widget" } })
  local w = h:start("w")
  w.env.barWidget.setGlyph("pin")
  w.env.barWidget.setText("3")
  w.env.barWidget.setTooltip("tip")
  h:reload("w")
  T.eq(w.shown, { text = "", tooltip = "tip" })
  T.eq(w.env.barWidget ~= nil, true, "the new VM has its own barWidget")
end)

T.test("barWidget and shortcut exist only for their own entry kind", function()
  local h = mk({ a = "", w = { src = "", kind = "widget" }, t = { src = "", kind = "shortcut" }, p = { src = "", kind = "panel" } })
  local a, w, t, p = h:start("a"), h:start("w"), h:start("t"), h:start("p")
  T.eq({ a.env.barWidget, a.env.shortcut }, {})
  T.eq({ p.env.barWidget, p.env.shortcut }, {})
  T.eq({ w.env.barWidget ~= nil, w.env.shortcut }, { true })
  T.eq({ t.env.shortcut ~= nil, t.env.barWidget }, { true })
end)

-- plugin_bindings.cpp:316-345 (shortcut.*); plugin_shortcut.cpp:152-181.
T.test("shortcut: setLabel and setIcon are recorded, one icon sets both states, and a reload resets them", function()
  local h = mk({ t = { src = "", kind = "shortcut" } })
  local t = h:start("t")
  T.eq(t.shown, { label = "", iconOn = "circle", iconOff = "circle", active = false, enabled = true })
  t.env.shortcut.setLabel("Pinboard")
  t.env.shortcut.setIcon("pin")
  T.eq({ t.shown.label, t.shown.iconOn, t.shown.iconOff, t.shown.active }, { "Pinboard", "pin", "pin", false })
  t.env.shortcut.setIcon("pin", "x")
  T.eq(t.shown.iconOff, "x")
  t.env.shortcut.setActive(true)
  T.eq(t.shown.active, true)
  h:reload("t")
  T.eq(t.shown, { label = "", iconOn = "circle", iconOff = "circle", active = false, enabled = true })
end)

T.test("shortcut: a member that is not faked raises, a label that is not a string is a violation", function()
  local h = mk({ t = { src = "", kind = "shortcut" } })
  local t = h:start("t")
  expectViolation(h, function()
    t.env.shortcut.setProgress(1)
  end, "unfaked host call shortcut.setProgress")
  expectViolation(h, function()
    t.env.shortcut.setLabel(3)
  end, "setLabel")
end)

-- A pointer on the widget or the tile enqueues onClick / onRightClick with no
-- arguments (plugin_widget.cpp:160-179; plugin_shortcut.cpp:238-248).
local CLICKS = [[
calls = {}
function onClick(...) table.insert(calls, "click " .. select("#", ...)) end
function onRightClick(...) table.insert(calls, "right " .. select("#", ...)) end
function onMiddleClick() table.insert(calls, "middle") end
]]

T.test("pointer: a left and a right tap call onClick and onRightClick on a drain, with no arguments", function()
  local h = mk({ w = { src = CLICKS, kind = "widget" }, t = { src = CLICKS, kind = "shortcut" } })
  local w, t = h:start("w"), h:start("t")
  w:tap("left")
  w:tap("right")
  t:tap("right")
  t:tap("left")
  T.eq(w.env.calls, {}, "nothing runs before a drain")
  h:drain()
  T.eq(w.env.calls, { "click 0", "right 0" })
  T.eq(t.env.calls, { "right 0", "click 0" })
end)

T.test("pointer: a middle click on a widget never reaches the script, and a service takes no tap", function()
  local h = mk({ w = { src = CLICKS, kind = "widget" }, s = "" })
  local w = h:start("w")
  w:tap("middle")
  h:drain()
  T.eq(w.env.calls, {})
  local ok = pcall(w.tap, w, "back")
  T.falsy(ok, "an unknown button raises")
  ok = pcall(h:start("s").tap, h.runtimes.s, "left")
  T.falsy(ok, "a service has no pointer")
end)

T.test("pointer: a tap on a script without the global is skipped", function()
  local h = mk({ w = { src = "", kind = "widget" } })
  local w = h:start("w")
  w:tap("left")
  h:drain()
end)

-- luau_host.cpp:778-786, 3790-3796 and script_runtime.cpp:216-221: the toggle
-- is a side effect applied after the callback returned, by panel id.
local TOGGLE = [[
function onClick()
  noctalia.togglePanel("torvaldz/pinboard:panel")
  seen = noctalia.state.get("k")
end
]]

T.test("togglePanel: opens the panel after the callback, a second call closes it and onClose follows", function()
  local h = mk({
    w = { src = TOGGLE, kind = "widget" },
    panel = { src = "closed = 0\nfunction onOpen(c) opened = c end\nfunction onClose() closed = closed + 1 end", kind = "panel" },
  })
  local w, p = h:start("w"), h:start("panel")
  h:drain()
  w:tap("left")
  h:drain()
  T.eq(p.isOpen, true)
  T.eq(p.env.opened, "", "opened with no context")
  w:tap("left")
  h:drain()
  T.eq(p.isOpen, false)
  T.eq(p.env.closed, 1)
end)

T.test("togglePanel: a set made before it is already stored when the panel opens", function()
  local src = 'function onClick() noctalia.state.set("pinboard.open_tab", "pins") noctalia.togglePanel("torvaldz/pinboard:panel") end'
  local h = mk({
    t = { src = src, kind = "shortcut" },
    panel = { src = 'function onOpen() tab = noctalia.state.get("pinboard.open_tab") end', kind = "panel" },
  })
  local t, p = h:start("t"), h:start("panel")
  t:tap("left")
  h:drain()
  T.eq(p.env.tab, "pins")
end)

T.test("togglePanel: an id that is not a started panel of the plugin raises", function()
  local h = mk({ a = "", panel = { src = "", kind = "panel" } })
  local a = h:start("a")
  for _, id in ipairs({ "torvaldz/pinboard:nope", "torvaldz/pinboard:a", "other/plugin:panel", "panel", "" }) do
    expectViolation(h, function()
      a.nc.togglePanel(id)
    end, "togglePanel: no started panel")
  end
  expectViolation(h, function()
    a.nc.togglePanel("torvaldz/pinboard:panel")
  end, "togglePanel: no started panel")
  expectViolation(h, function()
    a.nc.togglePanel(7)
  end, "string expected")
end)

-- Frame ticks (panel.setNeedsFrameTick) -----------------------------------------

-- plugin_bindings.cpp:672-676, 866 set the flag; plugin_panel.cpp:299-309 sends
-- onFrameTick(deltaMs) to an open panel only, deltaMs as the text of "{:.3F}",
-- coalesced to the latest frame; 391-396 apply the flag after a call; 257-267
-- resume it on the next open, and 255-285 stop it on close.
local FRAME = [[
ticks = {}
function onFrameTick(delta) table.insert(ticks, delta) end
]]

T.test("frame tick: nothing is delivered until the panel asks for it", function()
  local h = mk({ p = { src = FRAME, kind = "panel" } })
  local p = h:start("p")
  p:open()
  p:frame(16)
  h:drain()
  T.eq(p.env.ticks, {})
end)

T.test("frame tick: an open panel gets onFrameTick with the delta as text", function()
  local h = mk({ p = { src = FRAME, kind = "panel" } })
  local p = h:start("p")
  p:open()
  p.env.panel.setNeedsFrameTick(true)
  p:frame(16)
  T.eq(p.env.ticks, {}, "nothing runs before a drain")
  h:drain()
  p:frame(16.6667)
  p:frame(8)
  h:drain()
  T.eq(p.env.ticks, { "16.000", "8.000" })
  T.eq(type(p.env.ticks[1]), "string")
end)

T.test("frame tick: frames before a drain are coalesced to the latest", function()
  local h = mk({ p = { src = FRAME, kind = "panel" } })
  local p = h:start("p")
  p:open()
  p.env.panel.setNeedsFrameTick(true)
  p:frame(16)
  p:frame(17)
  p:frame(33.3333)
  h:drain()
  T.eq(p.env.ticks, { "33.333" })
end)

T.test("frame tick: setNeedsFrameTick(false) stops them", function()
  local h = mk({ p = { src = FRAME, kind = "panel" } })
  local p = h:start("p")
  p:open()
  p.env.panel.setNeedsFrameTick(true)
  p.env.panel.setNeedsFrameTick(false)
  p:frame(16)
  h:drain()
  T.eq(p.env.ticks, {})
end)

T.test("frame tick: none while the panel is closed, and they resume on the next open", function()
  local h = mk({ p = { src = FRAME, kind = "panel" } })
  local p = h:start("p")
  p:open()
  p.env.panel.setNeedsFrameTick(true)
  p.env.panel.close()
  h:drain()
  p:frame(16)
  h:drain()
  T.eq(p.env.ticks, {})
  p:open()
  h:drain()
  p:frame(16)
  h:drain()
  T.eq(p.env.ticks, { "16.000" })
end)

T.test("frame tick: a frame queued before a reload is dropped", function()
  local h = mk({ p = { src = FRAME, kind = "panel" } })
  local p = h:start("p")
  p:open()
  p.env.panel.setNeedsFrameTick(true)
  p:frame(16)
  h:reload("p")
  h:drain()
  T.eq(p.env.ticks, {})
end)

T.test("frame tick: a service has no panel table to ask with", function()
  local h = mk({ s = "" })
  local s = h:start("s")
  T.eq(s.env.panel, nil)
end)

-- Pointer context (panel.openContextMenu) ---------------------------------------

-- ui_tree_reconciler.cpp:2134-2155: only a button's onRightClick carries a
-- pointer context. A left click (1052-1058, drag source 1641-1643) and a drop
-- (1663-1665) do not, and plugin_bindings.cpp:848-854 then returns false.
local function menuFrom(h, p, build, act)
  local results = {}
  p.env.panel.render(build(function()
    table.insert(results, p.env.panel.openContextMenu({ items = { { id = "i", label = "Item" } }, onActivate = "onMenu" }))
  end))
  act()
  h:drain()
  return results
end

T.test("pointer: a button's right click can open a context menu", function()
  local h = mk({ p = { src = "function onMenu() end", kind = "panel" } })
  local p = h:start("p")
  p:open()
  local ui = p.env.ui
  T.eq(menuFrom(h, p, function(open)
    return ui.column({}, { ui.button({ key = "b", onRightClick = open }) })
  end, function()
    p:rightClick("b")
  end), { true })
end)

T.test("pointer: a button's left click gets no pointer context", function()
  local h = mk({ p = { src = "function onMenu() end", kind = "panel" } })
  local p = h:start("p")
  p:open()
  local ui = p.env.ui
  T.eq(menuFrom(h, p, function(open)
    return ui.column({}, { ui.button({ key = "b", onClick = open }) })
  end, function()
    p:click("b")
  end), { false })
end)

T.test("pointer: a drag source click and a drop get no pointer context", function()
  local h = mk({ p = { src = "function onMenu() end", kind = "panel" } })
  local p = h:start("p")
  p:open()
  local ui = p.env.ui
  T.eq(menuFrom(h, p, function(open)
    return ui.column({}, {
      ui.dragSource({ key = "src", dragType = "t", payload = "P", onClick = open }),
      ui.dropZone({ key = "zone", accepts = { "t" }, value = "v", onDrop = open }),
    })
  end, function()
    p:click("src")
    p:drag("src", "zone")
  end), { false, false })
end)

T.test("pointer: only a button has a right click; any other node raises", function()
  local h = mk({ p = { src = "", kind = "panel" } })
  local p = h:start("p")
  local ui = p.env.ui
  p.env.panel.render(ui.column({}, {
    ui.row({ key = "r", onRightClick = function() end }),
    ui.dragSource({ key = "src", dragType = "t", payload = "P", onRightClick = function() end }),
  }))
  for _, key in ipairs({ "r", "src" }) do
    local ok, err = pcall(p.rightClick, p, key)
    T.falsy(ok, key)
    T.truthy(tostring(err):find("button", 1, true), tostring(err))
  end
end)

-- One mailbox, several keys (N10) ------------------------------------------------

-- script_runtime.cpp:639-646, 547: every watch notification of a runtime is
-- appended to its single mailbox, whichever key it came from, and the mailbox is
-- drained in order (717-760). A set made before another, on a different key, is
-- therefore handled first, whatever the order of the watches.
T.test("state: sets on two keys reach one runtime in the order they were made", function()
  local h = mk({ a = "", b = "" })
  local a, b = h:start("a"), h:start("b")
  local seen = {}
  b.nc.state.watch("cmd", function(v)
    table.insert(seen, "cmd " .. v.n)
  end)
  b.nc.state.watch("save", function(v)
    table.insert(seen, "save " .. v.n)
  end)
  a.nc.state.set("save", { n = 1 })
  a.nc.state.set("cmd", { n = 1 })
  a.nc.state.set("save", { n = 2 })
  a.nc.state.set("cmd", { n = 2 })
  T.eq(seen, {}, "nothing runs before a drain")
  h:drain()
  T.eq(seen, { "save 1", "cmd 1", "save 2", "cmd 2" })
end)

T.test("state: a set made inside a callback is queued behind what is already waiting", function()
  local h = mk({ a = "", b = "" })
  local a, b = h:start("a"), h:start("b")
  local seen = {}
  b.nc.state.watch("cmd", function(v)
    table.insert(seen, "cmd " .. v.n)
  end)
  b.nc.state.watch("save", function(v)
    table.insert(seen, "save " .. v.n)
    if v.n == 1 then
      b.nc.state.set("cmd", { n = 9 })
    end
  end)
  a.nc.state.set("save", { n = 1 })
  a.nc.state.set("cmd", { n = 1 })
  h:drain()
  T.eq(seen, { "save 1", "cmd 1", "cmd 9" })
end)

-- Clipboard history, second ticks and time ([API] e0863556c) ---------------

local function listed(h)
  h:setHistory({
    { id = "p1", text = "locked", pinned = true, at = 5000 },
    { id = "t1", text = "line one\nline\ttwo\r" },
    { id = "i1", image = true, size = 1234, mime = "image/webp" },
    { id = "bad", text = "x", unreadable = true },
  })
end

T.test("history: missing, disabled and a list are three states", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  T.eq({ nc.clipboardHistory, nc.clipboardEntryText }, {})
  h:historyDisabled()
  T.eq(type(nc.clipboardHistory), "function")
  T.eq(nc.clipboardHistory(), nil)
  listed(h)
  local list = nc.clipboardHistory()
  T.eq(#list, 4)
  T.eq(list[1], { id = "p1", mimeType = "text/plain", preview = "locked", byteSize = 6, capturedAtMs = 5000, isImage = false, pinned = true })
  T.eq(list[2].preview, "line one line two ")
  T.eq(list[2].capturedAtMs, h.nc.time)
  T.eq(list[3], { id = "i1", mimeType = "image/webp", preview = "", byteSize = 1234, capturedAtMs = h.nc.time, isImage = true, pinned = false })
  h:historyMissing()
  T.eq(nc.clipboardHistory, nil)
end)

T.test("history: the preview is 200 bytes cut on a whole UTF-8 sequence", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  h:setHistory({ { id = "a", text = string.rep("x", 300) }, { id = "b", text = string.rep("x", 199) .. "é" } })
  local list = nc.clipboardHistory()
  T.eq(#list[1].preview, 200)
  T.eq(list[2].preview, string.rep("x", 199))
  T.eq(list[2].byteSize, 201)
end)

T.test("history: clipboardEntryText answers through the mailbox with the four errors", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  listed(h)
  local got = {}
  for _, id in ipairs({ "t1", "i1", "bad", "nope" }) do
    T.truthy(nc.clipboardEntryText(id, function(text, err)
      table.insert(got, { id, text, err })
    end))
  end
  T.eq(got, {})
  h:drain()
  T.eq(got, {
    { "t1", "line one\nline\ttwo\r" },
    { "i1", nil, "clipboard entry is an image" },
    { "bad", nil, "cannot read clipboard entry" },
    { "nope", nil, "no such clipboard entry" },
  })
  h:historyDisabled()
  nc.clipboardEntryText("t1", function(text, err)
    got = { text, err }
  end)
  h:drain()
  T.eq(got, { nil, "clipboard history is disabled" })
end)

T.test("history: an empty or non-string id and a non-function callback raise", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  listed(h)
  expectViolation(h, function()
    nc.clipboardEntryText("", function() end)
  end, "non-empty clipboard entry id")
  expectViolation(h, function()
    nc.clipboardEntryText(5, function() end)
  end, "string expected")
  expectViolation(h, function()
    nc.clipboardEntryText("t1", nil)
  end, "function expected")
end)

T.test("history: held reads wait for a release and carry the answer of the call", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  listed(h)
  h:holdEntryReads(true)
  local got = {}
  nc.clipboardEntryText("t1", function(text, err)
    table.insert(got, { text, err })
  end)
  nc.clipboardEntryText("p1", function(text, err)
    table.insert(got, { text, err })
  end)
  h:drain()
  T.eq({ got, h:heldEntryReads() }, { {}, 2 })
  -- the host looks the entry up right after the calling callback returns, so
  -- an entry removed, replaced or disabled while the answer waits still arrives
  h:setHistory({ { id = "p1", text = "replaced" } })
  h:releaseEntryReads(1)
  h:drain()
  T.eq(got, { { "line one\nline\ttwo\r" } })
  h:historyDisabled()
  h:releaseEntryReads()
  h:drain()
  T.eq({ got[2], h:heldEntryReads() }, { { "locked" }, 0 })
end)

T.test("history: 4 reads are outstanding at most, shared with readFileAsync, and a slot frees when its callback runs", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  listed(h)
  h:putFile("/d/f", "x")
  local noop = function() end
  T.truthy(nc.clipboardEntryText("t1", noop))
  T.truthy(nc.clipboardEntryText("t1", noop))
  T.truthy(nc.readFileAsync("/d/f", noop))
  T.truthy(nc.clipboardEntryText("t1", noop))
  T.eq(nc.clipboardEntryText("t1", noop), false)
  T.eq(nc.readFileAsync("/d/f", noop), false)
  h:drain()
  T.truthy(nc.readFileAsync("/d/f", noop), "the slots are free again")
  local refused = nil
  h:drain()
  nc.clipboardEntryText("t1", function()
    refused = nc.clipboardEntryText("t1", noop)
  end)
  h:drain()
  T.eq(refused, true, "the slot frees before the callback body runs")
end)

T.test("history: a held read keeps its slot until released, and a reload frees them", function()
  local h = mk({ a = { src = "", kind = "panel" } })
  local a = h:start("a")
  listed(h)
  h:holdEntryReads(true)
  for _ = 1, 4 do
    T.truthy(a.nc.clipboardEntryText("t1", function() end))
  end
  T.eq(a.nc.clipboardEntryText("t1", function() end), false)
  h:reload("a")
  T.truthy(a.nc.clipboardEntryText("t1", function() end), "the new VM starts with no pending read")
  h:releaseEntryReads()
  h:drain()
end)

local SECOND_TICKS = [[
calls = {}
function update() table.insert(calls, noctalia.nowMs()) end
panel.setWantsSecondTicks(true)
]]

T.test("ticks: a panel is ticked every 1000 ms from its open, only while open", function()
  local h = mk({ p = { src = SECOND_TICKS, kind = "panel" } })
  local p = h:start("p")
  h:advance(5000)
  T.eq(#p.env.calls, 0, "closed: no tick")
  local t0 = h.nc.time
  p:open()
  h:drain()
  h:advance(999)
  T.eq(#p.env.calls, 0)
  h:advance(1)
  T.eq(p.env.calls, { t0 + 1000 })
  h:advance(2000)
  T.eq(p.env.calls, { t0 + 1000, t0 + 2000, t0 + 3000 })
  p:dismiss()
  h:drain()
  h:advance(5000)
  T.eq(#p.env.calls, 3, "closed again: no tick")
end)

T.test("ticks: a panel that never asked gets none, and a reload resets the opt-in", function()
  local h = mk({ p = { src = "calls = 0 function update() calls += 1 end", kind = "panel" }, q = { src = SECOND_TICKS, kind = "panel" } })
  local p, q = h:start("p"), h:start("q")
  p:open()
  q:open()
  h:drain()
  h:advance(3000)
  T.eq({ p.env.calls, #q.env.calls }, { 0, 3 })
  h:reload("q")
  T.eq(q.wantsSecondTicks, true, "the reloaded script declares it again")
  q.env.panel.setWantsSecondTicks(false)
  h:advance(3000)
  T.eq(#q.env.calls, 0, "a new VM has its own list, and the flag is off")
end)

T.test("ticks: setUpdateInterval raises in a panel and still works in a service", function()
  local h = mk({ p = { src = "", kind = "panel" }, s = "" })
  local p, s = h:start("p"), h:start("s")
  expectViolation(h, function()
    p.nc.setUpdateInterval(1000)
  end, "use panel.setWantsSecondTicks")
  s.nc.setUpdateInterval(1000)
  T.eq(s.interval, 1000)
end)

T.test("time: formatTime is UTC and models strftime patterns, plain or in {:...} fields", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  local at = 1765700000 -- 2025-12-14 08:13:20 UTC
  T.eq(nc.formatTime("{:%H:%M}", at), "08:13")
  T.eq(nc.formatTime("%H:%M:%S", at), "08:13:20")
  T.eq(nc.formatTime("%-d %b %Y", at), "14 Dec 2025")
  T.eq(nc.formatTime("%Y-%m-%d", at, "UTC"), "2025-12-14")
  T.eq(nc.formatTime("at {:%H}h {{x}}", at), "at 08h {x}")
  T.eq(nc.formatTime("", at), "")
  T.eq(nc.formatTime("%H:%M"), os.date("!%H:%M", math.floor(h.nc.time / 1000)), "no timestamp means now")
  T.eq(nc.timeFormat(), "{:%H:%M}")
  h.timeFormat = "{:%I:%M %p}"
  T.eq(nc.timeFormat(), "{:%I:%M %p}")
end)

T.test("time: a pattern or zone the fake does not model raises", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  expectViolation(h, function()
    nc.formatTime("%x", 0)
  end, "does not model %x")
  expectViolation(h, function()
    nc.formatTime("{:%H}", 0, "Europe/Rome")
  end, "only UTC")
  expectViolation(h, function()
    nc.formatTime("plain", 0)
  end, "only strftime-style")
end)

T.finish()
