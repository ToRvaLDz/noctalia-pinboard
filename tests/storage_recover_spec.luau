--!nonstrict
-- What is kept when pins.json was damaged, gone or could not be seen: the files
-- without a record and pins.json.v1, in recovered/, before anything is saved.
local T = require("./assert")
local F = require("./storage_fixture")

local D = F.DIR
local A = "19b1bebd900-0000000a"
local B = "19b1bebd901-0000000b"
local C = "19b1bebd902-0000000c"
local E = "19b1bebd903-0000000e"
local INDEX, V1 = D .. "/pins.json", D .. "/pins.json.v1"

local function file(id)
  return D .. "/texts/" .. id .. ".txt"
end

local function logged(nc, needle)
  for _, line in ipairs(nc.logs) do
    if line:find(needle, 1, true) then
      return true
    end
  end
  return false
end

-- Files the index does not list any more ---------------------------------------------

local IMG = D .. "/images/" .. E .. ".png"
local KEPT = D .. "/recovered/" .. E .. ".png"

-- Ways to lose the record of the image E: pins.json gone, cut, or one bad record.
local DAMAGE = {
  missing = function(nc)
    nc.fs[INDEX] = nil
  end,
  cut = function(nc)
    nc.fs[INDEX] = nc.fs[INDEX]:sub(1, -5)
  end,
  ["one record"] = function(nc)
    local data = nc.json.decode(nc.fs[INDEX])
    data.pins[2].sha256 = "bad"
    nc.fs[INDEX] = nc.json.encode(data)
  end,
}

