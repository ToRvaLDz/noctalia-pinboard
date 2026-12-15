--!nonstrict
-- A store over a fake disk, for the specs about the loads and the crashes: each
-- start is a new Storage over the same disk, run by a real queue.
local fakeNc = require("./fake_nc")
local pins = require("../pinboard/lib/pins")
local clip = require("../pinboard/lib/clipboard")
local view = require("../pinboard/lib/view")
local Queue = require("../pinboard/lib/queue")
local Storage = require("../pinboard/lib/storage")
local storageLoad = require("../pinboard/lib/storage_load")

local M = {}

local D = "/d"
M.DIR = D

function M.text(id, body)
  return { id = id, kind = "text", text = body, created = 1 }
end

function M.image(id)
  return {
    id = id,
    kind = "image",
    file = "images/" .. id .. ".png",
    mime = "image/png",
    size = 3,
    sha256 = string.rep("ab", 32),
    created = 2,
  }
end

-- An empty data dir; with `from`, a copy of that disk.
function M.disk(from)
  local nc = fakeNc.new()
  if from ~= nil then
    nc.fs, nc.dirs, nc.time = table.clone(from.fs), table.clone(from.dirs), from.time
  end
  return nc
end

local function putImages(nc, list)
  for _, pin in ipairs(list) do
    if pin.kind == "image" then
      nc.fs[D .. "/" .. pin.file] = "png"
    end
  end
end

-- A version 1 store of `list`. Returns the disk and the bytes of pins.json.
function M.legacy(list)
  local nc = M.disk()
  local bytes = nc.json.encode({ version = 1, pins = list })
  nc.fs[D .. "/pins.json"] = bytes
  putImages(nc, list)
  return nc, bytes
end

function M.record(pin)
  if pin.kind ~= "text" then
    return pin
  end
  return pins.textRecord(pin.id, pin.created, pin.text, view.summaryPreview(pin.text))
end

-- A version 2 store of `list`.
function M.current(list)
  local nc = M.disk()
  local records = {}
  for i, pin in ipairs(list) do
    records[i] = M.record(pin)
    if pin.kind == "text" then
      nc.fs[D .. "/texts/" .. pin.id .. ".txt"] = pin.text
    end
  end
  nc.fs[D .. "/pins.json"] = nc.json.encode({ version = 2, pins = records })
  putImages(nc, list)
  return nc
end

-- One process of the service: its store and its queue. A job that is stopped is
-- followed by the reload in the same process, as service.luau does.
function M.process(nc)
  local st = Storage.new({
    nc = nc,
    pins = pins,
    loader = storageLoad,
    clip = clip,
    summary = view.summaryPreview,
    dir = D,
    nowMs = nc.nowMs,
    log = nc.log,
    notify = nc.notify,
    later = nc.later,
  })
  local p = { nc = nc, st = st, failed = {}, loads = 0 }
  local function loadJob(method)
    return function(ctx)
      st[method](st, ctx, function()
        p.loads += 1
        ctx.done()
      end)
    end
  end
  p.queue = Queue.new({
    now = nc.nowMs,
    log = nc.log,
    later = nc.later,
    maxJobMs = 60000,
    onFail = function(name)
      table.insert(p.failed, name or "job")
      if name ~= "load" and p.survives then
        nc.revive()
        p.queue:pushFront(loadJob("reload"), "load")
      end
    end,
  })
  function p.load()
    p.queue:push(loadJob("load"), "load")
  end
  function p.reload()
    p.queue:push(loadJob("reload"), "load")
  end
  -- What update() of service.luau does for the store.
  function p.tick()
    st:tick()
    if st:takeRecoveryWish() then
      p.queue:push(function(ctx)
        st:recover(ctx, ctx.done)
      end, "recovery")
    end
  end
  -- fn(ctx, st) as a job; it must end by itself or raise.
  function p.run(fn)
    p.queue:push(function(ctx)
      fn(ctx, st)
    end)
  end
  return p
end

-- A process whose start load ran (to its end, unless the disk crashes).
function M.start(nc)
  local p = M.process(nc)
  p.load()
  return p
end

-- The operations, as jobs.
function M.create(p, id, body)
  p.run(function(ctx, st)
    st:findText(ctx, body, function(_, preview)
      st:addText(id, body, preview)
      ctx.done()
    end)
  end)
end

function M.delete(p, id)
  p.run(function(ctx, st)
    st:deletePin(id)
    ctx.done()
  end)
end

function M.undo(p, id)
  p.run(function(ctx, st)
    st:restorePin(ctx, id, function(outcome)
      p.outcome = outcome
      ctx.done()
    end)
  end)
end

function M.ids(list)
  local out = {}
  for i, pin in ipairs(list) do
    out[i] = pin.id
  end
  return out
end

-- What pins.json lists, in order.
function M.storedIds(nc)
  return M.ids(nc.json.decode(nc.fs[D .. "/pins.json"]).pins)
end

-- The whole texts on disk: id -> bytes of texts/<id>.txt.
function M.texts(nc)
  local out = {}
  for _, name in ipairs(nc.names(D .. "/texts")) do
    out[name:gsub("%.txt$", "")] = nc.fs[D .. "/texts/" .. name]
  end
  return out
end

function M.bodiesOf(list)
  local out = {}
  for _, pin in ipairs(list) do
    if pin.kind == "text" then
      out[pin.id] = pin.text
    end
  end
  return out
end

function M.keys(nc)
  local out = {}
  for i, note in ipairs(nc.notes) do
    out[i] = note.key
  end
  return out
end

return M
