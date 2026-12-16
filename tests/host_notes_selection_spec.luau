--!nonstrict
-- note-from-selection of the real pinboard/service.luau against the fake host:
-- the one command run, the card at the top of the notes board, every refusal, the
-- queue order and an open draft. Run it through tests/run.sh, which hands the
-- entry sources in.
local T = require("./assert")
local FakeHost = require("./fake_host")
local Fixture = require("./notes_panel_fixture")
local Json = require("./fake_json")
local notes = require("../pinboard/lib/notes")

local X = Fixture.new(FakeHost.args(...))
local card, many, boot = X.card, X.many, X.boot
local published, publishedIds = X.published, X.publishedIds
local A, B = Fixture.A, Fixture.B
local CMD_KEY = Fixture.CMD_KEY

local COMMAND = "wl-paste --primary --no-newline && printf ."
local EXPORT_DIR = "/home/torvaldz/Documents/Pinboard"

-- The host trims trailing \n and \r from a command's stdout
-- (noctalia-v5 v5.7.0, system/process.cpp:84-88, :588). The fake does not, so
-- the runner applies it: without the sentinel a selection would lose its
-- line endings and the specs below would fail.
local function hostTrim(s)
  return (s:gsub("[\r\n]+$", ""))
end

-- A runner that plays the shell for the one command: `sel.text` is what the
-- primary selection holds; `sel.result` replaces the whole result.
local function runner(sel)
  return function(cmd)
    if sel.start == false then
      return false
    elseif sel.hang then
      return { hang = true }
    elseif sel.result ~= nil then
      return sel.result
    end
    local out = sel.text
    if cmd:sub(-#"&& printf .") == "&& printf ." then
      out ..= "."
    end
    return { stdout = hostTrim(out) }
  end
end

-- A booted host with wl-paste present and a selection ready.
local function setup(list, text, prepare)
  local sel = { text = text or "" }
  local h, svc, pnl = boot(list, function(host)
    host.nc.commands["wl-paste"] = true
    host.runner = runner(sel)
    if prepare ~= nil then
      prepare(host)
    end
  end)
  h:resetOps()
  return h, svc, pnl, sel
end

local function send(h, svc)
  svc:ipc("note-from-selection")
  h:drain()
end

local function orderIds(h)
  return notes.decodeOrder(Json.decode(h.nc.fs[h.dataDir .. "/notes-order.json"]))
end

local function stored(h, id)
  local bytes = h.nc.fs[h.dataDir .. "/notes/" .. id .. ".json"]
  return bytes ~= nil and notes.decodeCard(Json.decode(bytes), id) or nil
end

local function noteBodies(h)
  local out = {}
  for _, n in ipairs(h.notes) do
    table.insert(out, n.body)
  end
  return out
end

local function cardFiles(h)
  return #h.nc.names(h.dataDir .. "/notes")
end

local function rev(h, key)
  return Json.decode(h.state[key]).rev
end

-- The first card of the notes board, as stored on disk.
local function top(h)
  local id = orderIds(h)[1]
  return id, stored(h, id)
end

-- Creates ----------------------------------------------------------------

T.test("the command runs once as the constant string, 5000 ms, and a card lands on top", function()
  local h, svc = setup({ card(A), card(B) }, "Shopping list\nmilk\neggs")
  send(h, svc)
  T.eq(#h.runs, 1)
  T.eq(h.runs[1].cmd, COMMAND)
  T.eq(h.runs[1].argv, { "/bin/sh", "-c", COMMAND })
  T.eq(h.runs[1].timeout, 5000)
  local id, made = top(h)
  T.eq(orderIds(h), { id, A, B })
  T.eq({ made.title, made.body, made.color }, { "Shopping list", "Shopping list\nmilk\neggs", "yellow" })
  T.eq(publishedIds(h), { id, A, B })
  T.eq(published(h).notes[1].title, "Shopping list")
  T.eq(noteBodies(h), { "notify.note_from_selection" })
  T.eq(h.notes[1].kind, "info")
end)

T.test("nothing but the card file and the order file is written: no export, no temporary selection file", function()
  local h, svc = setup({ card(A) }, "text")
  send(h, svc)
  local id = top(h)
  local allowed = {
    [h.dataDir .. "/notes/" .. id .. ".json.tmp"] = true,
    [h.dataDir .. "/notes/" .. id .. ".json"] = true,
    [h.dataDir .. "/notes-order.json.tmp"] = true,
    [h.dataDir .. "/notes-order.json"] = true,
  }
  for _, op in ipairs(h.fileOps) do
    T.truthy(allowed[op.path], "unexpected write: " .. op.op .. " " .. op.path)
  end
  T.eq(h.nc.names(EXPORT_DIR), {})
end)

T.test("the body is the selection byte for byte, line endings and a final dot included", function()
  local cases = {
    { "hello\n", "hello" },
    { "hello\r\n", "hello" },
    { "hello\n\n\n", "hello" },
    { "\n\nlead", "" },
    { "ends.", "ends." },
    { "wait...\n", "wait..." },
    { "caff\xC3\xA8 \xE2\x82\xAC\n", "caffè €" },
    { "  padded  ", "padded" },
  }
  for _, case in ipairs(cases) do
    local h, svc = setup({ card(A) }, case[1])
    send(h, svc)
    local _, made = top(h)
    T.eq(made.body, case[1], "body of " .. T.show(case[1]))
    T.eq(made.title, case[2], "title of " .. T.show(case[1]))
  end
end)

T.test("a blank first line gives an empty title and keeps the whole body", function()
  local h, svc = setup({ card(A) }, "\nsecond line\nthird")
  send(h, svc)
  local _, made = top(h)
  T.eq({ made.title, made.body }, { "", "\nsecond line\nthird" })
end)

T.test("a long first line is cut for the title only, on a character boundary", function()
  local line = string.rep("€", 200)
  local h, svc = setup({ card(A) }, line .. "\nrest")
  send(h, svc)
  local _, made = top(h)
  T.eq(#made.title, 255)
  T.truthy(utf8.len(made.title) ~= nil)
  T.eq(made.body, line .. "\nrest")
end)

T.test("a created card raises the notes rev by one and leaves the snapshot alone", function()
  local h, svc = setup({ card(A) }, "text")
  local notesBefore, snapBefore = rev(h, Fixture.NOTES_KEY), rev(h, "pinboard.snapshot")
  send(h, svc)
  T.eq(rev(h, Fixture.NOTES_KEY), notesBefore + 1)
  T.eq(rev(h, "pinboard.snapshot"), snapBefore)
end)

T.test("two commands make two cards", function()
  local h, svc = setup({ card(A) }, "same")
  send(h, svc)
  send(h, svc)
  T.eq(published(h).count, 3)
  T.eq(noteBodies(h), { "notify.note_from_selection", "notify.note_from_selection" })
end)

T.test("the body cap: 4096 bytes make a card, 4097 do not", function()
  local h, svc = setup({ card(A) }, string.rep("a", 4096))
  send(h, svc)
  T.eq(published(h).count, 2)
  local over, svc2 = setup({ card(A) }, string.rep("a", 4097))
  send(over, svc2)
  T.eq(published(over).count, 1)
  T.eq(cardFiles(over), 1)
  T.eq(noteBodies(over), { "notify.selection_too_large" })
  T.eq(over.notes[1].kind, "error")
  T.eq(svc2.trCalls[#svc2.trCalls], { key = "notify.selection_too_large", subst = { limit = 4 } })
end)

T.test("pinboard.cmd carries the verb too, without an id", function()
  local h, svc = setup({ card(A) }, "from the channel")
  svc.nc.state.set(CMD_KEY, { action = "note-from-selection", seq = 1, src = "panel" })
  h:drain()
  T.eq(published(h).count, 2)
  T.eq(published(h).notes[1].title, "from the channel")
end)

-- Refusals ------------------------------------------------------------------

-- Each refusal: one notification, nothing created, and the queue still runs.
local REFUSALS = {
  { name = "nothing is copied", result = { exitCode = 1, stderr = "Nothing is copied\n" }, key = "notify.selection_empty", error = false },
  { name = "only the sentinel", text = "", key = "notify.selection_empty", error = false },
  { name = "only whitespace", text = "  \n\t\r\n ", key = "notify.selection_empty", error = false },
  { name = "a failed exit", result = { exitCode = 1, stderr = "boom" }, key = "notify.selection_failed", error = true },
  { name = "exit 0 without the sentinel", result = { stdout = "hello" }, key = "notify.selection_failed", error = true },
  { name = "a process that did not start", start = false, key = "notify.selection_failed", error = true },
  { name = "a truncated stdout", result = { stdout = "abc", stdoutTruncated = true }, key = "notify.selection_too_large", error = true },
  { name = "a NUL byte", text = "bin\0ary", key = "notify.selection_not_text", error = true },
  { name = "invalid UTF-8", text = "bad \255 byte", key = "notify.selection_not_text", error = true },
}

for _, case in ipairs(REFUSALS) do
  T.test("refused: " .. case.name .. ": one notification, nothing created, the next command works", function()
    local h, svc, _, sel = setup({ card(A) }, case.text)
    sel.result, sel.start = case.result, case.start
    local order = orderIds(h)
    send(h, svc)
    T.eq(noteBodies(h), { case.key })
    T.eq(h.notes[1].kind, case.error and "error" or "info")
    T.eq({ orderIds(h), cardFiles(h), published(h).count }, { order, 1, 1 })
    T.eq(#h.fileOps, 0)
    sel.result, sel.start, sel.text = nil, nil, "next"
    send(h, svc)
    T.eq(published(h).count, 2)
    T.eq(noteBodies(h)[2], "notify.note_from_selection")
  end)
end

T.test("refused: a timeout is a failure, reported at the deadline, and the queue goes on", function()
  local h, svc, _, sel = setup({ card(A) }, "x")
  sel.hang = true
  send(h, svc)
  h:advance(4999)
  T.eq(#h.notes, 0)
  h:advance(1)
  T.eq(noteBodies(h), { "notify.selection_failed" })
  T.eq(published(h).count, 1)
  sel.hang = nil
  send(h, svc)
  T.eq(published(h).count, 2)
end)

T.test("refused: wl-paste missing notifies, spawns nothing and creates nothing", function()
  local h, svc = setup({ card(A) }, "text", function(host)
    host.nc.commands["wl-paste"] = nil
  end)
  send(h, svc)
  T.eq(#h.runs, 0)
  T.eq(noteBodies(h), { "notify.selection_no_wl_paste" })
  T.eq({ published(h).count, #h.fileOps }, { 1, 0 })
  send(h, svc)
  T.eq(noteBodies(h), { "notify.selection_no_wl_paste", "notify.selection_no_wl_paste" })
end)

T.test("refused: at 150 cards the limit is notified and nothing is created", function()
  local h, svc = setup(many(150), "text")
  send(h, svc)
  T.eq(noteBodies(h), { "notify.notes_limit" })
  T.eq({ published(h).count, #h.fileOps }, { 150, 0 })
  send(h, svc)
  T.eq(noteBodies(h), { "notify.notes_limit", "notify.notes_limit" })
end)

T.test("refused: a blocked store notifies once and creates nothing", function()
  local h, svc = setup({ card(A) }, "text", function(host)
    host.nc.failOn("list", "/notes")
  end)
  local before, notesRev = #h.notes, rev(h, Fixture.NOTES_KEY)
  send(h, svc)
  T.eq(#h.notes, before + 1)
  T.eq(h.notes[#h.notes].body, "notify.notes_unreadable")
  T.eq(rev(h, Fixture.NOTES_KEY), notesRev, "nothing was published")
  T.eq(#h.fileOps, 0)
  send(h, svc)
  T.eq(#h.notes, before + 2)
  T.eq(h.notes[#h.notes].body, "notify.notes_unreadable")
end)

T.test("a failed order write leaves no card file and no confirmation, and the next command works", function()
  local h, svc = setup({ card(A) }, "text")
  h.nc.failOn("write", "notes-order.json.tmp")
  send(h, svc)
  T.eq(noteBodies(h), { "notify.save_failed" })
  T.eq({ cardFiles(h), published(h).count }, { 1, 1 })
  h.nc.clearFailures()
  send(h, svc)
  T.eq(noteBodies(h), { "notify.save_failed", "notify.note_from_selection" })
  T.eq(published(h).count, 2)
end)

-- Queue order -----------------------------------------------------------------

T.test("a command sent before the load finishes creates its card after the load", function()
  local sel = { text = "early" }
  local h = FakeHost.new(X.entries())
  X.seedNotes(h, { card(A), card(B) })
  h.nc.commands["wl-paste"] = true
  h.runner = runner(sel)
  local svc = h:start("service")
  svc:ipc("note-from-selection")
  h:drain()
  local id = orderIds(h)[1]
  T.eq(orderIds(h), { id, A, B })
  T.eq(publishedIds(h), { id, A, B })
  T.eq(published(h).ready, true)
end)

T.test("Export all right after it exports the new card too", function()
  local h, svc = setup({ card(A), card(B) }, "Fresh\nbody")
  svc:ipc("note-from-selection")
  svc:ipc("note-export-all")
  h:drain()
  T.eq(published(h).count, 3)
  T.eq(h.nc.names(EXPORT_DIR), { "Fresh.txt", "Title " .. A .. ".txt", "Title " .. B .. ".txt" })
end)

-- The open panel ---------------------------------------------------------------

T.test("an open draft survives the new card and is then saved", function()
  local h, svc, pnl = setup({ card(A) }, "from selection")
  pnl:click("note-new")
  h:drain()
  pnl:type(X.titleKey(pnl), "Draft")
  h:drain()
  send(h, svc)
  T.eq(published(h).count, 2)
  T.eq(pnl:find(X.titleKey(pnl)).props.value, "Draft")
  T.eq(published(h).notes[1].title, "from selection")
  X.waitAndTick(h, pnl, 800)
  T.eq(published(h).count, 3)
  T.eq(published(h).notes[1].title, "Draft")
  T.eq(published(h).notes[2].title, "from selection")
end)

T.test("a reserved draft is still created when the new card took the 150th place", function()
  local h, svc, pnl = setup(many(149), "from selection")
  pnl:click("note-new")
  h:drain()
  send(h, svc)
  T.eq(published(h).count, 150)
  pnl:type(X.titleKey(pnl), "Draft")
  h:drain()
  X.waitAndTick(h, pnl, 800)
  T.eq(published(h).count, 151)
  T.eq(published(h).notes[1].title, "Draft")
end)

T.finish()
