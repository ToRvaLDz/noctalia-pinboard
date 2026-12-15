--!nonstrict
-- pin-history through the real service.luau and the fake host: both routes
-- (IPC and pinboard.cmd), the API missing, disabled or refusing, and the
-- native id staying out of every file call. Run it through tests/run.sh, which
-- hands the entry sources in. The history rules cite the API branch
-- (e0863556c), see tests/fake_host.luau.
local T = require("./assert")
local FakeHost = require("./fake_host")
local pins = require("../pinboard/lib/pins")

local ENTRIES = FakeHost.args(...)

local A = "1a-00000001"
local B = "1b-00000002"
local CMD_KEY = "pinboard.cmd"
-- A native id that also passes pins.isValidId: the shapes can overlap.
local NATIVE = "19b1bebd900-0000000a"

local function boot(list)
  local h = FakeHost.new(ENTRIES)
  if list ~= nil then
    h:seedPins(list)
  end
  local svc = h:start("service")
  h:drain()
  return h, svc
end

-- The two routes of one verb: IPC, and a pinboard.cmd set from a writer.
local ROUTES = {
  ipc = function(h, svc, action, id)
    svc:ipc(action, id)
    h:drain()
  end,
  cmd = function(h, svc, action, id)
    svc.nc.state.set(CMD_KEY, { action = action, id = id, seq = 1, src = "panel" })
    h:drain()
  end,
}
local ROUTE_NAMES = { "ipc", "cmd" }

local function pinsPath(h)
  return h.dataDir .. "/pins.json"
end

-- The stored Fissati (pins.json, never the snapshot), top first.
local function stored(h, svc)
  local list = pins.decode(svc.nc.json.decode(h:file(pinsPath(h))))
  return list
end

local function texts(list)
  local out = {}
  for i, pin in ipairs(list) do
    out[i] = pin.text
  end
  return out
end

local function bodies(h)
  local out = {}
  for i, note in ipairs(h.notes) do
    out[i] = note.body
  end
  return out
end

