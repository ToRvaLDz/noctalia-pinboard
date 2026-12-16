--!nonstrict
-- What the real service.luau does when a job does not end by itself: the host
-- stops a callback that used up its CPU budget (h:killAfter), a job throws or
-- expires. Run it through tests/run.sh, which hands the entry sources in.
local T = require("./assert")
local FakeHost = require("./fake_host")

local ENTRIES = FakeHost.args(...)

local A = "1a-00000001"
local B = "1b-00000002"
local C = "1c-00000003"
local SNAPSHOT_KEY = "pinboard.snapshot"

local function text(id, body)
  return FakeHost.textPin(id, body or ("text " .. id))
end

local function boot(list)
  local h = FakeHost.new(ENTRIES)
  h:seedPins(list)
  local svc = h:start("service")
  h:drain()
  return h, svc
end

local function bodies(h)
  local out = {}
  for i, note in ipairs(h.notes) do
    out[i] = note.body
  end
  return out
end

local function isSnapshot(key)
  return key == SNAPSHOT_KEY
end

T.test("a job stopped by the CPU budget says so, and the next one runs", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  h:killAfter("service", "state.set", isSnapshot)
  svc:ipc("delete", A)
  svc:ipc("delete", B)
  h:drain()
  T.eq(bodies(h), { "notify.operation_failed", "notify.deleted" })
  T.eq(h.notes[1].kind, "error")
  T.eq(h:storedIds(), { C })
end)

T.test("a job stopped between the index and the list in memory: the next change keeps what is on disk", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  h:killAfter("service", "renameFile", function(_, to)
    return to == h.dataDir .. "/pins.json"
  end)
  svc:ipc("delete", A)
  svc:ipc("move", C .. " before:" .. B)
  h:drain()
  T.eq(h:storedIds(), { C, B }, "the deleted one is not saved again")
  T.eq({ h:snapshot().count, bodies(h) }, { 2, { "notify.operation_failed" } })
end)

T.test("the Undo of an earlier delete still works after an interrupted job", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  svc:ipc("delete", B)
  h:drain()
  h:killAfter("service", "state.set", isSnapshot)
  svc:ipc("delete", A)
  h:drain()
  T.eq(h:storedIds(), { C })
  h:action(h.notes[1], "undo")
  h:drain()
  T.eq(h:storedIds(), { B, C })
end)

-- Loads ------------------------------------------------------------------------

local function indexOf(h)
  return h:file(h.dataDir .. "/pins.json")
end

