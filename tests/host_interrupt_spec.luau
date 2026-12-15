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

T.finish()
