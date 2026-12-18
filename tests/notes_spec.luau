--!nonstrict
local T = require("./assert")
local notes = require("../pinboard/lib/notes")

local A = "19b1bebd900-0000000a"
local B = "19b1bebd901-0000000b"
local C = "19b1bebd902-0000000c"
local D = "19b1bebd903-0000000d"

T.test("the caps and the card limit are the approved numbers", function()
  T.eq({ notes.MAX_BODY_BYTES, notes.MAX_TITLE_BYTES, notes.MAX_CARDS, notes.PREVIEW_BYTES }, { 4096, 256, 150, 300 })
end)

T.test("fitsCaps accepts exactly the cap and refuses one byte over, for the title", function()
  T.truthy(notes.fitsCaps(string.rep("t", 256), ""))
  T.falsy(notes.fitsCaps(string.rep("t", 257), ""))
end)

T.test("fitsCaps accepts exactly the cap and refuses one byte over, for the body", function()
  T.truthy(notes.fitsCaps("", string.rep("b", 4096)))
  T.falsy(notes.fitsCaps("", string.rep("b", 4097)))
end)

T.test("fitsCaps counts bytes, not characters", function()
  -- "é" is two bytes: 128 of them fill the title cap, 129 do not
  T.truthy(notes.fitsCaps(string.rep("é", 128), ""))
  T.falsy(notes.fitsCaps(string.rep("é", 129), ""))
  T.truthy(notes.fitsCaps("", string.rep("€", 1365)))
  T.falsy(notes.fitsCaps("", string.rep("€", 1366)))
end)

T.test("fitsCaps refuses non-strings", function()
  T.falsy(notes.fitsCaps(nil, ""))
  T.falsy(notes.fitsCaps("", 5))
end)

T.test("canCreate holds below the limit only", function()
  T.truthy(notes.canCreate(0))
  T.truthy(notes.canCreate(149))
  T.falsy(notes.canCreate(150))
  T.falsy(notes.canCreate(151))
end)

T.test("colorKey keeps a preset key and falls back to yellow", function()
  for _, key in ipairs(notes.COLOR_KEYS) do
    T.eq(notes.colorKey(key), key)
  end
  T.eq(notes.colorKey("magenta"), "yellow")
  T.eq(notes.colorKey(nil), "yellow")
  T.eq(notes.colorKey(7), "yellow")
  T.eq(notes.colorKey("Yellow"), "yellow")
end)

T.test("the presets are the approved hex values, in swatch order", function()
  T.eq(notes.COLOR_KEYS, { "red", "orange", "yellow", "green", "teal", "blue", "purple", "pink", "gray" })
  T.eq(notes.colorHex("red"), "#EB5757")
  T.eq(notes.colorHex("orange"), "#F2994A")
  T.eq(notes.colorHex("gray"), "#A0A4AB")
  T.eq(notes.colorHex("yellow"), "#F2C94C")
  T.eq(notes.colorHex("green"), "#6FCF97")
  T.eq(notes.colorHex("teal"), "#56CCF2")
  T.eq(notes.colorHex("blue"), "#7B9CFF")
  T.eq(notes.colorHex("purple"), "#C7A6FF")
  T.eq(notes.colorHex("pink"), "#F28DB2")
  T.eq(notes.colorHex("nope"), "#F2C94C")
  T.eq({ notes.FILL_ALPHA, notes.SWATCH_ALPHA }, { "38", "B3" })
end)

T.test("isCardName returns the id of <valid id>.json and nothing else", function()
  T.eq(notes.isCardName(A .. ".json"), A)
  for _, bad in ipairs({ A, A .. ".json.tmp", A .. ".json.corrupt-5", "x.json", "../" .. A .. ".json", A .. ".JSON", "notes-order.json", ".json", A:upper() .. ".json" }) do
    T.eq(notes.isCardName(bad), nil, bad)
  end
end)

T.test("isStaleTmp matches the two tmp names only", function()
  T.truthy(notes.isStaleTmp(A .. ".json.tmp"))
  T.truthy(notes.isStaleTmp("notes-order.json.tmp"))
  for _, other in ipairs({ A .. ".json", "x.json.tmp", A .. ".tmp", "notes-order.json", "notes-order.json.corrupt", A .. ".json.tmp.tmp", ".tmp" }) do
    T.falsy(notes.isStaleTmp(other), other)
  end
end)

