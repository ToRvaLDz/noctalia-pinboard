--!nonstrict
local T = require("./assert")
local fakeNc = require("./fake_nc")
local pins = require("../pinboard/lib/pins")
local clip = require("../pinboard/lib/clipboard")
local Queue = require("../pinboard/lib/queue")
local Storage = require("../pinboard/lib/storage")
local storageLoad = require("../pinboard/lib/storage_load")
local capture = require("../pinboard/lib/capture")
local view = require("../pinboard/lib/view")

local D = "/d"
local MIB = 1048576
local ID1 = "19b1bebd900-00000001"

-- Deterministic stand-in for sha256sum: 64 lowercase hex digits from the bytes.
local function fakeSha(bytes)
  local sum = 5381
  for i = 1, #bytes do
    sum = (sum * 33 + bytes:byte(i)) % 4294967296
  end
  return string.rep(string.format("%08x", sum), 8)
end

-- The whole text of a pin, from its file.
local function fileText(nc, pin)
  return nc.fs[D .. "/texts/" .. pin.id .. ".txt"]
end

-- A fake host whose wl-paste offers `offer` (list-types stdout) and pastes
-- `payload`. Overridable per test: nc.listResult, nc.pasteResult, nc.shaResult.
local function host(opts)
  opts = opts or {}
  local nc = fakeNc.new()
  for _, dir in ipairs({ D, D .. "/images", D .. "/texts", D .. "/trash" }) do
    nc.dirs[dir] = true
  end
  nc.offer = opts.offer or "image/png\n"
  nc.payload = opts.payload or "PNGDATA"
  nc.commands["wl-paste"] = opts.wlPaste ~= false
  nc.runner = function(cmd, self)
    if type(cmd) == "table" and cmd[2] == "--list-types" then
      return self.listResult or { exitCode = 0, stdout = self.offer, stderr = "", timedOut = false }
    elseif type(cmd) == "table" and cmd[1] == "sha256sum" then
      if self.shaResult then
        return self.shaResult
      end
      local bytes = self.fs[cmd[2]] or ""
      return { exitCode = 0, stdout = fakeSha(bytes) .. "  " .. cmd[2] .. "\n", stderr = "", timedOut = false }
    elseif type(cmd) == "string" then
      if self.pasteResult then
        return self.pasteResult
      end
      local path = cmd:match("> '(.-)'$")
      self.fs[path] = self.payload
      return { exitCode = 0, stdout = "", stderr = "", timedOut = false }
    end
  end
  local st = Storage.new({ nc = nc, pins = pins, dir = D, nowMs = nc.nowMs, log = nc.log, notify = nc.notify, later = nc.later, clip = clip, summary = view.summaryPreview, loader = storageLoad })
  st.loaded = true -- the startup job is not part of these specs
  local counter = 0
  local d = {
    nc = nc,
    st = st,
    pins = pins,
    clip = clip,
    notify = nc.notify,
    flags = {},
    later = nc.later,
    published = 0,
    rand = function()
      counter += 1
      return counter
    end,
  }
  d.publish = function()
    d.published += 1
  end
  d.queue = Queue.new({ now = nc.nowMs, log = nc.log, later = nc.later, maxJobMs = 60000 })
  return d, nc, st
end

-- Runs one capture job to completion; returns whether the job ended.
local function pin(d)
  d.queue:push(function(ctx)
    capture.run(ctx, d)
  end)
  return d.queue.current == nil
end

local function ids(list)
  local out = {}
  for i, p in ipairs(list) do
    out[i] = p.id
  end
  return out
end

local function keys(nc)
  local out = {}
  for i, n in ipairs(nc.notes) do
    out[i] = n.key
  end
  return out
end

local function incoming(nc)
  local out = {}
  for _, name in ipairs(nc.names(D .. "/images")) do
    if name:find("^%.incoming%-") then
      table.insert(out, name)
    end
  end
  return out
end

