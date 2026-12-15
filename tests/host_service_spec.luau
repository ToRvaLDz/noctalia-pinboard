--!nonstrict
-- The real pinboard/service.luau against the fake host (tests/fake_host.luau):
-- startup, every command through the pinboard.cmd path and the IPC seam, the
-- atomic save, command delivery without a seq gate, the job queue and its expiry, copy
-- failures and the pin flow. Run it through tests/run.sh, which hands the
-- entry sources in.
local T = require("./assert")
local FakeHost = require("./fake_host")

local ENTRIES = FakeHost.args(...)

local A = "1a-00000001"
local B = "1b-00000002"
local C = "1c-00000003"
local CMD_KEY = "pinboard.cmd"
local COUNT_KEY = "pinboard.count"

local function text(id, body)
  return FakeHost.textPin(id, body or ("text " .. id))
end

-- A host with the service started and idle (the startup job has run).
local function boot(list, prepare)
  local h = FakeHost.new(ENTRIES)
  if list ~= nil then
    h:seedPins(list)
  end
  if prepare ~= nil then
    prepare(h)
  end
  local svc = h:start("service")
  h:drain()
  return h, svc
end

-- A command writer with its own seq counter, as the panel has.
local function writer(h, svc, src)
  local n = 0
  return function(action, id, arg)
    n += 1
    svc.nc.state.set(CMD_KEY, { action = action, id = id, arg = arg, seq = n, src = src })
    h:drain()
  end
end

local function ids(list)
  local out = {}
  for i, pin in ipairs(list or {}) do
    out[i] = pin.id
  end
  return out
end

local function pinsPath(h)
  return h.dataDir .. "/pins.json"
end

local function logged(rt, needle)
  for _, line in ipairs(rt.logs) do
    if line:find(needle, 1, true) then
      return true
    end
  end
  return false
end

local function publishes(rt)
  local n = 0
  for _, line in ipairs(rt.logs) do
    if line:find("publish rev=", 1, true) == 1 then
      n += 1
    end
  end
  return n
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

-- Startup -------------------------------------------------------------

T.test("startup: the first publish is not ready, the load makes it ready with the stored pins", function()
  local h = FakeHost.new(ENTRIES)
  h:seedPins({ text(A), text(B) })
  local svc = h:start("service")
  T.eq(h:snapshot(), { rev = 1, ready = false, blocked = false, imagesSupported = true, count = 0, pins = {} })
  h:drain()
  local snap = h:snapshot()
  T.eq(snap.rev, 2)
  T.eq(snap.ready, true)
  T.eq(snap.count, 2)
  T.eq(ids(snap.pins), { A, B })
  T.eq(svc.interval, 1000, "the watchdog tick is set")
end)

T.test("startup: rev continues across a reload of the service", function()
  local h = boot({ text(A) })
  T.eq(h:snapshot().rev, 2)
  h:reload("service")
  T.eq(h:snapshot().rev, 3, "the first publish of the new VM continues from the stored rev")
  T.eq(h:snapshot().ready, false)
  h:drain()
  T.eq(h:snapshot().rev, 4)
  T.eq(h:snapshot().ready, true)
  T.eq(ids(h:snapshot().pins), { A })
end)

T.test("startup: without wl-copy images are not supported", function()
  local h = boot({}, function(host)
    host.nc.commands["wl-copy"] = nil
  end)
  T.eq(h:snapshot().imagesSupported, false)
end)

T.test("startup: a command sent while the store loads runs after the load", function()
  local h = FakeHost.new(ENTRIES)
  h:seedPins({ text(A), text(B) })
  local svc = h:start("service")
  svc.nc.state.set(CMD_KEY, { action = "delete", id = A, seq = 1, src = "panel" })
  h:drain()
  T.eq(ids(h:snapshot().pins), { B })
  T.eq(h:storedIds(), { B })
end)

-- Commands through pinboard.cmd ----------------------------------------

T.test("move after: saves pins.json in the new order and publishes it", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  local send = writer(h, svc, "panel")
  local before = publishes(svc)
  send("move", A, "after:" .. C)
  T.eq(h:storedIds(), { B, C, A })
  T.eq(ids(h:snapshot().pins), { B, C, A })
  T.eq(publishes(svc), before + 1, "one publish")
end)

T.test("move before: puts the pin ahead of the anchor", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  writer(h, svc, "panel")("move", C, "before:" .. A)
  T.eq(h:storedIds(), { C, A, B })
end)

