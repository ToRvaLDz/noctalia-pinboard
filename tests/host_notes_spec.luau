--!nonstrict
-- The NoteCard half of the real pinboard/service.luau against the fake host:
-- the published summaries, note-open / note-new answers, the autosave channel,
-- the ordering of a save before a command, delete with Undo, the failed
-- rollback, the limit, the blocked store and the export. Run it through
-- tests/run.sh, which hands the entry sources in.
local T = require("./assert")
local FakeHost = require("./fake_host")
local Json = require("./fake_json")
local notes = require("../pinboard/lib/notes")

local BASE = FakeHost.args(...)

local A = "1a-00000001"
local B = "1b-00000002"
local C = "1c-00000003"
local D = "1d-00000004"
local NOTES_KEY = "pinboard.notes"
local BODY_KEY = "pinboard.note_body"
local SAVE_KEY = "pinboard.note_save"
local CMD_KEY = "pinboard.cmd"

local function entries()
  local out = {}
  for name, entry in pairs(BASE) do
    out[name] = entry
  end
  out.probe = { src = "", kind = "service", chunk = "@inline/probe.luau" }
  return out
end

local function card(id, over)
  local c = { id = id, title = "Title " .. id, body = "body " .. id, color = "green", created = 100, updated = 200 }
  for k, v in pairs(over or {}) do
    c[k] = v
  end
  return c
end

local function gen(n)
  return string.format("%x-%08x", 4096 + n, n)
end

-- Writes notes/<id>.json for each card and the order file, before the service starts.
local function seedNotes(h, list)
  local order = {}
  for i, c in ipairs(list) do
    h:putFile(h.dataDir .. "/notes/" .. c.id .. ".json", Json.encode(notes.encodeCard(c)))
    order[i] = c.id
  end
  h:putFile(h.dataDir .. "/notes-order.json", Json.encode(notes.encodeOrder(order)))
  h.nc.dirs[h.dataDir .. "/notes"] = true
  h.nc.dirs[h.dataDir .. "/trash"] = true
end

-- A host with the service (and a probe runtime that records the answers on
-- pinboard.note_body) started and idle.
local function boot(list, prepare)
  local h = FakeHost.new(entries())
  if list ~= nil then
    seedNotes(h, list)
  end
  if prepare ~= nil then
    prepare(h)
  end
  local svc = h:start("service")
  local probe = h:start("probe")
  probe.answers = {}
  probe.nc.state.watch(BODY_KEY, function(answer)
    table.insert(probe.answers, answer)
  end)
  h:drain()
  return h, svc, probe
end

-- The panel's way of writing: its own seq counter per key, nothing drained.
local function panel(h, svc)
  local cmdSeq, saveSeq = 0, 0
  local p = {}
  function p.cmd(action, id, arg)
    cmdSeq += 1
    svc.nc.state.set(CMD_KEY, { action = action, id = id, arg = arg, seq = cmdSeq, src = "panel" })
    return cmdSeq
  end
  function p.save(id, fields)
    saveSeq += 1
    local payload = { id = id, title = "t", body = "b", color = "blue", create = false, seq = saveSeq, src = "panel" }
    for k, v in pairs(fields or {}) do
      payload[k] = v
    end
    svc.nc.state.set(SAVE_KEY, payload)
    return saveSeq
  end
  function p.settle()
    h:drain()
  end
  return p
end

local function published(h)
  local json = h.state[NOTES_KEY]
  return json ~= nil and (Json.decode(json)) or nil
end

local function ids(list)
  local out = {}
  for i, entry in ipairs(list or {}) do
    out[i] = entry.id
  end
  return out
end

local function publishedIds(h)
  return ids(published(h).notes)
end

local function noteFile(h, id)
  return h.nc.fs[h.dataDir .. "/notes/" .. id .. ".json"]
end

local function stored(h, id)
  local bytes = noteFile(h, id)
  return bytes ~= nil and notes.decodeCard(Json.decode(bytes), id) or nil
end

local function storedOrder(h)
  local bytes = h.nc.fs[h.dataDir .. "/notes-order.json"]
  return bytes ~= nil and notes.decodeOrder(Json.decode(bytes)) or nil
end

local function trashFile(h, id)
  return h.nc.fs[h.dataDir .. "/trash/note-" .. id .. ".json"]
end

