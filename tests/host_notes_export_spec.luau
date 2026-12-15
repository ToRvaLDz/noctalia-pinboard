--!nonstrict
-- Export all of the real pinboard/service.luau against the fake host: a big
-- batch is written in slices, each in its own host callback, so no callback
-- goes past the host's 25 ms budget. Run it through tests/run.sh, which hands
-- the entry sources in.
local T = require("./assert")
local FakeHost = require("./fake_host")
local Json = require("./fake_json")
local notes = require("../pinboard/lib/notes")

local BASE = FakeHost.args(...)

-- The slice size the service names (EXPORT_SLICE_CARDS).
local SLICE = 50
local EXPORT_DIR = "/home/torvaldz/Documents/Pinboard"

local function gen(n)
  return string.format("%x-%08x", 4096 + n, n)
end

-- n cards, each titled by `title(i)`.
local function many(n, title)
  local list = {}
  for i = 1, n do
    list[i] = { id = gen(i), title = title(i), body = "body " .. i, color = "green", created = 100, updated = 200 }
  end
  return list
end

local function boot(list)
  local h = FakeHost.new(BASE)
  local order = {}
  for i, c in ipairs(list) do
    h:putFile(h.dataDir .. "/notes/" .. c.id .. ".json", Json.encode(notes.encodeCard(c)))
    order[i] = c.id
  end
  h:putFile(h.dataDir .. "/notes-order.json", Json.encode(notes.encodeOrder(order)))
  h.nc.dirs[h.dataDir .. "/notes"] = true
  h.nc.dirs[h.dataDir .. "/trash"] = true
  local svc = h:start("service")
  h:drain()
  h:resetOps()
  return h, svc
end

local function logged(rt, needle)
  for _, line in ipairs(rt.logs) do
    if line:find(needle, 1, true) then
      return true
    end
  end
  return false
end

local function maxOf(list)
  local top = 0
  for _, n in ipairs(list) do
    top = math.max(top, n)
  end
  return top
end

local function sum(list)
  local total = 0
  for _, n in ipairs(list) do
    total += n
  end
  return total
end

local function titled(i)
  return "Card " .. i
end

