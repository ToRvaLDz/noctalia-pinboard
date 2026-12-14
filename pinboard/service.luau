--!nonstrict
-- Pinboard service: owns the store of pinned clipboard items and publishes one
-- state snapshot for the panel and widget (other tickets).
--
-- Published state (noctalia.state):
--   pinboard.snapshot  { rev, ready, imagesSupported, count, pins }
--     rev continues from the previous snapshot in this Noctalia session (the
--     state store outlives a plugin reload) and restarts at 1 after a restart.
--     ready is false until the startup job (load, reconcile, cleanup) is done.
--
-- Commands (all serialised through one FIFO queue):
--   noctalia msg plugin torvaldz/pinboard:service all pin
--   noctalia msg plugin torvaldz/pinboard:service all delete <id>
--   noctalia msg plugin torvaldz/pinboard:service all dump
--   pinboard.cmd = { action = "pin" | "delete" | "dump", id = "<id>", seq = n }
--     (from the panel; only a seq above the last seen one runs, and a command
--     already in the store when the service starts is not replayed)
--
-- Logic lives in lib/*.luau as injected leaves so it can be tested under the
-- luau CLI; this file only wires them to the host.

local pins = require("./lib/pins.luau")
local clip = require("./lib/clipboard.luau")
local Queue = require("./lib/queue.luau")
local Storage = require("./lib/storage.luau")
local capture = require("./lib/capture.luau")

local SNAPSHOT_KEY = "pinboard.snapshot"
local CMD_KEY = "pinboard.cmd"
local MAX_JOB_MS = 60000
local WATCHDOG_TICK_MS = 1000

local previous = noctalia.state.get(SNAPSHOT_KEY)
local rev = type(previous) == "table" and tonumber(previous.rev) or 0
local ready = false
local imagesSupported = noctalia.commandExists("wl-paste")
local store = nil

local function notify(key, subst, isError)
  local send = isError and noctalia.notifyError or noctalia.notify
  send(noctalia.tr("notify.title"), noctalia.tr(key, subst))
end

-- One publish per completed operation; every publish writes one log line.
local function publish()
  rev += 1
  local list = store ~= nil and store.list or {}
  noctalia.state.set(SNAPSHOT_KEY, {
    rev = rev,
    ready = ready,
    imagesSupported = imagesSupported,
    count = #list,
    pins = list,
  })
  noctalia.log(
    string.format("publish rev=%d ready=%s imagesSupported=%s count=%d", rev, tostring(ready), tostring(imagesSupported), #list)
  )
end

-- Ids also carry the clock, and newId skips taken ids, so a weak seed is harmless.
math.randomseed(math.floor(noctalia.nowMs()) % 2147483647)

local function random32()
  return math.random(0, 0xFFFF) * 65536 + math.random(0, 0xFFFF)
end

local deps = nil

local function startStore()
  local dir, err = noctalia.pluginDataDir()
  if dir == nil then
    noctalia.log("no data dir: " .. tostring(err))
    notify("notify.save_failed", nil, true)
    return false
  end
  store = Storage.new({ nc = noctalia, pins = pins, dir = dir, nowMs = noctalia.nowMs, log = noctalia.log, notify = notify })
  deps = {
    nc = noctalia,
    st = store,
    pins = pins,
    clip = clip,
    rand = random32,
    notify = notify,
    publish = publish,
    flags = {},
  }
  return true
end

local queue = Queue.new({ now = noctalia.nowMs, log = noctalia.log, maxJobMs = MAX_JOB_MS })

local function deleteJob(id)
  return function(ctx)
    local outcome = store:deletePin(id)
    if outcome == "deleted" and ctx.alive() then
      publish()
    elseif outcome == "missing" then
      noctalia.log("delete: unknown id " .. id)
    end
    ctx.done()
  end
end

-- Reads the published snapshot back, so what a client would see is what is logged.
local function dump()
  local snap = noctalia.state.get(SNAPSHOT_KEY)
  if type(snap) ~= "table" then
    noctalia.log("dump: no snapshot")
    return
  end
  local ids = {}
  for i, pin in ipairs(snap.pins or {}) do
    ids[i] = pin.id
  end
  local limit = clip.formatMb(clip.imageLimitBytes(noctalia.getConfig("max_image_mb")))
  noctalia.log(
    string.format(
      "dump rev=%d ready=%s imagesSupported=%s count=%d ids=%s limit=%sMB",
      snap.rev,
      tostring(snap.ready),
      tostring(snap.imagesSupported),
      snap.count,
      table.concat(ids, ","),
      limit
    )
  )
end

-- Shared by onIpc and the pinboard.cmd watcher: one strict parser.
local function dispatch(action, arg)
  local cmd, reason = pins.parseCommand(action, type(arg) == "string" and pins.trim(arg) or arg)
  if cmd == nil then
    noctalia.log("rejected command " .. tostring(action) .. ": " .. tostring(reason))
  elseif cmd.action == "dump" then
    dump()
  elseif store == nil then
    noctalia.log("command ignored: no store")
  elseif cmd.action == "pin" then
    queue:push(function(ctx)
      capture.run(ctx, deps)
    end)
  elseif cmd.action == "delete" then
    queue:push(deleteJob(cmd.id))
  end
end

local lastCmd = noctalia.state.get(CMD_KEY)
local lastSeq = type(lastCmd) == "table" and tonumber(lastCmd.seq) or 0

noctalia.state.watch(CMD_KEY, function(cmd)
  if type(cmd) ~= "table" or type(cmd.seq) ~= "number" or cmd.seq <= lastSeq then
    return
  end
  lastSeq = cmd.seq
  dispatch(cmd.action, cmd.id)
end)

noctalia.setUpdateInterval(WATCHDOG_TICK_MS)
publish()
if startStore() then
  queue:push(function(ctx)
    store:load(ctx, function()
      ready = true
      publish()
      ctx.done()
    end)
  end)
else
  ready = true
  publish()
end

function update()
  queue:expire()
end

function onIpc(event, payload)
  dispatch(event, payload)
end
