--!nonstrict
local T = require("./assert")
local view = require("../pinboard/lib/view")

local ELLIPSIS = "…"

T.test("preview skips leading whitespace", function()
  T.eq(view.preview("  \n\t hello world"), "hello world")
  T.eq(view.preview(string.rep(" ", 300) .. "words after the gap"), "words after the gap")
end)

T.test("preview of whitespace only is empty", function()
  T.eq(view.preview(" \n\t "), "")
  T.eq(view.preview(""), "")
end)

T.test("preview turns CRLF into LF and tabs into spaces", function()
  T.eq(view.preview("a\r\nb\tc\r\n"), "a\nb c\n")
end)

T.test("flatPreview has no line break left, whatever the kind", function()
  T.eq(view.flatPreview("one\ntwo\r\nthree\rfour"), "one two three four")
  T.eq(view.flatPreview("one  \n\n\n  two"), "one two")
  T.eq(view.flatPreview("one\u{2029}two"), "one two")
  T.eq(view.flatPreview("perché\ncosì"), "perché così")
  T.eq(view.flatPreview("plain  text"), "plain  text")
end)

T.test("flatPreview folds U+2028 and every other line separator into one space", function()
  T.eq(view.flatPreview("one\u{2028}two"), "one two")
  T.eq(view.flatPreview("a\u{2028}\u{2029}\r\n\rb"), "a b")
  T.eq(view.flatPreview("a \u{2028} b"), "a b")
  T.eq(view.flatPreview("a\vb\fc\u{85}d"), "a b c d")
end)

T.test("flatPreview of many short lines is a single line", function()
  local lines = {}
  for i = 1, 20 do
    lines[i] = "line " .. i
  end
  local out = view.flatPreview(table.concat(lines, "\n"))
  T.eq(out:find("[\r\n]") == nil and out:find("\u{2028}", 1, true) == nil and out:find("\u{2029}", 1, true) == nil, true)
  T.eq(out:sub(1, 20), "line 1 line 2 line 3")
end)

T.test("flatPreview keeps the same result for blank and padded lines", function()
  T.eq(view.flatPreview("a\n"), "a ")
  T.eq(view.flatPreview("a\n \n\t\nb"), "a b")
  T.eq(view.flatPreview("a \t \n  b  "), "a b  ")
  T.eq(view.flatPreview("a  b   c"), "a  b   c")
end)

T.test("flatPreview of a long whitespace run without a break is left as it is", function()
  local text = "a" .. string.rep(" ", 400) .. "b"
  T.eq(view.flatPreview(text), text)
end)

T.test("preview cuts at 500 code points and marks the cut", function()
  T.eq(view.preview(string.rep("a", 500)), string.rep("a", 500))
  T.eq(view.preview(string.rep("a", 501)), string.rep("a", 500) .. ELLIPSIS)
end)

T.test("preview cuts on a code point boundary", function()
  local out = view.preview(string.rep("é", 600))
  T.eq(out, string.rep("é", 500) .. ELLIPSIS)
  T.eq(utf8.len(out), 501)
end)

T.test("preview of a long text after leading whitespace is never empty", function()
  local out = view.preview(string.rep("\n", 800) .. string.rep("b", 900))
  T.eq(out, string.rep("b", 500) .. ELLIPSIS)
end)

T.test("preview of a 1 MiB text stays bounded", function()
  local out = view.preview(string.rep("x", 1048576))
  T.eq(utf8.len(out), 501)
end)

