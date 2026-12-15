--!nonstrict
-- Durable store of the pin list under the plugin data dir. Memory (`list`) is
-- replaced only after a successful save, so memory and pins.json agree.
-- `order` is the same list plus the pins deleted in this session, each in the
-- slot it had, so an Undo puts a pin back between the pins it sat between;
-- only `list` is ever saved, published or counted.
-- The text of a Fissato is reached only through readText, findText and
-- restorePin, which answer in a callback: nothing outside may expect a text in
-- a pin of the list.
-- deps: nc (host fs + json), pins (pure model), dir, nowMs(), log(msg),
--       notify(key, subst, isError), later(fn) (fn in a fresh host callback).
local M = {}
M.__index = M

function M.new(deps)
  return setmetatable({
    deps = deps,
    dir = deps.dir,
    list = {},
    order = {}, -- list plus the deleted pins of `trashed`, in their slots
    trashIds = {}, -- ids staged in trash/ (live in memory only)
    trashed = {}, -- id -> { pin } of deletes that can still be restored
    dirty = false, -- memory holds something pins.json does not
    skipOrphans = false, -- a damaged load: orphan removal waits for a clean one
    pendingBackup = nil, -- { name, bytes } of a backup copy that failed to write
    blocked = false, -- pins.json could not be read: never overwrite it
    loaded = false, -- the startup job completed: until then saves are refused
  }, M)
end

function M:path(rel)
  return self.dir .. "/" .. rel
end

function M:fail(key)
  self.deps.notify(key, nil, true)
end

-- tmp + rename; the tmp file never survives a failure.
function M:writeAtomic(rel, bytes)
  local nc = self.deps.nc
  local tmp = self:path(rel .. ".tmp")
  local ok, err = nc.writeFile(tmp, bytes)
  if not ok then
    self.deps.log("write failed: " .. tostring(err))
    return false
  end
  ok, err = nc.renameFile(tmp, self:path(rel))
  if not ok then
    self.deps.log("rename failed: " .. tostring(err))
    nc.removeFile(tmp)
    return false
  end
  return true
end

-- A backup copy that failed at load is retried before every save.
function M:flushBackup()
  local backup = self.pendingBackup
  if backup == nil then
    return true
  end
  local ok = self.deps.nc.writeFile(self:path(backup.name), backup.bytes)
  if ok then
    self.pendingBackup = nil
  end
  return ok
end

-- Saves are refused until a load has completed: an unfinished load leaves the
-- list empty, and writing it would replace the real pins.json.
function M:save(list)
  if not self.loaded then
    return false
  end
  return self:write(list)
end

-- The save without the loaded gate, for the startup job itself.
function M:write(list)
  if self.blocked or not self:flushBackup() then
    return false
  end
  local bytes = self.deps.nc.json.encode(self.deps.pins.encode(list))
  return bytes ~= nil and self:writeAtomic("pins.json", bytes)
end

function M:commit(list)
  if not self:save(list) then
    self:fail("notify.save_failed")
    return false
  end
  self.list = list
  self.order = self.deps.pins.mergeOrder(self.order, list, self.trashed)
  self.dirty = false
  return true
end

function M:ensureDirs()
  local nc = self.deps.nc
  for _, rel in ipairs({ "", "images", "trash" }) do
    local ok, err = nc.mkdirAll(rel == "" and self.dir or self:path(rel))
    if not ok then
      self.deps.log("mkdir failed: " .. tostring(err))
      return false
    end
  end
  return true
end

function M:removeAll(rel, names)
  for _, name in ipairs(names) do
    local ok, err = self.deps.nc.removeFile(self:path(rel .. "/" .. name))
    if not ok then
      self.deps.log("cleanup failed: " .. tostring(err))
    end
  end
end

-- Moves staged images of still-listed pins back before the purge. A restore
-- that fails is protected: the pin counts as present and its staged file is
-- not purged. Returns the images listing (a new table) with the restored names.
function M:restoreStaged(list, trash, images, protected)
  local nc = self.deps.nc
  local out = {}
  for _, name in ipairs(images or {}) do
    table.insert(out, name)
  end
  for _, name in ipairs(self.deps.pins.restorable(list, trash)) do
    local ok, err = nc.renameFile(self:path("trash/" .. name), self:path("images/" .. name))
    if not ok then
      self.deps.log("restore failed: " .. tostring(err))
      protected[name] = true
    end
    table.insert(out, name)
  end
  return images ~= nil and out or nil
