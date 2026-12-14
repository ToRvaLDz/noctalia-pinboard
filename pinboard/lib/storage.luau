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

return M