for _, route in ipairs(ROUTE_NAMES) do
  local send = ROUTES[route]

  T.test(route .. ": a text entry becomes the top Fissato, and repeating it moves the same one", function()
    local h, svc = boot({ FakeHost.textPin(A, "older") })
    h:setHistory({ { id = "e1", text = "from history\nline 2" }, { id = "e2", text = "second" } })
    send(h, svc, "pin-history", "e1")
    local list = stored(h, svc)
    T.eq(texts(list), { "from history\nline 2", "older" })
    local first = list[1].id
    T.truthy(first ~= "e1" and pins.isValidId(first), "the Fissato has its own id")
    send(h, svc, "pin-history", "e2")
    T.eq(texts(stored(h, svc)), { "second", "from history\nline 2", "older" })
    send(h, svc, "pin-history", "e1")
    local again = stored(h, svc)
    T.eq(texts(again), { "from history\nline 2", "second", "older" })
    T.eq(again[1].id, first, "the same Fissato, not a copy")
    T.eq(#h.notes, 0, "no success notification")
  end)

  T.test(route .. ": the Fissato stays after the entry is gone from the history", function()
    local h, svc = boot({})
    h:setHistory({ { id = "e1", text = "keep me" } })
    send(h, svc, "pin-history", "e1")
    h:setHistory({})
    h:reload("service")
    h:drain()
    T.eq(texts(stored(h, svc)), { "keep me" })
  end)

  T.test(route .. ": with both API functions missing it notifies once, changes nothing and the queue goes on", function()
    local h, svc = boot({ FakeHost.textPin(A, "a"), FakeHost.textPin(B, "b") })
    T.eq(svc.nc.clipboardHistory, nil)
    local before = h:file(pinsPath(h))
    if route == "ipc" then
      svc:ipc("pin-history", "e1")
      svc:ipc("delete", A)
    else
      svc.nc.state.set(CMD_KEY, { action = "pin-history", id = "e1", seq = 1, src = "panel" })
      svc.nc.state.set(CMD_KEY, { action = "delete", id = A, seq = 2, src = "panel" })
    end
    h:drain()
    local unavailable = 0
    for _, body in ipairs(bodies(h)) do
      if body == "notify.history_unavailable" then
        unavailable += 1
      end
    end
    T.eq(unavailable, 1)
    T.eq(h.notes[1].kind, "error")
    T.truthy(before ~= h:file(pinsPath(h)), "the delete behind it ran")
    T.eq(h:storedIds(), { B })
    T.eq(texts(stored(h, svc)), { "b" })
  end)

  T.test(route .. ": unavailable and read failures leave pins.json as it was", function()
    local h, svc = boot({ FakeHost.textPin(A, "a") })
    local before = h:file(pinsPath(h))
    send(h, svc, "pin-history", "e1")
    T.eq(h:file(pinsPath(h)), before)
    T.eq(bodies(h), { "notify.history_unavailable" })
  end)
end

T.test("history disabled, an unknown id, an image and an unreadable entry each notify one read failure", function()
  for _, route in ipairs(ROUTE_NAMES) do
    local send = ROUTES[route]
    local cases = {
      disabled = function(h)
        h:historyDisabled()
      end,
      unknown = function(h)
        h:setHistory({ { id = "other", text = "x" } })
      end,
      image = function(h)
        h:setHistory({ { id = "e1", image = true, size = 10 } })
      end,
      unreadable = function(h)
        h:setHistory({ { id = "e1", text = "x", unreadable = true } })
      end,
    }
    for name, prepare in pairs(cases) do
      local h, svc = boot({ FakeHost.textPin(A, "a") })
      prepare(h)
      local before = h:file(pinsPath(h))
      send(h, svc, "pin-history", "e1")
      T.eq(bodies(h), { "notify.history_read_failed" }, route .. " " .. name)
      T.eq(h.notes[1].kind, "error")
      T.eq(h:file(pinsPath(h)), before, route .. " " .. name)
    end
  end
end)

T.test("a refused read (the queue is full) notifies one read failure and frees the queue", function()
  local h, svc = boot({ FakeHost.textPin(A, "a") })
  h:setHistory({ { id = "e1", text = "x" } })
  h:holdEntryReads(true)
  for _ = 1, 4 do
    T.truthy(svc.nc.clipboardEntryText("e1", function() end))
  end
  svc:ipc("pin-history", "e1")
  svc:ipc("delete", A)
  h:drain()
  T.eq(bodies(h)[1], "notify.history_read_failed")
  T.eq(h:storedIds(), {})
  h:releaseEntryReads()
  h:drain()
end)

T.test("the history text follows the empty, size and UTF-8 rules of the existing pin", function()
  local h, svc = boot({})
  h:setHistory({
    { id = "blank", text = "   " },
    { id = "big", text = string.rep("a", 1048577) },
    { id = "bin", text = "\xff" },
    { id = "ok", text = string.rep("a", 1048576) },
  })
  for _, id in ipairs({ "blank", "big", "bin" }) do
    svc:ipc("pin-history", id)
  end
  h:drain()
  T.eq(bodies(h), { "notify.empty", "notify.text_too_large", "notify.text_not_utf8" })
  T.eq(h:storedIds(), {})
  svc:ipc("pin-history", "ok")
  h:drain()
  T.eq(#h:storedIds(), 1)
end)

T.test("the native id reaches no file call, no path, no process and no stored byte", function()
  local h, svc = boot({ FakeHost.textPin(A, "a") })
  T.truthy(pins.isValidId(NATIVE), "the fixture id also passes the path guard")
  h:setHistory({ { id = NATIVE, text = "from history" } })
  local reads = {}
  for _, name in ipairs({ "readFile", "fileInfo", "fileExists", "listDir" }) do
    local real = svc.nc[name]
    svc.nc[name] = function(path, ...)
      table.insert(reads, path)
      return real(path, ...)
    end
  end
  h:resetOps()
  svc:ipc("pin-history", NATIVE)
  h:drain()
  T.eq(#h:storedIds(), 2, "the entry was pinned")
  T.truthy(#reads > 0, "the wrapped read calls were exercised")
  for _, path in ipairs(reads) do
    T.falsy(path:find(NATIVE, 1, true), "read call " .. path)
  end
  for _, op in ipairs(h.fileOps) do
    T.falsy(op.path:find(NATIVE, 1, true), "file op " .. op.path)
    T.falsy(op.to ~= nil and op.to:find(NATIVE, 1, true), "file op to")
  end
  T.falsy(h:file(pinsPath(h)):find(NATIVE, 1, true), "pins.json")
  T.eq(h.runs, {}, "no process is started")
  T.falsy(stored(h, svc)[1].id == NATIVE)
end)

T.test("a malformed id is rejected by the parser: no read, no notification", function()
  local h, svc = boot({})
  h:setHistory({ { id = "e1", text = "x" } })
  h:holdEntryReads(true)
  for _, bad in ipairs({ "", "../x", "a/b", "é" }) do
    svc:ipc("pin-history", bad)
  end
  svc.nc.state.set(CMD_KEY, { action = "pin-history", id = "a b", seq = 1, src = "panel" })
  svc.nc.state.set(CMD_KEY, { action = "pin-history", seq = 2, src = "panel" })
  h:drain()
  T.eq({ h:heldEntryReads(), #h.notes, #h:storedIds() }, { 0, 0, 0 })
  local rejected = 0
  for _, line in ipairs(svc.logs) do
    if line:find("rejected command pin-history", 1, true) then
      rejected += 1
    end
  end
  T.eq(rejected, 6)
end)

T.finish()
