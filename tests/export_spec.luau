--!nonstrict
local T = require("./assert")
local export = require("../pinboard/lib/export")
local FakeNc = require("./fake_nc")

T.test("fileBase keeps a plain title", function()
  T.eq(export.fileBase("Shopping list", "x"), "Shopping list")
  T.eq(export.fileBase("Idée à noter €", "x"), "Idée à noter €")
end)

T.test("fileBase replaces every path-hostile character", function()
  T.eq(export.fileBase("a/b\\c:d*e?f\"g<h>i|j", "x"), "a_b_c_d_e_f_g_h_i_j")
  T.eq(export.fileBase("../../etc/passwd", "x"), "_.._etc_passwd")
end)

T.test("fileBase replaces control characters", function()
  T.eq(export.fileBase("a\0b\1c\127d", "x"), "a_b_c_d")
end)

T.test("fileBase collapses whitespace and trims", function()
  T.eq(export.fileBase("  a   b\t\tc\n d  ", "x"), "a b c d")
end)

T.test("fileBase strips leading dots", function()
  T.eq(export.fileBase("...hidden", "x"), "hidden")
  T.eq(export.fileBase(". . name", "x"), "name")
  T.eq(export.fileBase("a.b.", "x"), "a.b.")
end)

T.test("fileBase uses the fallback for an empty result", function()
  T.eq(export.fileBase("", "NoteCard"), "NoteCard")
  T.eq(export.fileBase("   \n\t ", "NoteCard"), "NoteCard")
  T.eq(export.fileBase("....", "NoteCard"), "NoteCard")
  T.eq(export.fileBase("", ""), "note")
  T.eq(export.fileBase("", "a/b"), "a_b")
end)

