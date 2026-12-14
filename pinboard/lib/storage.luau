--!nonstrict
-- Durable store of the pin list under the plugin data dir. Memory (`list`) is
-- replaced only after a successful save, so memory and pins.json agree.
-- deps: nc (host fs + json), pins (pure model), dir, nowMs(), log(msg),
--       notify(key, subst, isError).
local M = {}
M.__index = M

function M.new(deps)
  return setmetatable({
    deps = deps,
    dir = deps.dir,
    list = {},
    trashIds = {}, -- ids staged in trash/ (live in memory only)
    dirty = false, -- memory holds something pins.json does not
    skipOrphans = false, -- a damaged load: orphan removal waits for a clean one
    pendingBackup = nil, -- { name, bytes } of a backup copy that failed to write
    blocked = false, -- pins.json could not be read: never overwrite it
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

function M:save(list)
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

-- Last step of the startup job: reconcile with the disk and clean up. Image
-- files and trash entries are only deleted when the listing that justifies it
-- succeeded.
function M:startup(list)
  local nc, pins = self.deps.nc, self.deps.pins
  local images = nc.listDir(self:path("images"))
  local trash = nc.listDir(self:path("trash"))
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
    self:removeAll("trash", trash)
  end
  self.trashIds = {}
  if (changed or self.dirty) and self.pendingBackup == nil then
    if self:save(list) then
      self.dirty = false
    else
      self.dirty = true
      self:fail("notify.save_failed")
    end
  elseif changed then
    self.dirty = true
  end
  self.list = list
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
  elseif partial and not self:save(valid) then
    self.dirty = true
  end
  return valid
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
  self:fail("notify.store_corrupt")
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
