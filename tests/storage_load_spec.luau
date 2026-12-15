--!nonstrict
-- The stages of a load, the migration from version 1, and the access to the
-- whole texts. Loads stopped halfway are tests/storage_crash_spec.luau.
local T = require("./assert")
local F = require("./storage_fixture")

local D = F.DIR
local A = "19b1bebd900-0000000a"
local B = "19b1bebd901-0000000b"
local C = "19b1bebd902-0000000c"
local E = "19b1bebd903-0000000e"
local MIB = 1048576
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

-- Texts that a careless copy would change.
local NASTY = {
  F.text(A, "trailing\n\n"),
  F.text(B, "cr\r\nlf\r\n \t"),
  F.image("19b1bebd9aa-000000aa"),
  F.text(C, 'nul \0 "q" \\ \u{1F600}\127'),
  F.text(E, "  " .. string.rep("a", 293) .. "\u{1F600}\u{1F600} end"),
}

-- Migration --------------------------------------------------------------------

T.test("a version 1 store becomes files and an index without texts, order kept", function()
  local nc, bytes = F.legacy(NASTY)
  local p = F.start(nc)
  T.eq(F.texts(nc), F.bodiesOf(NASTY))
  T.eq({ F.storedIds(nc), F.ids(p.st.list) }, { F.ids(NASTY), F.ids(NASTY) })
  T.eq(nc.fs[V1], bytes, "the original is kept")
  local index = nc.json.decode(nc.fs[INDEX])
  T.eq(index.version, 2)
  T.eq(index.pins[1], { id = A, kind = "text", created = 1, size = 10, preview = "trailing " })
  T.eq(index.pins[3], NASTY[3], "an image record is unchanged")
  T.eq(index.pins[5].preview, string.rep("a", 293) .. "\u{1F600}\u{2026}")
  T.eq(nc.notes, {})
end)

T.test("the next clean start compares the texts and removes pins.json.v1", function()
  local nc = F.legacy(NASTY)
  F.start(nc)
  local index = nc.fs[INDEX]
  local p = F.start(nc)
  T.eq({ nc.fs[V1], nc.fs[INDEX], F.ids(p.st.list) }, { nil, index, F.ids(NASTY) })
  T.eq({ F.texts(nc), nc.notes }, { F.bodiesOf(NASTY), {} })
end)

T.test("a text damaged or lost after the migration is written again, and pins.json.v1 stays one start more", function()
  local nc = F.legacy(NASTY)
  F.start(nc)
  nc.fs[file(A)] = "trailinX\n\n"
  nc.fs[file(C)] = nil
  F.start(nc)
  T.eq(F.texts(nc), F.bodiesOf(NASTY))
  T.eq({ F.storedIds(nc), nc.notes }, { F.ids(NASTY), {} })
  T.truthy(nc.fs[V1])
  F.start(nc)
  T.eq(nc.fs[V1], nil)
end)

T.test("a repair that cannot be written keeps the record and pins.json.v1", function()
  local nc = F.legacy(NASTY)
  F.start(nc)
  nc.fs[file(C)] = nil
  nc.failOn("write", "texts/")
  local p = F.start(nc)
  T.eq({ F.ids(p.st.list), nc.fs[V1] ~= nil, nc.notes }, { F.ids(NASTY), true, {} })
  nc.clearFailures()
  F.start(nc)
  T.eq(F.texts(nc), F.bodiesOf(NASTY))
end)

T.test("a Fissato deleted after the migration is not written again", function()
  local nc = F.legacy(NASTY)
  local p = F.start(nc)
  F.delete(p, B)
  F.start(nc)
  T.eq({ nc.fs[file(B)], nc.fs[V1] }, { nil, nil })
  T.eq(F.storedIds(nc), { A, NASTY[3].id, C, E })
end)

T.test("an unusable pins.json.v1 stays, and no text is dropped meanwhile", function()
  local nc = F.legacy(NASTY)
  F.start(nc)
  nc.fs[V1] = "{"
  nc.fs[file(C)] = nil
  local p = F.start(nc)
  T.eq({ F.ids(p.st.list), nc.fs[V1], nc.notes }, { F.ids(NASTY), "{", {} })
end)

T.test("a migration that cannot write a text, the copy or the index leaves version 1 and says so", function()
  for _, where in ipairs({ "texts/" .. C, "pins.json.v1", "pins.json.tmp" }) do
    local nc, bytes = F.legacy(NASTY)
    nc.failOn("write", where)
    local p = F.start(nc)
    T.eq({ nc.fs[INDEX], F.ids(p.st.list), F.keys(nc) }, { bytes, F.ids(NASTY), { "notify.save_failed" } }, where)
    nc.clearFailures()
    nc.notes = {}
    F.start(nc)
    T.eq({ F.texts(nc), F.storedIds(nc), nc.notes }, { F.bodiesOf(NASTY), F.ids(NASTY), {} }, where)
  end
end)

