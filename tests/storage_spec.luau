--!nonstrict
local T = require("./assert")
local fakeNc = require("./fake_nc")
local pins = require("../pinboard/lib/pins")
local Queue = require("../pinboard/lib/queue")
local Storage = require("../pinboard/lib/storage")
local storageLoad = require("../pinboard/lib/storage_load")
local clip = require("../pinboard/lib/clipboard")
local view = require("../pinboard/lib/view")

local D = "/d"
local A = "19b1bebd900-0000000a"
local B = "19b1bebd901-0000000b"
local C = "19b1bebd902-0000000c"
local SHA = string.rep("ab", 32)

-- The record of a short text whose summary is the text itself.
local function text(id, s)
  return { id = id, kind = "text", size = #s, preview = s, created = 1 }
end

local function image(id, ext)
  return {
    id = id,
    kind = "image",
    file = "images/" .. id .. "." .. ext,
    mime = pins.EXT_MIME[ext],
    size = 3,
    sha256 = SHA,
    created = 2,
  }
end

local function putText(nc, pin)
  nc.fs[D .. "/texts/" .. pin.id .. ".txt"] = pin.preview
end

-- A fresh fake host plus a storage over it; `store` is the pins.json content
-- of a previous run (a pin list, whose text files are written too, or a raw
-- string) or nil.
local function setup(store)
  local nc = fakeNc.new()
  nc.dirs[D] = true
  nc.dirs[D .. "/images"] = true
  nc.dirs[D .. "/trash"] = true
  if type(store) == "table" then
    nc.fs[D .. "/pins.json"] = nc.json.encode(pins.encode(store))
    for _, pin in ipairs(store) do
      if pin.kind == "text" then
        putText(nc, pin)
      end
    end
  elseif type(store) == "string" then
    nc.fs[D .. "/pins.json"] = store
  end
  local st = Storage.new({ nc = nc, pins = pins, dir = D, nowMs = nc.nowMs, log = nc.log, notify = nc.notify, later = nc.later, clip = clip, summary = view.summaryPreview, loader = storageLoad })
  return nc, st
end

-- A job context that is always alive, for the calls that answer in a callback.
local CTX = {
  guard = function(fn)
    return fn
  end,
}

-- restorePin, run to its answer: nc.later runs everything before it returns.
local function restore(st, id)
  local outcome
  st:restorePin(CTX, id, function(result)
    outcome = result
  end)
  return outcome
end

-- Marks a store as loaded for tests that exercise save/commit without a load.
local function ready(st)
  st.loaded = true
  return st
end

local function stored(nc)
  local data = nc.json.decode(nc.fs[D .. "/pins.json"])
  return pins.decode(data)
end

local function ids(list)
  local out = {}
  for i, pin in ipairs(list) do
    out[i] = pin.id
  end
  return out
end

T.test("save writes pins.json atomically through a tmp file", function()
  local nc, st = setup()
  ready(st)
  T.truthy(st:save({ text(A, "a") }))
  T.eq(ids(stored(nc)), { A })
  T.eq(nc.fs[D .. "/pins.json.tmp"], nil)
end)

T.test("save leaves pins.json untouched when the tmp write fails", function()
  local nc, st = setup({ text(A, "a") })
  ready(st)
  local before = nc.fs[D .. "/pins.json"]
  nc.failOn("write", "pins.json.tmp")
  T.falsy(st:save({ text(B, "b") }))
  T.eq(nc.fs[D .. "/pins.json"], before)
end)

T.test("save removes the tmp file and keeps pins.json when the rename fails", function()
  local nc, st = setup({ text(A, "a") })
  ready(st)
  local before = nc.fs[D .. "/pins.json"]
  nc.failOn("rename", "pins.json.tmp")
  T.falsy(st:save({ text(B, "b") }))
  T.eq(nc.fs[D .. "/pins.json"], before)
  T.eq(nc.fs[D .. "/pins.json.tmp"], nil)
end)

T.test("commit replaces memory only after a successful save", function()
  local nc, st = setup()
  ready(st)
  local list = { text(A, "a") }
  T.truthy(st:commit(list))
  T.eq(ids(st.list), { A })
  nc.failOn("write", "pins.json.tmp")
  T.falsy(st:commit({ text(B, "b") }))
  T.eq(ids(st.list), { A })
  T.eq(nc.notes[#nc.notes], { key = "notify.save_failed", subst = nil, err = true })
  T.eq(ids(stored(nc)), { A })
end)

-- Runs the startup job through a real queue so guards and ctx behave as live.
local function runLoad(st, nc)
  local q = Queue.new({ now = nc.nowMs, log = nc.log, later = nc.later, maxJobMs = 60000 })
  local finished = false
  q:push(function(ctx)
    st:load(ctx, function()
      finished = true
      ctx.done()
    end)
  end)
  return finished
end

local function put(nc, rel, bytes)
  nc.fs[D .. "/" .. rel] = bytes or "x"
end

T.test("load of a missing pins.json gives an empty list and writes nothing", function()
  local nc, st = setup()
  T.truthy(runLoad(st, nc))
  T.eq(st.list, {})
  T.eq(nc.fs[D .. "/pins.json"], nil)
  T.eq(nc.notes, {})
end)

T.test("load restores the saved order", function()
  local nc, st = setup({ text(A, "a"), text(B, "b") })
  T.truthy(runLoad(st, nc))
  T.eq(ids(st.list), { A, B })
end)

T.test("load drops image pins whose file is gone and saves the reduced list", function()
  local img = image(B, "png")
  local nc, st = setup({ text(A, "a"), img, image(C, "jpg") })
  put(nc, "images/" .. C .. ".jpg")
  T.truthy(runLoad(st, nc))
  T.eq(ids(st.list), { A, C })
  T.eq(ids(stored(nc)), { A, C })
end)

T.test("load removes orphans, .incoming files and trash junk, keeping referenced images", function()
  local nc, st = setup({ image(B, "png") })
  put(nc, "images/" .. B .. ".png")
  put(nc, "images/orphan.png")
  put(nc, "images/.incoming-x")
  put(nc, "images/.incoming-x.txt")
  put(nc, "trash/junk")
  T.truthy(runLoad(st, nc))
  T.eq(nc.names(D .. "/images"), { B .. ".png" })
  T.eq(nc.names(D .. "/trash"), {})
  T.eq(st.trashIds, {})
end)

T.test("load never purges trash/note-* files: they belong to the NoteCard store", function()
  local nc, st = setup({ text(A, "a") })
  put(nc, "trash/note-" .. B .. ".json", "{}")
  put(nc, "trash/note-" .. C .. ".json", "{}")
  put(nc, "trash/junk")
  T.truthy(runLoad(st, nc))
  T.eq(nc.names(D .. "/trash"), { "note-" .. B .. ".json", "note-" .. C .. ".json" })
end)

T.test("a damaged load keeps trash/note-* files too", function()
  local nc, st = setup("{")
  put(nc, "trash/note-" .. B .. ".json", "{}")
  runLoad(st, nc)
  T.eq(nc.names(D .. "/trash"), { "note-" .. B .. ".json" })
end)

T.test("load clears trashIds", function()
  local nc, st = setup()
  st.trashIds[A] = true
  T.truthy(runLoad(st, nc))
  T.eq(st.trashIds, {})
end)

T.test("an unreadable pins.json blocks the store and is never overwritten", function()
  local nc, st = setup({ text(A, "a") })
  local before = nc.fs[D .. "/pins.json"]
  put(nc, "images/orphan.png")
  nc.failOn("read", "pins.json")
  T.truthy(runLoad(st, nc))
  T.eq(nc.notes[1].key, "notify.store_unreadable")
  T.truthy(nc.fs[D .. "/images/orphan.png"])
  T.falsy(st:commit({ text(B, "b") }))
  T.eq(nc.fs[D .. "/pins.json"], before)
end)

T.test("a data dir that cannot be created reports the unreadable notice", function()
  local nc, st = setup()
  nc.failOn("mkdir", "/images")
  runLoad(st, nc)
  T.eq(nc.notes[1].key, "notify.store_unreadable")
end)

T.test("a failing images listing skips reconcile and orphan removal", function()
  local nc, st = setup({ image(B, "png") })
  put(nc, "images/orphan.png")
  nc.failOn("list", "/images")
  T.truthy(runLoad(st, nc))
  T.eq(ids(st.list), { B })
  T.truthy(nc.fs[D .. "/images/orphan.png"])
end)

T.test("a save failure after reconcile keeps memory reduced, and the next change writes it", function()
  local nc, st = setup({ text(A, "a"), image(B, "png") })
  local before = nc.fs[D .. "/pins.json"]
  nc.failOn("write", "pins.json.tmp")
  T.truthy(runLoad(st, nc))
  T.eq(ids(st.list), { A })
  T.eq(nc.fs[D .. "/pins.json"], before)
  nc.clearFailures()
  T.truthy(st:commit(st.list))
  T.eq(ids(stored(nc)), { A })
end)

-- A load that never completes must leave the store refusing every save.
local function pinsJsonRefusedAfter(nc, st)
  local before = nc.fs[D .. "/pins.json"]
  T.falsy(st:commit({ text(C, "new") }))
  T.eq(nc.fs[D .. "/pins.json"], before)
  T.eq(nc.notes[#nc.notes], { key = "notify.save_failed", subst = nil, err = true })
  st.list = { text(A, "a") } -- as if a pin were in memory
  T.eq(st:deletePin(A), "failed")
  T.eq(nc.fs[D .. "/pins.json"], before)
end

T.test("a save before any load is refused", function()
  local nc, st = setup({ text(A, "a") })
  T.falsy(st.loaded)
  pinsJsonRefusedAfter(nc, st)
end)

T.test("a load whose callback errors leaves the store refusing saves", function()
  local nc, st = setup({ text(A, "a") })
  nc.json.decode = function()
    error("boom")
  end
  T.falsy(runLoad(st, nc))
  T.falsy(st.loaded)
  pinsJsonRefusedAfter(nc, st)
end)

T.test("a load that expires leaves the store refusing saves, even after a late callback", function()
  local nc, st = setup({ text(A, "a") })
  local late
  nc.readFileAsync = function(_, cb)
    late = cb
    return true
  end
  local q = Queue.new({ now = nc.nowMs, log = nc.log, later = nc.later, maxJobMs = 60000 })
  q:push(function(ctx)
    st:load(ctx, function()
      ctx.done()
    end)
  end)
  nc.time += 60001
  q:expire()
  late(nc.fs[D .. "/pins.json"], nil)
  T.falsy(st.loaded)
  pinsJsonRefusedAfter(nc, st)
end)

T.test("a completed load enables saves, also for a missing or corrupt pins.json", function()
  for _, store in ipairs({ { text(A, "a") }, "{" }) do
    local nc, st = setup(store)
    runLoad(st, nc)
    T.truthy(st.loaded)
    T.truthy(st:commit({ text(C, "c") }))
  end
  local nc, st = setup()
  runLoad(st, nc)
  T.truthy(st.loaded)
  T.truthy(st:commit({ text(C, "c") }))
end)

T.test("an unreadable pins.json leaves loaded false", function()
  local nc, st = setup({ text(A, "a") })
  nc.failOn("read", "pins.json")
  runLoad(st, nc)
  T.falsy(st.loaded)
end)

local BACKUP = D .. "/pins.json.corrupt-1765700000000"

-- pins.json holding one valid text pin and one image record whose file escapes.
local function partlyInvalid(nc)
  local bad = image(B, "png")
  bad.file = "../../x.png"
  putText(nc, text(A, "ok"))
  return nc.json.encode({ version = 2, pins = { text(A, "ok"), bad } })
end

T.test("a fully corrupt store is copied, kept in place and loaded empty", function()
  local nc, st = setup("{")
  put(nc, "images/orphan.png")
  T.truthy(runLoad(st, nc))
  T.eq(nc.fs[BACKUP], "{")
  T.eq(nc.fs[D .. "/pins.json"], "{")
  T.eq({ st.list, st.skipOrphans }, { {}, true })
  T.eq(nc.notes[1].key, "notify.store_corrupt_recovered")
  T.truthy(nc.fs[D .. "/recovered/orphan.png"])
  T.truthy(st:commit({ text(A, "x") }))
  T.eq(ids(stored(nc)), { A })
end)

T.test("a wrong version is treated as fully corrupt", function()
  local raw = '{"version":3,"pins":[]}'
  local nc, st = setup(raw)
  T.truthy(runLoad(st, nc))
  T.eq({ nc.fs[BACKUP], nc.fs[D .. "/pins.json"], #st.list }, { raw, raw, 0 })
end)

T.test("a partly invalid store keeps a backup, saves the valid part and skips orphans", function()
  local nc, st = setup()
  local raw = partlyInvalid(nc)
  put(nc, "pins.json", raw)
  put(nc, "images/" .. B .. ".png", "rejected record image")
  T.truthy(runLoad(st, nc))
  T.eq(nc.fs[BACKUP], raw)
  T.eq(ids(stored(nc)), { A })
  T.eq({ ids(st.list), st.skipOrphans }, { { A }, true })
  T.eq({ nc.names(D .. "/images"), nc.fs[D .. "/recovered/" .. B .. ".png"] }, { {}, "rejected record image" })
end)

T.test("a partly invalid store whose save fails leaves pins.json byte-identical", function()
  local nc, st = setup()
  local raw = partlyInvalid(nc)
  put(nc, "pins.json", raw)
  nc.failOn("write", "pins.json.tmp")
  T.truthy(runLoad(st, nc))
  T.eq(nc.fs[D .. "/pins.json"], raw)
  T.eq({ ids(st.list), st.skipOrphans }, { { A }, true })
  -- a restart finds the original again and repeats the same policy
  local again = Storage.new({ nc = nc, pins = pins, dir = D, nowMs = nc.nowMs, log = nc.log, notify = nc.notify, later = nc.later, clip = clip, summary = view.summaryPreview, loader = storageLoad })
  T.truthy(runLoad(again, nc))
  T.eq(ids(again.list), { A })
end)

T.test("a failing backup copy holds back saves until it can be written", function()
  local nc, st = setup()
  local raw = partlyInvalid(nc)
  put(nc, "pins.json", raw)
  nc.failOn("write", "corrupt")
  T.truthy(runLoad(st, nc))
  T.eq(nc.fs[D .. "/pins.json"], raw)
  T.eq({ ids(st.list), st.skipOrphans, #st.pendingBackups }, { { A }, true, 1 })
  -- the backup still fails: nothing is saved and memory stays as it was
  T.falsy(st:commit({ text(C, "c") }))
  T.eq(ids(st.list), { A })
  T.eq(nc.fs[D .. "/pins.json"], raw)
  T.eq(nc.notes[#nc.notes].key, "notify.save_failed")
  -- once the backup can be written it goes first, then the save
  nc.clearFailures()
  T.truthy(st:commit({ text(C, "c") }))
  T.eq(nc.fs[BACKUP], raw)
  T.eq(ids(stored(nc)), { C })
  T.eq(#st.pendingBackups, 0)
end)

local function trashNames(nc)
  return nc.names(D .. "/trash")
end

T.test("deleting a text pin stages its file and commits pins.json", function()
  local nc, st = setup({ text(A, "a"), text(B, "b") })
  runLoad(st, nc)
  T.eq(st:deletePin(A), "deleted")
  T.eq({ ids(st.list), ids(stored(nc)), trashNames(nc), st.trashIds }, { { B }, { B }, { A .. ".txt" }, { [A] = true } })
  T.eq({ nc.names(D .. "/texts"), nc.fs[D .. "/trash/" .. A .. ".txt"] }, { { B .. ".txt" }, "a" })
end)

T.test("deleting an image pin also stages its file in trash/", function()
  local nc, st = setup({ image(B, "png"), text(A, "a") })
  put(nc, "images/" .. B .. ".png", "img")
  runLoad(st, nc)
  T.eq(st:deletePin(B), "deleted")
  T.eq(trashNames(nc), { B .. ".png" })
  T.eq(nc.names(D .. "/images"), {})
  T.eq(nc.fs[D .. "/trash/" .. B .. ".png"], "img")
  T.eq(ids(stored(nc)), { A })
end)

T.test("a deleted id stays taken so it cannot be reused", function()
  local nc, st = setup({ text(A, "a") })
  runLoad(st, nc)
  st:deletePin(A)
  T.truthy(pins.takenSet(st.list, st.trashIds)[A])
end)

T.test("a delete records the pin for a restore and keeps its slot in the order", function()
  local nc, st = setup({ text(A, "a"), text(B, "b"), text(C, "c") })
  runLoad(st, nc)
  T.eq(st:deletePin(B), "deleted")
  T.eq(st.trashed, { [B] = { pin = text(B, "b") } })
  T.eq({ ids(st.list), ids(st.order) }, { { A, C }, { A, B, C } })
  T.eq(ids(stored(nc)), { A, C }, "pins.json never holds the deleted pin")
end)

T.test("a failed or unknown delete records nothing", function()
  local nc, st = setup({ text(A, "a") })
  runLoad(st, nc)
  nc.failOn("write", "pins.json.tmp")
  T.eq(st:deletePin(A), "failed")
  T.eq(st:deletePin(C), "missing")
  T.eq(st.trashed, {})
end)

T.test("the delete records do not survive a load", function()
  local nc, st = setup({ text(A, "a") })
  runLoad(st, nc)
  st:deletePin(A)
  runLoad(st, nc)
  T.eq(st.trashed, {})
end)

T.test("restorePin of an unknown id reports missing and changes nothing", function()
  local nc, st = setup({ text(A, "a") })
  runLoad(st, nc)
  T.eq(restore(st, B), "missing")
  T.eq({ ids(st.list), trashNames(nc) }, { { A }, {} })
end)

T.test("restorePin puts a text pin back in its old slot", function()
  local nc, st = setup({ text(A, "a"), text(B, "b"), text(C, "c") })
  runLoad(st, nc)
  st:deletePin(B)
  T.eq(restore(st, B), "restored")
  T.eq({ ids(st.list), ids(stored(nc)) }, { { A, B, C }, { A, B, C } })
  T.eq({ trashNames(nc), st.trashIds, st.trashed }, { {}, {}, {} })
end)

T.test("restorePin moves an image back into images/", function()
  local nc, st = setup({ text(A, "a"), image(B, "png") })
  put(nc, "images/" .. B .. ".png", "img")
  runLoad(st, nc)
  st:deletePin(B)
  T.eq(restore(st, B), "restored")
  T.eq({ ids(st.list), nc.names(D .. "/images"), trashNames(nc) }, { { A, B }, { B .. ".png" }, {} })
  T.eq(nc.fs[D .. "/images/" .. B .. ".png"], "img")
  T.eq(ids(stored(nc)), { A, B })
end)

T.test("restorePin of the last pin after the one before it went lands at the end", function()
  local nc, st = setup({ text(A, "a"), text(B, "b"), text(C, "c") })
  runLoad(st, nc)
  st:deletePin(C)
  st:deletePin(A)
  T.eq(restore(st, C), "restored")
  T.eq(ids(st.list), { B, C })
end)

T.test("a restored id can be deleted and restored again", function()
  local nc, st = setup({ text(A, "a"), text(B, "b") })
  runLoad(st, nc)
  st:deletePin(A)
  restore(st, A)
  T.eq(st:deletePin(A), "deleted")
  T.eq(restore(st, A), "restored")
  T.eq(ids(st.list), { A, B })
  T.eq(restore(st, A), "missing")
end)

-- Undo order -------------------------------------------------------------
-- A restore puts the pin back between the pins it sat between, whatever
-- happened to the list since: the deleted pin keeps its slot in an order that
-- also holds the deleted ones (st.order), while st.list and pins.json only
-- ever hold the visible pins.

local D4 = "19b1bebd903-0000000d"
local N = "19b1bebd904-0000000e"

local function four()
  return { text(A, "a"), text(B, "b"), text(C, "c"), text(D4, "d") }
end

T.test("deleting two pins and undoing them in the same order restores the original order", function()
  local nc, st = setup(four())
  runLoad(st, nc)
  T.eq(st:deletePin(B), "deleted")
  T.eq(st:deletePin(C), "deleted")
  T.eq(restore(st, B), "restored")
  T.eq(ids(st.list), { A, B, D4 })
  T.eq(restore(st, C), "restored")
  T.eq({ ids(st.list), ids(stored(nc)), ids(st.order) }, { { A, B, C, D4 }, { A, B, C, D4 }, { A, B, C, D4 } })
end)

-- The pins of `base` that are not in `gone`, in the order of `base`.
local function without(base, gone)
  local out = {}
  for _, id in ipairs(base) do
    if not gone[id] then
      table.insert(out, id)
    end
  end
  return out
end

-- Every sequence of `depth` steps: each step deletes or undoes one of the four
-- pins (whichever it is not now), so 4^depth sequences. After every step the
-- list and pins.json must be the original order minus the deleted pins.
T.test("every order of deleting and undoing four pins keeps the original relative order", function()
  local base = { A, B, C, D4 }
  local depth = 6
  local function replay(steps)
    local nc, st = setup(four())
    runLoad(st, nc)
    local gone, trail = {}, {}
    for _, id in ipairs(steps) do
      local outcome
      if gone[id] then
        outcome = restore(st, id)
        gone[id] = nil
      else
        outcome = st:deletePin(id)
        gone[id] = true
      end
      table.insert(trail, id)
      local want = without(base, gone)
      local label = table.concat(trail, ">")
      T.eq(outcome == "restored" or outcome == "deleted", true, "step outcome after " .. label)
      T.eq(ids(st.list), want, "list after " .. label)
      T.eq(ids(stored(nc)), want, "pins.json after " .. label)
    end
  end
  local function walk(steps)
    if #steps == depth then
      return replay(steps)
    end
    for _, id in ipairs(base) do
      local nextSteps = table.clone(steps)
      table.insert(nextSteps, id)
      walk(nextSteps)
    end
  end
  walk({})
end)

-- Every interleaving in which each of the four pins is deleted once and then
-- undone once (the undo after its own delete): 8!/2^4 = 2520 sequences, the
-- ones the depth-limited walk above cannot reach.
T.test("every interleaving of four deletes with their undos keeps the original relative order", function()
  local base = { A, B, C, D4 }
  local function replay(steps)
    local nc, st = setup(four())
    runLoad(st, nc)
    local gone, trail = {}, {}
    for _, id in ipairs(steps) do
      if gone[id] then
        T.eq(restore(st, id), "restored")
        gone[id] = nil
      else
        T.eq(st:deletePin(id), "deleted")
        gone[id] = true
      end
      table.insert(trail, id)
      local want = without(base, gone)
      local label = table.concat(trail, ">")
      T.eq(ids(st.list), want, "list after " .. label)
      T.eq(ids(stored(nc)), want, "pins.json after " .. label)
    end
  end
  -- seen: id -> how many times it appears so far (1 = deleted, 2 = undone)
  local function walk(steps, seen)
    if #steps == 8 then
      return replay(steps)
    end
    for _, id in ipairs(base) do
      if (seen[id] or 0) < 2 then
        local nextSteps = table.clone(steps)
        table.insert(nextSteps, id)
        local nextSeen = table.clone(seen)
        nextSeen[id] = (seen[id] or 0) + 1
        walk(nextSteps, nextSeen)
      end
    end
  end
  walk({}, {})
end)

T.test("a pin added between a delete and its undo does not move the restored pin", function()
  local nc, st = setup(four())
  runLoad(st, nc)
  st:deletePin(B)
  T.truthy(st:commit(pins.prepend(st.list, text(N, "n"))))
  T.eq(restore(st, B), "restored")
  T.eq(ids(st.list), { N, A, B, C, D4 })
  T.eq(ids(stored(nc)), { N, A, B, C, D4 })
end)

T.test("a pin moved to the top between a delete and its undo leaves the others in place", function()
  local nc, st = setup(four())
  runLoad(st, nc)
  st:deletePin(B)
  T.truthy(st:commit(pins.moveToTop(st.list, 3)))
  T.eq(ids(st.list), { D4, A, C })
  T.eq(restore(st, B), "restored")
  T.eq(ids(st.list), { D4, A, B, C })
end)

T.test("a restored pin follows the pin it was behind when that one is moved", function()
  local nc, st = setup(four())
  runLoad(st, nc)
  st:deletePin(B)
  local moved = pins.move(st.list, D4, A, "before")
  T.truthy(st:commit(moved))
  T.eq(ids(st.list), { D4, A, C })
  T.eq(restore(st, B), "restored")
  T.eq(ids(st.list), { D4, A, B, C })
  st:deletePin(B)
  T.truthy(st:commit(pins.move(st.list, A, D4, "after")))
  T.eq(ids(st.list), { D4, A, C }, "A was already behind D4")
  T.truthy(st:commit(pins.move(st.list, A, C, "after")))
  T.eq(restore(st, B), "restored")
  T.eq(ids(st.list), { D4, C, A, B }, "the deleted pin stayed behind A")
end)

T.test("a deleted first pin comes back first even after a new pin was added", function()
  local nc, st = setup(four())
  runLoad(st, nc)
  st:deletePin(A)
  T.truthy(st:commit(pins.prepend(st.list, text(N, "n"))))
  T.eq(restore(st, A), "restored")
  T.eq(ids(st.list), { N, A, B, C, D4 })
end)

T.test("a deleted last pin comes back last, and all of them can be deleted and undone", function()
  local nc, st = setup(four())
  runLoad(st, nc)
  for _, id in ipairs({ D4, A, C, B }) do
    st:deletePin(id)
  end
  T.eq({ ids(st.list), ids(stored(nc)), ids(st.order) }, { {}, {}, { A, B, C, D4 } })
  T.truthy(st:commit(pins.prepend(st.list, text(N, "n"))))
  for _, id in ipairs({ C, D4, B, A }) do
    T.eq(restore(st, id), "restored")
  end
  T.eq(ids(st.list), { N, A, B, C, D4 })
end)

T.test("a failed save between a delete and its undo leaves the order as it was", function()
  local nc, st = setup(four())
  runLoad(st, nc)
  st:deletePin(B)
  nc.failOn("write", "pins.json.tmp")
  T.falsy(st:commit(pins.prepend(st.list, text(N, "n"))))
  T.eq(st:deletePin(C), "failed")
  nc.clearFailures()
  T.eq({ ids(st.list), ids(st.order) }, { { A, C, D4 }, { A, B, C, D4 } })
  T.eq(restore(st, B), "restored")
  T.eq({ ids(st.list), ids(stored(nc)) }, { { A, B, C, D4 }, { A, B, C, D4 } })
end)

T.test("a failed restore keeps the deleted pin's slot for the retry", function()
  local nc, st = setup(four())
  runLoad(st, nc)
  st:deletePin(B)
  st:deletePin(C)
  nc.failOn("write", "pins.json.tmp")
  T.eq(restore(st, C), "failed")
  nc.clearFailures()
  T.eq({ ids(st.list), ids(st.order) }, { { A, D4 }, { A, B, C, D4 } })
  T.eq(restore(st, C), "restored")
  T.eq(restore(st, B), "restored")
  T.eq(ids(st.list), { A, B, C, D4 })
end)

T.test("a restore that finds the text pinned again drops the slot of the deleted pin", function()
  local nc, st = setup(four())
  runLoad(st, nc)
  st:deletePin(B)
  putText(nc, text(N, "b"))
  st:commit(pins.prepend(st.list, text(N, "b")))
  T.eq(restore(st, B), "duplicate")
  T.eq(ids(st.order), { N, A, C, D4 })
  st:deletePin(C)
  T.eq(restore(st, C), "restored")
  T.eq(ids(st.list), { N, A, C, D4 })
end)

T.test("the order is rebuilt from the file at a load, with no deleted pin in it", function()
  local nc, st = setup(four())
  runLoad(st, nc)
  st:deletePin(B)
  runLoad(st, nc)
  T.eq({ ids(st.list), ids(st.order) }, { { A, C, D4 }, { A, C, D4 } })
end)

T.test("restorePin discards the entry when the same text was pinned again", function()
  local nc, st = setup({ text(A, "a"), text(B, "b") })
  runLoad(st, nc)
  st:deletePin(B)
  putText(nc, text(C, "b"))
  st:commit(pins.prepend(st.list, text(C, "b")))
  T.eq(restore(st, B), "duplicate")
  T.eq({ ids(st.list), ids(stored(nc)) }, { { C, A }, { C, A } })
  T.eq({ trashNames(nc), st.trashIds, st.trashed }, { {}, {}, {} })
  T.eq(restore(st, B), "missing")
end)

T.test("restorePin discards a deleted image whose sha was pinned again", function()
  local nc, st = setup({ image(B, "png") })
  put(nc, "images/" .. B .. ".png", "img")
  runLoad(st, nc)
  st:deletePin(B)
  local again = image(C, "png")
  put(nc, "images/" .. C .. ".png", "img")
  st:commit({ again })
  T.eq(restore(st, B), "duplicate")
  T.eq({ ids(st.list), nc.names(D .. "/images"), trashNames(nc) }, { { C }, { C .. ".png" }, {} })
  T.eq({ st.trashIds, st.trashed }, { {}, {} })
end)

T.test("a duplicate found after an Undo and its rollback failed leaves no file to adopt", function()
  for _, pin in ipairs({ text(B, "b"), image(B, "png") }) do
    local rel = pins.payload(pin).rel
    local nc, st = setup({ text(A, "a"), pin })
    put(nc, rel, "b")
    runLoad(st, nc)
    st:deletePin(B)
    nc.failOn("write", "pins.json.tmp")
    nc.failOn("rename", "trash/", 1) -- the file goes back, the rollback does not
    T.eq(restore(st, B), "failed")
    T.eq(nc.fs[D .. "/" .. rel], "b")
    nc.clearFailures()
    local again = table.clone(pin)
    again.id = C
    if pin.kind == "image" then
      again.file = "images/" .. C .. ".png"
    end
    put(nc, pins.payload(again).rel, "b")
    T.truthy(st:commit(pins.prepend(st.list, again)))
    T.eq(restore(st, B), "duplicate")
    T.eq({ nc.fs[D .. "/" .. rel], nc.fs[D .. "/" .. pins.payload(again).rel], trashNames(nc) }, { nil, "b", {} })
    runLoad(st, nc)
    T.eq(ids(st.list), { C, A })
  end
end)

T.test("restorePin still discards when the staged files cannot be removed", function()
  local nc, st = setup({ text(A, "a") })
  runLoad(st, nc)
  st:deletePin(A)
  putText(nc, text(C, "a"))
  st:commit({ text(C, "a") })
  nc.failOn("remove", "trash/")
  T.eq(restore(st, A), "duplicate")
  T.eq({ st.trashIds, st.trashed }, { {}, {} })
end)

T.test("restorePin fails and keeps the entry when the image cannot move back", function()
  local nc, st = setup({ text(A, "a"), image(B, "png") })
  put(nc, "images/" .. B .. ".png", "img")
  runLoad(st, nc)
  st:deletePin(B)
  nc.failOn("rename", "images/")
  T.eq(restore(st, B), "failed")
  T.eq(nc.notes[#nc.notes], { key = "notify.restore_failed", subst = nil, err = true })
  T.eq({ ids(st.list), ids(stored(nc)) }, { { A }, { A } })
  T.eq({ trashNames(nc), st.trashIds, st.trashed[B] ~= nil }, { { B .. ".png" }, { [B] = true }, true })
  nc.clearFailures()
  T.eq(restore(st, B), "restored")
  T.eq(ids(st.list), { A, B })
end)

T.test("restorePin rolls the image back to trash/ when the save fails", function()
  local nc, st = setup({ text(A, "a"), image(B, "png") })
  put(nc, "images/" .. B .. ".png", "img")
  runLoad(st, nc)
  st:deletePin(B)
  nc.failOn("write", "pins.json.tmp")
  T.eq(restore(st, B), "failed")
  T.eq(nc.notes[#nc.notes], { key = "notify.restore_failed", subst = nil, err = true })
  T.eq({ ids(st.list), nc.names(D .. "/images"), trashNames(nc) }, { { A }, {}, { B .. ".png" } })
  T.eq({ st.trashIds, st.trashed[B] ~= nil }, { { [B] = true }, true })
  nc.clearFailures()
  T.eq(restore(st, B), "restored")
  T.eq({ ids(st.list), nc.names(D .. "/images") }, { { A, B }, { B .. ".png" } })
end)

T.test("restorePin keeps a text entry when the save fails", function()
  local nc, st = setup({ text(A, "a"), text(B, "b") })
  runLoad(st, nc)
  st:deletePin(A)
  nc.failOn("write", "pins.json.tmp")
  T.eq(restore(st, A), "failed")
  T.eq(nc.notes[#nc.notes].key, "notify.restore_failed")
  T.eq({ ids(st.list), trashNames(nc), st.trashed[A] ~= nil }, { { B }, { A .. ".txt" }, true })
end)

T.test("restorePin logs a rollback that cannot move the image back and retries safely", function()
  local nc, st = setup({ image(B, "png") })
  put(nc, "images/" .. B .. ".png", "img")
  runLoad(st, nc)
  st:deletePin(B)
  nc.failOn("write", "pins.json.tmp")
  nc.failOn("rename", "trash/" .. B .. ".png", 1) -- the move back works, the rollback does not
  T.eq(restore(st, B), "failed")
  T.truthy(nc.fs[D .. "/images/" .. B .. ".png"])
  T.truthy(nc.logs[#nc.logs]:find(B, 1, true))
  T.eq(st.trashed[B] ~= nil, true)
  -- the image is already in images/: the retry must not need the rename
  nc.clearFailures()
  T.eq(restore(st, B), "restored")
  T.eq({ ids(st.list), nc.names(D .. "/images"), trashNames(nc) }, { { B }, { B .. ".png" }, {} })
end)

T.test("deleting an unknown id reports missing and changes nothing", function()
  local nc, st = setup({ text(A, "a") })
  runLoad(st, nc)
  T.eq(st:deletePin(C), "missing")
  T.eq({ ids(st.list), trashNames(nc), st.trashIds }, { { A }, {}, {} })
end)

T.test("a failed pins.json save rolls the image back", function()
  local nc, st = setup({ image(B, "png") })
  put(nc, "images/" .. B .. ".png", "img")
  runLoad(st, nc)
  local before = nc.fs[D .. "/pins.json"]
  nc.failOn("write", "pins.json.tmp")
  T.eq(st:deletePin(B), "failed")
  T.eq(nc.fs[D .. "/images/" .. B .. ".png"], "img")
  T.eq({ trashNames(nc), st.trashIds, ids(st.list), nc.fs[D .. "/pins.json"] }, { {}, {}, { B }, before })
  T.eq(nc.notes[#nc.notes].key, "notify.delete_failed")
end)

T.test("a pin whose file is in neither place is deleted at once, with nothing to undo", function()
  local nc, st = setup({ text(A, "a"), text(B, "b"), image(C, "png") })
  put(nc, "images/" .. C .. ".png", "img")
  runLoad(st, nc)
  nc.fs[D .. "/texts/" .. A .. ".txt"], nc.fs[D .. "/images/" .. C .. ".png"] = nil, nil
  nc.noEntry = "File o directory non esistente" -- the host answers in the user's language
  T.eq({ st:deletePin(A), st:deletePin(C) }, { "removed", "removed" })
  T.eq({ ids(st.list), ids(st.order), ids(stored(nc)) }, { { B }, { B }, { B } })
  T.eq({ trashNames(nc), st.trashIds, st.trashed, nc.notes }, { {}, {}, {}, {} })
end)

T.test("deleting a pin without a file keeps it when the save fails, or while pins.json.v1 may hold its text", function()
  local nc, st = setup({ text(A, "a") })
  runLoad(st, nc)
  nc.fs[D .. "/texts/" .. A .. ".txt"] = nil
  nc.failOn("write", "pins.json.tmp")
  T.eq({ st:deletePin(A), ids(st.list), nc.notes[1].key }, { "failed", { A }, "notify.delete_failed" })
  nc.clearFailures()
  put(nc, "pins.json.v1", "{}")
  T.eq({ st:deletePin(A), ids(st.list), ids(stored(nc)) }, { "failed", { A }, { A } })
end)

T.test("fileExists answers false on any error: a delete still keeps the file and its Undo", function()
  local nc, st = setup({ text(A, "alpha") })
  runLoad(st, nc)
  nc.fileExists = function()
    return false
  end
  T.eq({ st:deletePin(A), st.trashed[A] ~= nil, nc.fs[D .. "/trash/" .. A .. ".txt"] }, { "deleted", true, "alpha" })
end)

T.test("a delete that cannot move the file for another reason keeps the pin", function()
  for _, dir in ipairs({ "texts/", "trash/" }) do
    local nc, st = setup({ text(A, "alpha") })
    runLoad(st, nc)
    nc.fs[D .. "/texts/" .. A .. ".txt"] = nil
    nc.fs[D .. "/" .. dir .. A .. ".txt"] = "alpha"
    nc.failOn("rename", dir)
    nc.fileExists = function()
      return false
    end
    T.eq({ st:deletePin(A), ids(st.list), nc.notes[1].key }, { "failed", { A }, "notify.delete_failed" }, dir)
  end
end)

T.test("a failed staging leaves everything as it was", function()
  local nc, st = setup({ image(B, "png") })
  put(nc, "images/" .. B .. ".png", "img")
  runLoad(st, nc)
  nc.failOn("rename", ".png")
  T.eq(st:deletePin(B), "failed")
  T.eq({ nc.names(D .. "/images"), trashNames(nc), st.trashIds, ids(st.list) }, { { B .. ".png" }, {}, {}, { B } })
end)

T.test("a rollback whose rename back fails keeps the id and recovers at the next start", function()
  local nc, st = setup({ image(B, "png") })
  put(nc, "images/" .. B .. ".png", "img")
  runLoad(st, nc)
  local before = nc.fs[D .. "/pins.json"]
  nc.failOn("write", "pins.json.tmp")
  nc.failOn("rename", ".png", 1) -- staging passes, the rename back fails
  T.eq(st:deletePin(B), "failed")
  T.eq({ st.trashIds, ids(st.list), nc.fs[D .. "/pins.json"], st.blocked }, { { [B] = true }, { B }, before, false })
  T.eq(nc.notes[#nc.notes].key, "notify.delete_failed")
  T.eq(trashNames(nc), { B .. ".png" })
  -- restart: the image goes back before the purge
  nc.clearFailures()
  local again = Storage.new({ nc = nc, pins = pins, dir = D, nowMs = nc.nowMs, log = nc.log, notify = nc.notify, later = nc.later, clip = clip, summary = view.summaryPreview, loader = storageLoad })
  runLoad(again, nc)
  T.eq({ ids(again.list), nc.names(D .. "/images"), trashNames(nc) }, { { B }, { B .. ".png" }, {} })
end)

T.test("a damaged load deletes nothing of trash/: it goes to recovered/", function()
  local nc, st = setup("{")
  put(nc, "trash/" .. B .. ".png", "img")
  put(nc, "trash/" .. A .. ".txt", "a")
  runLoad(st, nc)
  T.eq({ trashNames(nc), nc.names(D .. "/recovered") }, { {}, { A .. ".txt", B .. ".png" } })
  T.eq(st.list, {}, "a payload in trash/ is never adopted")
end)

T.test("a partly invalid load deletes nothing from trash/ either", function()
  local nc, st = setup()
  put(nc, "pins.json", partlyInvalid(nc))
  put(nc, "trash/" .. C .. ".png", "img")
  runLoad(st, nc)
  T.eq({ trashNames(nc), nc.fs[D .. "/recovered/" .. C .. ".png"] }, { {}, "img" })
end)

T.test("a repeated delete after a failed rollback keeps the id reserved", function()
  local nc, st = setup({ image(B, "png") })
  put(nc, "images/" .. B .. ".png", "img")
  runLoad(st, nc)
  nc.failOn("write", "pins.json.tmp")
  nc.failOn("rename", ".png", 1) -- the first delete stages, its rename back fails
  T.eq(st:deletePin(B), "failed")
  T.eq(trashNames(nc), { B .. ".png" })
  -- second attempt: the image is not in images/ any more, staging fails
  T.eq(st:deletePin(B), "failed")
  T.eq(st.trashIds, { [B] = true })
  T.truthy(nc.fs[D .. "/trash/" .. B .. ".png"])
  T.truthy(pins.takenSet(st.list, st.trashIds)[B])
end)

T.test("recovery (a): a listed text staged in trash/ goes back", function()
  local nc, st = setup({ text(A, "a") })
  nc.fs[D .. "/trash/" .. A .. ".txt"] = nc.fs[D .. "/texts/" .. A .. ".txt"]
  nc.fs[D .. "/texts/" .. A .. ".txt"] = nil
  runLoad(st, nc)
  T.eq({ ids(st.list), nc.names(D .. "/texts"), trashNames(nc) }, { { A }, { A .. ".txt" }, {} })
  T.eq({ nc.fs[D .. "/texts/" .. A .. ".txt"], nc.notes }, { "a", {} })
end)

T.test("recovery (b): a listed image staged in trash/ goes back", function()
  local nc, st = setup({ image(B, "png") })
  put(nc, "trash/" .. B .. ".png", "img")
  runLoad(st, nc)
  T.eq({ ids(st.list), nc.names(D .. "/images"), trashNames(nc) }, { { B }, { B .. ".png" }, {} })
  T.eq(nc.fs[D .. "/images/" .. B .. ".png"], "img")
end)

T.test("recovery (c): a listed pin whose file is in both places loses the trash copy only", function()
  local nc, st = setup({ text(A, "a") })
  put(nc, "trash/" .. A .. ".txt", "a")
  runLoad(st, nc)
  T.eq({ ids(st.list), nc.fs[D .. "/texts/" .. A .. ".txt"], trashNames(nc) }, { { A }, "a", {} })
  T.eq(nc.logs, {})
end)

T.test("recovery (d): what is staged without a pin is purged, with the records of version 1", function()
  local nc, st = setup({ text(A, "a") })
  put(nc, "trash/" .. B .. ".png", "img")
  put(nc, "trash/" .. C .. ".json")
  put(nc, "trash/" .. C .. ".txt")
  runLoad(st, nc)
  T.eq({ ids(st.list), nc.names(D .. "/images"), trashNames(nc) }, { { A }, {}, {} })
end)

T.test("a restore that fails keeps the pin and the staged image", function()
  local nc, st = setup({ image(B, "png") })
  put(nc, "trash/" .. B .. ".png", "img")
  nc.failOn("rename", ".png")
  runLoad(st, nc)
  T.eq({ ids(st.list), trashNames(nc) }, { { B }, { B .. ".png" } })
end)

T.finish()
