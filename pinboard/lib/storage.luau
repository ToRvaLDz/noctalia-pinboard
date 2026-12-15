--!nonstrict
-- Durable store of the Fissati under the plugin data dir:
--   pins.json         the index, version 2: one record per pin, top first
--   texts/<id>.txt    the exact bytes of a text, never changed once written
--   images/<id>.<ext> an image
--   trash/<name>      the file of a deleted pin, kept for the Undo
--   pins.json.v1      the version 1 store as it was, until a later start has
--                     compared the texts taken from it (see checkLegacy)
-- The atomic replace of pins.json is the commit point of every change: a create
-- writes its file before it, a delete moves its file to trash/ before it. So a
-- file in texts/ that the index does not list is always a text the user asked
-- to save: it is adopted, never deleted.
--
-- Memory (`list`) is replaced only after a successful save, so memory and
-- pins.json agree. A text is never held in memory: readText, findText and
-- restorePin answer in a callback. `order` is the list plus the pins deleted in
-- this session, each in the slot it had, so an Undo puts a pin back between the
-- pins it sat between; only `list` is ever saved, published or counted.
-- deps: nc (host fs + json), pins (pure model), clip (acceptText), summary(text)
--       (view.summaryPreview), dir, nowMs(), log(msg), notify(key, subst,
--       isError), later(fn) (fn in a fresh host callback).
local M = {}
M.__index = M

local INDEX = "pins.json"
local LEGACY_COPY = "pins.json.v1"
-- Only a version 1 store holds texts, and the only one there is has 2 KB. A
-- larger file is decoded only when its end says version 2 (the host writes the
-- keys sorted, so the version is last): one JSON decode of a large text would
-- use up the CPU budget.
local MAX_LEGACY_BYTES = 65536
local INDEX_TAIL = '"version":2}'
-- Texts written per callback by the migration.
local MIGRATE_SLICE = 50
local REFUSED = "readFileAsync refused"

function M.new(deps)
  return setmetatable({
    deps = deps,
    dir = deps.dir,
    list = {},
    order = {}, -- list plus the deleted pins of `trashed`, in their slots
    trashIds = {}, -- ids staged in trash/ (live in memory only)
    trashed = {}, -- id -> { pin } of deletes that can still be restored
    dirty = false, -- memory holds something pins.json does not
    skipOrphans = false, -- the index was damaged or missing: nothing is purged
    pendingBackups = {}, -- { name, bytes } of the backup copies that failed to write
    blocked = false, -- pins.json could not be read: never overwrite it
    loaded = false, -- a load completed: until then saves are refused
  }, M)
end

function M:path(rel)
  return self.dir .. "/" .. rel
end

function M:fail(key)
  self.deps.notify(key, nil, true)
end

-- Writing ------------------------------------------------------------------

-- tmp + rename; the tmp file never survives a failure.
function M:writeAtomic(rel, bytes)
  local nc = self.deps.nc
  local tmp = self:path(rel .. ".tmp")
  local ok, err = nc.writeFile(tmp, bytes)
  if not ok then
    self.deps.log("write failed: " .. tostring(err))
    nc.removeFile(tmp)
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
function M:flushBackups()
  local left = {}
  for _, backup in ipairs(self.pendingBackups) do
    if not self:writeAtomic(backup.name, backup.bytes) then
      table.insert(left, backup)
    end
  end
  self.pendingBackups = left
  return #left == 0
end

function M:backup(name, bytes)
  local all = table.clone(self.pendingBackups)
  table.insert(all, { name = name, bytes = bytes })
  self.pendingBackups = all
  return self:flushBackups()
end

-- Saves are refused until a load has completed: an unfinished load leaves the
-- list empty, and writing it would replace the real pins.json.
function M:canSave()
  return self.loaded and not self.blocked
end

function M:save(list)
  return self:canSave() and self:write(list)
end

-- The save without the loaded gate, for the load itself.
function M:write(list)
  if self.blocked or not self:flushBackups() then
    return false
  end
  local bytes = self.deps.nc.json.encode(self.deps.pins.encode(list))
  return bytes ~= nil and self:writeAtomic(INDEX, bytes)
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