T.test("fileBase caps at 100 bytes, exactly", function()
  T.eq(#export.fileBase(string.rep("a", 100), "x"), 100)
  T.eq(#export.fileBase(string.rep("a", 101), "x"), 100)
  T.eq(#export.fileBase(string.rep("a", 256), "x"), 100)
end)

T.test("fileBase never splits a multi-byte character at the cap", function()
  -- 99 ASCII bytes then "€": the cut at 100 falls inside the character
  local out = export.fileBase(string.rep("a", 99) .. "€", "x")
  T.eq(out, string.rep("a", 99))
  T.truthy(utf8.len(out) ~= nil)
  out = export.fileBase(string.rep("a", 97) .. "€" .. "zz", "x")
  T.eq(out, string.rep("a", 97) .. "€")
end)

T.test("fileBase trims a space left at the cut", function()
  T.eq(export.fileBase(string.rep("a", 99) .. " b", "x"), string.rep("a", 99))
end)

T.test("uniqueName gives base.txt, then base-2.txt, base-3.txt", function()
  local none = function()
    return false
  end
  T.eq(export.uniqueName("n", {}, none), "n.txt")
  T.eq(export.uniqueName("n", { ["n.txt"] = true }, none), "n-2.txt")
  T.eq(export.uniqueName("n", { ["n.txt"] = true, ["n-2.txt"] = true }, none), "n-3.txt")
end)

T.test("uniqueName checks the disk as well as the batch", function()
  local onDisk = { ["n.txt"] = true, ["n-3.txt"] = true }
  local exists = function(name)
    return onDisk[name] == true
  end
  T.eq(export.uniqueName("n", {}, exists), "n-2.txt")
  T.eq(export.uniqueName("n", { ["n-2.txt"] = true }, exists), "n-4.txt")
end)

T.test("exportText is the title, a blank line, then the body", function()
  T.eq(export.exportText("Title", "line 1\nline 2"), "Title\n\nline 1\nline 2")
  T.eq(export.exportText("", "body"), "\n\nbody")
  T.eq(export.exportText("Title", ""), "Title\n\n")
end)

local DIR = "/out/Pinboard"

local function newNc()
  local nc = FakeNc.new()
  return nc
end

T.test("writeAll creates the folder and writes each file", function()
  local nc = newNc()
  local res, err = export.writeAll(nc, DIR, { { title = "One", body = "b1", fallback = "f1" }, { title = "Two", body = "b2", fallback = "f2" } })
  T.eq({ res, err }, { { names = { "One.txt", "Two.txt" }, failed = 0 }, nil })
  T.truthy(nc.dirs[DIR])
  T.eq(nc.fs[DIR .. "/One.txt"], "One\n\nb1")
  T.eq(nc.fs[DIR .. "/Two.txt"], "Two\n\nb2")
end)

T.test("writeAll leaves no tmp file behind", function()
  local nc = newNc()
  export.writeAll(nc, DIR, { { title = "One", body = "b", fallback = "f" } })
  T.eq(nc.names(DIR), { "One.txt" })
end)

T.test("writeAll writes a hidden tmp first and renames it", function()
  local nc = newNc()
  local seen = {}
  local write = nc.writeFile
  nc.writeFile = function(path, contents)
    table.insert(seen, path)
    return write(path, contents)
  end
  export.writeAll(nc, DIR, { { title = "One", body = "b", fallback = "f" } })
  T.eq(seen, { DIR .. "/.One.txt.tmp" })
end)

T.test("writeAll adds -2 and -3 for equal titles in one batch", function()
  local nc = newNc()
  local item = { title = "Same", body = "b", fallback = "f" }
  local res = export.writeAll(nc, DIR, { item, item, item })
  T.eq(res.names, { "Same.txt", "Same-2.txt", "Same-3.txt" })
end)

T.test("writeAll never overwrites a file already in the folder", function()
  local nc = newNc()
  nc.dirs[DIR] = true
  nc.fs[DIR .. "/Same.txt"] = "mine"
  local res = export.writeAll(nc, DIR, { { title = "Same", body = "b", fallback = "f" } })
  T.eq(res.names, { "Same-2.txt" })
  T.eq(nc.fs[DIR .. "/Same.txt"], "mine")
end)

T.test("writeAll rechecks just before the rename and moves to the next name", function()
  local nc = newNc()
  nc.dirs[DIR] = true
  local write = nc.writeFile
  local raced = false
  nc.writeFile = function(path, contents)
    local ok, err = write(path, contents)
    if not raced then
      -- another program creates the target after our tmp was written
      raced = true
      nc.fs[DIR .. "/Race.txt"] = "someone else"
    end
    return ok, err
  end
  local res = export.writeAll(nc, DIR, { { title = "Race", body = "b", fallback = "f" } })
  T.eq(res.names, { "Race-2.txt" })
  T.eq(nc.fs[DIR .. "/Race.txt"], "someone else")
  T.eq(nc.names(DIR), { "Race-2.txt", "Race.txt" })
end)

T.test("writeAll uses the fallback for an untitled card", function()
  local nc = newNc()
  local res = export.writeAll(nc, DIR, { { title = "", body = "b", fallback = "NoteCard" } })
  T.eq(res.names, { "NoteCard.txt" })
  T.eq(nc.fs[DIR .. "/NoteCard.txt"], "\n\nb")
end)

T.test("writeAll sanitises a hostile title: the file stays inside the folder", function()
  local nc = newNc()
  local res = export.writeAll(nc, DIR, { { title = "../../x", body = "b", fallback = "f" } })
  T.eq(res.names, { "_.._x.txt" })
  T.truthy(nc.fs[DIR .. "/_.._x.txt"])
end)

T.test("writeAll reports a folder that cannot be created", function()
  local nc = newNc()
  nc.failOn("mkdir", DIR)
  local res, err = export.writeAll(nc, DIR, { { title = "One", body = "b", fallback = "f" } })
  T.eq({ res, type(err) }, { nil, "string" })
  T.eq(nc.names(DIR), {})
end)

T.test("writeAll counts a failed write, removes its tmp and keeps going", function()
  local nc = newNc()
  nc.failOn("write", ".Bad.txt.tmp")
  local res = export.writeAll(nc, DIR, {
    { title = "Bad", body = "b", fallback = "f" },
    { title = "Good", body = "b", fallback = "f" },
  })
  T.eq(res, { names = { "Good.txt" }, failed = 1 })
  T.eq(nc.names(DIR), { "Good.txt" })
end)

T.test("writeAll counts a failed rename and removes its tmp", function()
  local nc = newNc()
  nc.failOn("rename", ".Bad.txt.tmp")
  local res = export.writeAll(nc, DIR, {
    { title = "Bad", body = "b", fallback = "f" },
    { title = "Good", body = "b", fallback = "f" },
  })
  T.eq(res, { names = { "Good.txt" }, failed = 1 })
  T.eq(nc.names(DIR), { "Good.txt" })
end)

-- Counts every fileExists the writer makes.
local function countExists(nc)
  local counter = { n = 0 }
  local exists = nc.fileExists
  nc.fileExists = function(path)
    counter.n += 1
    return exists(path)
  end
  return counter
end

T.test("writeAll searches names in linear time for many equal titles on a used folder", function()
  local CARDS = 300
  local nc = newNc()
  nc.dirs[DIR] = true
  -- an earlier export left Same.txt, Same-2.txt ... Same-300.txt behind
  nc.fs[DIR .. "/Same.txt"] = "old"
  for n = 2, CARDS do
    nc.fs[DIR .. "/Same-" .. n .. ".txt"] = "old"
  end
  local items = {}
  for i = 1, CARDS do
    items[i] = { title = "Same", body = "b" .. i, fallback = "f" }
  end
  local counter = countExists(nc)
  local res = export.writeAll(nc, DIR, items)
  T.eq(res.failed, 0)
  T.eq(#res.names, CARDS)
  T.eq(res.names[1], "Same-301.txt")
  T.eq(res.names[CARDS], "Same-600.txt")
  -- one pass over the existing files, then about two checks per card
  T.truthy(counter.n <= 4 * (CARDS + CARDS), "fileExists calls: " .. counter.n)
end)

T.test("writeAll searches names in linear time for many untitled cards", function()
  local CARDS = 300
  local nc = newNc()
  local items = {}
  for i = 1, CARDS do
    items[i] = { title = "", body = "b", fallback = "Untitled" }
  end
  local counter = countExists(nc)
  local res = export.writeAll(nc, DIR, items)
  T.eq(#res.names, CARDS)
  T.eq(res.names[CARDS], "Untitled-300.txt")
  T.truthy(counter.n <= 4 * CARDS, "fileExists calls: " .. counter.n)
end)

T.finish()

-- A batch written in slices: the same names as one writeAll call.
local function sameItems(n)
  local items = {}
  for i = 1, n do
    items[i] = { title = "Same", body = "b" .. i, fallback = "f" }
  end
  return items
end

T.test("begin creates the folder and writes nothing yet", function()
  local nc = newNc()
  local batch = export.begin(nc, DIR, sameItems(3))
  T.truthy(nc.dirs[DIR])
  T.eq(nc.names(DIR), {})
  T.eq(batch.names, {})
  T.eq(batch.failed, 0)
end)

T.test("begin reports a folder that cannot be created", function()
  local nc = newNc()
  nc.failOn("mkdir", DIR)
  local batch, err = export.begin(nc, DIR, sameItems(1))
  T.eq(batch, nil)
  T.truthy(err)
end)

T.test("step writes at most `limit` items and says when the batch is done", function()
  local nc = newNc()
  local batch = export.begin(nc, DIR, sameItems(5))
  T.eq(batch:step(2), false)
  T.eq(#batch.names, 2)
  T.eq(batch:step(2), false)
  T.eq(#batch.names, 4)
  T.eq(batch:step(2), true)
  T.eq(#batch.names, 5)
  T.eq(batch:step(2), true, "a finished batch stays done and writes nothing")
  T.eq(#batch.names, 5)
end)

T.test("slices keep the names unique across the whole batch", function()
  local nc = newNc()
  nc.dirs[DIR] = true
  nc.fs[DIR .. "/Same-2.txt"] = "theirs"
  local batch = export.begin(nc, DIR, sameItems(5))
  while not batch:step(2) do
  end
  T.eq(batch.names, { "Same.txt", "Same-3.txt", "Same-4.txt", "Same-5.txt", "Same-6.txt" })
  T.eq(nc.fs[DIR .. "/Same-2.txt"], "theirs")
end)

T.test("slices search names in linear time, like one call", function()
  local one, sliced = newNc(), newNc()
  local a = countExists(one)
  local b = countExists(sliced)
  export.writeAll(one, DIR, sameItems(60))
  local batch = export.begin(sliced, DIR, sameItems(60))
  while not batch:step(7) do
  end
  T.eq(b.n, a.n)
end)

T.test("slices count a failed file and keep going", function()
  local nc = newNc()
  nc.failOn("write", ".B.txt.tmp")
  local items = {}
  for i, title in ipairs({ "A", "B", "C", "D" }) do
    items[i] = { title = title, body = "b", fallback = "f" }
  end
  local batch = export.begin(nc, DIR, items)
  while not batch:step(1) do
  end
  T.eq(batch.failed, 1)
  T.eq(batch.names, { "A.txt", "C.txt", "D.txt" })
end)

T.test("an empty batch is done at the first step", function()
  local nc = newNc()
  local batch = export.begin(nc, DIR, {})
  T.eq(batch:step(10), true)
end)