end

-- Last step of the startup job: reconcile with the disk and clean up. Image
-- files and trash entries are only deleted when the listing that justifies it
-- succeeded.
function M:startup(list)
  local nc, pins = self.deps.nc, self.deps.pins
  local images = nc.listDir(self:path("images"))
  local trash = nc.listDir(self:path("trash"))
  local protected = {}
  if trash ~= nil then
    images = self:restoreStaged(list, trash, images, protected)
  end
  local changed = false
  if images ~= nil then
    local removed
    list, removed = pins.reconcile(list, images)
    changed = removed > 0
    if not self.skipOrphans then
      self:removeAll("images", pins.orphans(list, images))
    end
  else
    self.deps.log("images listing failed: skipping reconcile and orphan removal")
  end
  if trash ~= nil then
    local purge = {}
    for _, name in ipairs(trash) do
      -- a damaged load may have lost pins: their staged images stay
      -- note-<id>.json belongs to the NoteCard store, which purges its own
      local keep = protected[name] or name:sub(1, 5) == "note-" or (self.skipOrphans and not name:match("%.json$"))
      if not keep then
        table.insert(purge, name)
      end
    end
    self:removeAll("trash", purge)
  end
  self.trashIds = {}
  self.trashed = {}
  if (changed or self.dirty) and self.pendingBackup == nil then
    if self:write(list) then
      self.dirty = false
    else
      self.dirty = true
      self:fail("notify.save_failed")
    end
  elseif changed then
    self.dirty = true
  end
  self.list = list
  self.order = list
  self.loaded = true
end

-- A damaged pins.json is never renamed away: its bytes are copied to
-- pins.json.corrupt-<ms> and pins.json stays until a save replaces it. While
-- the copy cannot be written, saves are held back (pendingBackup).
function M:quarantine(contents, valid, partial)
  self.skipOrphans = true
  self:fail("notify.store_corrupt")
  local name = "pins.json.corrupt-" .. string.format("%d", self.deps.nowMs())
  if not self.deps.nc.writeFile(self:path(name), contents) then
    self.pendingBackup = { name = name, bytes = contents }
    self.dirty = true
  elseif partial and not self:write(valid) then
    self.dirty = true
  end
  return valid
end

-- Delete with pins.json as the commit point: stage trash/<id>.json (and the
-- image), save the list without the pin, then swap memory. Returns "deleted",
-- "missing" or "failed"; a failed attempt rolls back in reverse order.
function M:deletePin(id)
  local pins = self.deps.pins
  local index = pins.indexOf(self.list, id)
  if index == nil then
    return "missing"
  end
  local pin = self.list[index]
  local wasReserved = self.trashIds[id] == true
  self.trashIds[id] = true
  local staged = self:stage(pin)
  local rest = pins.remove(self.list, id)
  if staged ~= nil and self:save(rest) then
    self.list = rest
    self.dirty = false
    self.trashed[id] = { pin = pin }
    self.order = pins.mergeOrder(self.order, rest, self.trashed)
    return "deleted"
  end
  self:rollback(pin, staged, wasReserved)
  return "failed"
end

-- cb(text) in a later callback, or cb(nil) when it cannot be read. Returns
-- false, and never calls cb, when the read could not start.
function M:readText(pin, cb)
  self.deps.later(function()
    cb(pin.text)
  end)
  return true
end

-- cb(index) of the text pin that holds exactly `text`, cb(nil) without one.
function M:findText(ctx, text, cb)
  self.deps.later(ctx.guard(function()
    cb(self.deps.pins.findText(self.list, text))
  end))
end

-- Undo of a delete from this session. cb("restored", "duplicate", "missing" or
-- "failed").
function M:restorePin(ctx, id, cb)
  self.deps.later(ctx.guard(function()
    cb(self:restoreNow(id))
  end))
end

-- The image goes back before the save, so the list never shows a pin whose
-- file is absent.
function M:restoreNow(id)
  local pins = self.deps.pins
  local entry = self.trashed[id]
  if entry == nil then
    return "missing"
  end
  local pin = entry.pin
  local base = pin.kind == "image" and pin.file:match("[^/]+$") or nil
  if self:alreadyPinned(pin) then
    self.order = (pins.remove(self.order, id))
    self:discardTrashed(id, base)
    return "duplicate"
  end
  if base ~= nil and not self:imageBack(pin, base) then
    return self:restoreFailed()
  end
  local list = pins.insertAt(self.list, pin, pins.slotOf(self.order, self.trashed, id) or 1)
  if not self:save(list) then
    self:rollbackRestore(pin, base)
    return self:restoreFailed()
  end
  self.list = list
  self.dirty = false
  self:discardTrashed(id, nil)
  return "restored"