-- A new text on top: its file, then the index. preview is its summary, as
-- findText gave it. When the index cannot be saved the file goes away again; if
-- that fails too the next load adopts the text.
function M:addText(id, text, preview)
  if not self:canSave() then
    self:fail("notify.save_failed")
    return false
  end
  local pins = self.deps.pins
  local pin = pins.textRecord(id, math.floor(self.deps.nowMs()), text, preview)
  local file = pins.payload(pin)
  if not self:writeAtomic(file.rel, text) then
    self:fail("notify.save_failed")
    return false
  end
  if self:commit(pins.prepend(self.list, pin)) then
    return true
  end
  self:removeLogged(file.rel)
  return false
end

function M:removeLogged(rel)
  local ok, err = self.deps.nc.removeFile(self:path(rel))
  if not ok then
    self.deps.log("cleanup failed for " .. rel .. ": " .. tostring(err))
  end
  return ok
end

function M:move(from, to, what)
  local ok, err = self.deps.nc.renameFile(self:path(from), self:path(to))
  if not ok then
    self.deps.log(what .. " failed for " .. from .. ": " .. tostring(err))
  end
  return ok
end

-- Reading a text -------------------------------------------------------------

-- cb(bytes) or cb(nil) when the file cannot be read. Returns false, and never
-- calls cb, when the host refused the read (4 are pending already).
function M:readText(pin, cb)
  local file = self.deps.pins.payload(pin)
  return self.deps.nc.readFileAsync(self:path(file.rel), function(contents)
    cb(contents)
  end)
end

-- cb(contents) or cb(nil, why), for a job: a refused read answers too.
function M:read(ctx, rel, cb)
  if not self.deps.nc.readFileAsync(self:path(rel), ctx.guard(cb)) then
    self.deps.later(ctx.guard(function()
      cb(nil, REFUSED)
    end))
  end
end

-- cb(index, preview): where the list holds exactly `text` (nil when it does
-- not), and the summary of `text`.
function M:findText(ctx, text, cb)
  local preview = self.deps.summary(text)
  self:matchText(ctx, text, preview, function(index)
    cb(index, preview)
  end)
end