T.test("a png is stored under images/<id>.png with its sha256 and published once", function()
  local d, nc, st = host()
  pin(d)
  T.eq(ids(st.list), { ID1 })
  local p = st.list[1]
  T.eq({ p.kind, p.file, p.mime, p.size, p.sha256 }, { "image", "images/" .. ID1 .. ".png", "image/png", 7, fakeSha("PNGDATA") })
  T.eq(nc.fs[D .. "/images/" .. ID1 .. ".png"], "PNGDATA")
  T.eq({ d.published, incoming(nc), nc.notes }, { 1, {}, {} })
  T.eq(pins.decode(nc.json.decode(nc.fs[D .. "/pins.json"]))[1].id, ID1)
end)

T.test("the image paste uses the hand-written command and the planned timeouts", function()
  local d, nc = host()
  pin(d)
  T.eq(nc.runs[1], { cmd = { "wl-paste", "--list-types" }, timeout = 2000 })
  T.eq(nc.runs[2].cmd, "exec wl-paste --type 'image/png' > '/d/images/.incoming-" .. ID1 .. "'")
  T.eq(nc.runs[2].timeout, 30000)
  T.eq(nc.runs[3].timeout, 10000)
  T.eq(nc.runs[3].cmd[1], "sha256sum")
end)

T.test("a jpeg is stored with the jpg extension and the canonical mime", function()
  local d, nc, st = host({ offer = "image/jpeg\n" })
  pin(d)
  T.eq({ st.list[1].file, st.list[1].mime }, { "images/" .. ID1 .. ".jpg", "image/jpeg" })
end)

T.test("a save failure removes the renamed image and the incoming file and does not publish", function()
  local d, nc, st = host()
  nc.failOn("write", "pins.json.tmp")
  T.truthy(pin(d))
  T.eq({ st.list, nc.names(D .. "/images"), d.published, keys(nc) }, { {}, {}, 0, { "notify.save_failed" } })
end)

T.test("an image over the configured limit is rejected with its size and the limit", function()
  local d, nc, st = host({ payload = string.rep("x", MIB + 1) })
  nc.config.max_image_mb = 1
  pin(d)
  T.eq({ st.list, nc.names(D .. "/images"), d.published }, { {}, {}, 0 })
  T.eq(nc.notes[1], { key = "notify.too_large", subst = { size = "1.1", limit = "1" }, err = true })
end)