T.test("delete raises one notification with an Undo action, and Undo restores the pin in its old place", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  local send = writer(h, svc, "panel")
  send("delete", B)
  T.eq(ids(h:snapshot().pins), { A, C })
  T.eq(h:storedIds(), { A, C })
  T.eq(#h.notes, 1)
  local note = h.notes[1]
  T.eq(note.kind, "info")
  T.eq(note.title, "notify.title")
  T.eq(note.body, "notify.deleted")
  T.eq(note.options, {
    actions = { { id = "undo", label = "notify.undo" } },
    onAction = "onPinboardNotifyAction",
    context = B,
  })
  h:action(note, "undo")
  h:drain()
  T.eq(ids(h:snapshot().pins), { A, B, C })
  T.eq(h:storedIds(), { A, B, C })
  T.eq(#h.notes, 1, "a successful restore says nothing")
end)

local D = "1d-00000004"

T.test("Undo of two deletes in the order they were made restores the original order", function()
  local h, svc = boot({ text(A), text(B), text(C), text(D) })
  local send = writer(h, svc, "panel")
  send("delete", B)
  send("delete", C)
  T.eq(#h.notes, 2)
  T.eq({ ids(h:snapshot().pins), h:snapshot().count, svc.nc.state.get(COUNT_KEY) }, { { A, D }, 2, 2 })
  h:action(h.notes[1], "undo")
  h:drain()
  T.eq({ ids(h:snapshot().pins), h:storedIds() }, { { A, B, D }, { A, B, D } })
  h:action(h.notes[2], "undo")
  h:drain()
  T.eq({ ids(h:snapshot().pins), h:storedIds() }, { { A, B, C, D }, { A, B, C, D } })
  T.eq({ h:snapshot().count, svc.nc.state.get(COUNT_KEY) }, { 4, 4 })
  T.eq(#h.notes, 2, "a successful restore says nothing")
end)

T.test("Undo after a new pin keeps the restored pin between its old neighbours", function()
  local h, svc = boot({ text(A), text(B), text(C), text(D) })
  local send = writer(h, svc, "panel")
  send("delete", B)
  h.runner = clipboardRunner("new text")
  send("pin")
  local fresh = h:snapshot().pins[1].id
  h:action(h.notes[1], "undo")
  h:drain()
  T.eq(h:storedIds(), { fresh, A, B, C, D })
  T.eq(ids(h:snapshot().pins), { fresh, A, B, C, D })
end)

T.test("Undo after a move in between puts the pin back next to the pin it followed", function()
  local h, svc = boot({ text(A), text(B), text(C), text(D) })
  local send = writer(h, svc, "panel")
  send("delete", B)
  send("move", D, "before:" .. A)
  h:action(h.notes[1], "undo")
  h:drain()
  T.eq(h:storedIds(), { D, A, B, C })
  T.eq(ids(h:snapshot().pins), { D, A, B, C })
end)

T.test("Undo after a save that failed in between restores in the right place", function()
  local h, svc = boot({ text(A), text(B), text(C), text(D) })
  local send = writer(h, svc, "panel")
  send("delete", B)
  h.nc.failOn("rename", "pins.json.tmp")
  send("move", D, "before:" .. A)
  h.nc.clearFailures()
  T.eq(h:storedIds(), { A, C, D })
  send("delete", C)
  h:action(h.notes[1], "undo")
  h:drain()
  T.eq(h:storedIds(), { A, B, D })
  h:action(h.notes[#h.notes], "undo")
  h:drain()
  T.eq(h:storedIds(), { A, B, C, D })
end)

T.test("Undo after a reload of the service reaches the new VM and reports restore_failed", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  writer(h, svc, "panel")("delete", B)
  h:reload("service")
  h:drain()
  h:action(h.notes[1], "undo")
  h:drain()
  T.eq(#h.notes, 2)
  T.eq(h.notes[2].kind, "error")
  T.eq(h.notes[2].body, "notify.restore_failed")
  T.eq(h:storedIds(), { A, C }, "startup cleared the trash records")
end)

T.test("restore of an unknown id gives restore_failed", function()
  local h, svc = boot({ text(A) })
  writer(h, svc, "panel")("restore", B)
  T.eq(#h.notes, 1)
  T.eq(h.notes[1].kind, "error")
  T.eq(h.notes[1].body, "notify.restore_failed")
end)

T.test("delete of an unknown id only logs", function()
  local h, svc = boot({ text(A) })
  writer(h, svc, "panel")("delete", B)
  T.eq(#h.notes, 0)
  T.truthy(logged(svc, "delete: unknown id " .. B))
  T.eq(h:storedIds(), { A })
end)

T.test("a restore of a pin pinned again meanwhile only logs", function()
  local h, svc = boot({ text(A, "same") })
  local send = writer(h, svc, "panel")
  send("delete", A)
  h.runner = function(cmd, fs)
    if type(cmd) == "table" then
      return { stdout = "text/plain\n" }
    end
    local path = cmd:match("> '([^']+)'$")
    return { effects = function(f)
      f.fs[path] = "same"
    end }
  end
  send("pin")
  T.eq(#h:snapshot().pins, 1, "pinned again")
  send("restore", A)
  T.truthy(logged(svc, "was pinned again, nothing to restore"))
  T.eq(#h:snapshot().pins, 1)
end)

T.test("an invalid command is rejected and logged", function()
  local h, svc = boot({ text(A) })
  writer(h, svc, "panel")("delete", "not-an-id")
  T.truthy(logged(svc, "rejected command delete: invalid id"))
  writer(h, svc, "other")("bogus")
  T.truthy(logged(svc, "rejected command bogus: unknown action"))
  T.eq(h:storedIds(), { A })
end)

-- The IPC seam ---------------------------------------------------------

T.test("ipc: dump logs the published snapshot", function()
  local h, svc = boot({ text(A), text(B) })
  svc:ipc("dump")
  h:drain()
  T.truthy(logged(svc, "dump rev=2 ready=true imagesSupported=true count=2 ids=" .. A .. "," .. B .. " limit=10MB"))
end)

T.test("dump through the command key logs the same snapshot as the IPC event", function()
  local h, svc = boot({ text(A), text(B) })
  writer(h, svc, "panel")("dump")
  T.truthy(logged(svc, "dump rev=2 ready=true imagesSupported=true count=2 ids=" .. A .. "," .. B .. " limit=10MB"))
end)

T.test("ipc: delete <id> and restore <id> go through the same path as the command key", function()
  local h, svc = boot({ text(A), text(B) })
  svc:ipc("delete", A)
  h:drain()
  T.eq(h:storedIds(), { B })
  T.eq(#h.notes, 1)
  svc:ipc("restore", A)
  h:drain()
  T.eq(h:storedIds(), { A, B })
end)

T.test("ipc: move <id> before:<anchor> reorders", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  svc:ipc("move", C .. " before:" .. A)
  h:drain()
  T.eq(h:storedIds(), { C, A, B })
end)

T.test("ipc: copy <id> copies a text pin", function()
  local h, svc = boot({ text(A, "hello") })
  svc:ipc("copy", A)
  h:drain()
  T.eq(h.copies, { { text = "hello", mime = "text/plain" } })
end)

T.test("ipc: pin captures the clipboard", function()
  local h, svc = boot({})
  h.runner = function(cmd)
    if type(cmd) == "table" then
      return { stdout = "text/plain\n" }
    end
    local path = cmd:match("> '([^']+)'$")
    return { effects = function(f)
      f.fs[path] = "from ipc"
    end }
  end
  svc:ipc("pin")
  h:drain()
  T.eq({ h:snapshot().pins[1].preview, h:storedTexts() }, { "from ipc", { "from ipc" } })
end)

T.test("limit: an Undo and an adopted text are never refused, a new pin says the limit", function()
  local list = {}
  for i = 1, 150 do
    list[i] = text(string.format("1a-%08x", i))
  end
  local h = FakeHost.new(ENTRIES)
  h:seedPins(list)
  h:putFile(h.dataDir .. "/texts/2b-00000001.txt", "left by a crash")
  local svc = h:start("service")
  h:drain()
  T.eq({ h:snapshot().count, h:storedIds()[1] }, { 151, "2b-00000001" })
  svc:ipc("delete", list[7].id)
  h:drain()
  h:action(h.notes[1], "undo")
  h:drain()
  T.eq({ h:snapshot().count, h:storedIds()[8] }, { 151, list[7].id })
  h.runner = clipboardRunner("one more")
  svc:ipc("pin")
  h:drain()
  T.eq({ h:snapshot().count, h.notes[2].kind, h.notes[2].body }, { 151, "error", "notify.pins_limit" })
end)

T.test("no data folder: every pin and pin-history says that it was not stored", function()
  local h = FakeHost.new(ENTRIES)
  h.noDataDir = true
  local svc = h:start("service")
  h:drain()
  T.eq({ h:snapshot().ready, h:snapshot().blocked }, { true, true })
  h.notes = {}
  svc:ipc("pin")
  svc:ipc("pin-history", "e1")
  writer(h, svc, "widget")("pin")
  local out = {}
  for i, note in ipairs(h.notes) do
    out[i] = note.kind .. ":" .. note.body
  end
  T.eq(out, { "error:notify.save_failed", "error:notify.save_failed", "error:notify.save_failed" })
  svc:ipc("delete", A)
  h:drain()
  T.eq(#h.notes, 3, "nothing is listed, so nothing else can be asked from the panel")
end)

T.test("ipc: an unknown event is rejected and logged", function()
  local h, svc = boot({})
  svc:ipc("nope", "x")
  h:drain()
  T.truthy(logged(svc, "rejected command nope: unknown action"))
end)

-- The atomic save through the entry ---------------------------------------
-- The lib-level contract (tmp then rename, tmp removed on a failed rename) is
-- tests/storage_spec.luau:65-90; these prove the service's wiring goes through
-- that path, with the fake host's ordered file trace.

T.test("atomic save: a move writes the tmp file then renames it, never writing pins.json directly", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  local send = writer(h, svc, "panel")
  local pins, tmp = pinsPath(h), pinsPath(h) .. ".tmp"
  h:resetOps()
  send("move", A, "after:" .. C)
  T.eq(h.fileOps, {
    { op = "write", path = tmp, ok = true },
    { op = "rename", path = tmp, to = pins, ok = true },
  })
  T.eq(ids(h:snapshot().pins), { B, C, A })
  T.eq(h:file(tmp), nil)
end)

T.test("atomic save: a failed rename removes the tmp, keeps pins.json and publishes nothing", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  local send = writer(h, svc, "panel")
  local pins, tmp = pinsPath(h), pinsPath(h) .. ".tmp"
  local before = h:file(pins)
  local snapBefore = h:snapshot()
  h.nc.failOn("rename", "pins.json.tmp")
  h:resetOps()
  send("move", A, "after:" .. C)
  T.eq(h.fileOps, {
    { op = "write", path = tmp, ok = true },
    { op = "rename", path = tmp, to = pins, ok = false },
    { op = "remove", path = tmp, ok = true },
  })
  T.eq(h:file(pins), before, "pins.json is byte-identical")
  T.eq(h:file(tmp), nil)
  T.eq(#h.notes, 1)
  T.eq(h.notes[1].kind, "error")
  T.eq(h.notes[1].body, "notify.save_failed")
  T.eq(h:snapshot(), snapBefore, "no snapshot with the new order is published")
  h.nc.clearFailures()
end)

T.test("atomic save: a failed tmp write attempts no rename and keeps pins.json", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  local send = writer(h, svc, "panel")
  local tmp = pinsPath(h) .. ".tmp"
  local before = h:file(pinsPath(h))
  h.nc.failOn("write", "pins.json.tmp")
  h:resetOps()
  send("move", A, "after:" .. C)
  T.eq(h.fileOps, {
    { op = "write", path = tmp, ok = false },
    { op = "remove", path = tmp, ok = false },
  })
  T.eq(h:file(pinsPath(h)), before)
  T.eq(h.notes[1].body, "notify.save_failed")
  T.eq(ids(h:snapshot().pins), { A, B, C })
end)

-- Command delivery: no seq gate ------------------------------------------

T.test("a command runs whatever its seq: two writers sending the same seq, or none, both run", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  local function put(cmd)
    svc.nc.state.set(CMD_KEY, cmd)
    h:drain()
  end
  put({ action = "move", id = C, arg = "before:" .. A, seq = 1, src = "panel" })
  T.eq(h:storedIds(), { C, A, B })
  put({ action = "move", id = B, arg = "before:" .. C, seq = 1, src = "widget" })
  T.eq(h:storedIds(), { B, C, A }, "another writer with the same seq runs")
  put({ action = "move", id = A, arg = "before:" .. B, seq = 1, src = "widget" })
  T.eq(h:storedIds(), { A, B, C }, "the same writer with the same seq runs")
  put({ action = "move", id = C, arg = "before:" .. A, src = "widget" })
  T.eq(h:storedIds(), { C, A, B }, "a command without a seq runs")
  put({ action = "move", id = B, arg = "before:" .. C, seq = 0, src = "panel" })
  T.eq(h:storedIds(), { B, C, A }, "a lower seq than the last one runs")
end)

T.test("a lone reload of the panel after another writer took the key does not drop its next click", function()
  local h, svc = boot({ text(A), text(B) })
  svc.nc.state.set(CMD_KEY, { action = "move", id = B, arg = "before:" .. A, seq = 7, src = "panel" })
  h:drain()
  svc.nc.state.set(CMD_KEY, { action = "dump", src = "widget" })
  h:drain()
  svc.nc.state.set(CMD_KEY, { action = "move", id = A, arg = "before:" .. B, seq = 1, src = "panel" })
  h:drain()
  T.eq(h:storedIds(), { A, B })
end)

T.test("a command that is not a table is ignored", function()
  local h, svc = boot({ text(A) })
  svc.nc.state.set(CMD_KEY, 7)
  svc.nc.state.set(CMD_KEY, "delete")
  h:drain()
  T.eq(h:storedIds(), { A })
  T.eq(#h.notes, 0)
end)

T.test("a command already in the store at start is not replayed", function()
  local h = FakeHost.new(ENTRIES)
  h:seedPins({ text(A), text(B) })
  h:setState(CMD_KEY, { action = "delete", id = A, seq = 5, src = "panel" })
  local svc = h:start("service")
  h:drain()
  T.eq(h:storedIds(), { A, B })
  T.eq(#h.notes, 0)
  svc.nc.state.set(CMD_KEY, { action = "delete", id = A, seq = 5, src = "panel" })
  h:drain()
  T.eq(h:storedIds(), { B }, "the same command sent again is a new click")
end)

T.test("a command stored before a reload is not replayed by it", function()
  local h, svc = boot({ text(A), text(B) })
  svc.nc.state.set(CMD_KEY, { action = "delete", id = A, seq = 1, src = "panel" })
  h:drain()
  svc:ipc("restore", A)
  h:drain()
  T.eq(h:storedIds(), { A, B })
  h:reload("service")
  h:drain()
  T.eq(h:storedIds(), { A, B }, "the stored delete did not run again")
  svc.nc.state.set(CMD_KEY, { action = "delete", id = B, seq = 1, src = "panel" })
  h:drain()
  T.eq(h:storedIds(), { A }, "a new command after the reload runs")
end)

-- Queue -------------------------------------------------------------------

T.test("queue: a held wl-copy blocks a later delete until the job expires past 60 s", function()
  local h, svc = boot({ FakeHost.imagePin(A), text(B) })
  h.runner = function(cmd)
    if type(cmd) == "string" and cmd:find("wl-copy", 1, true) then
      return "hold"
    end
  end
  local send = writer(h, svc, "panel")
  send("copy", A)
  send("delete", B)
  T.eq(h:held(), 1)
  T.eq(h:storedIds(), { A, B }, "the delete waits behind the copy")
  h:advance(60000)
  T.eq(h:storedIds(), { A, B }, "60 s is not past the limit")
  h:advance(1000)
  T.eq(h:storedIds(), { A }, "the tick past 60 s expires the copy and the delete runs on it")
  T.truthy(logged(svc, "job expired after 60000 ms"))
  T.eq(#h.notes, 2)
  T.eq({ h.notes[1].body, h.notes[1].kind }, { "notify.operation_failed", "error" }, "the expired copy says so")
  T.eq(h.notes[2].body, "notify.deleted")
  h:release({})
  h:drain()
  T.eq(#h.notes, 2, "the late result of the expired copy is ignored")
  T.eq(h.inflight, 0)
end)

-- Copy ---------------------------------------------------------------------

T.test("copy: a text pin goes through copyToClipboard as text/plain", function()
  local h, svc = boot({ text(A, "hello") })
  writer(h, svc, "panel")("copy", A)
  T.eq(h.copies, { { text = "hello", mime = "text/plain" } })
  T.eq(#h.notes, 0)
  T.eq(#h.runs, 0)
end)

T.test("copy: a text pin whose clipboard write fails reports copy_failed", function()
  local h, svc = boot({ text(A, "hello") })
  h.clipboardOk = false
  writer(h, svc, "panel")("copy", A)
  T.eq(#h.notes, 1)
  T.eq(h.notes[1].kind, "error")
  T.eq(h.notes[1].body, "notify.copy_failed")
end)

T.test("copy: an unknown id only logs", function()
  local h, svc = boot({ text(A) })
  writer(h, svc, "panel")("copy", B)
  T.truthy(logged(svc, "copy: unknown id " .. B))
  T.eq(#h.notes, 0)
end)

T.test("copy: an image pin runs wl-copy from its file with a 5 s timeout, exit 0 is silent", function()
  local h, svc = boot({ FakeHost.imagePin(A) })
  writer(h, svc, "panel")("copy", A)
  T.eq(#h.runs, 1)
  T.eq(h.runs[1].cmd, "exec wl-copy --type 'image/png' < '" .. h.dataDir .. "/images/" .. A .. ".png'")
  T.eq(h.runs[1].timeout, 5000)
  T.eq(#h.notes, 0)
end)

T.test("copy: a non-zero exit reports copy_failed", function()
  local h, svc = boot({ FakeHost.imagePin(A) })
  h.runner = function()
    return { exitCode = 1 }
  end
  writer(h, svc, "panel")("copy", A)
  T.eq(#h.notes, 1)
  T.eq(h.notes[1].body, "notify.copy_failed")
  T.eq(h.notes[1].kind, "error")
end)

T.test("copy: runAsync refusing to start reports copy_failed", function()
  local h, svc = boot({ FakeHost.imagePin(A) })
  h.runner = function()
    return false
  end
  writer(h, svc, "panel")("copy", A)
  T.eq(#h.notes, 1)
  T.eq(h.notes[1].body, "notify.copy_failed")
end)

T.test("copy: a timed-out wl-copy reports copy_failed and logs the timeout", function()
  local h, svc = boot({ FakeHost.imagePin(A) })
  h.runner = function()
    return { hang = true }
  end
  writer(h, svc, "panel")("copy", A)
  T.eq(#h.notes, 0, "nothing before the deadline")
  h:advance(4999)
  T.eq(#h.notes, 0)
  h:advance(1)
  T.eq(#h.notes, 1)
  T.eq(h.notes[1].kind, "error")
  T.eq(h.notes[1].body, "notify.copy_failed")
  T.truthy(logged(svc, "copy: wl-copy timed out and was killed, the clipboard is not set"))
end)

T.test("copy: without wl-copy an image copy fails without running anything", function()
  local h, svc = boot({ FakeHost.imagePin(A) }, function(host)
    host.nc.commands["wl-copy"] = nil
  end)
  writer(h, svc, "panel")("copy", A)
  T.eq(#h.runs, 0)
  T.eq(h.notes[1].body, "notify.copy_failed")
end)

T.test("copy: a copy held across a reload sends nothing to the new VM", function()
  local h, svc = boot({ FakeHost.imagePin(A) })
  h.runner = function()
    return "hold"
  end
  writer(h, svc, "panel")("copy", A)
  T.eq(h:held(), 1)
  h:reload("service")
  h:drain()
  h:release({ result = { exitCode = 1 } })
  h:drain()
  T.eq(#h.notes, 0)
  T.eq(h.inflight, 0)
  T.eq(h:storedIds(), { A })
end)

-- Pin ----------------------------------------------------------------------

T.test("pin: a text clipboard becomes a pin, published once, with the temp file cleaned up", function()
  local h, svc = boot({})
  local incoming
  h.runner = function(cmd)
    if type(cmd) == "table" then
      T.eq(cmd, { "wl-paste", "--list-types" })
      return { stdout = "text/plain\n" }
    end
    incoming = cmd:match("> '([^']+)'$")
    T.truthy(cmd:find("exec wl-paste --no-newline --type 'text/plain' > ", 1, true), cmd)
    return {
      effects = function(fs)
        fs.fs[incoming] = "pinned text"
      end,
    }
  end
  local before = publishes(svc)
  writer(h, svc, "panel")("pin")
  T.eq(publishes(svc), before + 1, "one publish")
  local snap = h:snapshot()
  T.eq(snap.count, 1)
  T.eq({ snap.pins[1].preview, h:storedTexts() }, { "pinned text", { "pinned text" } })
  T.eq(snap.pins[1].kind, "text")
  T.eq(h:storedIds(), { snap.pins[1].id })
  T.truthy(incoming, "the paste command ran")
  T.eq(h:file(incoming), nil, "the temp file is gone")
  T.eq(#h.notes, 0)
end)

T.test("pin: pinning the same text again moves it to the top without a second copy", function()
  local h, svc = boot({ text(A, "dup"), text(B, "other") })
  h.runner = function(cmd)
    if type(cmd) == "table" then
      return { stdout = "text/plain\n" }
    end
    local path = cmd:match("> '([^']+)'$")
    return {
      effects = function(fs)
        fs.fs[path] = "other"
      end,
    }
  end
  writer(h, svc, "panel")("pin")
  T.eq(h:storedIds(), { B, A })
end)

T.test("pin: an empty clipboard says so", function()
  local h, svc = boot({})
  h.runner = function()
    return { exitCode = 1, stderr = "Nothing is copied" }
  end
  writer(h, svc, "panel")("pin")
  T.eq(h.notes[1].body, "notify.empty")
  T.eq(h:snapshot().count, 0)
end)

-- Count and the widget's pin feedback ------------------------------------------

local function bodiesOf(h)
  local out = {}
  for i, note in ipairs(h.notes) do
    out[i] = note.body
  end
  return out
end

T.test("count: absent on a first start until the load is ready, then the loaded count", function()
  local h = FakeHost.new(ENTRIES)
  h:seedPins({ text(A), text(B) })
  local svc = h:start("service")
  T.eq(svc.nc.state.get(COUNT_KEY), nil, "the startup publish is not ready: no count yet")
  h:drain()
  T.eq(svc.nc.state.get(COUNT_KEY), 2)
end)

T.test("count: follows pin, delete and restore", function()
  local h, svc = boot({ text(A) })
  h.runner = clipboardRunner("new text")
  local send = writer(h, svc, "widget")
  send("pin")
  T.eq(svc.nc.state.get(COUNT_KEY), 2)
  send("delete", A)
  T.eq(svc.nc.state.get(COUNT_KEY), 1)
  send("restore", A)
  T.eq(svc.nc.state.get(COUNT_KEY), 2)
end)

T.test("count: a reload keeps the previous value until the new service is ready, then takes the loaded one", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  T.eq(svc.nc.state.get(COUNT_KEY), 3)
  h:reload("service")
  T.eq(svc.nc.state.get(COUNT_KEY), 3, "not cleared by the startup publish")
  h:drain()
  T.eq(svc.nc.state.get(COUNT_KEY), 3)
  svc:ipc("delete", A)
  h:drain()
  h:reload("service")
  T.eq(svc.nc.state.get(COUNT_KEY), 2)
  h:drain()
  T.eq(svc.nc.state.get(COUNT_KEY), 2)
end)

T.test("notify: a widget pin shows one notification for a new pin and for a duplicate", function()
  local h, svc = boot({ text(A, "dup"), text(B, "other") })
  local send = writer(h, svc, "widget")
  h.runner = clipboardRunner("fresh")
  send("pin")
  T.eq(bodiesOf(h), { "notify.pinned" })
  T.eq(h.notes[1].kind, "info")
  h.runner = clipboardRunner("dup")
  send("pin")
  T.eq(bodiesOf(h), { "notify.pinned", "notify.pinned" })
  T.eq(h:storedIds()[1], A, "the duplicate moved to the top")
end)

T.test("notify: a widget pin that fails gives only the error, an empty clipboard only its message", function()
  local h, svc = boot({})
  local send = writer(h, svc, "widget")
  h.runner = clipboardRunner("x")
  h.nc.failOn("rename", "pins.json.tmp")
  send("pin")
  T.eq(bodiesOf(h), { "notify.save_failed" })
  h.nc.clearFailures()
  h.runner = function()
    return { exitCode = 1, stderr = "Nothing is copied" }
  end
  send("pin")
  T.eq(bodiesOf(h), { "notify.save_failed", "notify.empty" })
end)

T.test("notify: panel and IPC pins give no success notification", function()
  local h, svc = boot({})
  h.runner = clipboardRunner("from the panel")
  writer(h, svc, "panel")("pin")
  h.runner = clipboardRunner("from ipc")
  svc:ipc("pin")
  h:drain()
  T.eq(h:snapshot().count, 2)
  T.eq(#h.notes, 0)
end)

T.finish()