T.test("export all writes every card across several callbacks, never more than a slice in one", function()
  local h, svc = boot(many(120, titled))
  svc:ipc("note-export-all")
  h:drain()
  T.eq(#h.nc.names(EXPORT_DIR), 120)
  T.eq(h.nc.fs[EXPORT_DIR .. "/Card 77.txt"], "Card 77\n\nbody 77")
  T.eq(h:opsPerCallback("write"), { SLICE, SLICE, 20 })
  T.eq(h:opsPerCallback("rename"), { SLICE, SLICE, 20 })
  T.eq(h.nc.names(EXPORT_DIR .. "/.Card 1.txt.tmp"), {})
end)

T.test("export all of one slice or less is one callback", function()
  for _, n in ipairs({ 1, SLICE }) do
    local h, svc = boot(many(n, titled))
    svc:ipc("note-export-all")
    h:drain()
    T.eq(#h.nc.names(EXPORT_DIR), n)
    T.eq(h:opsPerCallback("write"), { n })
  end
  local h, svc = boot(many(SLICE + 1, titled))
  svc:ipc("note-export-all")
  h:drain()
  T.eq(h:opsPerCallback("write"), { SLICE, 1 })
end)

T.test("export all ends in one notification with the full count", function()
  local h, svc = boot(many(120, titled))
  svc:ipc("note-export-all")
  h:drain()
  T.eq(#h.notes, 1)
  T.eq(h.notes[1].body, "notify.notes_exported")
  T.eq(svc.trCalls[#svc.trCalls].count, 120)
end)

T.test("export all gives equal titles unique names across slices", function()
  local h, svc = boot(many(120, function()
    return "Same"
  end))
  svc:ipc("note-export-all")
  h:drain()
  local names = h.nc.names(EXPORT_DIR)
  T.eq(#names, 120)
  T.truthy(h.nc.fs[EXPORT_DIR .. "/Same.txt"])
  T.truthy(h.nc.fs[EXPORT_DIR .. "/Same-120.txt"])
  T.eq(h:opsPerCallback("rename"), { SLICE, SLICE, 20 })
end)

T.test("export all still avoids files already in the folder in a later slice", function()
  local h, svc = boot(many(60, function()
    return "Same"
  end))
  h:putFile(EXPORT_DIR .. "/Same-55.txt", "theirs")
  svc:ipc("note-export-all")
  h:drain()
  T.eq(h.nc.fs[EXPORT_DIR .. "/Same-55.txt"], "theirs")
  T.eq(#h.nc.names(EXPORT_DIR), 61)
  T.eq(svc.trCalls[#svc.trCalls].count, 60)
end)

T.test("a command queued during the export runs after it, and the export has the cards of its start", function()
  local h, svc = boot(many(120, titled))
  svc:ipc("note-export-all")
  svc:ipc("note-delete", gen(120))
  h:drain()
  T.eq(#h.nc.names(EXPORT_DIR), 120, "the card deleted meanwhile is still in the export")
  T.truthy(h.nc.fs[EXPORT_DIR .. "/Card 120.txt"])
  T.truthy(h.nc.fs[h.dataDir .. "/trash/note-" .. gen(120) .. ".json"], "the delete ran")
  local lastExport, trashed = 0, nil
  for i, op in ipairs(h.fileOps) do
    if op.op == "rename" and op.to:find(EXPORT_DIR, 1, true) == 1 then
      lastExport = i
    elseif op.op == "rename" and op.to:find("/trash/", 1, true) then
      trashed = trashed or i
    end
  end
  T.truthy(trashed ~= nil and trashed > lastExport, "the delete's rename came after the last export rename")
end)

T.test("a job that expires mid-export ends there: the late continuation writes nothing", function()
  local h, svc = boot(many(120, titled))
  local write = h.nc.writeFile
  local jumped = false
  h.nc.writeFile = function(path, contents)
    if not jumped and path:find(EXPORT_DIR, 1, true) == 1 then
      jumped = true
      h.nc.time += 61000 -- the first slice took longer than the watchdog allows
    end
    return write(path, contents)
  end
  svc:ipc("note-export-all")
  svc:_runOne() -- the command asks for the job's callback
  svc:tick() -- the watchdog tick queues behind the first slice
  h:drain()
  T.truthy(logged(svc, "job expired"))
  T.eq(sum(h:opsPerCallback("write")), SLICE)
  T.eq(#h.notes, 1)
  T.eq(h.notes[1].body, "notify.operation_failed")
  -- the queue moved on: the next export runs whole
  h.nc.writeFile = write
  svc:ipc("note-export-all")
  h:drain()
  T.eq(maxOf(h:opsPerCallback("write")), SLICE)
  T.eq(svc.trCalls[#svc.trCalls].count, 120)
end)

T.test("a failed file in a sliced export is reported once next to the ones that worked", function()
  local h, svc = boot(many(120, titled))
  h.nc.failOn("write", ".Card 100.txt.tmp")
  svc:ipc("note-export-all")
  h:drain()
  T.eq(#h.nc.names(EXPORT_DIR), 119)
  T.eq(#h.notes, 2)
  T.eq(h.notes[1].body, "notify.notes_exported")
  for i = #svc.trCalls, 1, -1 do
    if svc.trCalls[i].plural then
      T.eq(svc.trCalls[i].count, 119)
      break
    end
  end
  T.eq(h.notes[2].body, "notify.notes_export_failed")
end)

T.test("a continuation the mailbox dropped is picked up by the next update tick", function()
  local h, svc = boot(many(120, titled))
  svc:ipc("note-export-all")
  svc:_runOne() -- the command asks for the job's callback
  svc:_runOne() -- the job starts, writes its first slice and asks for the second
  T.eq(sum(h:opsPerCallback("write")), SLICE)
  svc.mailbox = {} -- the host drops the watcher event of a full mailbox
  h:drain()
  T.eq(#h.nc.names(EXPORT_DIR), SLICE, "nothing moves without the event")
  svc:tick()
  h:drain()
  T.eq(#h.nc.names(EXPORT_DIR), 120)
  T.eq(#h.notes, 1)
  T.eq(maxOf(h:opsPerCallback("write")), SLICE)
end)

T.test("export all after export all: a slice never shares a callback with the end of the job before", function()
  local h, svc = boot(many(120, titled))
  svc:ipc("note-export-all")
  svc:ipc("note-export-all")
  h:drain()
  T.eq(h:opsPerCallback("write"), { SLICE, SLICE, 20, SLICE, SLICE, 20 })
  T.eq(h:opsPerCallback("rename"), { SLICE, SLICE, 20, SLICE, SLICE, 20 })
  T.eq(#h.nc.names(EXPORT_DIR), 240)
  T.eq(#h.notes, 2)
end)

T.test("a tick that ends a hung job does not run the next export's first slice beside its second", function()
  local h, svc = boot(many(120, titled))
  svc:ipc("note-export-all")
  svc:ipc("note-export-all")
  svc:_runOne() -- the first command asks for the job's callback
  svc:_runOne() -- its other command is queued behind it
  h.nc.time += 61000 -- the first job hangs past the watchdog
  svc:tick()
  h:drain()
  T.eq(maxOf(h:opsPerCallback("write")), SLICE)
end)

T.finish()