T.test("the limit is re-read on every capture, so raising it needs no restart", function()
  local d, nc, st = host({ payload = string.rep("x", MIB + 1) })
  nc.config.max_image_mb = 1
  pin(d)
  nc.config.max_image_mb = 10
  pin(d)
  T.eq(#st.list, 1)
  T.eq(d.published, 1)
end)

T.test("an image of exactly the limit is accepted", function()
  local d, nc, st = host({ payload = string.rep("x", MIB) })
  nc.config.max_image_mb = 1
  pin(d)
  T.eq(#st.list, 1)
end)

T.test("an invalid setting falls back to the 10 MiB default", function()
  local d, nc, st = host({ payload = string.rep("x", 2 * MIB) })
  nc.config.max_image_mb = "banana"
  pin(d)
  T.eq(#st.list, 1)
end)

T.test("a zero-size image is reported empty and leaves nothing behind", function()
  local d, nc, st = host({ payload = "" })
  pin(d)
  T.eq({ st.list, incoming(nc), keys(nc), d.published }, { {}, {}, { "notify.empty" }, 0 })
end)

local function setText(nc, text, offer)
  nc.offer = offer or "text/plain;charset=utf-8\ntext/plain\n"
  nc.payload = text
end

T.test("the same image again moves to the top with no new file and one publish", function()
  local d, nc, st = host()
  pin(d)
  setText(nc, "hello")
  pin(d)
  nc.offer = "image/png\n"
  nc.payload = "PNGDATA"
  pin(d)
  T.eq({ #st.list, st.list[1].kind, d.published }, { 2, "image", 3 })
  T.eq(nc.names(D .. "/images"), { ID1 .. ".png" })
  T.eq(incoming(nc), {})
end)

T.test("a duplicate already at the top still commits and publishes once", function()
  local d, nc, st = host()
  pin(d)
  pin(d)
  T.eq({ #st.list, d.published, incoming(nc) }, { 1, 2, {} })
  T.eq(#pins.decode(nc.json.decode(nc.fs[D .. "/pins.json"])), 1)
end)

T.test("text is stored verbatim through the temp file, without a sha256", function()
  local d, nc, st = host({ offer = "text/plain;charset=utf-8\ntext/plain\nimage/png\n", payload = "line\n" })
  pin(d)
  T.eq(fileText(nc, st.list[1]), "line\n")
  T.eq(st.list[1].kind, "text")
  T.eq(st.list[1].sha256, nil)
  T.eq(d.published, 1)
  T.eq(nc.runs[2].cmd, "exec wl-paste --no-newline --type 'text/plain;charset=utf-8' > '/d/images/.incoming-" .. ID1 .. ".txt'")
  T.eq(nc.runs[2].timeout, 5000)
  T.eq(#nc.runs, 2)
end)

T.test("the text temp file is removed on success", function()
  local d, nc, st = host()
  setText(nc, "hello")
  pin(d)
  T.eq({ #st.list, nc.names(D .. "/images"), nc.fs[D .. "/images/.incoming-" .. ID1 .. ".txt"] }, { 1, {}, nil })
end)

T.test("the text temp file is removed after a dedup hit", function()
  local d, nc, st = host()
  setText(nc, "hello")
  pin(d)
  pin(d)
  T.eq({ #st.list, d.published, nc.names(D .. "/images") }, { 1, 2, {} })
end)

T.test("a duplicate text moves to the top; near-duplicates are distinct pins", function()
  local d, nc, st = host()
  for _, s in ipairs({ "hello", "hello\n", "Hello", "hello" }) do
    setText(nc, s)
    pin(d)
  end
  local texts = {}
  for i, p in ipairs(st.list) do
    texts[i] = fileText(nc, p)
  end
  T.eq(texts, { "hello", "Hello", "hello\n" })
end)

T.test("text keeps a trailing newline and non-ASCII exactly", function()
  local d, nc, st = host()
  setText(nc, "caffè ✓")
  pin(d)
  T.eq(fileText(nc, st.list[1]), "caffè ✓")
end)

T.test("text of exactly 1 MiB is accepted and one byte more is rejected", function()
  local d, nc, st = host()
  setText(nc, string.rep("a", MIB))
  pin(d)
  T.eq(#st.list, 1)
  setText(nc, string.rep("b", MIB + 1))
  pin(d)
  T.eq({ #st.list, keys(nc), nc.names(D .. "/images") }, { 1, { "notify.text_too_large" }, {} })
end)

T.test("invalid UTF-8 text is rejected and leaves no file", function()
  local d, nc, st = host()
  setText(nc, "\xff\xfe")
  pin(d)
  T.eq({ #st.list, keys(nc), nc.names(D .. "/images"), d.published }, { 0, { "notify.text_not_utf8" }, {}, 0 })
end)

T.test("whitespace-only text is reported empty", function()
  local d, nc, st = host()
  setText(nc, " \n\t ")
  pin(d)
  T.eq({ #st.list, keys(nc), nc.names(D .. "/images") }, { 0, { "notify.empty" }, {} })
end)

T.test("text wins over an image offered by the same source", function()
  local d, nc, st = host({ offer = "image/png\ntext/plain\n", payload = "words" })
  pin(d)
  T.eq({ st.list[1].kind, fileText(nc, st.list[1]) }, { "text", "words" })
end)

T.test("a source with no text/plain variant that offers a latin1-only plain text still pastes it", function()
  local d, nc, st = host({ offer = "text/plain;charset=latin1\n", payload = "abc" })
  pin(d)
  T.eq(fileText(nc, st.list[1]), "abc")
  T.truthy(nc.runs[2].cmd:find("--type 'text/plain;charset=latin1'", 1, true))
end)

-- A failed capture must change nothing, leave no .incoming-* and free the queue.
local function assertClean(d, nc, st, key)
  T.eq({ st.list, d.published, incoming(nc), keys(nc) }, { {}, 0, {}, { key } })
  local nextRan = false
  d.queue:push(function(ctx)
    nextRan = true
    ctx.done()
  end)
  T.truthy(nextRan, "the next job runs")
end

-- Makes wl-paste answer with `result` (or refuse to start with false) for the
-- command whose runs satisfy `match`.
local function override(nc, match, result)
  local base = nc.runner
  nc.runner = function(cmd, self, timeout)
    if match(cmd) then
      return result
    end
    return base(cmd, self, timeout)
  end
end

local TMP = D .. "/images/.incoming-"

local function isList(cmd)
  return type(cmd) == "table" and cmd[2] == "--list-types"
end
local function isPaste(cmd)
  return type(cmd) == "string"
end
local function isSha(cmd)
  return type(cmd) == "table" and cmd[1] == "sha256sum"
end
local function res(code, out, err, timedOut)
  return { exitCode = code, stdout = out or "", stderr = err or "", timedOut = timedOut == true }
end

T.test("a list-types process that cannot start ends the job", function()
  local d, nc, st = host()
  override(nc, isList, false)
  pin(d)
  assertClean(d, nc, st, "notify.capture_failed")
end)

T.test("a list-types failure or timeout ends the job", function()
  for _, r in ipairs({ res(1, "", "wl-paste: boom"), res(0, "text/plain", "", true) }) do
    local d, nc, st = host()
    override(nc, isList, r)
    pin(d)
    assertClean(d, nc, st, "notify.capture_failed")
  end
end)

T.test("an empty clipboard is reported empty and creates nothing", function()
  for _, r in ipairs({ res(1, "", "Nothing is copied\n"), res(0, "\n") }) do
    local d, nc, st = host()
    override(nc, isList, r)
    pin(d)
    assertClean(d, nc, st, "notify.empty")
    T.eq(#nc.runs, 1)
  end
end)

T.test("only unpinnable types are reported as such", function()
  local d, nc, st = host({ offer = "application/x-foo\nTARGETS\n" })
  pin(d)
  assertClean(d, nc, st, "notify.nothing_pinnable")
end)

T.test("an image paste that fails, times out or cannot start ends the job cleanly", function()
  for _, r in ipairs({ res(1, "", "wl-paste: boom"), res(0, "", "", true), false }) do
    local d, nc, st = host()
    nc.fs[TMP .. ID1] = "PNGDATA" -- a timed-out paste may still have written data
    override(nc, isPaste, r)
    pin(d)
    assertClean(d, nc, st, "notify.capture_failed")
  end
end)

T.test("a fileInfo error after the paste ends the job and removes the temp file", function()
  local d, nc, st = host()
  nc.failOn("info", ".incoming")
  pin(d)
  assertClean(d, nc, st, "notify.capture_failed")
end)

T.test("a sha256sum failure, timeout, bad output or refusal ends the job cleanly", function()
  local good = fakeSha("PNGDATA") .. "  f\n"
  for _, r in ipairs({ res(1, good, "boom"), res(0, good, "", true), res(0, "not a digest\n"), res(0, ""), false }) do
    local d, nc, st = host()
    override(nc, isSha, r)
    pin(d)
    assertClean(d, nc, st, "notify.capture_failed")
  end
end)

T.test("a rename failure into images/ ends the job and removes the temp file", function()
  local d, nc, st = host()
  nc.failOn("rename", ".incoming-")
  pin(d)
  assertClean(d, nc, st, "notify.capture_failed")
end)

T.test("a text paste that fails or cannot start ends the job cleanly", function()
  for _, r in ipairs({ res(1, "", "boom"), res(0, "", "", true), false }) do
    local d, nc, st = host({ offer = "text/plain\n", payload = "x" })
    nc.fs[TMP .. ID1 .. ".txt"] = "x"
    override(nc, isPaste, r)
    pin(d)
    assertClean(d, nc, st, "notify.capture_failed")
  end
end)

T.test("a text fileInfo or read failure ends the job and removes the temp file", function()
  for _, op in ipairs({ "info", "read" }) do
    local d, nc, st = host({ offer = "text/plain\n", payload = "x" })
    nc.failOn(op, ".incoming")
    pin(d)
    assertClean(d, nc, st, "notify.capture_failed")
  end
end)

T.test("without wl-paste the clipboardText fallback pins text and runs nothing", function()
  local d, nc, st = host({ wlPaste = false })
  nc.clipboard = "from fallback"
  pin(d)
  T.eq({ fileText(nc, st.list[1]), #nc.runs, d.published, keys(nc) }, { "from fallback", 0, 1, { "notify.no_wl_clipboard" } })
end)

T.test("the no-wl-clipboard notice shows once per service lifetime", function()
  local d, nc = host({ wlPaste = false })
  nc.clipboard = "one"
  pin(d)
  nc.clipboard = "two"
  pin(d)
  T.eq(keys(nc), { "notify.no_wl_clipboard" })
end)

T.test("the fallback applies the same text rules and dedup", function()
  local d, nc, st = host({ wlPaste = false })
  nc.clipboard = nil
  pin(d)
  nc.clipboard = "   "
  pin(d)
  nc.clipboard = string.rep("a", MIB + 1)
  pin(d)
  nc.clipboard = "\xff"
  pin(d)
  T.eq(keys(nc), { "notify.no_wl_clipboard", "notify.empty", "notify.empty", "notify.text_too_large", "notify.text_not_utf8" })
  T.eq({ #st.list, d.published }, { 0, 0 })
  nc.clipboard = "dup"
  pin(d)
  nc.clipboard = "other"
  pin(d)
  nc.clipboard = "dup"
  pin(d)
  T.eq({ #st.list, fileText(nc, st.list[1]), d.published }, { 2, "dup", 3 })
end)

T.test("a late callback after expire does nothing", function()
  for _, stage in ipairs({ "list", "paste" }) do
    local d, nc, st = host()
    override(nc, stage == "list" and isList or isPaste, "hold")
    pin(d)
    nc.time += 70000
    d.queue:expire()
    local before = #nc.runs
    nc.fs[TMP .. ID1] = "PNGDATA" -- what an unguarded callback would go on to read
    nc.held(stage == "list" and res(0, "image/png\n") or res(0))
    T.eq({ #nc.runs, st.list, d.published }, { before, {}, 0 })
  end
end)

-- The limit of 150 ------------------------------------------------------------

-- A store with `count` text pins already in it.
local function filled(count)
  local d, nc, st = host({ offer = "text/plain\n" })
  local list = {}
  for i = 1, count do
    local id = string.format("1a-%08x", i)
    list[i] = pins.textRecord(id, 1, "text " .. i, "text " .. i)
    nc.fs[D .. "/texts/" .. id .. ".txt"] = "text " .. i
  end
  T.truthy(st:commit(list))
  return d, nc, st
end

T.test("limit: the 150th pinned item is stored, a 151st text is refused with a message", function()
  local d, nc, st = filled(149)
  nc.payload = "new 150"
  pin(d)
  T.eq({ #st.list, d.published, nc.notes }, { 150, 1, {} })
  nc.payload = "new 151"
  T.truthy(pin(d))
  T.eq({ #st.list, d.published, #nc.names(D .. "/texts"), incoming(nc) }, { 150, 1, 150, {} })
  T.eq(nc.notes, { { key = "notify.pins_limit", subst = { limit = 150 }, err = true } })
end)

T.test("limit: an image over it is refused, and leaves no file", function()
  local d, nc, st = filled(150)
  nc.offer, nc.payload = "image/png\n", "PNGDATA"
  pin(d)
  T.eq({ #st.list, d.published, nc.names(D .. "/images"), keys(nc) }, { 150, 0, {}, { "notify.pins_limit" } })
end)

T.test("limit: a text or an image that is already pinned still moves to the top", function()
  local d, nc, st = filled(149)
  nc.offer, nc.payload = "image/png\n", "PNGDATA"
  pin(d)
  local image = st.list[1].id
  nc.offer, nc.payload = "text/plain\n", "text 149"
  pin(d)
  T.eq({ fileText(nc, st.list[1]), #st.list }, { "text 149", 150 })
  nc.offer, nc.payload = "image/png\n", "PNGDATA"
  pin(d)
  T.eq({ st.list[1].id, #st.list, nc.notes }, { image, 150, {} })
end)

T.test("a deleted id in trashIds is never reused for a new pin", function()
  local d, nc, st = host({ offer = "text/plain\n", payload = "x" })
  st.trashIds[ID1] = true
  pin(d)
  T.eq(ids(st.list), { "19b1bebd900-00000002" })
end)

T.test("a live id is never reused either", function()
  local d, nc, st = host({ offer = "text/plain\n", payload = "a" })
  pin(d)
  nc.payload = "b"
  pin(d)
  T.eq(ids(st.list), { "19b1bebd900-00000002", ID1 })
end)

-- Pin from the native history (runEntry) ---------------------------------

local ENTRY = "1765700000000-12345678"

-- Installs noctalia.clipboardEntryText on the fake: `answers` maps an id to a
-- text, or to { err = "..." }; an id not in it answers "no such clipboard
-- entry". hold keeps the callbacks in nc.heldReads for the spec to fire.
local function history(nc, answers, hold)
  nc.entryReads = {}
  nc.heldReads = {}
  nc.clipboardEntryText = function(id, cb)
    table.insert(nc.entryReads, id)
    local answer = answers[id]
    local function deliver()
      if type(answer) == "string" then
        cb(answer, nil)
      else
        cb(nil, answer ~= nil and answer.err or "no such clipboard entry")
      end
    end
    if hold then
      table.insert(nc.heldReads, deliver)
    else
      deliver()
    end
    return true
  end
end

local function pinEntry(d, id)
  d.queue:push(function(ctx)
    capture.runEntry(ctx, d, id)
  end)
end

-- Like assertClean for a failed entry pin, with the next job's turn.
local function assertEntryClean(d, nc, st, key)
  T.eq({ st.list, d.published, incoming(nc), keys(nc) }, { {}, 0, {}, { key } })
  local nextRan = false
  d.queue:push(function(ctx)
    nextRan = true
    ctx.done()
  end)
  T.truthy(nextRan, "the next job runs")
end

T.test("a history text entry is pinned as an independent pinned item and published once", function()
  local d, nc, st = host({ wlPaste = false })
  history(nc, { [ENTRY] = "from history\nline 2" })
  pinEntry(d, ENTRY)
  T.eq(nc.entryReads, { ENTRY })
  T.eq(ids(st.list), { ID1 })
  T.eq({ st.list[1].kind, fileText(nc, st.list[1]), st.list[1].created }, { "text", "from history\nline 2", nc.time })
  T.eq({ d.published, keys(nc), incoming(nc), #nc.runs }, { 1, {}, {}, 0 })
  T.eq(pins.decode(nc.json.decode(nc.fs[D .. "/pins.json"])), st.list)
end)

T.test("a history entry whose text is already pinned moves that pinned item to the top", function()
  local d, nc, st = host({ wlPaste = false })
  history(nc, { [ENTRY] = "same", other = "other" })
  pinEntry(d, ENTRY)
  pinEntry(d, "other")
  pinEntry(d, ENTRY)
  T.eq({ #st.list, fileText(nc, st.list[1]), st.list[1].id, d.published }, { 2, "same", ID1, 3 })
end)

T.test("without the history API the job notifies once, changes nothing and frees the queue", function()
  local d, nc, st = host({ wlPaste = false })
  T.eq(nc.clipboardEntryText, nil)
  pinEntry(d, ENTRY)
  assertEntryClean(d, nc, st, "notify.history_unavailable")
  T.eq(nc.notes[1].err, true)
end)

T.test("a refused read, an error and a nil text each notify the read failure and free the queue", function()
  for _, how in ipairs({ "refused", "error", "nil", "disabled" }) do
    local d, nc, st = host({ wlPaste = false })
    history(nc, { [ENTRY] = { err = how == "disabled" and "clipboard history is disabled" or "cannot read clipboard entry" } })
    if how == "refused" then
      nc.clipboardEntryText = function()
        return false
      end
    elseif how == "nil" then
      nc.clipboardEntryText = function(_, cb)
        cb(nil, nil)
        return true
      end
    end
    pinEntry(d, ENTRY)
    assertEntryClean(d, nc, st, "notify.history_read_failed")
    T.eq(nc.notes[1].err, true, how)
  end
end)

T.test("an unknown id and an image entry notify the read failure", function()
  for _, err in ipairs({ "no such clipboard entry", "clipboard entry is an image" }) do
    local d, nc, st = host({ wlPaste = false })
    history(nc, { [ENTRY] = { err = err } })
    pinEntry(d, ENTRY)
    assertEntryClean(d, nc, st, "notify.history_read_failed")
  end
end)

T.test("a read error is logged with the entry id", function()
  local d, nc = host({ wlPaste = false })
  history(nc, { [ENTRY] = { err = "cannot read clipboard entry" } })
  pinEntry(d, ENTRY)
  local logged = false
  for _, line in ipairs(nc.logs) do
    logged = logged or (line:find(ENTRY, 1, true) ~= nil and line:find("cannot read clipboard entry", 1, true) ~= nil)
  end
  T.truthy(logged, "a log line names the entry and the error")
end)

T.test("a history text follows the same empty, size and UTF-8 rules", function()
  local cases = {
    { "   ", "notify.empty" },
    { string.rep("a", MIB + 1), "notify.text_too_large" },
    { "\xff", "notify.text_not_utf8" },
  }
  for _, case in ipairs(cases) do
    local d, nc, st = host({ wlPaste = false })
    history(nc, { [ENTRY] = case[1] })
    pinEntry(d, ENTRY)
    assertEntryClean(d, nc, st, case[2])
  end
  local d, nc, st = host({ wlPaste = false })
  history(nc, { [ENTRY] = string.rep("a", MIB) })
  pinEntry(d, ENTRY)
  T.eq(#st.list, 1, "exactly 1 MiB is accepted")
end)

T.test("the native id is used for the read only: never as the pinned item id or in a path", function()
  local native = ID1 -- a native id that also passes isValidId
  local d, nc, st = host({ wlPaste = false })
  history(nc, { [native] = "text" })
  d.rand = function()
    return 0xab
  end
  pinEntry(d, native)
  T.truthy(st.list[1].id ~= native, "the pinned item gets its own id")
  T.eq(st.list[1].id, "19b1bebd900-000000ab")
  for path in pairs(nc.fs) do
    T.falsy(path:find(native, 1, true), path)
  end
  T.falsy(nc.json.encode(st.list):find(native, 1, true))
end)

T.test("a late history answer after expire does nothing", function()
  local d, nc, st = host({ wlPaste = false })
  history(nc, { [ENTRY] = "late" }, true)
  pinEntry(d, ENTRY)
  T.eq({ #nc.heldReads, st.list }, { 1, {} })
  nc.time += 70000
  d.queue:expire()
  nc.heldReads[1]()
  T.eq({ st.list, d.published, keys(nc) }, { {}, 0, {} })
end)

T.finish()
