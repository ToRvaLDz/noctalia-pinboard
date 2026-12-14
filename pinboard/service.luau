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
--   noctalia msg plugin torvaldz/pinboard:service all copy <id>
--   noctalia msg plugin torvaldz/pinboard:service all restore <id>
--   noctalia msg plugin torvaldz/pinboard:service all move <id> before:<anchor-id>
--   noctalia msg plugin torvaldz/pinboard:service all move <id> after:<anchor-id>
--   noctalia msg plugin torvaldz/pinboard:service all dump
--   pinboard.cmd = { action = "pin" | "delete" | "copy" | "restore" | "move" | "dump",
--                    id = "<id>", arg = "before:<id>" | "after:<id>" (move only),
--                    seq = n, src = "panel" }
--     (from the UI entries). Every writer has its own seq counter, named by
--     src (lowercase letters, at most 16; none means ""): only a seq above the
--     last one seen for that src runs, and a command already in the store when
--     the service starts is not replayed.
--   A delete raises a notification with an Undo button that sends restore.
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
-- Capturing an image needs wl-paste, copying one back needs wl-copy.
local imagesSupported = noctalia.commandExists("wl-paste") and noctalia.commandExists("wl-copy")
local store = nil

-- options (optional): the host's notification options, e.g. action buttons.
local function notify(key, subst, isError, options)
  local send = isError and noctalia.notifyError or noctalia.notify
  send(noctalia.tr("notify.title"), noctalia.tr(key, subst), options)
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

local UNDO_ACTION = "undo"
local COPY_TIMEOUT_MS = 5000

-- Every delete (panel, IPC, widget) raises the same Undo notification.
local function notifyDeleted(id)
  notify("notify.deleted", nil, false, {
    actions = { { id = UNDO_ACTION, label = noctalia.tr("notify.undo") } },
    onAction = "onPinboardNotifyAction",
    context = id,
  })
end

local function deleteJob(id)
  return function(ctx)
    local outcome = store:deletePin(id)
    if outcome == "deleted" and ctx.alive() then
      publish()
      notifyDeleted(id)
    elseif outcome == "missing" then
      noctalia.log("delete: unknown id " .. id)
    end
    ctx.done()
  end
end

local function moveJob(cmd)
  return function(ctx)
    local list, changed = pins.move(store.list, cmd.id, cmd.anchor, cmd.place)
    if changed and store:commit(list) and ctx.alive() then
      publish()
    end
    ctx.done()
  end
end

local function restoreJob(id)
  return function(ctx)
    local outcome = store:restorePin(id)
    if outcome == "restored" and ctx.alive() then
      publish()
    elseif outcome == "missing" then
      notify("notify.restore_failed", nil, true)
    elseif outcome == "duplicate" then
      noctalia.log("restore: " .. id .. " was pinned again, nothing to restore")
    end
    ctx.done()
  end
end

local function copyFailed(ctx)
  notify("notify.copy_failed", nil, true)
  ctx.done()
end

-- A timeout is a failure: the host kills the whole process group on timeout,
-- so wl-copy is no longer serving the selection.
local function onImageCopied(ctx, res)
  if res.timedOut then
    noctalia.log("copy: wl-copy timed out and was killed, the clipboard is not set")
    return copyFailed(ctx)
  end
  if res.exitCode ~= 0 then
    return copyFailed(ctx)
  end
  ctx.done()
end

local function copyImage(ctx, pin)
  if not noctalia.commandExists("wl-copy") then
    return copyFailed(ctx)
  end
  local cmd = clip.copyFromFileCmd(pin.mime, store:path(pin.file))
  local started = noctalia.runAsync(cmd, ctx.guard(function(res)
    onImageCopied(ctx, res)
  end), COPY_TIMEOUT_MS)
  if not started then
    copyFailed(ctx)
  end
end

local function copyJob(id)
  return function(ctx)
    local index = pins.indexOf(store.list, id)
    if index == nil then
      noctalia.log("copy: unknown id " .. id)
      return ctx.done()
    end
    local pin = store.list[index]
    if pin.kind == "text" then
      if noctalia.copyToClipboard(pin.text, "text/plain") then
        return ctx.done()
      end
      return copyFailed(ctx)
    end
    copyImage(ctx, pin)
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
local function dispatch(action, id, arg)
  local cmd, reason = pins.parseCommand(action, id, arg)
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
  elseif cmd.action == "move" then
    queue:push(moveJob(cmd))
  elseif cmd.action == "restore" then
    queue:push(restoreJob(cmd.id))
  elseif cmd.action == "copy" then
    queue:push(copyJob(cmd.id))
  end
end

-- Last accepted seq per writer; a command already stored is never replayed.
local _, lastBySrc = pins.acceptSeq({}, noctalia.state.get(CMD_KEY))

noctalia.state.watch(CMD_KEY, function(cmd)
  local accepted, seen = pins.acceptSeq(lastBySrc, cmd)
  lastBySrc = seen
  if accepted then
    dispatch(cmd.action, cmd.id, cmd.arg)
  end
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
  dispatch(event, pins.splitPayload(payload))
end

-- The Undo button of the delete notification.
function onPinboardNotifyAction(actionId, context)
  if actionId == UNDO_ACTION then
    dispatch("restore", context)
  end
end
