--!nonstrict
-- The whole texts of the pinned items through the real service: copied byte for
-- byte, never in the snapshot, and at most one of them read or written in one
-- host callback. Run it through tests/run.sh, which hands the entry sources in.
local T = require("./assert")
local FakeHost = require("./fake_host")

local ENTRIES = FakeHost.args(...)

local A = "1a-00000001"
local B = "1b-00000002"
local C = "1c-00000003"
local MIB = 1048576

local function text(id, body)
  return FakeHost.textPin(id, body)
end

local function boot(list)
  local h = FakeHost.new(ENTRIES)
  h:seedPins(list)
  local svc = h:start("service")
  h:drain()
  return h, svc
end

local function textFile(h, id)
  return h.dataDir .. "/texts/" .. id .. ".txt"
end

T.test("copy: the exact bytes, whatever they are", function()
  local bodies = {
    "trailing\n\n",
    "cr\r\nlf\r\n",
    "nul \0 and \1\127",
    "  " .. string.rep("a", 293) .. "\u{1F600}\u{1F600}",
    string.rep("x", MIB - 1) .. "\n",
  }
  for _, body in ipairs(bodies) do
    local h, svc = boot({ text(A, body) })
    svc:ipc("copy", A)
    h:drain()
    T.eq({ #h.copies, h.copies[1].mime, h.copies[1].text == body, #h.notes }, { 1, "text/plain", true, 0 })
  end
end)

T.test("copy: a text file changed by hand or gone is an error, not a wrong copy", function()
  for _, body in ipairs({ "short", "" }) do
    local h, svc = boot({ text(A, "the whole text") })
    h:putFile(textFile(h, A), body)
    svc:ipc("copy", A)
    h:drain()
    T.eq({ #h.copies, h.notes[1].kind, h.notes[1].body }, { 0, "error", "notify.copy_failed" })
  end
  local h, svc = boot({ text(A, "the whole text") })
  h.nc.fs[textFile(h, A)] = nil
  svc:ipc("copy", A)
  h:drain()
  T.eq({ #h.copies, h.notes[1].body }, { 0, "notify.copy_failed" })
end)

T.test("delete: a pinned item whose file is gone goes at once, without an Undo that could not work", function()
  local h, svc = boot({ text(A, "a"), text(B, "b") })
  h.nc.fs[textFile(h, A)] = nil
  svc:ipc("delete", A)
  h:drain()
  T.eq({ h:snapshot().count, h:storedIds(), #h.notes }, { 1, { B }, 0 })
end)

T.test("pin: with every read slot taken the duplicate is still found, at the next tick", function()
  local h, svc = boot({ text(A, "a"), text(B, "b") })
  h:setHistory({ { id = "e1", text = "b" } })
  local read, refused = svc.nc.readFileAsync, 0
  svc.nc.readFileAsync = function(path, cb)
    if refused == 0 then
      refused += 1
      return false
    end
    return read(path, cb)
  end
  svc:ipc("pin-history", "e1")
  h:drain()
  T.eq({ h:storedIds(), refused }, { { A, B }, 1 })
  h:advance(1000)
  h:drain()
  T.eq({ h:storedIds(), h:storedTexts(), #h.notes }, { { B, A }, { "b", "a" }, 0 })
end)

T.test("the snapshot has the size and the summary of a text, never the text", function()
  local h = boot({ text(A, string.rep("a", 1000)) })
  T.eq(h:snapshot().pins, {
    { id = A, kind = "text", created = 1, size = 1000, preview = string.rep("a", 297) .. "\u{2026}" },
  })
end)

-- In texts/, or in trash/ after a delete.
local function isStored(path)
  return path:find("/texts/", 1, true) ~= nil or path:find("/trash/.+%.txt$") ~= nil
end

-- Counts the stored texts each callback of the service reads or writes: the
-- async reads by the callback they are delivered in, the writes from the trace.
local function watchTexts(h, svc)
  local perEvent = {}
  local function count()
    perEvent[h.eventNo] = (perEvent[h.eventNo] or 0) + 1
  end
  local read = svc.nc.readFileAsync
  svc.nc.readFileAsync = function(path, cb)
    return read(path, function(...)
      if isStored(path) then
        count()
      end
      cb(...)
    end)
  end
  local write = svc.nc.writeFile
  svc.nc.writeFile = function(path, bytes)
    if isStored(path) then
      count()
    end
    return write(path, bytes)
  end
  return function()
    local most, total = 0, 0
    for _, n in pairs(perEvent) do
      most, total = math.max(most, n), total + n
    end
    return most, total
  end
end

local function clipboard(body)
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

-- name -> { what to do, how many texts it reads or writes in all }
local SAME = string.rep("s", 400)
local OPERATIONS = {
  { "pin", function(h, svc)
    h.runner = clipboard("fresh")
    svc:ipc("pin")
  end, 1 },
  { "pin with the same summary as three others", function(h, svc)
    h.runner = clipboard(SAME .. "9")
    svc:ipc("pin")
  end, 4 },
  { "delete", function(_, svc)
    svc:ipc("delete", A)
    svc:ipc("delete", B)
  end, 0 },
  { "delete and Undo beside the same summary", function(h, svc)
    svc:ipc("delete", A)
    h:drain()
    svc:ipc("restore", A)
  end, 3 },
  { "copy", function(_, svc)
    svc:ipc("copy", A)
    svc:ipc("copy", B)
  end, 2 },
  { "search", function(_, svc)
    svc.nc.state.set("pinboard.search", { query = "s", seq = 1, src = "panel" })
  end, 3 },
  { "move and dump", function(_, svc)
    svc:ipc("move", A .. " after:" .. C)
    svc:ipc("dump")
  end, 0 },
}

for _, operation in ipairs(OPERATIONS) do
  local name, run, want = table.unpack(operation)
  T.test("one stored text per callback at most: " .. name, function()
    local h, svc = boot({ text(A, SAME .. "1"), text(B, SAME .. "2"), text(C, SAME .. "3") })
    local result = watchTexts(h, svc)
    run(h, svc)
    h:drain()
    local most, total = result()
    T.eq({ most <= 1, total }, { true, want })
  end)
end

T.test("one stored text per callback at most: a start reads none, and adopts one at a time", function()
  local h = FakeHost.new(ENTRIES)
  h:seedPins({ text(A, "a") })
  h:putFile(textFile(h, B), "b")
  h:putFile(textFile(h, C), "c")
  local svc = h:start("service")
  local result = watchTexts(h, svc)
  h:drain()
  local most, total = result()
  T.eq({ most, total, h:storedTexts() }, { 1, 2, { "c", "b", "a" } })
end)

T.finish()