end

-- The image is in images/ again: a retry after a failed rollback finds it there.
function M:imageBack(pin, base)
  local nc = self.deps.nc
  if nc.fileExists(self:path(pin.file)) then
    return true
  end
  local ok, err = nc.renameFile(self:path("trash/" .. base), self:path(pin.file))
  if not ok then
    self.deps.log("restore rename failed: " .. tostring(err))
  end
  return ok
end

-- A save that failed after the image moved back: put it into trash/ again, so
-- the record stays valid. If that fails too, the next startup removes the orphan.
function M:rollbackRestore(pin, base)
  if base == nil then
    return
  end
  local ok, err = self.deps.nc.renameFile(self:path(pin.file), self:path("trash/" .. base))
  if not ok then
    self.deps.log("restore rollback failed for " .. pin.id .. ": " .. tostring(err))
  end
end

function M:restoreFailed()
  self:fail("notify.restore_failed")
  return "failed"
end

-- The same text or image sha is pinned again meanwhile.
function M:alreadyPinned(pin)
  local pins = self.deps.pins
  if pin.kind == "image" then
    return pins.findSha(self.list, pin.sha256) ~= nil
  end
  return pins.findText(self.list, pin.text) ~= nil
end

-- Drops the staged json (and image, unless it went back) and the records of a
-- delete that is settled; removal is best effort.
function M:discardTrashed(id, imageBase)
  local nc = self.deps.nc
  nc.removeFile(self:path("trash/" .. id .. ".json"))
  if imageBase ~= nil then
    nc.removeFile(self:path("trash/" .. imageBase))
  end
  self.trashed[id] = nil
  self.trashIds[id] = nil
end

-- Steps 1 and 2 of a delete. Returns { json = true, image = bool } or nil.
function M:stage(pin)
  local nc = self.deps.nc
  local jsonPath = self:path("trash/" .. pin.id .. ".json")
  if not nc.writeFile(jsonPath, nc.json.encode(pin)) then
    return nil
  end
  if pin.kind == "image" then
    local base = pin.file:match("[^/]+$")
    local ok = nc.renameFile(self:path(pin.file), self:path("trash/" .. base))
    if not ok then
      nc.removeFile(jsonPath)
      return nil
    end
    return { image = base }
  end
  return {}
end

-- wasReserved: the id was already staged by an earlier failed delete, whose
-- image may still sit in trash/; a rollback that moved nothing keeps that.
function M:rollback(pin, staged, wasReserved)
  local nc = self.deps.nc
  self.deps.notify("notify.delete_failed", nil, true)
  if staged ~= nil and staged.image ~= nil then
    local ok = nc.renameFile(self:path("trash/" .. staged.image), self:path(pin.file))
    if not ok then
      -- the id stays reserved; the next start restores the image
      self.deps.log("rollback failed for " .. pin.id)
      return
    end
  end
  if staged ~= nil then
    nc.removeFile(self:path("trash/" .. pin.id .. ".json"))
  end
  if staged ~= nil or not wasReserved then
    self.trashIds[pin.id] = nil
  end
end

function M:decodeStore(contents)
  local data = self.deps.nc.json.decode(contents)
  local list, invalid = self.deps.pins.decode(data)
  if list ~= nil and invalid == 0 then
    return list
  end
  return self:quarantine(contents, list or {}, list ~= nil)
end

function M:unreadable(cb, why)
  self.deps.log("pins.json unreadable: " .. tostring(why))
  self.blocked = true
  self:fail("notify.store_unreadable")
  cb()
end

-- Startup job; every async callback goes through ctx.guard. cb() when done.
function M:load(ctx, cb)
  if not self:ensureDirs() then
    return self:unreadable(cb, "data dir")
  end
  local nc = self.deps.nc
  local file = self:path("pins.json")
  local function onRead(contents, err)
    if contents == nil then
      return self:unreadable(cb, err)
    end
    self:startup(self:decodeStore(contents))
    cb()
  end
  if not nc.fileExists(file) then
    self:startup({})
    return cb()
  end
  if not nc.readFileAsync(file, ctx.guard(onRead)) then
    self:unreadable(cb, "readFileAsync refused")
  end
end

return M
