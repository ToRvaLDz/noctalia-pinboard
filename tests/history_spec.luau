--!nonstrict
local T = require("./assert")
local history = require("../pinboard/lib/history")

-- An entry as noctalia.clipboardHistory() returns it.
local function entry(id, opts)
  opts = opts or {}
  local preview = opts.preview or ("text " .. id)
  return {
    id = id,
    mimeType = opts.image and "image/png" or "text/plain",
    preview = opts.image and "" or preview,
    byteSize = opts.byteSize or #preview,
    capturedAtMs = opts.at or 0,
    isImage = opts.image == true,
    pinned = opts.pinned == true,
  }
end

local function many(prefix, n, opts)
  local out = {}
  for i = 1, n do
    out[i] = entry(prefix .. i, opts)
  end
  return out
end

local function concat(...)
  local out = {}
  for _, list in ipairs({ ... }) do
    for _, e in ipairs(list) do
      table.insert(out, e)
    end
  end
  return out
end

local function ids(rows)
  local out = {}
  for i, row in ipairs(rows) do
    out[i] = row.id
  end
  return out
end

-- select -------------------------------------------------------------------

T.test("select shows the whole list in API order when it fits", function()
  local list = { entry("r1"), entry("p1", { pinned = true }), entry("r2") }
  local sel = history.select(list)
  T.eq(ids(sel.rows), { "r1", "p1", "r2" }, "no reordering, pinned or not")
  T.eq({ sel.hidden, sel.recentHidden }, { 0, false })
  T.eq({ #list, list[1].id }, { 3, "r1" }, "the input is untouched")
end)

T.test("select cuts at 50 rows and counts the rest", function()
  T.eq(history.MAX_ROWS, 50)
  local fifty = history.select(many("r", 50))
  T.eq({ #fifty.rows, fifty.hidden }, { 50, 0 })
  local more = history.select(many("r", 51))
  T.eq({ #more.rows, more.hidden, more.rows[50].id }, { 50, 1, "r50" })
  T.eq(history.select(many("r", 120)).hidden, 70)
end)

T.test("60 Bloccata and 10 recent entries show the first 50 Bloccata ones and report the hidden recent copies", function()
  local list = concat(many("p", 60, { pinned = true }), many("r", 10))
  local sel = history.select(list)
  T.eq(#sel.rows, 50)
  T.eq(sel.rows[1].id, "p1")
  T.eq(sel.rows[50].id, "p50")
  T.eq({ sel.hidden, sel.recentHidden }, { 20, true })
end)

T.test("recentHidden needs every shown row Bloccata and an unlocked entry among the hidden ones", function()
  -- 50 Bloccata shown, only Bloccata hidden: no recent copy is lost
  local onlyLocked = history.select(many("p", 53, { pinned = true }))
  T.eq({ onlyLocked.hidden, onlyLocked.recentHidden }, { 3, false })
  -- 50 Bloccata shown, one recent copy hidden
  local lost = history.select(concat(many("p", 50, { pinned = true }), many("r", 1)))
  T.eq({ lost.hidden, lost.recentHidden }, { 1, true })
  -- a recent copy is shown: nothing to report
  local shown = history.select(concat(many("p", 49, { pinned = true }), many("r", 5)))
  T.eq({ shown.hidden, shown.recentHidden }, { 4, false })
  -- nothing hidden
  T.eq(history.select(many("p", 50, { pinned = true })).recentHidden, false)
  T.eq(history.select({}).recentHidden, false)
end)

T.test("select of an unavailable history is empty", function()
  local sel = history.select(nil)
  T.eq({ #sel.rows, sel.hidden, sel.recentHidden }, { 0, 0, false })
end)

-- changeKey ----------------------------------------------------------------

T.test("changeKey tells unavailable from empty", function()
  T.truthy(history.changeKey(nil) ~= history.changeKey({}))
  T.eq(history.changeKey(nil), history.changeKey(nil))
  T.eq(history.changeKey({}), history.changeKey({}))
end)

T.test("changeKey follows the ids, their order and the locked flag of what is shown", function()
  local base = { entry("a"), entry("b", { pinned = true }) }
  local key = history.changeKey(base)
  T.eq(history.changeKey({ entry("a"), entry("b", { pinned = true }) }), key)
  T.truthy(history.changeKey({ entry("b", { pinned = true }), entry("a") }) ~= key, "order")
  T.truthy(history.changeKey({ entry("a"), entry("b") }) ~= key, "locked flag")
  T.truthy(history.changeKey({ entry("a"), entry("c", { pinned = true }) }) ~= key, "id")
  T.truthy(history.changeKey({ entry("a") }) ~= key, "a row less")
  T.truthy(history.changeKey(concat(base, { entry("c") })) ~= key, "a row more")
end)

T.test("changeKey does not merge ids that read the same when joined", function()
  T.truthy(history.changeKey({ entry("a"), entry("b") }) ~= history.changeKey({ entry("a,b") }))
  T.truthy(history.changeKey({ entry("a1"), entry("2") }) ~= history.changeKey({ entry("a"), entry("12") }))
end)

T.test("changeKey follows the hidden count and the recent-hidden flag", function()
  local locked = many("p", 50, { pinned = true })
  local oneRecent = history.changeKey(concat(locked, many("r", 1)))
  local oneLocked = history.changeKey(concat(locked, many("q", 1, { pinned = true })))
  local twoRecent = history.changeKey(concat(locked, many("r", 2)))
  T.truthy(oneRecent ~= oneLocked, "same count hidden, but a recent copy is among them")
  T.truthy(oneRecent ~= twoRecent, "one more hidden")
end)

T.test("changeKey ignores what is below the cap and what is not drawn from the entry", function()
  local a = many("r", 60)
  local b = many("r", 60)
  b[60] = entry("other-below-cap")
  T.eq(history.changeKey(a), history.changeKey(b), "a swap below the cap keeps the count: no redraw, by design")
  local c = many("r", 3)
  c[2].capturedAtMs = 99
  T.eq(history.changeKey(c), history.changeKey(many("r", 3)))
end)

-- formatSize ---------------------------------------------------------------

T.test("formatSize uses B, KB, MB and GB in base 1024 with one decimal", function()
  local cases = {
    { 0, "0 B" },
    { 1, "1 B" },
    { 1023, "1023 B" },
    { 1024, "1.0 KB" },
    { 1536, "1.5 KB" },
    { 1048576, "1.0 MB" },
    { 1258291, "1.2 MB" },
    { 1073741824, "1.0 GB" },
    { 1099511627776, "1024.0 GB" },
  }
  for _, case in ipairs(cases) do
    T.eq(history.formatSize(case[1]), case[2], tostring(case[1]))
  end
end)

-- formatTime ---------------------------------------------------------------

-- The injected formatter: UTC, and only the three patterns the column asks for.
local function formatter(nowMs)
  return {
    now = function()
      return nowMs
    end,
    timePattern = "{:%H:%M}",
    formatTime = function(pattern, seconds)
      if pattern == "{:%H:%M}" then
        return os.date("!%H:%M", seconds)
      elseif pattern == "%Y-%m-%d" then
        return os.date("!%Y-%m-%d", seconds)
      elseif pattern == "%-d %b" then
        return (os.date("!%d %b", seconds):gsub("^0", ""))
      end
      error("unexpected pattern " .. pattern)
    end,
  }
end

-- 2025-12-14 08:13:20 UTC is 1765700000 s.
local NOW = 1765700000000

T.test("formatTime shows the clock for today and the date otherwise", function()
  local fmt = formatter(NOW)
  T.eq(history.formatTime(NOW - 60000, fmt), "08:12")
  T.eq(history.formatTime(NOW - 86400000, fmt), "13 Dec")
  T.eq(history.formatTime(NOW - 30 * 86400000, fmt), "14 Nov")
  T.eq(history.formatTime(NOW - 5 * 86400000 - 9 * 3600000, fmt), "8 Dec")
end)

T.test("formatTime changes day at midnight, not after 24 hours", function()
  local midnight = 1765670400000 -- 2025-12-14 00:00:00 UTC
  T.eq(history.formatTime(midnight - 1000, formatter(midnight + 1000)), "13 Dec")
  T.eq(history.formatTime(midnight, formatter(midnight + 1000)), "00:00")
  T.eq(history.formatTime(midnight - 1000, formatter(midnight - 500)), "23:59")
end)

T.test("formatTime treats a time ahead of the clock as another day", function()
  T.eq(history.formatTime(NOW + 86400000, formatter(NOW)), "15 Dec")
end)

-- rowModel -----------------------------------------------------------------

local FMT = formatter(NOW)

T.test("rowModel of a text entry carries the id, the size, the time and no copy", function()
  local row = history.rowModel(entry("e1", { preview = "hello world", at = NOW - 60000, byteSize = 11 }), FMT)
  T.eq(row, { id = "e1", isImage = false, locked = false, text = "hello world", size = "11 B", time = "08:12" })
end)

T.test("rowModel skips leading blanks and keeps the rest", function()
  local preview = "   \t \n  indented  text"
  local row = history.rowModel(entry("e1", { preview = preview, byteSize = #preview }), FMT)
  T.eq(row.text, "indented  text")
  T.eq(history.rowModel(entry("e2", { preview = "     ", byteSize = 5 }), FMT).text, "")
end)

T.test("rowModel turns U+2028 and U+2029 into a space", function()
  local row = history.rowModel(entry("e1", { preview = "one\u{2029}two\u{2029}three", byteSize = 17 }), FMT)
  T.eq(row.text, "one two three")
  local line = "one\u{2028}two\u{2028}three\u{2029}four"
  T.eq(history.rowModel(entry("e2", { preview = line, byteSize = #line }), FMT).text, "one two three four")
end)

T.test("rowModel turns VT, FF and NEL (U+0085) into a space like the other line breaks", function()
  local line = "one\vtwo\fthree\u{85}four\u{2028}five"
  T.eq(history.rowModel(entry("e1", { preview = line, byteSize = #line }), FMT).text, "one two three four five")
  -- U+2005 ends in the byte 0x85 too, but it is not a break and stays as it is
  local kept = "a\u{2005}b"
  T.eq(history.rowModel(entry("e2", { preview = kept, byteSize = #kept }), FMT).text, kept)
end)

T.test("rowModel ends in an ellipsis only when the entry is longer than its preview", function()
  local preview = string.rep("a", 200)
  T.eq(history.rowModel(entry("e1", { preview = preview, byteSize = 200 }), FMT).text, preview)
  T.eq(history.rowModel(entry("e1", { preview = preview, byteSize = 201 }), FMT).text, preview .. "…")
  T.eq(history.rowModel(entry("e1", { preview = "  b", byteSize = 5000 }), FMT).text, "b…", "leading blanks do not hide the cut")
end)

T.test("rowModel of a locked entry and of an image entry", function()
  local locked = history.rowModel(entry("p1", { pinned = true, preview = "x", byteSize = 1 }), FMT)
  T.eq({ locked.locked, locked.isImage }, { true, false })
  local image = history.rowModel(entry("i1", { image = true, byteSize = 1258291, at = NOW - 86400000 }), FMT)
  T.eq(image, { id = "i1", isImage = true, locked = false, text = "", size = "1.2 MB", time = "13 Dec" })
end)

T.finish()