T.test("preview does not raise on invalid UTF-8", function()
  local ok, out = pcall(view.preview, "\x80abc")
  T.eq(ok, true)
  T.eq(type(out), "string")
  T.eq(view.preview("  \x80abc"):sub(-3), "abc")
  T.eq(#view.preview(string.rep("\x80", 900)) <= 500 + #ELLIPSIS, true)
end)

-- The summary stored in the index: flat, at most 300 bytes, always valid UTF-8.

T.test("summaryPreview of a short text is its flat preview", function()
  T.eq(view.summaryPreview("  one\r\n\ttwo"), "one two")
  T.eq(view.summaryPreview(""), "")
  T.eq(view.summaryPreview(string.rep("a", 300)), string.rep("a", 300))
end)

T.test("summaryPreview cuts at 300 bytes, the ellipsis included", function()
  T.eq(view.summaryPreview(string.rep("a", 301)), string.rep("a", 297) .. ELLIPSIS)
  T.eq(#view.summaryPreview(string.rep("a", 1048576)), 300)
end)

T.test("summaryPreview never splits a character", function()
  local grin = "\u{1F600}"
  for lead = 0, 3 do
    local out = view.summaryPreview(string.rep("a", lead) .. string.rep(grin, 200))
    T.truthy(utf8.len(out) ~= nil, "valid UTF-8 after " .. lead)
    T.truthy(#out <= 300 and #out > 300 - 4, "close to 300 bytes, got " .. #out)
  end
  T.eq(view.summaryPreview(string.rep(grin, 200)), string.rep(grin, 74) .. ELLIPSIS)
end)

T.test("summaryPreview turns control bytes into spaces and keeps everything else", function()
  T.eq(view.summaryPreview("a\0b\1c\27d\127e"), "a b c d e")
  T.eq(view.summaryPreview("caff\u{e8} \u{65E5}\u{672C} \"q\" \\"), "caff\u{e8} \u{65E5}\u{672C} \"q\" \\")
end)

local function text(id, s)
  return { id = id, kind = "text", text = s, created = 1 }
end

local function image(id)
  return { id = id, kind = "image", file = "images/" .. id .. ".png", mime = "image/png", size = 3, sha256 = string.rep("a", 64), created = 1 }
end

local function idsOf(list)
  local out = {}
  for i, pin in ipairs(list) do
    out[i] = pin.id
  end
  return out
end

T.test("buildIndex maps text pin ids to their lowercase text", function()
  local list = { text("a", "Hello WORLD"), image("b"), text("c", "ÉCole") }
  T.eq(view.buildIndex(list), { a = "hello world", c = "École" })
end)

T.test("filter returns everything for an empty or blank query", function()
  local list = { text("a", "one"), image("b"), text("c", "two") }
  local index = view.buildIndex(list)
  T.eq(idsOf(view.filter(list, index, "")), { "a", "b", "c" })
  T.eq(idsOf(view.filter(list, index, " \t\n ")), { "a", "b", "c" })
end)

T.test("filter matches text pins case-insensitively and drops images", function()
  local list = { text("a", "Hello ABC"), image("b"), text("c", "nothing"), text("d", "xabcx") }
  local index = view.buildIndex(list)
  T.eq(idsOf(view.filter(list, index, "ABC")), { "a", "d" })
  T.eq(idsOf(view.filter(list, index, "  abc ")), { "a", "d" })
  T.eq(idsOf(view.filter(list, index, "zzz")), {})
end)

T.test("filter treats pattern characters in the query literally", function()
  local list = { text("a", "100% sure"), text("b", "a.c"), text("c", "abc"), text("d", "f(x)") }
  local index = view.buildIndex(list)
  T.eq(idsOf(view.filter(list, index, "%")), { "a" })
  T.eq(idsOf(view.filter(list, index, "a.c")), { "b" })
  T.eq(idsOf(view.filter(list, index, "(x)")), { "d" })
  T.eq(idsOf(view.filter(list, index, "%s")), {})
end)

T.test("filter folds ASCII case only", function()
  local list = { text("a", "École") }
  local index = view.buildIndex(list)
  T.eq(idsOf(view.filter(list, index, "école")), {})
  T.eq(idsOf(view.filter(list, index, "cole")), { "a" })
end)

T.test("filter keeps the list order and never mutates the input", function()
  local list = { text("c", "x"), text("a", "x"), text("b", "x") }
  local out = view.filter(list, view.buildIndex(list), "x")
  T.eq(idsOf(out), { "c", "a", "b" })
  T.eq(idsOf(list), { "c", "a", "b" })
end)


T.test("dropSlots gives a before slot per row and an after slot for the last", function()
  T.eq(view.dropSlots({ "a", "b", "c" }), { "before:a", "before:b", "before:c", "after:c" })
  T.eq(view.dropSlots({ "a" }), { "before:a", "after:a" })
end)

T.test("dropSlots of an empty list has no slot", function()
  T.eq(view.dropSlots({}), {})
end)


T.test("nextSeq continues past a stored command of the same writer", function()
  T.eq(view.nextSeq({ action = "pin", seq = 7, src = "panel" }, "panel", 2), 8)
  T.eq(view.nextSeq({ action = "pin", seq = 3, src = "panel" }, "panel", 9), 10)
end)

T.test("nextSeq ignores a stored command of another writer", function()
  T.eq(view.nextSeq({ seq = 50, src = "widget" }, "panel", 4), 5)
  T.eq(view.nextSeq({ seq = 50 }, "panel", 4), 5)
end)

T.test("nextSeq survives a missing or damaged stored command", function()
  T.eq(view.nextSeq(nil, "panel", 0), 1)
  for _, bad in ipairs({ "x", 5, true, {}, { src = "panel" }, { src = "panel", seq = "9" }, { src = "panel", seq = 0 / 0 }, { src = "panel", seq = math.huge }, { src = "panel", seq = 2.5 } }) do
    T.eq(view.nextSeq(bad, "panel", 3), 4, T.show(bad))
  end
end)


T.test("hasHistory is false for nil and false and true for a node", function()
  T.eq(view.hasHistory(nil), false)
  T.eq(view.hasHistory(false), false)
  T.eq(view.hasHistory({ type = "box", props = {}, children = {} }), true)
end)


-- The host's ui.* constructors are plain table-taggers; a fake with the same
-- shape is enough to inspect the tree paneRoot builds.
local function fakeUi()
  local ui = {}
  for _, name in ipairs({ "row", "column", "box" }) do
    ui[name] = function(props, children)
      return { type = name, props = props or {}, children = children or {} }
    end
  end
  return ui
end

local TABS = { type = "box", props = { tag = "tabs" }, children = {} }
local HISTORY = { type = "box", props = { tag = "history" }, children = {} }

T.test("paneRoot without a history column is one flexible tabs pane", function()
  local root = view.paneRoot(fakeUi(), nil, TABS)
  T.eq(root.type, "row")
  T.eq(root.props.flexGrow, 1)
  T.eq(#root.children, 1)
  local pane = root.children[1]
  T.eq(pane.type, "column")
  T.eq(pane.props, { key = "pane-tabs", flexGrow = 1 }, "the same key with and without a column")
  T.eq(pane.children, { TABS })
end)


T.test("paneRoot with a history node puts a fixed 300 slot before the tabs pane", function()
  local root = view.paneRoot(fakeUi(), HISTORY, TABS)
  T.eq(root.type, "row")
  T.eq(root.props, { flexGrow = 1, gap = 12 })
  T.eq(#root.children, 2)
  local slot, pane = root.children[1], root.children[2]
  T.eq(slot.type, "column")
  T.eq(slot.props, { key = "pane-history", width = 300 })
  T.eq(slot.props.flexGrow, nil)
  T.eq(slot.children, { HISTORY })
  T.eq(pane.props, { key = "pane-tabs", flexGrow = 1 }, "the same key with and without a column")
  T.eq(pane.children, { TABS })
end)


T.test("paneRoot treats false like nil, as hasHistory does", function()
  T.eq(view.hasHistory(false), false)
  T.eq(view.paneRoot(fakeUi(), false, TABS), view.paneRoot(fakeUi(), nil, TABS))
  T.eq(#view.paneRoot(fakeUi(), false, TABS).children, 1)
end)

local function chunkUi()
  local ui = {}
  ui.column = function(props, children)
    return { type = "column", props = props or {}, children = children or {} }
  end
  return ui
end

local function leaves(n)
  local out = {}
  for i = 1, n do
    out[i] = { type = "box", props = { key = "r" .. i }, children = {} }
  end
  return out
end

local function flatten(nodes, acc)
  for _, node in ipairs(nodes) do
    if node.type == "column" then
      flatten(node.children, acc)
    else
      table.insert(acc, node)
    end
  end
  return acc
end

local function maxWidth(nodes)
  local widest = #nodes
  for _, node in ipairs(nodes) do
    if node.type == "column" then
      widest = math.max(widest, maxWidth(node.children))
    end
  end
  return widest
end

T.test("capChildren leaves a short list untouched", function()
  local kids = leaves(256)
  T.eq(view.capChildren(chunkUi(), kids, "g"), kids)
  T.eq(view.capChildren(chunkUi(), {}, "g"), {})
end)

T.test("capChildren groups 257 children into two columns of at most 256", function()
  local out = view.capChildren(chunkUi(), leaves(257), "g")
  T.eq(#out, 2)
  T.eq(out[1].type, "column")
  T.eq(out[1].props, { key = "g:1" })
  T.eq(out[2].props, { key = "g:2" })
  T.eq(#out[1].children, 256)
  T.eq(#out[2].children, 1)
end)

T.test("capChildren keeps order and every child, at any depth", function()
  local n = 256 * 256 + 5
  local out = view.capChildren(chunkUi(), leaves(n), "g")
  T.eq(maxWidth(out) <= 256, true)
  local flat = flatten(out, {})
  T.eq(#flat, n)
  T.eq(flat[1].props.key, "r1")
  T.eq(flat[n].props.key, "r" .. n)
  T.eq(flat[65000].props.key, "r65000")
end)

T.test("capChildren group keys are unique", function()
  local seen, dup = {}, false
  local function walk(nodes)
    for _, node in ipairs(nodes) do
      if node.type == "column" then
        if seen[node.props.key] then
          dup = true
        end
        seen[node.props.key] = true
        walk(node.children)
      end
    end
  end
  walk(view.capChildren(chunkUi(), leaves(256 * 256 + 5), "g"))
  T.eq(dup, false)
end)

T.test("bachecaColumns is 2 with the history column and 3 without", function()
  T.eq(view.bachecaColumns({ type = "column" }), 2)
  T.eq(view.bachecaColumns(true), 2)
  T.eq(view.bachecaColumns(nil), 3)
  T.eq(view.bachecaColumns(false), 3)
end)

T.test("gridRows cuts a list into rows of the column count, the last one short", function()
  T.eq(view.gridRows({ "a", "b", "c", "d", "e", "f", "g" }, 3), { { "a", "b", "c" }, { "d", "e", "f" }, { "g" } })
  T.eq(view.gridRows({ "a", "b", "c", "d" }, 2), { { "a", "b" }, { "c", "d" } })
  T.eq(view.gridRows({ "a" }, 3), { { "a" } })
  T.eq(view.gridRows({}, 3), {})
end)

T.test("gridRows keeps the order and does not mutate its input", function()
  local list = {}
  for i = 1, 769 do
    list[i] = i
  end
  local rows = view.gridRows(list, 3)
  T.eq(#rows, 257)
  T.eq(rows[257], { 769 })
  T.eq(rows[1], { 1, 2, 3 })
  T.eq(#list, 769)
end)

T.test("gridRows treats a column count below 1 as 1", function()
  T.eq(view.gridRows({ "a", "b" }, 0), { { "a" }, { "b" } })
end)

local GRID = { "a", "b", "c", "d" }

T.test("gridDropArg drops before the target when moving backward and after it when moving forward", function()
  T.eq(view.gridDropArg(GRID, "d", "b"), "before:b")
  T.eq(view.gridDropArg(GRID, "c", "a"), "before:a")
  T.eq(view.gridDropArg(GRID, "a", "c"), "after:c")
  T.eq(view.gridDropArg(GRID, "b", "d"), "after:d")
  T.eq(view.gridDropArg(GRID, "a", "b"), "after:b")
  T.eq(view.gridDropArg(GRID, "b", "a"), "before:a")
end)

T.test("gridDropArg is nil on itself and for an unknown id", function()
  T.eq(view.gridDropArg(GRID, "b", "b"), nil)
  T.eq(view.gridDropArg(GRID, "x", "b"), nil)
  T.eq(view.gridDropArg(GRID, "b", "x"), nil)
  T.eq(view.gridDropArg({}, "a", "b"), nil)
end)

T.test("gridDropArg on the first and last of a long list", function()
  local ids = {}
  for i = 1, 769 do
    ids[i] = "id" .. i
  end
  T.eq(view.gridDropArg(ids, "id1", "id769"), "after:id769")
  T.eq(view.gridDropArg(ids, "id769", "id1"), "before:id1")
end)

T.finish()