local function logged(rt, needle)
  for _, line in ipairs(rt.logs) do
    if line:find(needle, 1, true) then
      return true
    end
  end
  return false
end

local function bodies(notesList)
  local out = {}
  for _, n in ipairs(notesList) do
    table.insert(out, n.body)
  end
  return out
end

local function noteBodies(h)
  local out = {}
  for _, n in ipairs(h.notes) do
    table.insert(out, n.body)
  end
  return out
end

-- Startup and publish --------------------------------------------------

T.test("startup: the first notes publish is not ready, the load makes it ready with the cards", function()
  local h = FakeHost.new(entries())
  seedNotes(h, { card(A), card(B) })
  h:start("service")
  T.eq(published(h), { rev = 1, ready = false, blocked = false, count = 0, notes = {} })
  h:drain()
  local p = published(h)
  T.eq({ p.rev, p.ready, p.blocked, p.count }, { 2, true, false, 2 })
  T.eq(ids(p.notes), { A, B })
end)

T.test("startup: the notes rev continues across a reload of the service", function()
  local h = boot({ card(A) })
  T.eq(published(h).rev, 2)
  h:reload("service")
  T.eq(published(h).rev, 3)
  h:drain()
  T.eq({ published(h).rev, published(h).ready }, { 4, true })
end)

