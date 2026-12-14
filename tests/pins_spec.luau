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

T.finish()