T.test("a save after a failed migration never leaves a text without a copy", function()
  for _, where in ipairs({ "texts/" .. C, "pins.json.v1" }) do
    local nc = F.legacy(NASTY)
    nc.failOn("write", where)
    local p = F.start(nc)
    F.delete(p, A)
    if where == "pins.json.v1" then
      T.eq(F.storedIds(nc)[1], A, "saves wait for the copy")
      nc.clearFailures()
      F.delete(p, A)
    end
    T.eq(F.storedIds(nc)[1], B)
    nc.clearFailures()
    F.start(nc)
    T.eq({ F.storedIds(nc)[1], nc.fs[file(C)], nc.fs[file(A)] }, { B, NASTY[4].text, nil }, where)
  end
end)

T.test("many texts migrate in slices, all of them", function()
  local list = {}
  for i = 1, 120 do
    list[i] = F.text(string.format("19b1bebd900-%08x", i), "text " .. i)
  end
  local nc = F.legacy(list)
  F.start(nc)
  T.eq({ F.storedIds(nc), F.texts(nc) }, { F.ids(list), F.bodiesOf(list) })
end)

T.test("a version 1 store over 64 KiB is left as it is and blocks the store", function()
  local nc, bytes = F.legacy({ F.text(A, string.rep("a", 65536)) })
  local p = F.start(nc)
  T.eq({ nc.fs[INDEX] == bytes, nc.fs[V1], nc.names(D .. "/texts") }, { true, nil, {} })
  T.eq({ p.st.blocked, p.st.loaded, F.keys(nc) }, { true, false, { "notify.store_unreadable" } })
  F.create(p, B, "new")
  T.eq({ nc.fs[INDEX] == bytes, nc.names(D .. "/texts") }, { true, {} }, "a pin writes nothing")
  T.eq(nc.notes[2].key, "notify.save_failed")
end)

