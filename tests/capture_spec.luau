--!nonstrict
local T = require("./assert")
local fakeNc = require("./fake_nc")
local pins = require("../pinboard/lib/pins")
local clip = require("../pinboard/lib/clipboard")
local Queue = require("../pinboard/lib/queue")
local Storage = require("../pinboard/lib/storage")
local capture = require("../pinboard/lib/capture")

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

-- A fake host whose wl-paste offers `offer` (list-types stdout) and pastes
-- `payload`. Overridable per test: nc.listResult, nc.pasteResult, nc.shaResult.
local function host(opts)
  opts = opts or {}
  local nc = fakeNc.new()
  for _, dir in ipairs({ D, D .. "/images", D .. "/trash" }) do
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
  local st = Storage.new({ nc = nc, pins = pins, dir = D, nowMs = nc.nowMs, log = nc.log, notify = nc.notify })
  local counter = 0
  local d = {
    nc = nc,
    st = st,
    pins = pins,
    clip = clip,
    notify = nc.notify,
    flags = {},
    published = 0,
    rand = function()
      counter += 1
      return counter
    end,
  }
  d.publish = function()
    d.published += 1
  end
  d.queue = Queue.new({ now = nc.nowMs, log = nc.log, maxJobMs = 60000 })
  return d, nc, st
end

-- Runs one capture job to completion; returns whether the job ended.
local function pin(d)
  local ended = false
  d.queue:push(function(ctx)
    capture.run(ctx, d)
    if not ctx.alive() then
      ended = true
    end
  end)
  return ended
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

T.finish()