T.test("a first run with no notes at all is ready and empty, not blocked", function()
  local h = boot()
  local p = published(h)
  T.eq({ p.ready, p.blocked, p.count, #p.notes }, { true, false, 0, 0 })
end)

T.test("pinboard.notes carries summaries only: no body, a bounded preview", function()
  local h = boot({ card(A, { body = string.rep("x", 4000) }), card(B) })
  local raw = h.state[NOTES_KEY]
  T.eq(raw:find('"body"', 1, true), nil)
  T.falsy(raw:find(string.rep("x", 301), 1, true))
  T.eq(#raw < 2000, true)
  local first = published(h).notes[1]
  T.eq(first, { id = A, title = "Title " .. A, preview = string.rep("x", 300), color = "green", created = 100, updated = 200, seq = 0 })
end)

T.test("a store that cannot be listed publishes the error state, never the empty one", function()
  local h = boot(nil, function(host)
    host.nc.dirs[host.dataDir .. "/notes"] = true
    host.nc.failOn("list", "/notes")
  end)
  local p = published(h)
  T.eq({ p.ready, p.blocked, p.count }, { true, true, 0 })
  T.eq(noteBodies(h), { "notify.notes_unreadable" })
end)

-- note-open and note-new answers -----------------------------------------------

T.test("note-open answers on pinboard.note_body with the writer's src and seq and the body", function()
  local h, svc, probe = boot({ card(A, { body = "the text" }) })
  local panelSide = panel(h, svc)
  local req = panelSide.cmd("note-open", A)
  panelSide.settle()
  T.eq(probe.answers, { { id = A, src = "panel", req = req, body = "the text", seq = 0 } })
end)

T.test("two note-open for one card with a save between: each echoes its own req and body", function()
  local h, svc, probe = boot({ card(A, { body = "old" }) })
  local panelSide = panel(h, svc)
  local first = panelSide.cmd("note-open", A)
  local saveSeq = panelSide.save(A, { title = "t", body = "new", color = "green" })
  local second = panelSide.cmd("note-open", A)
  panelSide.settle()
  T.eq(probe.answers, {
    { id = A, src = "panel", req = first, body = "old", seq = 0 },
    { id = A, src = "panel", req = second, body = "new", seq = saveSeq },
  })
end)

T.test("note-open of an unknown id answers missing", function()
  local h, svc, probe = boot({ card(A) })
  local panelSide = panel(h, svc)
  local req = panelSide.cmd("note-open", B)
  panelSide.settle()
  T.eq(probe.answers, { { id = B, src = "panel", req = req, missing = true } })
end)

T.test("note-new answers with an empty body and writes nothing", function()
  local h, svc, probe = boot({ card(A) })
  local panelSide = panel(h, svc)
  local req = panelSide.cmd("note-new", B)
  panelSide.settle()
  T.eq(probe.answers, { { id = B, src = "panel", req = req, body = "", seq = 0 } })
  T.eq(noteFile(h, B), nil)
  T.eq(storedOrder(h), { A })
  T.eq(publishedIds(h), { A })
end)

T.test("note-new and note-open over IPC are rejected with a log line", function()
  local h, svc, probe = boot({ card(A) })
  svc:ipc("note-new", B)
  svc:ipc("note-open", A)
  h:drain()
  T.eq(probe.answers, {})
  T.truthy(logged(svc, "rejected command note-new"))
  T.truthy(logged(svc, "rejected command note-open"))
end)

-- The limit (B13) -------------------------------------------------------------

local function many(n)
  local list = {}
  for i = 1, n do
    list[i] = card(gen(i), { updated = 1000 - i })
  end
  return list
end

T.test("B13: note-new is refused at 150 cards and nothing is written", function()
  local h, svc, probe = boot(many(150))
  local panelSide = panel(h, svc)
  local before = storedOrder(h)
  local req = panelSide.cmd("note-new", A)
  panelSide.settle()
  T.eq(probe.answers, { { id = A, src = "panel", req = req, refused = "limit" } })
  T.eq(noteFile(h, A), nil)
  T.eq(storedOrder(h), before)
  T.eq(published(h).count, 150)
end)

T.test("B13: note-new is allowed at 149 cards", function()
  local h, svc, probe = boot(many(149))
  local panelSide = panel(h, svc)
  panelSide.cmd("note-new", A)
  panelSide.settle()
  T.eq(probe.answers[1].refused, nil)
  T.eq(probe.answers[1].body, "")
end)

T.test("B13: note-new is refused while the store is blocked, and nothing is written", function()
  local h, svc, probe = boot({ card(A) }, function(host)
    host.nc.failOn("list", "/notes")
  end)
  local panelSide = panel(h, svc)
  local req = panelSide.cmd("note-new", B)
  panelSide.settle()
  T.eq(probe.answers, { { id = B, src = "panel", req = req, refused = "blocked" } })
  T.eq(noteFile(h, B), nil)
end)

T.test("a create save at the limit is refused and notified, one past the limit is not created", function()
  local h, svc = boot(many(150))
  local panelSide = panel(h, svc)
  panelSide.save(A, { create = true, title = "x" })
  panelSide.settle()
  T.eq(noteFile(h, A), nil)
  T.eq(published(h).count, 150)
  T.eq(noteBodies(h), { "notify.notes_limit" })
end)

T.test("an id reserved at 149 is created even after the last place was taken", function()
  local h, svc, probe = boot(many(149))
  local panelSide = panel(h, svc)
  panelSide.cmd("note-new", A)
  panelSide.settle()
  T.eq(probe.answers[1].body, "")
  panelSide.cmd("note-new", B)
  panelSide.save(B, { create = true, title = "second" })
  panelSide.settle()
  T.eq(published(h).count, 150)
  panelSide.save(A, { create = true, title = "first" })
  panelSide.settle()
  T.eq(stored(h, A).title, "first")
  T.eq(published(h).count, 151)
end)

-- The autosave channel ------------------------------------------------------

T.test("a save of a held card writes it, publishes it with its seq and keeps the order", function()
  local h, svc = boot({ card(A), card(B) })
  local panelSide = panel(h, svc)
  local seq = panelSide.save(B, { title = "new title", body = "new body", color = "pink" })
  panelSide.settle()
  local c = stored(h, B)
  T.eq({ c.title, c.body, c.color }, { "new title", "new body", "pink" })
  local summary = published(h).notes[2]
  T.eq({ summary.id, summary.title, summary.preview, summary.color, summary.seq }, { B, "new title", "new body", "pink", seq })
  T.eq(publishedIds(h), { A, B })
  T.eq(storedOrder(h), { A, B })
end)

T.test("a create save adds the card at the top and writes the order", function()
  local h, svc = boot({ card(A) })
  local panelSide = panel(h, svc)
  panelSide.save(B, { create = true, title = "fresh", body = "text", color = "teal" })
  panelSide.settle()
  T.eq(publishedIds(h), { B, A })
  T.eq(storedOrder(h), { B, A })
  T.eq(stored(h, B).color, "teal")
end)

T.test("two creates before the publish give one card", function()
  local h, svc = boot({ card(A) })
  local panelSide = panel(h, svc)
  panelSide.save(B, { create = true, title = "one" })
  panelSide.save(B, { create = true, title = "two" })
  panelSide.settle()
  T.eq(publishedIds(h), { B, A })
  T.eq(stored(h, B).title, "two")
  T.eq(storedOrder(h), { B, A })
end)

T.test("a failed create is notified and retried by the next save", function()
  local h, svc = boot({ card(A) })
  local panelSide = panel(h, svc)
  h.nc.failOn("write", B .. ".json.tmp")
  panelSide.save(B, { create = true, title = "one" })
  panelSide.settle()
  T.eq(noteBodies(h), { "notify.save_failed" })
  T.eq(publishedIds(h), { A })
  h.nc.clearFailures()
  panelSide.save(B, { create = true, title = "one" })
  panelSide.settle()
  T.eq(publishedIds(h), { B, A })
end)

T.test("an unknown id without create is rejected and logged", function()
  local h, svc = boot({ card(A) })
  local panelSide = panel(h, svc)
  panelSide.save(B, { create = false })
  panelSide.settle()
  T.eq(noteFile(h, B), nil)
  T.eq(publishedIds(h), { A })
  T.truthy(logged(svc, "note save for " .. B .. " rejected: unknown"))
end)

T.test("an over-cap save is rejected and notified, and the stored card is untouched", function()
  local h, svc = boot({ card(A) })
  local panelSide = panel(h, svc)
  local before = noteFile(h, A)
  panelSide.save(A, { body = string.rep("b", 4097) })
  panelSide.save(A, { title = string.rep("t", 257) })
  panelSide.settle()
  T.eq(noteFile(h, A), before)
  T.eq(noteBodies(h), { "notify.note_too_large", "notify.note_too_large" })
  T.truthy(logged(svc, "rejected note save: caps"))
end)

T.test("a body and a title exactly at the caps are saved", function()
  local h, svc = boot({ card(A) })
  local panelSide = panel(h, svc)
  panelSide.save(A, { body = string.rep("b", 4096), title = string.rep("t", 256) })
  panelSide.settle()
  T.eq(#stored(h, A).body, 4096)
  T.eq(noteBodies(h), {})
end)

T.test("a malformed save is rejected without a notification", function()
  local h, svc = boot({ card(A) })
  local panelSide = panel(h, svc)
  panelSide.save("../x", { create = true })
  panelSide.save(A, { create = "yes" })
  panelSide.settle()
  T.eq(noteBodies(h), {})
  T.truthy(logged(svc, "rejected note save: invalid"))
end)

T.test("a save runs whatever its seq: the same seq again, a lower one and none are all applied", function()
  local h, svc = boot({ card(A) })
  local function put(title, seq)
    svc.nc.state.set(SAVE_KEY, { id = A, title = title, body = "b", color = "blue", create = false, seq = seq, src = "panel" })
    h:drain()
  end
  put("t1", 5)
  T.eq(stored(h, A).title, "t1")
  put("t2", 5)
  T.eq(stored(h, A).title, "t2", "the same seq again")
  put("t3", 4)
  T.eq(stored(h, A).title, "t3", "a lower seq")
  put("t4", nil)
  T.eq(stored(h, A).title, "t4", "no seq")
end)

T.test("a save already stored when the service starts is not replayed", function()
  local h = FakeHost.new(entries())
  seedNotes(h, { card(A) })
  h:setState(SAVE_KEY, { id = A, title = "stored", body = "b", color = "blue", create = false, seq = 5, src = "panel" })
  local svc = h:start("service")
  h:drain()
  T.eq(stored(h, A).title, "Title " .. A)
  svc.nc.state.set(SAVE_KEY, { id = A, title = "t6", body = "b", color = "blue", create = false, seq = 6, src = "panel" })
  h:drain()
  h:reload("service")
  h:drain()
  T.eq(stored(h, A).title, "t6", "a reload does not replay the stored save")
  svc.nc.state.set(SAVE_KEY, { id = A, title = "t7", body = "b", color = "blue", create = false, seq = 1, src = "panel" })
  h:drain()
  T.eq(stored(h, A).title, "t7", "a save after the reload runs, whatever its seq")
end)

T.test("the same save sent twice writes the card file once and keeps updated", function()
  local h, svc = boot({ card(A) })
  local panelSide = panel(h, svc)
  panelSide.save(A, { title = "same", body = "text", color = "pink" })
  panelSide.settle()
  local written = noteFile(h, A)
  local updated = stored(h, A).updated
  h:advance(5000)
  h:resetOps()
  panelSide.save(A, { title = "same", body = "text", color = "pink" })
  panelSide.settle()
  T.eq(h.fileOps, {}, "no file call for the repeat")
  T.eq(noteFile(h, A), written)
  T.eq(stored(h, A).updated, updated)
end)

T.test("a save while the store is blocked is refused and notified", function()
  local h, svc = boot({ card(A) }, function(host)
    host.nc.failOn("list", "/notes")
  end)
  local panelSide = panel(h, svc)
  local before = noteFile(h, A)
  panelSide.save(A, { title = "x" })
  panelSide.settle()
  T.eq(noteFile(h, A), before)
  T.eq(noteBodies(h), { "notify.notes_unreadable", "notify.notes_unreadable" })
end)

-- N10: a save before a command in the same tick -----------------------------------

T.test("N10: a save then a delete in one tick stages the new text, and Undo brings it back", function()
  local h, svc = boot({ card(A, { body = "old" }), card(B) })
  local panelSide = panel(h, svc)
  panelSide.save(A, { title = "t", body = "new text", color = "green" })
  panelSide.cmd("note-delete", A)
  panelSide.settle()
  T.eq(noteFile(h, A), nil)
  T.eq(notes.decodeCard(Json.decode(trashFile(h, A)), A).body, "new text")
  T.eq(publishedIds(h), { B })
  h:action(h.notes[1], "undo_note")
  h:drain()
  T.eq(stored(h, A).body, "new text")
  T.eq(publishedIds(h), { A, B })
end)

T.test("N10: a save then an open in one tick answers with the new text", function()
  local h, svc, probe = boot({ card(A, { body = "old" }) })
  local panelSide = panel(h, svc)
  panelSide.save(A, { title = "t", body = "newest", color = "green" })
  panelSide.cmd("note-open", A)
  panelSide.settle()
  T.eq(probe.answers[1].body, "newest")
end)

T.test("N10: a save then an export in one tick writes the new text", function()
  local h, svc = boot({ card(A, { title = "Plan", body = "old" }) })
  local panelSide = panel(h, svc)
  panelSide.save(A, { title = "Plan", body = "new text", color = "green" })
  panelSide.cmd("note-export", A)
  panelSide.settle()
  T.eq(h.nc.fs[h.home .. "/Documents/Pinboard/Plan.txt"], "Plan\n\nnew text")
end)

T.test("N10: a create save then note-export-all in one tick exports the new card", function()
  local h, svc = boot({ card(A, { title = "Old", body = "x" }) })
  local panelSide = panel(h, svc)
  panelSide.save(B, { create = true, title = "Fresh", body = "y" })
  panelSide.cmd("note-export-all")
  panelSide.settle()
  T.eq(h.nc.names(h.home .. "/Documents/Pinboard"), { "Fresh.txt", "Old.txt" })
end)

-- Delete, Undo and the failed rollback ----------------------------------------------

T.test("delete raises one NoteCard notification with an Undo action carrying the id", function()
  local h, svc = boot({ card(A), card(B), card(C) })
  panel(h, svc).cmd("note-delete", B)
  h:drain()
  T.eq(publishedIds(h), { A, C })
  T.eq(storedOrder(h), { A, C })
  T.eq(#h.notes, 1)
  T.eq(h.notes[1].kind, "info")
  T.eq(h.notes[1].body, "notify.note_deleted")
  T.eq(h.notes[1].options, {
    actions = { { id = "undo_note", label = "notify.undo" } },
    onAction = "onPinboardNotifyAction",
    context = B,
  })
  h:action(h.notes[1], "undo_note")
  h:drain()
  T.eq(publishedIds(h), { A, B, C })
  T.eq(storedOrder(h), { A, B, C })
  T.eq(#h.notes, 1, "a successful Undo says nothing")
end)

T.test("two delete notifications, each with its own id, undone in both orders", function()
  for _, undo in ipairs({ { 1, 2 }, { 2, 1 } }) do
    local h, svc = boot({ card(A), card(B), card(C) })
    local panelSide = panel(h, svc)
    panelSide.cmd("note-delete", A)
    panelSide.cmd("note-delete", C)
    panelSide.settle()
    T.eq({ h.notes[1].options.context, h.notes[2].options.context }, { A, C })
    for _, n in ipairs(undo) do
      h:action(h.notes[n], "undo_note")
      h:drain()
    end
    T.eq(publishedIds(h), { A, B, C })
    T.eq(storedOrder(h), { A, B, C })
  end
end)

T.test("a delete of an unknown id only logs", function()
  local h, svc = boot({ card(A) })
  panel(h, svc).cmd("note-delete", B)
  h:drain()
  T.eq(#h.notes, 0)
  T.truthy(logged(svc, "note-delete: unknown id " .. B))
end)

T.test("Undo of an unknown id gives note_restore_failed", function()
  local h, svc = boot({ card(A) })
  panel(h, svc).cmd("note-restore", B)
  h:drain()
  T.eq(noteBodies(h), { "notify.note_restore_failed" })
  T.eq(h.notes[1].kind, "error")
end)

T.test("a save after a delete does not bring the card back", function()
  local h, svc = boot({ card(A), card(B) })
  local panelSide = panel(h, svc)
  panelSide.cmd("note-delete", A)
  panelSide.settle()
  panelSide.save(A, { create = true, title = "ghost" })
  panelSide.save(A, { create = false, title = "ghost" })
  panelSide.settle()
  T.eq(noteFile(h, A), nil)
  T.eq(publishedIds(h), { B })
  T.truthy(logged(svc, "note save for " .. A .. " rejected: deleted"))
end)

T.test("a failed rollback notifies, raises no Undo, and a restarted service recovers the card", function()
  local h, svc = boot({ card(A), card(B) })
  local panelSide = panel(h, svc)
  h.nc.failOn("write", "notes-order.json.tmp")
  h.nc.failOn("rename", "trash/note-" .. B .. ".json " .. h.dataDir .. "/notes/" .. B .. ".json")
  panelSide.cmd("note-delete", B)
  panelSide.settle()
  T.eq(noteBodies(h), { "notify.note_delete_failed" })
  T.eq(h.notes[1].options, nil)
  T.eq(publishedIds(h), { A, B }, "the card stays published")
  h.nc.clearFailures()
  h:reload("service")
  h:drain()
  T.eq(publishedIds(h), { A, B })
  T.truthy(noteFile(h, B))
  T.eq(trashFile(h, B), nil)
end)

T.test("move writes the new order and publishes it", function()
  local h, svc = boot({ card(A), card(B), card(C) })
  panel(h, svc).cmd("note-move", C, "before:" .. A)
  h:drain()
  T.eq(storedOrder(h), { C, A, B })
  T.eq(publishedIds(h), { C, A, B })
end)

T.test("note-pin and note-hide reach the store, publish and keep the order file", function()
  local h, svc = boot({ card(A), card(B), card(C) })
  local side = panel(h, svc)
  side.cmd("note-pin", C)
  side.cmd("note-hide", B)
  h:drain()
  T.eq(publishedIds(h), { C, A, B })
  T.eq(storedOrder(h), { A, B, C })
  svc:ipc("note-unpin", C)
  svc:ipc("note-show", B)
  h:drain()
  T.eq(publishedIds(h), { A, B, C })
end)

T.test("a delete or move while blocked is refused and notified", function()
  local h, svc = boot({ card(A), card(B) }, function(host)
    host.nc.failOn("list", "/notes")
  end)
  local panelSide = panel(h, svc)
  local before = noteFile(h, A)
  panelSide.cmd("note-delete", A)
  panelSide.cmd("note-move", B, "before:" .. A)
  panelSide.settle()
  T.eq(noteFile(h, A), before)
  T.eq(noteBodies(h), { "notify.notes_unreadable", "notify.notes_unreadable", "notify.notes_unreadable" })
end)

-- Export ---------------------------------------------------------------

T.test("note-export writes title, a blank line and the body, creating the folder", function()
  local h, svc = boot({ card(A, { title = "Shopping", body = "milk\neggs" }) })
  local dir = h.home .. "/Documents/Pinboard"
  T.eq(h.nc.dirs[dir], nil)
  panel(h, svc).cmd("note-export", A)
  h:drain()
  T.truthy(h.nc.dirs[dir])
  T.eq(h.nc.fs[dir .. "/Shopping.txt"], "Shopping\n\nmilk\neggs")
  T.eq(h.nc.names(dir), { "Shopping.txt" })
  T.eq(#h.notes, 1)
  T.eq(h.notes[1].body, "notify.notes_exported")
  T.eq(svc.trCalls[#svc.trCalls], { key = "notify.notes_exported", plural = true, count = 1, subst = { dir = "~/Documents/Pinboard", count = "1" } })
end)

T.test("export all names conflicts with -2 and -3 and an empty title Untitled", function()
  local h, svc = boot({ card(A, { title = "Same" }), card(B, { title = "Same" }), card(C, { title = "Same" }), card(D, { title = "" }) })
  svc:ipc("note-export-all")
  h:drain()
  T.eq(h.nc.names(h.home .. "/Documents/Pinboard"), { "Same-2.txt", "Same-3.txt", "Same.txt", "Untitled.txt" })
  T.eq(svc.trCalls[#svc.trCalls].count, 4)
end)

T.test("export never overwrites a file already in the folder", function()
  local h, svc = boot({ card(A, { title = "Same", body = "mine" }) }, function(host)
    host:putFile(host.home .. "/Documents/Pinboard/Same.txt", "theirs")
    host.nc.dirs[host.home .. "/Documents/Pinboard"] = true
  end)
  panel(h, svc).cmd("note-export", A)
  h:drain()
  T.eq(h.nc.fs[h.home .. "/Documents/Pinboard/Same.txt"], "theirs")
  T.eq(h.nc.fs[h.home .. "/Documents/Pinboard/Same-2.txt"], "Same\n\nmine")
end)

T.test("export follows the export_dir setting", function()
  local h, svc = boot({ card(A, { title = "One" }) })
  h:setConfig("export_dir", "/srv/out")
  panel(h, svc).cmd("note-export", A)
  h:drain()
  T.eq(h.nc.fs["/srv/out/One.txt"], "One\n\nbody " .. A)
  T.eq(svc.trCalls[#svc.trCalls].subst.dir, "/srv/out")
end)

T.test("a relative export folder is refused and notified", function()
  local h, svc = boot({ card(A) })
  h:setConfig("export_dir", "relative/dir")
  panel(h, svc).cmd("note-export", A)
  h:drain()
  T.eq(noteBodies(h), { "notify.notes_export_failed" })
  T.eq(h.notes[1].kind, "error")
end)

T.test("an export folder that cannot be created is notified", function()
  local h, svc = boot({ card(A) })
  h.nc.failOn("mkdir", "Documents/Pinboard")
  panel(h, svc).cmd("note-export", A)
  h:drain()
  T.eq(noteBodies(h), { "notify.notes_export_failed" })
end)

T.test("a failed file in an export is reported next to the ones that worked", function()
  local h, svc = boot({ card(A, { title = "Bad" }), card(B, { title = "Good" }) })
  h.nc.failOn("write", ".Bad.txt.tmp")
  svc:ipc("note-export-all")
  h:drain()
  T.eq(h.nc.names(h.home .. "/Documents/Pinboard"), { "Good.txt" })
  T.eq(noteBodies(h), { "notify.notes_exported", "notify.notes_export_failed" })
end)

T.test("export of an unknown id, and export all with no cards, only log", function()
  local h, svc = boot()
  local panelSide = panel(h, svc)
  panelSide.cmd("note-export", A)
  panelSide.cmd("note-export-all")
  h:drain()
  T.eq(#h.notes, 0)
  T.truthy(logged(svc, "note-export: unknown id " .. A))
  T.truthy(logged(svc, "note-export-all: no NoteCards"))
end)

-- IPC and dump -------------------------------------------------------------

T.test("ipc: note-delete, note-restore and note-move reach the same jobs as the command key", function()
  local h, svc = boot({ card(A), card(B) })
  svc:ipc("note-delete", A)
  h:drain()
  T.eq(publishedIds(h), { B })
  svc:ipc("note-restore", A)
  h:drain()
  T.eq(publishedIds(h), { A, B })
  svc:ipc("note-move", B .. " before:" .. A)
  h:drain()
  T.eq(storedOrder(h), { B, A })
end)

T.test("dump also logs the notes rev, ready, blocked, count and ids", function()
  local h, svc = boot({ card(A), card(B) })
  svc:ipc("dump")
  h:drain()
  T.truthy(logged(svc, "dump notes rev=2 ready=true blocked=false count=2 ids=" .. A .. "," .. B))
end)

T.test("a command that is not a note verb still runs beside the notes", function()
  local h, svc = boot({ card(A) })
  h:seedPins({ FakeHost.textPin(B, "pinned") })
  h:reload("service")
  h:drain()
  T.eq(h:storedIds(), { B })
  T.eq(publishedIds(h), { A })
end)

T.finish()