T.test("a version 2 index over 64 KiB loads", function()
  local list = {}
  for i = 1, 200 do
    list[i] = F.text(string.format("19b1bebd900-%08x", i), i .. string.rep("a", 400))
  end
  local nc = F.current(list)
  T.truthy(#nc.fs[INDEX] > 65536)
  T.eq(F.ids(F.start(nc).st.list), F.ids(list))
end)

T.test("a partly invalid version 1 store migrates the valid part and keeps the rest in the corrupt copy", function()
  local nc = F.legacy({ F.text(A, "a"), { id = "bad", kind = "text" }, F.text(B, "b") })
  local bytes = nc.fs[INDEX]
  F.start(nc)
  T.eq({ F.storedIds(nc), F.texts(nc) }, { { A, B }, { [A] = "a", [B] = "b" } })
  T.eq({ nc.fs[D .. "/pins.json.corrupt-1765700000000"], F.keys(nc) }, { bytes, { "notify.store_corrupt" } })
end)

T.test("an error of the JSON parser is never logged: it can quote a text", function()
  local nc = F.current({ F.text(A, "a") })
  nc.json.decode = function()
    return nil, "parse error near 'my secret'"
  end
  F.start(nc)
  T.falsy(logged(nc, "secret"))
end)

-- Adoption -----------------------------------------------------------------------

T.test("texts the index does not list go on top, newest first, and are saved", function()
  local nc = F.current({ F.text(B, "b") })
  nc.fs[file(A)] = "old\n"
  nc.fs[file(E)] = "new"
  local p = F.start(nc)
  T.eq({ F.ids(p.st.list), F.storedIds(nc) }, { { E, A, B }, { E, A, B } })
  T.eq(p.st.list[2], { id = A, kind = "text", created = 1765700000000, size = 4, preview = "old " })
  T.eq(F.texts(nc), { [A] = "old\n", [B] = "b", [E] = "new" })
  T.eq(nc.notes, {})
end)

T.test("an orphan text that cannot be pinned stays on disk and is logged by id only", function()
  local bad = { " \n", "private \xff", string.rep("a", MIB + 1) }
  for _, body in ipairs(bad) do
    local nc = F.current({ F.text(B, "b") })
    nc.fs[file(A)] = body
    local p = F.start(nc)
    T.eq({ F.ids(p.st.list), nc.fs[file(A)] == body, logged(nc, A), logged(nc, "private") }, { { B }, true, true, false })
  end
end)

T.test("a file in texts/ that is not named by an id is neither adopted nor removed", function()
  local nc = F.current({ F.text(B, "b") })
  nc.fs[D .. "/texts/notes.txt"] = "mine"
  T.eq(F.ids(F.start(nc).st.list), { B })
  T.eq(nc.fs[D .. "/texts/notes.txt"], "mine")
end)

T.test("without a pins.json the texts are adopted, and images are kept", function()
  local nc = F.current({ F.text(A, "a"), F.text(B, "b"), F.image(C) })
  nc.fs[INDEX] = nil
  F.start(nc)
  T.eq({ F.storedIds(nc), nc.fs[D .. "/recovered/" .. C .. ".png"] }, { { B, A }, "png" })
end)

T.test("a damaged index: the texts are adopted in memory, pins.json is replaced by the next change only", function()
  local nc = F.current({ F.text(A, "a"), F.text(B, "b") })
  nc.fs[INDEX] = "{"
  local p = F.start(nc)
  T.eq({ F.ids(p.st.list), nc.fs[INDEX] }, { { B, A }, "{" })
  F.create(p, C, "c")
  T.eq(F.storedIds(nc), { C, B, A })
end)

T.test("a record that is damaged comes back from its file", function()
  local nc = F.current({ F.text(A, "a"), F.text(B, "b") })
  local data = nc.json.decode(nc.fs[INDEX])
  data.pins[2].size = -1
  nc.fs[INDEX] = nc.json.encode(data)
  F.start(nc)
  T.eq({ F.storedIds(nc), F.texts(nc) }, { { B, A }, { [A] = "a", [B] = "b" } })
end)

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

T.test("a Fissato deleted on purpose after a healthy migration leaves nothing on disk", function()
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

-- Lost files and clean up ----------------------------------------------------------

T.test("a record whose text is nowhere is dropped with a message", function()
  local nc = F.current({ F.text(A, "a"), F.text(B, "b") })
  nc.fs[file(A)] = nil
  F.start(nc)
  T.eq({ F.storedIds(nc), F.keys(nc) }, { { B }, { "notify.texts_missing" } })
end)

T.test("a lost image is dropped without the message about texts", function()
  local nc = F.current({ F.image(A), F.text(B, "b") })
  nc.fs[D .. "/images/" .. A .. ".png"] = nil
  F.start(nc)
  T.eq({ F.storedIds(nc), nc.notes }, { { B }, {} })
end)

T.test("a folder that cannot be listed drops nothing", function()
  for _, dir in ipairs({ "/texts", "/trash" }) do
    local nc = F.current({ F.text(A, "a"), F.text(B, "b") })
    nc.fs[file(A)] = nil
    nc.failOn("list", dir)
    F.start(nc)
    T.eq({ F.storedIds(nc), nc.notes }, { { A, B }, {} }, dir)
  end
end)

T.test("a staged text that cannot go back keeps its record and its file", function()
  local nc = F.current({ F.text(A, "a") })
  nc.fs[D .. "/trash/" .. A .. ".txt"], nc.fs[file(A)] = "a", nil
  nc.failOn("rename", "trash/")
  F.start(nc)
  T.eq({ F.storedIds(nc), nc.fs[D .. "/trash/" .. A .. ".txt"], nc.notes }, { { A }, "a", {} })
  nc.clearFailures()
  F.start(nc)
  T.eq(F.texts(nc), { [A] = "a" })
end)

T.test("left-over tmp files go, by their exact names", function()
  local nc = F.current({ F.text(A, "a") })
  for _, rel in ipairs({ "texts/" .. B .. ".txt.tmp", "pins.json.tmp", "pins.json.v1.tmp", "texts/x.tmp", "other.tmp" }) do
    nc.fs[D .. "/" .. rel] = "half"
  end
  F.start(nc)
  T.eq(nc.names(D .. "/texts"), { A .. ".txt", "x.tmp" })
  T.eq({ nc.fs[INDEX .. ".tmp"], nc.fs[V1 .. ".tmp"], nc.fs[D .. "/other.tmp"] }, { nil, nil, "half" })
end)

-- The reload after an interrupted job ------------------------------------------------

T.test("a reload keeps trash/ and the deletes that can be undone, in their places", function()
  local nc = F.current({ F.text(A, "a"), F.text(B, "b"), F.text(C, "c") })
  local p = F.start(nc)
  F.delete(p, B)
  p.reload()
  T.eq({ F.ids(p.st.list), nc.names(D .. "/trash"), p.loads }, { { A, C }, { B .. ".txt" }, 2 })
  F.undo(p, B)
  T.eq({ F.storedIds(nc), F.texts(nc)[B] }, { { A, B, C }, "b" })
end)

T.test("a reload takes the list from the disk, not from memory", function()
  local nc = F.current({ F.text(A, "a"), F.text(B, "b") })
  local p = F.start(nc)
  nc.fs[INDEX] = F.current({ F.text(B, "b"), F.text(A, "a") }).fs[INDEX]
  p.reload()
  T.eq(F.ids(p.st.list), { B, A })
end)

T.test("a blocked store has no pins and refuses every change", function()
  local nc = F.current({ F.text(A, "a") })
  local p = F.start(nc)
  local before = nc.fs[INDEX]
  p.st:block()
  F.create(p, B, "b")
  F.delete(p, A)
  T.eq({ p.st.list, nc.fs[INDEX], F.texts(nc) }, { {}, before, { [A] = "a" } })
end)

-- Create, read and dedup ---------------------------------------------------------------

T.test("a new text is stored byte for byte, with its size and summary in the index", function()
  local body = "\n caff\u{e8}\r\n\0 end \n"
  local nc = F.current({ F.text(B, "b") })
  F.create(F.start(nc), A, body)
  T.eq({ F.storedIds(nc), F.texts(nc)[A] }, { { A, B }, body })
  local rec = nc.json.decode(nc.fs[INDEX]).pins[1]
  T.eq(rec, { id = A, kind = "text", created = 1765700000000, size = 17, preview = "caff\u{e8}   end " })
end)

T.test("a create that cannot write its file or the index leaves no file and says so", function()
  for _, where in ipairs({ "texts/", "pins.json.tmp" }) do
    local nc = F.current({ F.text(B, "b") })
    local p = F.start(nc)
    local before = nc.fs[INDEX]
    nc.failOn("write", where)
    F.create(p, A, "a")
    T.eq({ F.texts(nc), nc.fs[INDEX], F.ids(p.st.list), F.keys(nc) }, { { [B] = "b" }, before, { B }, { "notify.save_failed" } }, where)
  end
end)

local function find(p, body)
  local index
  p.run(function(ctx, st)
    st:findText(ctx, body, function(at)
      index = at
      ctx.done()
    end)
  end)
  return index
end

T.test("dedup compares the bytes of every text with the same size and summary", function()
  local start = string.rep("a", 400)
  local p = F.start(F.current({ F.text(A, start .. "1"), F.text(B, start .. "2"), F.text(C, "a  b"), F.text(E, "a \nb") }))
  T.eq({ find(p, start .. "2"), find(p, start .. "3"), find(p, "a \nb"), find(p, "a\n b") }, { 2, nil, 4, nil })
  T.eq({ find(p, start .. "1"), find(p, start) }, { 1, nil })
end)

T.test("a candidate that cannot be read is not the same text", function()
  local nc = F.current({ F.text(A, "same"), F.text(B, "same") })
  local p = F.start(nc)
  nc.failOn("read", A)
  T.eq(find(p, "same"), 2)
end)

T.test("a read the host refuses is asked again at the next tick: a duplicate is still found", function()
  local nc = F.current({ F.text(A, "same") })
  local p = F.start(nc)
  local real, asked = nc.readFileAsync, 0
  nc.readFileAsync = function(path, cb)
    asked += 1
    return asked > 2 and real(path, cb) or false
  end
  local index = "waiting"
  p.run(function(ctx, st)
    st:findText(ctx, "same", function(at)
      index = at
      ctx.done()
    end)
  end)
  T.eq({ index, asked }, { "waiting", 1 })
  p.st:tick()
  T.eq({ index, asked }, { "waiting", 2 })
  p.st:tick()
  p.st:tick()
  T.eq({ index, asked, #p.failed }, { 1, 3, 0 })
end)

T.test("an Undo does not take a text with the same summary for its own", function()
  local start = string.rep("a", 400)
  local nc = F.current({ F.text(A, start .. "1"), F.text(B, start .. "2") })
  local p = F.start(nc)
  F.delete(p, A)
  F.undo(p, A)
  T.eq({ p.outcome, F.storedIds(nc) }, { "restored", { A, B } })
end)

T.test("readText gives the exact bytes, or nil when the file is gone", function()
  local body = string.rep("x\r\n", 300000) .. "\0"
  local nc = F.current({ F.text(A, body) })
  local p = F.start(nc)
  local got = "none"
  T.truthy(p.st:readText(p.st.list[1], function(contents)
    got = contents
  end))
  T.truthy(got == body)
  nc.fs[file(A)] = nil
  p.st:readText(p.st.list[1], function(contents)
    got = contents
  end)
  T.eq(got, nil)
end)

T.finish()