for how, damage in pairs(DAMAGE) do
  T.test("an image whose record was lost (" .. how .. ") outlives every later load and save", function()
    local nc = F.current({ F.text(A, "a"), F.image(E) })
    damage(nc)
    local p = F.start(nc)
    local function kept(when)
      T.truthy(nc.fs[IMG] == "png" or nc.fs[KEPT] == "png", when)
    end
    kept("the load")
    p.reload()
    kept("a reload")
    F.create(p, C, "new")
    kept("a save")
    p.reload()
    kept("a reload after the save")
    F.start(nc)
    F.start(nc)
    kept("two starts")
    T.eq({ F.storedIds(nc), nc.fs[IMG], nc.fs[KEPT] }, { { C, A }, nil, "png" })
    T.truthy(logged(nc, E))
  end)

  T.test("an image in trash/ when the index was lost (" .. how .. ") is kept too, a later delete is not", function()
    local nc = F.current({ F.text(A, "a"), F.image(E) })
    nc.fs[D .. "/trash/" .. E .. ".png"], nc.fs[IMG] = "png", nil -- its delete never reached the index
    damage(nc)
    local p = F.start(nc)
    F.delete(p, A)
    T.eq(nc.names(D .. "/trash")[1], A .. ".txt", "the Undo still has its file")
    F.start(nc)
    T.eq({ F.storedIds(nc), nc.fs[KEPT], nc.names(D .. "/trash") }, { {}, "png", {} })
    T.eq(nc.names(D .. "/recovered"), { E .. ".png" })
  end)

  T.test("no save happens before the images without a record are safe (" .. how .. ")", function()
    for _, failure in ipairs({ { "rename", "recovered/" }, { "mkdir", "recovered" }, { "list", "images" }, { "list", "trash" } }) do
      local nc = F.current({ F.text(A, "a"), F.image(E) })
      damage(nc)
      nc.failOn(failure[1], failure[2])
      local p = F.start(nc)
      local before = nc.fs[INDEX]
      F.create(p, C, "new")
      T.eq({ nc.fs[INDEX], nc.fs[IMG] or nc.fs[KEPT], nc.notes[#nc.notes].key }, { before, "png", "notify.save_failed" })
      nc.clearFailures()
      p.tick()
      F.create(p, C, "new")
      T.eq({ F.storedIds(nc)[1], nc.fs[KEPT] }, { C, "png" })
    end
  end)
end

T.test("one notification says where the files without a record went", function()
  local dir = { dir = D .. "/recovered" }
  local lost = { key = "notify.files_recovered", subst = dir, err = true }
  local both = { key = "notify.store_corrupt_recovered", subst = dir, err = true }
  for how, note in pairs({ missing = lost, cut = both, ["one record"] = both }) do
    local nc = F.current({ F.text(A, "a"), F.image(E) })
    DAMAGE[how](nc)
    local p = F.start(nc)
    F.create(p, C, "new")
    F.start(nc)
    T.eq(nc.notes, { note }, how)
  end
end)

T.test("a damage that leaves no file without a record names no folder", function()
  local nc = F.current({ F.text(A, "a") })
  nc.fs[INDEX] = "{"
  F.start(nc)
  T.eq(F.keys(nc), { "notify.store_corrupt" })
  nc = F.current({ F.text(A, "a") })
  nc.fs[INDEX] = nil
  F.start(nc)
  T.eq(F.keys(nc), {})
end)

T.test("files that can move only at a later save are told then", function()
  local nc = F.current({ F.text(A, "a"), F.image(E) })
  nc.fs[INDEX] = "{"
  nc.failOn("rename", "recovered/")
  local p = F.start(nc)
  T.eq(F.keys(nc), { "notify.store_corrupt" })
  nc.clearFailures()
  F.create(p, C, "new")
  p.tick()
  F.create(p, "19b1bebd904-0000000f", "newer")
  T.eq(F.keys(nc), { "notify.store_corrupt", "notify.save_failed", "notify.files_recovered" })
end)

-- `count` images without a record beside one listed text, pins.json damaged.
-- seen: the moves to recovered/ in each callback, the mkdirs of it, and how many
-- files had moved at the first write of pins.json.
local function manyUnlisted(count)
  local nc = F.current({ F.text(A, "a") })
  for i = 1, count do
    nc.fs[string.format("%s/images/19b1bebe%03x-%08x.png", D, i, i)] = "png"
  end
  nc.fs[INDEX] = "{"
  local seen = { worst = 0, moved = 0, mkdirs = 0, atSave = nil }
  local now = 0
  local later, rename, mkdir, write = nc.later, nc.renameFile, nc.mkdirAll, nc.writeFile
  nc.later = function(fn)
    later(function()
      now = 0
      fn()
    end)
  end
  nc.renameFile = function(from, to)
    local ok, err = rename(from, to)
    if ok and to:find("/recovered/", 1, true) then
      now += 1
      seen.moved += 1
      seen.worst = math.max(seen.worst, now)
    end
    return ok, err
  end
  nc.mkdirAll = function(path)
    seen.mkdirs += path:find("recovered", 1, true) and 1 or 0
    return mkdir(path)
  end
  nc.writeFile = function(path, bytes)
    if path == INDEX .. ".tmp" then
      seen.atSave = seen.atSave or seen.moved
    end
    return write(path, bytes)
  end
  return nc, seen
end

T.test("many files without a record move 50 per callback, all of them before the first save", function()
  local nc, seen = manyUnlisted(120)
  local p = F.start(nc)
  T.eq({ seen.moved, seen.worst, seen.mkdirs, #nc.names(D .. "/images") }, { 120, 50, 1, 0 })
  F.create(p, C, "new")
  T.eq({ seen.atSave, F.storedIds(nc) }, { 120, { C, A } })
  local lines = {}
  for _, line in ipairs(nc.logs) do
    if line:find("recovered", 1, true) then
      table.insert(lines, line)
    end
  end
  T.eq(lines, {
    "120 files without a record kept in recovered/: 19b1bebe001-00000001, 19b1bebe002-00000002, 19b1bebe003-00000003, ...",
  })
end)

T.test("a load stopped half way through the moves is finished by the next one", function()
  for _, k in ipairs({ 10, 55, 110 }) do
    local nc = manyUnlisted(120)
    nc.crashAfter(k)
    T.eq(#F.start(nc).failed, 1)
    nc = F.disk(nc)
    F.create(F.start(nc), C, "new")
    T.eq({ #nc.names(D .. "/recovered"), F.storedIds(nc) }, { 120, { C, A } }, "stopped at " .. k)
  end
end)

T.test("a save never moves the files that failed at the load: it asks for a job that does", function()
  local nc, seen = manyUnlisted(200)
  nc.failOn("rename", "recovered/", 60)
  local p = F.start(nc)
  p.tick()
  T.eq(seen.moved, 60, "nothing to save yet, so no retry")
  nc.clearFailures()
  nc.failOn("remove", "texts/")
  F.create(p, C, "new")
  nc.clearFailures()
  T.eq({ seen.moved, nc.fs[INDEX], F.ids(p.st.list) }, { 60, "{", { A } })
  T.eq({ F.keys(nc)[#nc.notes], nc.fs[file(C)] }, { "notify.save_failed", nil }, "refused before its file is written")
  p.tick()
  T.eq({ seen.moved, seen.worst, nc.fs[INDEX] }, { 200, 50, "{" })
  F.create(p, C, "new")
  T.eq({ seen.atSave, F.storedIds(nc) }, { 200, { C, A } })
end)

T.test("a retry that fails waits for the next refused save", function()
  local nc, seen = manyUnlisted(3)
  nc.failOn("rename", "recovered/")
  local p = F.start(nc)
  F.create(p, C, "new")
  p.tick()
  local lines = #nc.logs
  p.tick()
  T.eq({ #nc.logs, seen.moved, nc.fs[INDEX] }, { lines, 0, "{" })
end)

T.test("a store without left-over files makes no recovered/", function()
  local nc = F.disk()
  F.create(F.start(nc), A, "a")
  T.eq({ nc.dirs[D .. "/recovered"], F.storedIds(nc) }, { nil, { A } })
end)

T.test("a migration that drops a bad image record keeps its image", function()
  local bad = F.image(E)
  bad.sha256 = "bad"
  local nc = F.legacy({ F.text(A, "a"), bad })
  F.start(nc)
  F.start(nc)
  T.eq({ F.storedIds(nc), nc.fs[KEPT] }, { { A }, "png" })
end)

-- One failed stat: fileExists answers false although the file is there.
local function blind(nc, name)
  local real = nc.fileExists
  nc.fileExists = function(path)
    return path ~= D .. "/" .. name and real(path)
  end
  return function()
    nc.fileExists = real
  end
end

T.test("a pins.json that fileExists does not see is read, not taken for a missing one", function()
  for _, store in ipairs({ F.legacy, F.current }) do
    local nc = store({ F.text(A, "alpha"), F.image(E) })
    blind(nc, "pins.json")
    F.create(F.start(nc), C, "charlie")
    T.eq({ F.storedIds(nc), nc.fs[IMG], nc.notes }, { { C, A, E }, "png", {} })
  end
end)

T.test("a pins.json that cannot be read nor proven missing blocks the store", function()
  local nc = F.current({ F.text(A, "alpha") })
  local before = nc.fs[INDEX]
  blind(nc, "pins.json")
  nc.failOn("read", "pins.json")
  nc.failOn("rename", "pins.json")
  local p = F.start(nc)
  T.eq({ p.st.blocked, nc.fs[INDEX], F.keys(nc) }, { true, before, { "notify.store_unreadable" } })
end)

-- The texts of pins.json.v1 ---------------------------------------------------------

local V1_KEPT = D .. "/recovered/pins.json.v1"

local function badRecord(nc, id)
  local data = nc.json.decode(nc.fs[INDEX])
  for _, rec in ipairs(data.pins) do
    if rec.id == id then
      rec.created = "bad"
    end
  end
  nc.fs[INDEX] = nc.json.encode(data)
end

-- A migration that could not write the text of B: only pins.json.v1 has it, and
-- the pin after it makes pins.json version 2.
local function halfMigrated()
  local nc, bytes = F.legacy({ F.text(A, "alpha"), F.text(B, "bravo") })
  nc.failOn("write", "texts/" .. B)
  local p = F.start(nc)
  nc.clearFailures()
  F.create(p, C, "charlie")
  T.eq({ nc.json.decode(nc.fs[INDEX]).version, nc.fs[file(B)], nc.fs[V1] }, { 2, nil, bytes })
  return nc, bytes
end

local LOST = {
  missing = function(nc)
    nc.fs[INDEX] = nil
  end,
  damaged = function(nc)
    nc.fs[INDEX] = "{"
  end,
  ["only its record bad"] = function(nc)
    badRecord(nc, B)
  end,
}

for how, damage in pairs(LOST) do
  T.test("a text that only pins.json.v1 has survives the loss of its record: " .. how, function()
    local nc, bytes = halfMigrated()
    damage(nc)
    F.create(F.start(nc), E, "echo")
    T.eq(nc.fs[V1_KEPT], bytes)
    T.eq(#nc.notes, 2, "one of the migration, one of the copy")
    T.eq(nc.notes[2].subst, { dir = D .. "/recovered" })
    F.start(nc)
    F.start(nc)
    T.eq({ nc.fs[V1_KEPT], nc.fs[V1] }, { bytes, nil }, "the copy stays, pins.json.v1 goes")
    T.eq(F.texts(nc), { [A] = "alpha", [C] = "charlie", [E] = "echo" })
  end)

  T.test("nothing is saved, and pins.json.v1 stays, until its copy is written: " .. how, function()
    local nc, bytes = halfMigrated()
    damage(nc)
    local before = nc.fs[INDEX]
    nc.failOn("write", "recovered/")
    F.create(F.start(nc), E, "echo")
    F.start(nc)
    T.eq({ nc.fs[INDEX], nc.fs[V1], nc.notes[#nc.notes].key ~= nil }, { before, bytes, true })
    nc.clearFailures()
    F.create(F.start(nc), E, "echo")
    T.eq({ nc.fs[V1_KEPT], F.storedIds(nc)[1] }, { bytes, E })
  end)

  T.test("a second copy of pins.json.v1 does not replace one with other bytes: " .. how, function()
    local nc, bytes = halfMigrated()
    nc.fs[V1_KEPT] = "an earlier one"
    nc.fs[V1_KEPT .. "-2"] = "another one"
    damage(nc)
    F.create(F.start(nc), E, "echo")
    T.eq({ nc.fs[V1_KEPT], nc.fs[V1_KEPT .. "-2"], nc.fs[V1_KEPT .. "-3"] }, { "an earlier one", "another one", bytes })
    nc.fs[INDEX] = "{"
    nc.fs[V1] = bytes
    F.create(F.start(nc), "19b1bebd904-0000000f", "golf")
    T.eq(nc.fs[V1_KEPT .. "-4"], nil, "the same bytes are kept once")
  end)
end

T.test("a pins.json.v1 that fileExists does not see is compared and copied all the same", function()
  local nc, bytes = halfMigrated()
  blind(nc, "pins.json.v1")
  F.start(nc)
  T.eq(F.texts(nc)[B], "bravo", "written again from pins.json.v1")
  nc.fs[INDEX], nc.fs[file(B)], nc.fs[V1] = "{", nil, bytes
  F.create(F.start(nc), E, "echo")
  T.eq(nc.fs[V1_KEPT], bytes)
end)

T.test("an earlier copy of pins.json.v1 that cannot be read is not replaced", function()
  local nc, bytes = halfMigrated()
  nc.fs[V1_KEPT], nc.fs[INDEX] = "an earlier one", "{"
  blind(nc, "recovered/pins.json.v1")
  nc.failOn("read", "recovered/")
  F.create(F.start(nc), E, "echo")
  T.eq({ nc.fs[V1_KEPT], nc.fs[V1_KEPT .. "-2"] }, { "an earlier one", bytes })
end)

T.test("two damages in the same millisecond keep both copies", function()
  local nc = F.legacy({ F.text(A, "alpha") })
  badRecord(nc, A)
  local bytes = nc.fs[INDEX]
  F.start(nc)
  for _ = 1, 2 do
    nc.fs[INDEX] = "{"
    F.start(nc)
  end
  local copy = D .. "/pins.json.corrupt-1765700000000"
  T.eq({ nc.fs[copy], nc.fs[copy .. "-2"], nc.fs[copy .. "-3"] }, { bytes, "{", nil })
end)

T.test("a record that is bad while the store still is version 1 keeps the original bytes", function()
  local nc = F.legacy({ F.text(A, "alpha"), F.text(B, "bravo") })
  badRecord(nc, B)
  local bytes = nc.fs[INDEX]
  F.create(F.start(nc), C, "charlie")
  F.start(nc)
  F.start(nc)
  T.eq({ nc.fs[D .. "/pins.json.corrupt-1765700000000"], F.storedIds(nc) }, { bytes, { C, A } })
end)

T.test("a migration does not replace a pins.json.v1 that holds other texts", function()
  local nc = F.legacy({ F.text(A, "alpha") })
  nc.fs[V1] = "an earlier store"
  nc.failOn("write", "recovered/")
  F.create(F.start(nc), C, "charlie")
  T.eq({ nc.fs[V1], nc.json.decode(nc.fs[INDEX]).version }, { "an earlier store", 1 })
  nc.clearFailures()
  F.create(F.start(nc), C, "charlie")
  T.eq({ nc.fs[V1_KEPT], F.storedIds(nc) }, { "an earlier store", { C, A } })
end)

T.test("a pinned item deleted on purpose after a healthy migration leaves nothing on disk", function()
  local nc = F.legacy({ F.text(A, "alpha"), F.text(B, "bravo") })
  F.delete(F.start(nc), B)
  F.start(nc)
  for path, bytes in pairs(nc.fs) do
    T.falsy(bytes:find("bravo", 1, true), path)
  end
  T.eq({ nc.fs[V1], nc.dirs[D .. "/recovered"] }, { nil, nil })
end)

T.test("a reload never deletes an image, a start with a healthy index cleans the left-over ones", function()
  local nc = F.current({ F.text(A, "a") })
  local p = F.start(nc)
  nc.fs[IMG], nc.fs[D .. "/images/.incoming-x"] = "png", "half"
  p.reload()
  T.eq(nc.fs[IMG], "png")
  F.start(nc)
  T.eq({ nc.names(D .. "/images"), nc.dirs[D .. "/recovered"] }, { {}, nil })
end)

T.test("a first start and a first pin create nothing needless", function()
  local nc = F.disk()
  local p = F.start(nc)
  T.eq({ nc.fs, nc.notes }, { {}, {} })
  nc.fs[D .. "/images/.incoming-x"] = "a pin in progress"
  F.create(p, A, "a")
  T.eq({ F.storedIds(nc), nc.dirs[D .. "/recovered"], nc.fs[D .. "/images/.incoming-x"] }, { { A }, nil, "a pin in progress" })
end)

T.finish()
