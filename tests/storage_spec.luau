--!nonstrict
local T = require("./assert")
local fakeNc = require("./fake_nc")
local pins = require("../pinboard/lib/pins")
local Storage = require("../pinboard/lib/storage")

local D = "/d"
local A = "19b1bebd900-0000000a"
local B = "19b1bebd901-0000000b"
local C = "19b1bebd902-0000000c"
local SHA = string.rep("ab", 32)

local function text(id, s)
  return { id = id, kind = "text", text = s, created = 1 }
end

local function image(id, ext)
  return {
    id = id,
    kind = "image",
    file = "images/" .. id .. "." .. ext,
    mime = pins.EXT_MIME[ext],
    size = 3,
    sha256 = SHA,
    created = 2,
  }
end

-- A fresh fake host plus a storage over it; `store` is the pins.json content
-- of a previous run (a pin list or a raw string) or nil.
local function setup(store)
  local nc = fakeNc.new()
  nc.dirs[D] = true
  nc.dirs[D .. "/images"] = true
  nc.dirs[D .. "/trash"] = true
  if type(store) == "table" then
    nc.fs[D .. "/pins.json"] = nc.json.encode(pins.encode(store))
  elseif type(store) == "string" then
    nc.fs[D .. "/pins.json"] = store
  end
  local st = Storage.new({ nc = nc, pins = pins, dir = D, nowMs = nc.nowMs, log = nc.log, notify = nc.notify })
  return nc, st
end

local function stored(nc)
  local data = nc.json.decode(nc.fs[D .. "/pins.json"])
  return pins.decode(data)
end

local function ids(list)
  local out = {}
  for i, pin in ipairs(list) do
    out[i] = pin.id
  end
  return out
end

T.test("save writes pins.json atomically through a tmp file", function()
  local nc, st = setup()
  T.truthy(st:save({ text(A, "a") }))
  T.eq(ids(stored(nc)), { A })
  T.eq(nc.fs[D .. "/pins.json.tmp"], nil)
end)

T.test("save leaves pins.json untouched when the tmp write fails", function()
  local nc, st = setup({ text(A, "a") })
  local before = nc.fs[D .. "/pins.json"]
  nc.failOn("write", "pins.json.tmp")
  T.falsy(st:save({ text(B, "b") }))
  T.eq(nc.fs[D .. "/pins.json"], before)
end)

T.test("save removes the tmp file and keeps pins.json when the rename fails", function()
  local nc, st = setup({ text(A, "a") })
  local before = nc.fs[D .. "/pins.json"]
  nc.failOn("rename", "pins.json.tmp")
  T.falsy(st:save({ text(B, "b") }))
  T.eq(nc.fs[D .. "/pins.json"], before)
  T.eq(nc.fs[D .. "/pins.json.tmp"], nil)
end)

T.test("commit replaces memory only after a successful save", function()
  local nc, st = setup()
  local list = { text(A, "a") }
  T.truthy(st:commit(list))
  T.eq(ids(st.list), { A })
  nc.failOn("write", "pins.json.tmp")
  T.falsy(st:commit({ text(B, "b") }))
  T.eq(ids(st.list), { A })
  T.eq(nc.notes[#nc.notes], { key = "notify.save_failed", subst = nil, err = true })
  T.eq(ids(stored(nc)), { A })
end)

T.finish()