T.test("summaryPreview keeps a short body whole", function()
  T.eq(notes.summaryPreview("hello\nworld"), "hello\nworld")
  T.eq(notes.summaryPreview(""), "")
end)

T.test("summaryPreview cuts at 300 bytes, exactly", function()
  T.eq(#notes.summaryPreview(string.rep("a", 300)), 300)
  T.eq(#notes.summaryPreview(string.rep("a", 301)), 300)
  T.eq(#notes.summaryPreview(string.rep("a", 4096)), 300)
end)

T.test("summaryPreview never splits a multi-byte character", function()
  -- 299 ASCII bytes then "€" (3 bytes): the cut at 300 falls inside it
  local out = notes.summaryPreview(string.rep("a", 299) .. "€")
  T.eq(out, string.rep("a", 299))
  T.truthy(utf8.len(out) ~= nil)
  -- a character that ends exactly on the cap stays
  out = notes.summaryPreview(string.rep("a", 297) .. "€" .. "zzz")
  T.eq(out, string.rep("a", 297) .. "€")
  -- all four-byte characters: 75 of them are 300 bytes
  out = notes.summaryPreview(string.rep("😀", 80))
  T.eq({ #out, utf8.len(out) }, { 300, 75 })
end)

T.test("cutUtf8 keeps a short text and backs up to a character boundary", function()
  T.eq(notes.cutUtf8("abc", 3), "abc")
  T.eq(notes.cutUtf8("abcd", 3), "abc")
  T.eq(notes.cutUtf8("ab€", 3), "ab")
  T.eq(notes.cutUtf8("ab€", 5), "ab€")
  T.eq(notes.cutUtf8("€", 2), "")
end)

T.test("titleFrom takes the first line only", function()
  T.eq(notes.titleFrom("Shopping\nmilk\neggs"), "Shopping")
  T.eq(notes.titleFrom("Shopping"), "Shopping")
  T.eq(notes.titleFrom("Shopping\n"), "Shopping")
  T.eq(notes.titleFrom("Shopping\r\nmilk"), "Shopping")
  T.eq(notes.titleFrom("Shopping\rmilk"), "Shopping")
end)

T.test("titleFrom gives an empty title for a blank first line, whatever follows", function()
  T.eq(notes.titleFrom("\nreal text"), "")
  T.eq(notes.titleFrom("   \t \nreal text"), "")
  T.eq(notes.titleFrom("\r\nreal text"), "")
  T.eq(notes.titleFrom(""), "")
end)

T.test("titleFrom turns each run of whitespace or control bytes into one space", function()
  T.eq(notes.titleFrom("  a \t\t b\1\2c  "), "a b c")
  T.eq(notes.titleFrom("a\127b"), "a b")
end)

T.test("titleFrom cuts at 256 bytes on a character boundary and trims the end", function()
  T.eq(#notes.titleFrom(string.rep("a", 256)), 256)
  T.eq(#notes.titleFrom(string.rep("a", 300)), 256)
  -- 255 ASCII bytes then "€": the cut at 256 falls inside it
  T.eq(notes.titleFrom(string.rep("a", 255) .. "€"), string.rep("a", 255))
  -- the cut leaves a space at the end: trimmed again
  T.eq(notes.titleFrom(string.rep("a", 255) .. " b"), string.rep("a", 255))
  T.truthy(notes.fitsCaps(notes.titleFrom(string.rep("€", 200)), ""))
end)

local function card(id, over)
  local c = { id = id, title = "T " .. id:sub(-1), body = "body", color = "green", created = 100, updated = 200 }
  for k, v in pairs(over or {}) do
    c[k] = v
  end
  return c
end

T.test("encodeCard writes the versioned record and decodeCard reads it back", function()
  local c = card(A, { title = "héllo", body = "line\nline €" })
  T.eq(notes.encodeCard(c), { version = 1, id = A, title = "héllo", body = "line\nline €", color = "green", created = 100, updated = 200 })
  T.eq(notes.decodeCard(notes.encodeCard(c), A), c)
end)

T.test("decodeCard refuses every off-schema record", function()
  local good = notes.encodeCard(card(A))
  local function with(key, value)
    local rec = notes.encodeCard(card(A))
    rec[key] = value
    return rec
  end
  local bad = {
    with("version", 2),
    with("version", nil),
    with("id", B),
    with("id", "../x"),
    with("id", nil),
    with("title", 5),
    with("title", nil),
    with("body", nil),
    with("body", {}),
    with("color", 5),
    with("color", nil),
    with("created", "1"),
    with("created", nil),
    with("updated", nil),
    with("updated", 0 / 0),
    with("title", "bad \xff utf8"),
    with("body", "bad \xc3 utf8"),
    with("title", string.rep("t", 257)),
    with("body", string.rep("b", 4097)),
    "text",
    5,
  }
  for i, rec in ipairs(bad) do
    local out, reason = notes.decodeCard(rec, A)
    T.eq({ out, type(reason) }, { nil, "string" }, "case " .. i)
  end
  T.truthy(notes.decodeCard(good, A))
  T.eq(notes.decodeCard(nil, A), nil)
end)

T.test("decodeCard accepts a card at both caps exactly", function()
  local rec = notes.encodeCard(card(A, { title = string.rep("t", 256), body = string.rep("b", 4096) }))
  T.truthy(notes.decodeCard(rec, A))
end)

T.test("decodeCard turns an unknown color key into the default", function()
  local rec = notes.encodeCard(card(A))
  rec.color = "chartreuse"
  T.eq(notes.decodeCard(rec, A).color, "yellow")
end)

T.test("decodeCard checks the file's own id against the name it was read under", function()
  local out, reason = notes.decodeCard(notes.encodeCard(card(A)), B)
  T.eq({ out, reason }, { nil, "id" })
end)

T.test("summary carries no body and a bounded preview", function()
  local c = card(A, { body = string.rep("x", 1000), color = "blue" })
  local s = notes.summary(c, 4)
  T.eq(s, { id = A, title = "T a", preview = string.rep("x", 300), color = "blue", created = 100, updated = 200, seq = 4 })
  T.eq(s.body, nil)
end)

T.test("summary seq defaults to 0", function()
  T.eq(notes.summary(card(A), nil).seq, 0)
end)

T.test("a card file without flags decodes as before: neither pinned nor hidden", function()
  local rec = notes.encodeCard(card(A))
  T.eq({ rec.pinned, rec.hidden }, { nil, nil })
  local c = notes.decodeCard(rec, A)
  T.eq({ c.pinned, c.hidden }, { nil, nil })
end)

T.test("the pinned and hidden flags round-trip; false is the same as absent", function()
  local c = card(A, { pinned = true, hidden = true })
  local rec = notes.encodeCard(c)
  T.eq({ rec.pinned, rec.hidden }, { true, true })
  T.eq(notes.decodeCard(rec, A), c)
  rec.pinned, rec.hidden = false, false
  local back = notes.decodeCard(rec, A)
  T.eq({ back.pinned, back.hidden }, { nil, nil })
end)

T.test("decodeCard refuses a flag that is not a boolean", function()
  for _, key in ipairs({ "pinned", "hidden" }) do
    local rec = notes.encodeCard(card(A))
    rec[key] = "yes"
    local out, reason = notes.decodeCard(rec, A)
    T.eq({ out, reason }, { nil, key })
  end
end)

T.test("summary of a hidden card publishes no preview", function()
  local s = notes.summary(card(A, { hidden = true, pinned = true }), 1)
  T.eq({ s.preview, s.hidden, s.pinned }, { "", true, true })
end)

T.test("withFlag sets or clears one flag on a copy", function()
  local c = card(A)
  local p = notes.withFlag(c, "pinned", true)
  T.eq({ p.pinned, c.pinned, p.title, p.updated }, { true, nil, c.title, c.updated })
  T.eq(notes.withFlag(p, "pinned", false).pinned, nil)
  T.eq(notes.withFlag(c, "hidden", true).hidden, true)
end)

T.test("pinnedFirst puts pinned ids first and keeps the order inside each group", function()
  local pinned = { [B] = true, [D] = true }
  local function isPinned(id)
    return pinned[id] == true
  end
  T.eq(notes.pinnedFirst({ A, B, C, D }, isPinned), { B, D, A, C })
  T.eq(notes.pinnedFirst({ A, C }, isPinned), { A, C })
  T.eq(notes.pinnedFirst({}, isPinned), {})
end)

T.test("encodeOrder and decodeOrder round-trip the id list", function()
  T.eq(notes.encodeOrder({ A, B }), { version = 1, order = { A, B } })
  T.eq(notes.decodeOrder(notes.encodeOrder({ A, B, C })), { A, B, C })
  T.eq(notes.decodeOrder(notes.encodeOrder({})), {})
end)

T.test("decodeOrder refuses anything off-schema", function()
  for i, data in ipairs({
    "x",
    5,
    { version = 2, order = {} },
    { order = {} },
    { version = 1 },
    { version = 1, order = "A" },
    { version = 1, order = { A, "../x" } },
    { version = 1, order = { A, A } },
    { version = 1, order = { A, 5 } },
    { version = 1, order = { [1] = A, [3] = B } },
    { version = 1, order = { A, key = B } },
  }) do
    local out, reason = notes.decodeOrder(data)
    T.eq({ out, type(reason) }, { nil, "string" }, "case " .. i)
  end
  T.eq(notes.decodeOrder(nil), nil)
end)

T.test("rebuildOrder is newest updated first, ties broken by id", function()
  local cards = { card(C, { updated = 10 }), card(A, { updated = 30 }), card(B, { updated = 10 }), card(D, { updated = 20 }) }
  T.eq(notes.rebuildOrder(cards), { A, D, B, C })
end)

T.test("rebuildOrder gives the same result whatever the input order", function()
  local one = { card(A, { updated = 5 }), card(B, { updated = 5 }), card(C, { updated = 5 }) }
  local two = { one[3], one[1], one[2] }
  local three = { one[2], one[3], one[1] }
  T.eq(notes.rebuildOrder(one), { A, B, C })
  T.eq(notes.rebuildOrder(two), { A, B, C })
  T.eq(notes.rebuildOrder(three), { A, B, C })
  T.eq(notes.rebuildOrder({}), {})
end)

local function decide(over)
  local s = { held = false, deleted = false, reserved = false, create = true, count = 0 }
  for k, v in pairs(over or {}) do
    s[k] = v
  end
  return notes.saveAction(s)
end

T.test("saveAction creates a new id below the limit and updates a held one", function()
  T.eq(decide({ count = 5 }), "create")
  T.eq(decide({ held = true, create = false }), "update")
  T.eq(decide({ held = true, create = true }), "update")
end)

T.test("saveAction at 149, 150 and 151 cards, with and without a reservation", function()
  T.eq(decide({ count = 149 }), "create")
  T.eq(decide({ count = 149, reserved = true }), "create")
  T.eq(decide({ count = 150 }), "limit")
  T.eq(decide({ count = 151 }), "limit")
  -- a reserved id is created even if the last place was filled meanwhile
  T.eq(decide({ count = 150, reserved = true }), "create")
  T.eq(decide({ count = 151, reserved = true }), "create")
end)

T.test("saveAction never brings a deleted id back", function()
  T.eq(decide({ deleted = true }), "deleted")
  T.eq(decide({ deleted = true, reserved = true }), "deleted")
  T.eq(decide({ deleted = true, create = false }), "deleted")
end)

T.test("saveAction rejects an unknown id that does not ask to create", function()
  T.eq(decide({ create = false }), "unknown")
  T.eq(decide({ create = false, reserved = true }), "unknown")
  T.eq(decide({ create = false, count = 150 }), "unknown")
end)

local function payload(over)
  local p = { id = A, title = "t", body = "b", color = "pink", create = true, seq = 3, src = "panel" }
  for k, v in pairs(over or {}) do
    p[k] = v
  end
  return p
end

T.test("parseSave returns the normalised fields of a good payload", function()
  T.eq(notes.parseSave(payload()), { id = A, title = "t", body = "b", color = "pink", create = true })
  T.eq(notes.parseSave(payload({ color = "nope", create = false })).color, "yellow")
end)

T.test("parseSave names the reason: caps or invalid", function()
  T.eq({ notes.parseSave(payload({ title = string.rep("t", 257) })) }, { nil, "caps" })
  T.eq({ notes.parseSave(payload({ body = string.rep("b", 4097) })) }, { nil, "caps" })
  for i, over in ipairs({ { id = "../x" }, { id = 5 }, { title = 5 }, { body = false }, { color = 5 }, { create = "yes" }, { create = 1 } }) do
    local out, reason = notes.parseSave(payload(over))
    T.eq({ out, reason }, { nil, "invalid" }, "case " .. i)
  end
  T.eq({ notes.parseSave(nil) }, { nil, "invalid" })
  T.eq({ notes.parseSave(payload({ body = "bad \xff" })) }, { nil, "invalid" })
end)

-- full order: entries { id, kind = "card" | "placeholder" | "tombstone" }
local function kinds(full)
  local out = {}
  for i, e in ipairs(full) do
    out[i] = e.id:sub(-1) .. ":" .. e.kind:sub(1, 1)
  end
  return out
end

local function fullOf(...)
  local ids = { ... }
  local list = {}
  for i, id in ipairs(ids) do
    list[i] = card(id)
  end
  return (notes.reconcile(ids, list, {}))
end

T.test("reconcile keeps the stored order and appends adopted cards by rebuildOrder", function()
  local cards = { card(A, { updated = 1 }), card(B, { updated = 1 }), card(C, { updated = 9 }), card(D, { updated = 5 }) }
  local full, adopted, dropped = notes.reconcile({ B, A }, cards, {})
  T.eq(kinds(full), { "b:c", "a:c", "c:c", "d:c" })
  T.eq(adopted, { C, D })
  T.eq(dropped, {})
end)

T.test("reconcile drops order ids without a card, unless they are kept as placeholders", function()
  local full, adopted, dropped = notes.reconcile({ A, B, C }, { card(A) }, { [C] = true })
  T.eq(kinds(full), { "a:c", "c:p" })
  T.eq(adopted, {})
  T.eq(dropped, { B })
end)

T.test("reconcile with no order adopts every card, newest first", function()
  local cards = { card(A, { updated = 1 }), card(B, { updated = 2 }) }
  local full, adopted = notes.reconcile({}, cards, {})
  T.eq(kinds(full), { "b:c", "a:c" })
  T.eq(adopted, { B, A })
end)

T.test("reconcile ignores a repeated order id and a kept id that has a card", function()
  local full = notes.reconcile({ A, A, B }, { card(A), card(B) }, { [A] = true })
  T.eq(kinds(full), { "a:c", "b:c" })
end)

T.test("fileIds omits tombstones and keeps placeholders; cardIds and count are cards only", function()
  local full = notes.reconcile({ A, B, C }, { card(A), card(C) }, { [B] = true })
  T.eq(notes.fileIds(full), { A, B, C })
  T.eq(notes.cardIds(full), { A, C })
  T.eq(notes.count(full), 2)
  local removed = notes.remove(full, A)
  T.eq(notes.fileIds(removed), { B, C })
  T.eq(notes.cardIds(removed), { C })
  T.eq(notes.count(removed), 1)
end)

T.test("create puts the id at the top and never mutates its input", function()
  local full = fullOf(A, B)
  local out, ok = notes.create(full, C)
  T.eq({ kinds(out), ok }, { { "c:c", "a:c", "b:c" }, true })
  T.eq(kinds(full), { "a:c", "b:c" })
  local again, ok2 = notes.create(out, C)
  T.eq({ kinds(again), ok2 }, { { "c:c", "a:c", "b:c" }, false })
end)

T.test("create at an index counts published cards and goes before the card there", function()
  local full = fullOf(A, B, C)
  T.eq(kinds((notes.create(full, D, 2))), { "a:c", "d:c", "b:c", "c:c" })
  T.eq(kinds((notes.create(full, D, 1))), { "d:c", "a:c", "b:c", "c:c" })
  T.eq(kinds((notes.create(full, D, 0))), { "d:c", "a:c", "b:c", "c:c" })
  T.eq(kinds((notes.create(full, D, 4))), { "a:c", "b:c", "c:c", "d:c" })
  T.eq(kinds((notes.create(full, D, 99))), { "a:c", "b:c", "c:c", "d:c" })
  local gap = notes.remove(full, B)
  T.eq(kinds((notes.create(gap, D, 2))), { "a:c", "b:t", "d:c", "c:c" })
end)

T.test("remove leaves a tombstone in place and the limit does not count it", function()
  local full = fullOf(A, B, C)
  local out, ok = notes.remove(full, B)
  T.eq({ kinds(out), ok }, { { "a:c", "b:t", "c:c" }, true })
  T.eq(notes.count(out), 2)
  T.truthy(notes.isDeleted(out, B))
  T.falsy(notes.isDeleted(out, A))
  T.eq(kinds(full), { "a:c", "b:c", "c:c" })
  T.eq(select(2, notes.remove(out, B)), false)
  T.eq(select(2, notes.remove(out, D)), false)
end)

T.test("a placeholder cannot be removed or moved", function()
  local full = notes.reconcile({ A, B }, { card(A) }, { [B] = true })
  T.eq(select(2, notes.remove(full, B)), false)
  T.eq(select(2, notes.move(full, B, A, "before")), false)
  T.eq(select(2, notes.move(full, A, B, "before")), false)
end)

T.test("restore clears the tombstone at its place", function()
  local full = fullOf(A, B, C)
  local out, ok = notes.restore(notes.remove(full, B), B)
  T.eq({ kinds(out), ok }, { { "a:c", "b:c", "c:c" }, true })
  T.eq(select(2, notes.restore(full, B)), false)
  T.eq(select(2, notes.restore(full, D)), false)
end)

T.test("two deletes undone in either order return the original order", function()
  local full = fullOf(A, B, C, D)
  local both = notes.remove(notes.remove(full, B), C)
  T.eq(kinds(notes.restore(notes.restore(both, B), C)), kinds(full))
  T.eq(kinds(notes.restore(notes.restore(both, C), B)), kinds(full))
end)

T.test("two deletes undone in either order are right after a create in between", function()
  local full = fullOf(A, B, C, D)
  local both = notes.create(notes.remove(notes.remove(full, B), C), "19b1bebd999-000000ee")
  T.eq(kinds(notes.restore(notes.restore(both, B), C)), { "e:c", "a:c", "b:c", "c:c", "d:c" })
  T.eq(kinds(notes.restore(notes.restore(both, C), B)), { "e:c", "a:c", "b:c", "c:c", "d:c" })
end)

T.test("two deletes undone in either order are right after a move in between", function()
  local full = fullOf(A, B, C, D)
  local both = notes.remove(notes.remove(full, B), C)
  local moved = notes.move(both, D, A, "before")
  T.eq(kinds(moved), { "d:c", "a:c", "b:t", "c:t" })
  T.eq(kinds(notes.restore(notes.restore(moved, B), C)), { "d:c", "a:c", "b:c", "c:c" })
  T.eq(kinds(notes.restore(notes.restore(moved, C), B)), { "d:c", "a:c", "b:c", "c:c" })
end)

T.test("move puts a card directly next to its anchor and reports a change", function()
  local full = fullOf(A, B, C, D)
  T.eq({ kinds((notes.move(full, A, C, "after"))), select(2, notes.move(full, A, C, "after")) }, { { "b:c", "c:c", "a:c", "d:c" }, true })
  T.eq(kinds((notes.move(full, D, B, "before"))), { "a:c", "d:c", "b:c", "c:c" })
  T.eq(kinds((notes.move(full, B, D, "before"))), { "a:c", "c:c", "b:c", "d:c" })
  T.eq(kinds((notes.move(full, C, A, "before"))), { "c:c", "a:c", "b:c", "d:c" })
  T.eq(kinds((notes.move(full, A, D, "after"))), { "b:c", "c:c", "d:c", "a:c" })
end)

T.test("move that leaves the visible order unchanged reports false", function()
  local full = fullOf(A, B, C)
  for _, case in ipairs({ { B, A, "after" }, { B, C, "before" }, { A, B, "before" }, { C, B, "after" } }) do
    local out, changed = notes.move(full, case[1], case[2], case[3])
    T.eq({ kinds(out), changed }, { { "a:c", "b:c", "c:c" }, false }, case[1] .. case[3])
  end
  T.eq(select(2, notes.move(full, A, A, "after")), false)
  T.eq(select(2, notes.move(full, A, D, "after")), false)
  T.eq(select(2, notes.move(full, D, A, "after")), false)
end)

T.test("move keeps placeholders and tombstones in the full order", function()
  local full = notes.reconcile({ A, B, C }, { card(A), card(C), card(D) }, { [B] = true })
  T.eq(kinds(full), { "a:c", "b:p", "c:c", "d:c" })
  local out = notes.move(full, D, A, "before")
  T.eq(notes.fileIds(out), { D, A, B, C })
end)

T.test("kindOf and ids reflect the entry kinds", function()
  local full = notes.remove(fullOf(A, B), B)
  T.eq({ notes.kindOf(full, A), notes.kindOf(full, B), notes.kindOf(full, C) }, { "card", "tombstone", nil })
end)

T.finish()