local function assertBlocked(h, svc, before)
  local snap = h:snapshot()
  T.eq({ snap.ready, snap.blocked, snap.count }, { true, true, 0 })
  T.eq({ h.notes[#h.notes].kind, h.notes[#h.notes].body }, { "error", "notify.store_unreadable" })
  h.runner = function(cmd)
    if type(cmd) == "table" then
      return { stdout = "text/plain\n" }
    end
    local path = cmd:match("> '([^']+)'$")
    return {
      effects = function(fs)
        fs.fs[path] = "lost?"
      end,
    }
  end
  svc:ipc("pin")
  h:drain()
  T.eq(h.notes[#h.notes].body, "notify.save_failed", "a pin says it was not stored")
  T.eq(indexOf(h), before, "pins.json is as it was")
end

T.test("a load stopped by the budget blocks the store: nothing is listed, saved or lost", function()
  local h = FakeHost.new(ENTRIES)
  h:seedPins({ text(A), text(B) })
  local before = indexOf(h)
  h:killAfter("service", "json.decode", function(bytes)
    return bytes == before
  end)
  local svc = h:start("service")
  h:drain()
  assertBlocked(h, svc, before)
  h:reload("service")
  h:drain()
  T.eq({ h:snapshot().blocked, h:storedTexts() }, { false, { "text " .. A, "text " .. B } })
end)

T.test("a reload stopped by the budget blocks the store too", function()
  local h, svc = boot({ text(A), text(B) })
  local reads = 0
  h:killAfter("service", "state.set", isSnapshot)
  svc:ipc("delete", A)
  local read = svc.nc.listDir
  svc.nc.listDir = function(path)
    reads += 1
    if reads == 1 then
      error("stopped")
    end
    return read(path)
  end
  h:drain()
  T.eq(bodies(h), { "notify.operation_failed", "notify.store_unreadable" })
  assertBlocked(h, svc, indexOf(h))
end)

T.test("files that could not move to recovered/ at the start move after a refused change, by themselves", function()
  local h = FakeHost.new(ENTRIES)
  h:seedPins({ FakeHost.textPin("1a-00000001", "alpha"), FakeHost.textPin("1b-00000002", "bravo") })
  local index, image = h.dataDir .. "/pins.json", h.dataDir .. "/images/19b1bebd903-0000000e.png"
  h.nc.fs[index], h.nc.fs[image] = "{", "png"
  h.nc.failOn("rename", "recovered/")
  local svc = h:start("service")
  h:drain()
  h.nc.clearFailures()
  svc:ipc("delete", "1a-00000001")
  h:drain()
  T.eq({ h.nc.fs[index], h.nc.fs[image], h:snapshot().count }, { "{", "png", 2 })
  h:advance(1000)
  h:drain()
  T.eq({ h.nc.fs[image], h.nc.fs[h.dataDir .. "/recovered/19b1bebd903-0000000e.png"] }, { nil, "png" })
  T.eq(h.notes[#h.notes].body, "notify.files_recovered")
  svc:ipc("delete", "1a-00000001")
  h:drain()
  T.eq({ h:snapshot().count, h.nc.fs[index] ~= "{" }, { 1, true })
end)

T.test("an old store over 64 KiB is reported, left as it is and shown as blocked", function()
  local h = FakeHost.new(ENTRIES)
  local before = h:seedLegacyPins({ text(A, string.rep("a", 70000)) })
  local svc = h:start("service")
  h:drain()
  assertBlocked(h, svc, before)
end)

T.test("an old store becomes version 2 at the first start, with the same texts in the same order", function()
  local h = FakeHost.new(ENTRIES)
  h:seedLegacyPins({ text(B, "b\r\n"), FakeHost.imagePin(C), text(A, "a\0") })
  h:start("service")
  h:drain()
  T.eq({ h:storedIds(), h:storedTexts(), h.notes }, { { B, C, A }, { "b\r\n", "a\0" }, {} })
  T.eq({ h:snapshot().blocked, h:snapshot().pins[1] }, {
    false,
    { id = B, kind = "text", created = 1, size = 3, preview = "b " },
  })
end)

T.test("several waiting deletes run in one callback each", function()
  local h, svc = boot({ text(A), text(B), text(C) })
  h:resetOps()
  for _, id in ipairs({ A, B, C }) do
    svc:ipc("delete", id)
  end
  h:drain()
  T.eq(h:storedIds(), {})
  local saves = {}
  for i, op in ipairs(h.fileOps) do
    if op.op == "rename" and op.to == h.dataDir .. "/pins.json" then
      table.insert(saves, h.opEvents[i])
    end
  end
  T.eq(#saves, 3)
  T.truthy(saves[1] < saves[2] and saves[2] < saves[3], "each save has a callback of its own")
end)

-- Pin --------------------------------------------------------------------------

-- The clipboard offers text/plain and holds `body`.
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

-- Matches the nth call only.
local function nth(n)
  local seen = 0
  return function()
    seen += 1
    return seen == n
  end
end

T.test("a pin checks the text in one callback and commits in a later one", function()
  local h, svc = boot({ text(A) })
  h.runner = clipboardRunner("fresh")
  local checkedIn, savedIn
  svc:ipc("pin")
  local read = svc.nc.readFileAsync
  svc.nc.readFileAsync = function(path, cb)
    return read(path, function(...)
      checkedIn = checkedIn or h.eventNo
      cb(...)
    end)
  end
  h:resetOps()
  h:drain()
  for i, op in ipairs(h.fileOps) do
    if op.op == "write" and op.path == h.dataDir .. "/pins.json.tmp" then
      savedIn = h.opEvents[i]
    end
  end
  T.truthy(checkedIn ~= nil and savedIn ~= nil and checkedIn < savedIn)
end)

T.test("a pin stopped between its steps says so and keeps the stored pinned items", function()
  local stopped = 0
  for n = 1, 10 do
    local h, svc = boot({ text(A), text(B) })
    h.runner = clipboardRunner("fresh")
    svc:ipc("pin")
    svc:_runOne() -- the command is in the queue
    h:killAfter("service", "state.set", nth(n))
    h:drain()
    if h.kill == nil then
      stopped += 1
      T.eq(bodies(h)[1], "notify.operation_failed", "stopped at state.set " .. n)
      local ids = h:storedIds()
      T.eq({ ids[#ids - 1], ids[#ids] }, { A, B })
    end
  end
  T.truthy(stopped >= 3, "check, dedup and publish were stopped")
end)

T.test("a pin stopped at the write of its text or at the save says so, and loses nothing", function()
  local steps = {
    { "writeFile", function(path)
      return path:find("/texts/", 1, true) ~= nil
    end },
    { "renameFile", function(_, to)
      return to:find("/texts/", 1, true) ~= nil
    end },
    { "writeFile", function(path)
      return path:find("/pins.json", 1, true) ~= nil
    end },
    { "renameFile", function(_, to)
      return to:find("/pins.json", 1, true) ~= nil
    end },
  }
  for i, step in ipairs(steps) do
    local h, svc = boot({ text(A), text(B) })
    h.runner = clipboardRunner("fresh")
    h:killAfter("service", step[1], step[2])
    svc:ipc("pin")
    h:drain()
    T.eq({ h.kill, bodies(h) }, { nil, { "notify.operation_failed" } }, "step " .. i)
    local old = { "text " .. A, "text " .. B }
    -- before its text has its name nothing is kept; after it, the text is
    local want = i == 1 and old or { "fresh", table.unpack(old) }
    T.eq({ h:storedTexts(), h:snapshot().count, #h:storedIds() }, { want, #want, #want }, "step " .. i)
  end
end)

T.finish()
