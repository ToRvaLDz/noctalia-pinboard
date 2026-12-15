--!nonstrict
local T = require("./assert")
local pins = require("../pinboard/lib/pins")

local function text(id, s)
  return { id = id, kind = "text", text = s, created = 1 }
end

local A = "19b1bebd900-0000000a"
local B = "19b1bebd901-0000000b"
local C = "19b1bebd902-0000000c"

T.test("prepend puts the new pin first without mutating the input", function()
  local list = { text(A, "a") }
  local out = pins.prepend(list, text(B, "b"))
  T.eq(#list, 1)
  T.eq({ out[1].id, out[2].id }, { B, A })
end)

T.test("findText is exact equality", function()
  local list = { text(A, "hello"), text(B, "Hello") }
  T.eq(pins.findText(list, "Hello"), 2)
  T.eq(pins.findText(list, "hello "), nil)
end)

T.test("findSha matches image pins only", function()
  local sha = string.rep("a", 64)
  local list = { text(A, sha), { id = B, kind = "image", sha256 = sha } }
  T.eq(pins.findSha(list, sha), 2)
end)

T.test("moveToTop moves instead of duplicating and keeps the input", function()
  local list = { text(A, "a"), text(B, "b"), text(C, "c") }
  local out = pins.moveToTop(list, 3)
  T.eq({ out[1].id, out[2].id, out[3].id }, { C, A, B })
  T.eq(list[1].id, A)
  T.eq(#pins.moveToTop(list, 1), 3)
end)

T.test("remove drops one id and reports whether it existed", function()
  local list = { text(A, "a"), text(B, "b") }
  local out, removed = pins.remove(list, A)
  T.eq({ #out, out[1].id, removed }, { 1, B, true })
  T.eq(#list, 2)
  local same, none = pins.remove(list, C)
  T.eq({ #same, none }, { 2, false })
end)

T.test("indexOf finds an id", function()
  T.eq(pins.indexOf({ text(A, "a"), text(B, "b") }, B), 2)
  T.eq(pins.indexOf({}, B), nil)
end)

T.test("isValidId accepts only <hex ms>-<8 lowercase hex>", function()
  T.truthy(pins.isValidId(A))
  for _, bad in ipairs({ "", "../x", "abc", "19b1-0000000", "19b1-0000000AB", "19b1-000000000", "x-00000000", A .. "/", 5 }) do
    T.falsy(pins.isValidId(bad), tostring(bad))
  end
end)

T.test("newId formats ms and random and skips taken ids", function()
  T.eq(pins.newId(1765700000000, function() return 255 end, {}), "19b1bebd900-000000ff")
  local seq = { 1, 1, 2 }
  local i = 0
  local id = pins.newId(1765700000000, function()
    i += 1
    return seq[i]
  end, { ["19b1bebd900-00000001"] = true })
  T.eq(id, "19b1bebd900-00000002")
  T.truthy(pins.isValidId(id))
end)

T.test("takenSet unions live ids and trash ids", function()
  local set = pins.takenSet({ text(A, "a") }, { [B] = true })
  T.eq(set, { [A] = true, [B] = true })
end)

T.test("imageFile builds only allow-listed names from valid ids", function()
  T.eq(pins.imageFile(A, "png"), "images/" .. A .. ".png")
  T.eq(pins.imageFile(A, "jpg"), "images/" .. A .. ".jpg")
  T.eq(pins.imageFile(A, "exe"), nil)
  T.eq(pins.imageFile("../x", "png"), nil)
end)

local SHA = string.rep("ab", 32)

local function image(id, ext)
  return {
    id = id,
    kind = "image",
    file = "images/" .. id .. "." .. ext,
    mime = pins.EXT_MIME[ext],
    size = 10,
    sha256 = SHA,
    created = 2,
  }
end

local function doc(list)
  return { version = 1, pins = list }
end

T.test("decode accepts a valid store and keeps the order", function()
  local list, invalid = pins.decode(doc({ text(A, "a"), image(B, "png") }))
  T.eq({ #list, invalid, list[1].id, list[2].id }, { 2, 0, A, B })
  T.eq(list[2], image(B, "png"))
end)

T.test("decode accepts an empty list", function()
  local list, invalid = pins.decode(doc({}))
  T.eq({ #list, invalid }, { 0, 0 })
end)

T.test("decode rejects a wrong version or a non-list as fully corrupt", function()
  T.eq(pins.decode({ version = 2, pins = {} }), nil)
  T.eq(pins.decode({ version = 1, pins = "x" }), nil)
  T.eq(pins.decode({ version = 1, pins = { a = 1 } }), nil)
  T.eq(pins.decode("x"), nil)
  T.eq(pins.decode(nil), nil)
end)

T.test("decode counts a text record with invalid UTF-8 as invalid", function()
  local list, invalid = pins.decode(doc({ text(A, "ok"), text(B, "\x80abc"), text(C, "caf\xc3") }))
  T.eq({ #list, invalid, list[1].id }, { 1, 2, A })
end)

T.test("decode drops invalid records and counts them", function()
  local escaping = image(B, "png")
  escaping.file = "../../x.png"
  local badId = text("../x", "x")
  local badMime = image(C, "png")
  badMime.mime = "image/jpeg"
  local badSha = image("19b1bebd903-0000000d", "png")
  badSha.sha256 = "zz"
  local negSize = image("19b1bebd904-0000000e", "png")
  negSize.size = -1
  local badExt = image("19b1bebd905-0000000f", "png")
  badExt.file = "images/19b1bebd905-0000000f.exe"
  local noText = { id = "19b1bebd906-00000010", kind = "text", created = 1 }
  local list, invalid = pins.decode(doc({
    text(A, "ok"), escaping, badId, badMime, badSha, negSize, badExt, noText, "junk",
  }))
  T.eq({ #list, invalid, list[1].id }, { 1, 8, A })
end)

T.test("decode rejects duplicate ids, keeping the first", function()
  local list, invalid = pins.decode(doc({ text(A, "one"), text(A, "two") }))
  T.eq({ #list, invalid, list[1].text }, { 1, 1, "one" })
end)

T.test("decode ignores unknown fields and text pins carry no sha256", function()
  local rec = text(A, "a")
  rec.extra = "x"
  rec.sha256 = SHA
  local list = pins.decode(doc({ rec }))
  T.eq(list[1], text(A, "a"))
end)

T.test("encode wraps a copy of the list with the version", function()
  local list = { text(A, "a") }
  local out = pins.encode(list)
  T.eq(out, { version = 1, pins = { text(A, "a") } })
  out.pins[1] = nil
  T.eq(#list, 1)
end)

local function baseOf(pin)
  return pin.file:match("[^/]+$")
end

T.test("reconcile drops image pins whose file is gone and keeps text pins", function()
  local list = { text(A, "a"), image(B, "png"), image(C, "jpg") }
  local out, removed = pins.reconcile(list, { baseOf(list[2]) })
  T.eq({ #out, removed, out[1].id, out[2].id }, { 2, 1, A, B })
  T.eq(#list, 3)
end)

T.test("reconcile keeps everything when all files exist", function()
  local list = { image(B, "png") }
  local out, removed = pins.reconcile(list, { baseOf(list[1]) })
  T.eq({ #out, removed }, { 1, 0 })
end)

T.test("orphans lists unreferenced names, dotfiles included, never a referenced one", function()
  local list = { image(B, "png") }
  local names = { baseOf(list[1]), "orphan.png", ".incoming-x", ".incoming-x.txt" }
  T.eq(pins.orphans(list, names), { "orphan.png", ".incoming-x", ".incoming-x.txt" })
  T.eq(pins.orphans(list, { baseOf(list[1]) }), {})
end)

T.test("restorable finds staged images of pins still listed", function()
  local list = { text(A, "a"), image(B, "png"), image(C, "jpg") }
  local trash = { A .. ".json", B .. ".json", B .. ".png", "junk", "other.png" }
  T.eq(pins.restorable(list, trash), { B .. ".png" })
  T.eq(pins.restorable(list, {}), {})
end)

T.test("restorable ignores a staged image whose pin is no longer listed", function()
  T.eq(pins.restorable({ text(A, "a") }, { B .. ".png" }), {})
end)

T.test("parseCommand accepts pin and dump and ignores the argument", function()
  T.eq(pins.parseCommand("pin", ""), { action = "pin" })
  T.eq(pins.parseCommand("pin", nil), { action = "pin" })
  T.eq(pins.parseCommand("dump", "x"), { action = "dump" })
end)

T.test("parseCommand accepts delete, copy and restore only for a valid id", function()
  for _, action in ipairs({ "delete", "copy", "restore" }) do
    T.eq(pins.parseCommand(action, A), { action = action, id = A })
    for _, bad in ipairs({ "", "../x", "x y", A .. "/..", "19b1", " " .. A, A .. "\n", 5 }) do
      local cmd, reason = pins.parseCommand(action, bad)
      T.eq({ cmd, type(reason) }, { nil, "string" }, action .. " " .. tostring(bad))
    end
    T.eq(pins.parseCommand(action, nil), nil)
  end
end)

T.test("parseCommand accepts move with a before or after anchor", function()
  T.eq(pins.parseCommand("move", A, "before:" .. B), { action = "move", id = A, place = "before", anchor = B })
  T.eq(pins.parseCommand("move", A, "after:" .. B), { action = "move", id = A, place = "after", anchor = B })
end)

T.test("parseCommand rejects a malformed move", function()
  for _, arg in ipairs({ "", "before:", "before:" .. A, "after:" .. A, "before:../x", "over:" .. B, B, "before:" .. B .. " ", " before:" .. B, "Before:" .. B, 7 }) do
    local cmd, reason = pins.parseCommand("move", A, arg)
    T.eq({ cmd, type(reason) }, { nil, "string" }, tostring(arg))
  end
  T.eq(pins.parseCommand("move", A, nil), nil)
  T.eq(pins.parseCommand("move", "bad", "before:" .. B), nil)
end)

T.test("parseCommand accepts the note id verbs only for a valid id", function()
  for _, action in ipairs({ "note-new", "note-open", "note-delete", "note-restore", "note-export" }) do
    T.eq(pins.parseCommand(action, A), { action = action, id = A })
    for _, bad in ipairs({ "", "../x", "x y", A .. "/..", "19b1", " " .. A, A .. "\n", 5 }) do
      local cmd, reason = pins.parseCommand(action, bad)
      T.eq({ cmd, type(reason) }, { nil, "string" }, action .. " " .. tostring(bad))
    end
    T.eq(pins.parseCommand(action, nil), nil)
  end
end)

T.test("parseCommand accepts note-move with a before or after anchor", function()
  T.eq(pins.parseCommand("note-move", A, "before:" .. B), { action = "note-move", id = A, place = "before", anchor = B })
  T.eq(pins.parseCommand("note-move", A, "after:" .. B), { action = "note-move", id = A, place = "after", anchor = B })
end)

T.test("parseCommand rejects a malformed note-move", function()
  for _, arg in ipairs({ "", "before:", "before:" .. A, "after:" .. A, "before:../x", "over:" .. B, B, " before:" .. B, 7 }) do
    local cmd, reason = pins.parseCommand("note-move", A, arg)
    T.eq({ cmd, type(reason) }, { nil, "string" }, tostring(arg))
  end
  T.eq(pins.parseCommand("note-move", A, nil), nil)
  T.eq(pins.parseCommand("note-move", "bad", "before:" .. B), nil)
end)

T.test("parseCommand accepts note-export-all and ignores id and arg", function()
  T.eq(pins.parseCommand("note-export-all"), { action = "note-export-all" })
  T.eq(pins.parseCommand("note-export-all", "../x", 3), { action = "note-export-all" })
end)

T.test("parseCommand accepts note-from-selection and ignores id and arg", function()
  T.eq(pins.parseCommand("note-from-selection"), { action = "note-from-selection" })
  T.eq(pins.parseCommand("note-from-selection", "../x", 3), { action = "note-from-selection" })
end)

T.test("parseCommand ignores id and arg for pin and dump", function()
  T.eq(pins.parseCommand("pin", A, "x"), { action = "pin" })
  T.eq(pins.parseCommand("dump", "x", 3), { action = "dump" })
end)

T.test("splitPayload splits an IPC payload into a trimmed id and argument", function()
  T.eq({ pins.splitPayload(A) }, { A, nil })
  T.eq({ pins.splitPayload(" " .. A .. "\n") }, { A, nil })
  T.eq({ pins.splitPayload(A .. " before:" .. B) }, { A, "before:" .. B })
  T.eq({ pins.splitPayload("  " .. A .. " \t after:" .. B .. "  ") }, { A, "after:" .. B })
  T.eq({ pins.splitPayload("") }, { "", nil })
  T.eq({ pins.splitPayload(nil) }, { "", nil })
end)

T.test("splitPayload output feeds parseCommand like an IPC call", function()
  T.eq(pins.parseCommand("delete", pins.splitPayload(" " .. A .. "\n")), { action = "delete", id = A })
  T.eq(pins.parseCommand("move", pins.splitPayload(A .. " before:" .. B)), { action = "move", id = A, place = "before", anchor = B })
end)

T.test("parseCommand rejects unknown actions", function()
  local cmd, reason = pins.parseCommand("rm", A)
  T.eq({ cmd, type(reason) }, { nil, "string" })
  T.eq(pins.parseCommand(nil, nil), nil)
end)

T.test("acceptSeq takes a higher seq per source and returns a new map", function()
  local start = {}
  local ok, map = pins.acceptSeq(start, { seq = 1 })
  T.eq({ ok, map }, { true, { [""] = 1 } })
  T.eq(start, {})
  local ok2, map2 = pins.acceptSeq(map, { seq = 2, src = "panel" })
  T.eq({ ok2, map2 }, { true, { [""] = 1, panel = 2 } })
  T.eq(map, { [""] = 1 })
end)

T.test("acceptSeq refuses a replayed or older seq and keeps the map", function()
  local last = { panel = 5 }
  for _, seq in ipairs({ 5, 4, 1 }) do
    local ok, map = pins.acceptSeq(last, { seq = seq, src = "panel" })
    T.eq({ ok, map }, { false, { panel = 5 } }, tostring(seq))
  end
end)

T.test("acceptSeq keeps the writers apart", function()
  local last = { panel = 9 }
  local ok, map = pins.acceptSeq(last, { seq = 1, src = "widget" })
  T.eq({ ok, map }, { true, { panel = 9, widget = 1 } })
  T.eq(({ pins.acceptSeq({ [""] = 3 }, { seq = 2, src = "panel" }) })[1], true)
  T.eq(({ pins.acceptSeq({ panel = 3 }, { seq = 2 }) })[1], true)
end)

T.test("acceptSeq needs a finite integer seq of at least 1", function()
  for _, seq in ipairs({ 0, -1, 1.5, 0 / 0, math.huge, -math.huge }) do
    T.eq((pins.acceptSeq({}, { seq = seq })), false, tostring(seq))
  end
  T.eq((pins.acceptSeq({}, { seq = "2" })), false)
  T.eq((pins.acceptSeq({}, {})), false)
  T.eq((pins.acceptSeq({}, nil)), false)
  T.eq((pins.acceptSeq({}, "x")), false)
end)

T.test("acceptSeq needs a src of at most 16 lowercase letters", function()
  T.eq((pins.acceptSeq({}, { seq = 1, src = string.rep("a", 16) })), true)
  for _, src in ipairs({ string.rep("a", 17), "Panel", "pa nel", "p1", "", 3, true }) do
    T.eq((pins.acceptSeq({}, { seq = 1, src = src })), false, tostring(src))
  end
end)

local function order(list)
  local out = {}
  for i, pin in ipairs(list) do
    out[i] = pin.id
  end
  return out
end

local D = "19b1bebd903-0000000d"

T.test("move places a pin before or after its anchor", function()
  local list = { text(A, "a"), text(B, "b"), text(C, "c"), text(D, "d") }
  local out, changed = pins.move(list, C, A, "before")
  T.eq({ order(out), changed }, { { C, A, B, D }, true })
  out, changed = pins.move(list, A, C, "after")
  T.eq({ order(out), changed }, { { B, C, A, D }, true })
  out, changed = pins.move(list, A, D, "after")
  T.eq({ order(out), changed }, { { B, C, D, A }, true })
  out, changed = pins.move(list, D, B, "before")
  T.eq({ order(out), changed }, { { A, D, B, C }, true })
end)

T.test("move never mutates its input", function()
  local list = { text(A, "a"), text(B, "b"), text(C, "c") }
  pins.move(list, C, A, "before")
  T.eq(order(list), { A, B, C })
end)

T.test("move reports a drop that leaves the order as unchanged", function()
  local list = { text(A, "a"), text(B, "b"), text(C, "c") }
  for _, case in ipairs({ { B, A, "after" }, { B, C, "before" }, { A, B, "before" }, { C, B, "after" } }) do
    local out, changed = pins.move(list, case[1], case[2], case[3])
    T.eq({ order(out), changed }, { { A, B, C }, false }, case[1] .. case[3])
  end
end)

T.test("move with an unknown id or anchor returns an unchanged copy", function()
  local list = { text(A, "a"), text(B, "b") }
  local out, changed = pins.move(list, C, A, "before")
  T.eq({ order(out), changed }, { { A, B }, false })
  out, changed = pins.move(list, A, C, "after")
  T.eq({ order(out), changed }, { { A, B }, false })
  out, changed = pins.move(list, A, A, "after")
  T.eq(changed, false)
  T.truthy(out ~= list)
end)

T.test("insertAt puts a pin at an index and clamps out-of-range ones", function()
  local list = { text(A, "a"), text(B, "b") }
  T.eq(order(pins.insertAt(list, text(C, "c"), 1)), { C, A, B })
  T.eq(order(pins.insertAt(list, text(C, "c"), 2)), { A, C, B })
  T.eq(order(pins.insertAt(list, text(C, "c"), 3)), { A, B, C })
  T.eq(order(pins.insertAt(list, text(C, "c"), 99)), { A, B, C })
  T.eq(order(pins.insertAt(list, text(C, "c"), 0)), { C, A, B })
  T.eq(order(pins.insertAt(list, text(C, "c"), -4)), { C, A, B })
  T.eq(order(pins.insertAt({}, text(C, "c"), 5)), { C })
  T.eq(order(list), { A, B })
end)

T.finish()