-- Compares `text` with the file of every pin of its size and summary, one per
-- callback. A file that cannot be read is not the same text.
function M:matchText(ctx, text, preview, cb)
  local pins = self.deps.pins
  local candidates = pins.candidates(self.list, #text, preview)
  local function try(at)
    local pin = candidates[at]
    if pin == nil then
      return cb(nil)
    end
    self:read(ctx, pins.payload(pin).rel, function(contents)
      if contents == text then
        return cb(pins.indexOf(self.list, pin.id))
      end
      try(at + 1)
    end)
  end
  try(1)
end

-- Delete and Undo ------------------------------------------------------------

-- Delete with pins.json as the commit point: move the file to trash/, save the
-- list without the pin, then swap memory. Returns "deleted", "missing" or
-- "failed"; a failed attempt rolls back.
function M:deletePin(id)
  local pins = self.deps.pins
  local index = pins.indexOf(self.list, id)
  if index == nil then
    return "missing"
  end
  local pin = self.list[index]
  local file = pins.payload(pin)
  local wasReserved = self.trashIds[id] == true
  self.trashIds[id] = true
  local staged = self:move(file.rel, file.staged, "delete")
  local rest = pins.remove(self.list, id)
  if staged and self:save(rest) then
    self.list = rest
    self.dirty = false
    self.trashed[id] = { pin = pin }
    self.order = pins.mergeOrder(self.order, rest, self.trashed)
    return "deleted"
  end
  self:rollback(pin, file, staged, wasReserved)
  return "failed"
end

-- wasReserved: the id was already staged by an earlier failed delete, whose
-- file may still sit in trash/; a rollback that moved nothing keeps that. When
-- the file cannot go back the id stays reserved and the next load moves it.
function M:rollback(pin, file, staged, wasReserved)
  self:fail("notify.delete_failed")
  if staged and not self:move(file.staged, file.rel, "delete rollback") then
    return
  end
  if staged or not wasReserved then
    self.trashIds[pin.id] = nil
  end
end

-- Undo of a delete from this session. cb("restored", "duplicate", "missing" or
-- "failed").
function M:restorePin(ctx, id, cb)
  local entry = self.trashed[id]
  if entry == nil then
    return cb("missing")
  end
  self:findCopy(ctx, entry.pin, function(index)
    self.deps.later(ctx.guard(function()
      if index ~= nil then
        self:discard(entry.pin)
        return cb("duplicate")
      end
      cb(self:putBack(entry.pin))
    end))
  end)
end

-- cb(index) of a pin with the same content as the deleted one, pinned again
-- meanwhile. The deleted text is read only when some pin could be equal.
function M:findCopy(ctx, pin, cb)
  local pins = self.deps.pins
  if pin.kind == "image" then
    return cb(pins.findSha(self.list, pin.sha256))
  elseif #pins.candidates(self.list, pin.size, pin.preview) == 0 then
    return cb(nil)
  end
  local file = pins.payload(pin)
  local staged = self.deps.nc.fileExists(self:path(file.staged))
  self:read(ctx, staged and file.staged or file.rel, function(text)
    if text == nil then
      return cb(nil)
    end
    self:matchText(ctx, text, pin.preview, cb)
  end)
end

-- The file goes back before the save, so the index never lists a pin whose file
-- is absent.
function M:putBack(pin)
  local pins, id = self.deps.pins, pin.id
  local file = pins.payload(pin)
  -- a retry after a failed rollback finds the file in its place already
  local inPlace = self.deps.nc.fileExists(self:path(file.rel)) or self:move(file.staged, file.rel, "restore")
  if not inPlace then
    self:fail("notify.restore_failed")
    return "failed"
  end
  local list = pins.insertAt(self.list, pin, pins.slotOf(self.order, self.trashed, id) or 1)
  if not self:save(list) then
    self:move(file.rel, file.staged, "restore rollback")
    self:fail("notify.restore_failed")
    return "failed"
  end
  self.list = list
  self.dirty = false
  self.trashed[id] = nil
  self.trashIds[id] = nil
  return "restored"
end

-- Forgets a deleted pin whose content is pinned again; removal is best effort.
function M:discard(pin)
  self.order = (self.deps.pins.remove(self.order, pin.id))
  self:removeLogged(self.deps.pins.payload(pin).staged)
  self.trashed[pin.id] = nil
  self.trashIds[pin.id] = nil
end

-- Load -------------------------------------------------------------------------
-- The stages run in this order, each in a callback of its own, and each can be
-- repeated after a crash at any point:
--   openIndex     read and decode pins.json; a version 1 store is migrated
--   listFolders   list the folders, undo the deletes that never committed
--   checkLegacy   compare the listed texts with pins.json.v1, once it exists
--   adoptOrphans  take in the texts the index does not list
--   settle        drop the pins whose file is nowhere, clean up, save
-- `s` is the state of one load: ctx, cb, purge, list (the pins so far), names
-- (folder -> set of file names, nil when it could not be listed), changed (the
-- index must be saved), keepIndex (leave pins.json as it is), holdTexts (no
-- text may be dropped) and held (file name -> true: a listed pin whose file is
-- not in its place now but is safe in trash/ or in pins.json.v1).

-- The load at start. cb() when done, also when the store ends up blocked.
function M:load(ctx, cb)
  self.trashed, self.order = {}, {}
  self:begin({ ctx = ctx, cb = cb, purge = true })
end

-- The load after an interrupted job: the disk is the truth, what memory says is
-- not. The deletes that can still be undone are kept, so trash/ is not purged.
function M:reload(ctx, cb)
  self:begin({ ctx = ctx, cb = cb, purge = false })
end

function M:begin(s)
  self.loaded, self.blocked, self.dirty, self.skipOrphans = false, false, false, false
  self.pendingBackups = {}
  s.list, s.held, s.changed = {}, {}, false
  if not self:ensureDirs() then
    return self:unreadable(s, "data dir")
  end
  if not self.deps.nc.fileExists(self:path(INDEX)) then
    self.skipOrphans = true
    return self:next(s, self.listFolders)
  end
  self:read(s.ctx, INDEX, function(contents, err)
    if contents == nil then
      return self:unreadable(s, err)
    end
    self:openIndex(s, contents)
  end)
end

-- Runs one stage in a fresh callback of the load job.
function M:next(s, stage)
  self.deps.later(s.ctx.guard(function()
    stage(self, s)
  end))
end

function M:ensureDirs()
  local nc, pins = self.deps.nc, self.deps.pins
  for _, rel in ipairs({ "", pins.IMAGES_DIR, pins.TEXTS_DIR, pins.TRASH_DIR }) do
    local ok, err = nc.mkdirAll(rel == "" and self.dir or self:path(rel))
    if not ok then
      self.deps.log("mkdir failed: " .. tostring(err))
      return false
    end
  end
  return true
end

-- Nothing is read, written or shown any more until the next start.
function M:block()
  self.blocked, self.loaded = true, false
  self.list, self.order, self.trashed = {}, {}, {}
end

function M:unreadable(s, why)
  self.deps.log("pins.json unreadable: " .. tostring(why))
  self:block()
  self:fail("notify.store_unreadable")
  s.cb()
end

function M:openIndex(s, contents)
  if #contents > MAX_LEGACY_BYTES and contents:sub(-#INDEX_TAIL) ~= INDEX_TAIL then
    return self:unreadable(s, "too large and not version 2")
  end
  local pins = self.deps.pins
  -- the error of a decode can quote a text, so it is dropped, not logged
  local data = self.deps.nc.json.decode(contents)
  local legacy = type(data) == "table" and data.version == pins.LEGACY_VERSION
  local list, invalid
  if legacy then
    list, invalid = pins.decodeLegacy(data)
  else
    list, invalid = pins.decode(data)
  end
  if list == nil or invalid > 0 then
    self:quarantine(contents)
    s.changed, s.keepIndex = list ~= nil, list == nil
  end
  if legacy and list ~= nil then
    s.legacy, s.original = list, contents
    return self:next(s, self.migrateSlice)
  end
  s.list = list or {}
  self:next(s, self.listFolders)
end

-- A damaged pins.json is never renamed away: its bytes are copied to
-- pins.json.corrupt-<ms> and pins.json stays until a save replaces it. While
-- the copy cannot be written, saves are held back (pendingBackups).
function M:quarantine(contents)
  self.skipOrphans = true
  self:fail("notify.store_corrupt")
  self:backup(INDEX .. ".corrupt-" .. string.format("%d", self.deps.nowMs()), contents)
end

-- Version 1 to 2: write every text, keep the original bytes as pins.json.v1,
-- then replace pins.json. Until that last rename pins.json is the version 1
-- store, and the next start does all of it again over the same files.
function M:migrateSlice(s)
  for i = #s.list + 1, math.min(#s.list + MIGRATE_SLICE, #s.legacy) do
    local old = s.legacy[i]
    s.list[i] = old.kind == "text" and self:migrateText(s, old) or old
  end
  self:next(s, #s.list < #s.legacy and self.migrateSlice or self.commitMigration)
end

function M:migrateText(s, old)
  local pins = self.deps.pins
  local pin = pins.textRecord(old.id, old.created, old.text, self.deps.summary(old.text))
  if not self:writeAtomic(pins.payload(pin).rel, old.text) then
    s.holdTexts = true
  end
  return pin
end

-- After a failed write pins.json stays at version 1. The list in memory can be
-- saved by a later change, but only behind a pins.json.v1, which holds the
-- texts that have no file.
function M:commitMigration(s)
  local copied = self:backup(LEGACY_COPY, s.original)
  if s.holdTexts or not copied or not self:write(s.list) then
    s.keepIndex, s.holdTexts = true, true
    self.dirty = true
    self:fail("notify.save_failed")
  end
  s.changed = false
  self:next(s, self.listFolders)
end

-- The names in a folder as a set, or nil when it cannot be listed.
function M:listSet(rel)
  local names, err = self.deps.nc.listDir(self:path(rel))
  if names == nil then
    self.deps.log("listing of " .. rel .. "/ failed: " .. tostring(err))
    return nil
  end
  local set = {}
  for _, name in ipairs(names) do
    set[name] = true
  end
  return set
end

-- A listed pin whose file is in trash/ is a delete that never reached its
-- commit point: the file goes back.
function M:listFolders(s)
  local nc, pins = self.deps.nc, self.deps.pins
  local names = {}
  for _, dir in ipairs({ pins.TEXTS_DIR, pins.IMAGES_DIR, pins.TRASH_DIR }) do
    names[dir] = self:listSet(dir)
  end
  s.names = names
  for _, pin in ipairs(s.list) do
    local file = pins.payload(pin)
    if names.trash ~= nil and names.trash[file.name] then
      if nc.fileExists(self:path(file.rel)) then
        if self:removeLogged(file.staged) then
          names.trash[file.name] = nil
        end
      elseif self:move(file.staged, file.rel, "restore") then
        names.trash[file.name] = nil
        if names[file.dir] ~= nil then
          names[file.dir][file.name] = true
        end
      else
        s.held[file.name] = true
      end
    end
  end
  self:next(s, self.checkLegacy)
end

-- pins.json.v1 goes away at the first load that finds every listed text equal
-- to the one it holds. A text file never changes, so a difference is damage and
-- the original is written again. Only pins of the index are looked at: the text
-- of a Fissato deleted since the migration does not come back.
function M:checkLegacy(s)
  if s.original ~= nil or not self.deps.nc.fileExists(self:path(LEGACY_COPY)) then
    return self:adoptOrphans(s)
  end
  self:read(s.ctx, LEGACY_COPY, function(contents)
    local list = nil
    if contents ~= nil and #contents <= MAX_LEGACY_BYTES then
      list = self.deps.pins.decodeLegacy((self.deps.nc.json.decode(contents)))
    end
    if list == nil then
      self.deps.log("pins.json.v1 cannot be read: it is kept, and no text is dropped")
      s.holdTexts = true
      return self:next(s, self.adoptOrphans)
    end
    s.originals = {}
    for _, old in ipairs(list) do
      s.originals[old.id] = old.text
    end
    self:checkText(s, 1, true)
  end)
end

-- same: every text so far was equal.
function M:checkText(s, at, same)
  local pin = s.list[at]
  if pin == nil then
    if same and not self.skipOrphans then
      self:removeLogged(LEGACY_COPY)
    end
    s.originals = nil
    return self:next(s, self.adoptOrphans)
  end
  local original = s.originals[pin.id]
  local file = self.deps.pins.payload(pin)
  if pin.kind ~= "text" or original == nil then
    return self:checkText(s, at + 1, same)
  elseif s.held[file.name] then
    return self:checkText(s, at + 1, false)
  end
  self:read(s.ctx, file.rel, function(contents, err)
    if contents ~= original then
      self:repairText(s, file, original, err)
    end
    self:checkText(s, at + 1, same and contents == original)
  end)
end

function M:repairText(s, file, original, err)
  if err == REFUSED or not self:writeAtomic(file.rel, original) then
    s.held[file.name] = true
    return
  end
  self.deps.log("text " .. file.name .. " was damaged or missing: written again from pins.json.v1")
  if s.names.texts ~= nil then
    s.names.texts[file.name] = true
  end
end

-- The texts no index lists go on top, newest first, one read per callback.
function M:adoptOrphans(s)
  local names = s.names.texts
  self:putBackRemembered(s)
  if names == nil then
    return self:next(s, self.settle)
  end
  s.orphans = self.deps.pins.orphanTexts(s.list, self:sorted(names))
  s.adopted = {}
  self:adoptNext(s, 1)
end

-- A file back in its place whose pin is still remembered as deleted is an Undo
-- that was interrupted before the index: the pin returns to its old slot.
function M:putBackRemembered(s)
  local pins = self.deps.pins
  local hidden = table.clone(self.trashed)
  for id, entry in pairs(self.trashed) do
    local file = pins.payload(entry.pin)
    local there = s.names[file.dir]
    if there ~= nil and there[file.name] and pins.indexOf(s.list, id) == nil then
      local order = pins.mergeOrder(self.order, s.list, hidden)
      s.list = pins.insertAt(s.list, entry.pin, pins.slotOf(order, hidden, id) or 1)
      s.changed = true
      hidden[id] = nil
    end
  end
end

-- The check and the summary of a 1 MiB text do not share a callback.
function M:adoptNext(s, at)
  local id, pins = s.orphans[at], self.deps.pins
  if id == nil then
    s.list = table.move(s.list, 1, #s.list, #s.adopted + 1, s.adopted)
    return self:next(s, self.settle)
  end
  self:read(s.ctx, pins.payload({ id = id, kind = "text" }).rel, function(text, err)
    local verdict = text == nil and tostring(err) or self.deps.clip.acceptText(text)
    if verdict ~= "ok" then
      self.deps.log("text " .. id .. " is not in the index and stays on disk: " .. verdict)
      return self:adoptNext(s, at + 1)
    end
    self:next(s, function()
      table.insert(s.adopted, pins.textRecord(id, pins.createdOf(id), text, self.deps.summary(text)))
      s.changed = true
      self.deps.log("text " .. id .. " was not in the index: adopted")
      self:adoptNext(s, at + 1)
    end)
  end)
end

function M:settle(s)
  local lost = self:dropLost(s)
  self:cleanUp(s)
  if s.changed and (s.keepIndex or #self.pendingBackups > 0) then
    self.dirty = true
  elseif s.changed and not self:write(s.list) then
    self.dirty = true
    self:fail("notify.save_failed")
  end
  self:swapMemory(s)
  if lost then
    self:fail("notify.texts_missing")
  end
  self:next(s, function()
    s.cb()
  end)
end

-- Drops the pins whose file is neither in its folder nor in trash/. Both
-- listings must say so, and a look at the file itself. Returns true when a text
-- went.
function M:dropLost(s)
  local nc, pins = self.deps.nc, self.deps.pins
  local kept, lost = {}, false
  for _, pin in ipairs(s.list) do
    local file = pins.payload(pin)
    local there = s.names[file.dir]
    local safe = there == nil or there[file.name] or s.held[file.name] or s.names.trash == nil
    safe = safe or (pin.kind == "text" and s.holdTexts)
    if safe or nc.fileExists(self:path(file.rel)) or nc.fileExists(self:path(file.staged)) then
      table.insert(kept, pin)
    else
      self.deps.log("pin " .. pin.id .. " dropped: its file is gone")
      s.changed = true
      lost = lost or pin.kind == "text"
    end
  end
  s.list = kept
  return lost
end

function M:sorted(set)
  local names = {}
  for name in pairs(set) do
    table.insert(names, name)
  end
  table.sort(names)
  return names
end

-- Images without a pin and trash/ go only when the index was read cleanly: a
-- damaged one may have lost their pins. note-<id>.json belongs to the NoteCard
-- store, which purges its own.
function M:cleanUp(s)
  local pins, names = self.deps.pins, s.names
  if names.images ~= nil and not self.skipOrphans then
    for _, name in ipairs(pins.orphans(s.list, self:sorted(names.images))) do
      self:removeLogged(pins.IMAGES_DIR .. "/" .. name)
    end
  end
  for _, name in ipairs(self:sorted(names.texts or {})) do
    if pins.isStaleTextTmp(name) then
      self:removeLogged(pins.TEXTS_DIR .. "/" .. name)
    end
  end
  for _, rel in ipairs({ INDEX .. ".tmp", LEGACY_COPY .. ".tmp" }) do
    if self.deps.nc.fileExists(self:path(rel)) then
      self:removeLogged(rel)
    end
  end
  if s.purge and names.trash ~= nil and not self.skipOrphans then
    for _, name in ipairs(self:sorted(names.trash)) do
      if not s.held[name] and name:sub(1, 5) ~= "note-" then
        self:removeLogged(pins.TRASH_DIR .. "/" .. name)
      end
    end
  end
end

-- Replaces memory with what the load found. Of the deletes remembered, the ones
-- whose file is still in trash/ and that no index lists can still be undone.
function M:swapMemory(s)
  local pins = self.deps.pins
  local trashed, ids = {}, {}
  for id, entry in pairs(self.trashed) do
    local staged = s.names.trash == nil or s.names.trash[pins.payload(entry.pin).name]
    if staged and pins.indexOf(s.list, id) == nil then
      trashed[id], ids[id] = entry, true
    end
  end
  self.list = s.list
  self.trashed, self.trashIds = trashed, ids
  self.order = pins.mergeOrder(self.order, s.list, trashed)
  self.loaded = true
end

return M
