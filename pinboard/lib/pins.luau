--!nonstrict
-- Pure pins model: ordering, dedup, strict codec, reconcile, ids, commands.
-- No host access and no requires: everything arrives as arguments.
local M = {}

M.VERSION = 1
M.IMAGES_DIR = "images"
-- Allow-list of image extensions and the mime each one stands for.
M.EXT_MIME = { png = "image/png", jpg = "image/jpeg", webp = "image/webp", gif = "image/gif" }

local MAX_ID_LEN = 40

function M.trim(s)
  local r = s:gsub("^%s+", "")
  r = r:gsub("%s+$", "")
  return r
end

-- Ids look like <hex ms>-<8 lowercase hex>; nothing else may reach a path.
function M.isValidId(id)
  if type(id) ~= "string" or #id > MAX_ID_LEN or id:find("%u") then
    return false
  end
  return id:find("^%x+%-%x%x%x%x%x%x%x%x$") ~= nil
end

-- taken: set of ids that must not be reused (see takenSet).
function M.newId(nowMs, rand, taken)
  for _ = 1, 64 do
    local id = string.format("%x-%08x", math.floor(nowMs), rand())
    if not taken[id] then
      return id
    end
  end
  return nil
end

function M.takenSet(list, trashIds)
  local set = {}
  for _, pin in ipairs(list) do
    set[pin.id] = true
  end
  for id in pairs(trashIds) do
    set[id] = true
  end
  return set
end

function M.imageFile(id, ext)
  if not M.isValidId(id) or M.EXT_MIME[ext] == nil then
    return nil
  end
  return M.IMAGES_DIR .. "/" .. id .. "." .. ext
end

local function copy(list)
  local out = {}
  for i, pin in ipairs(list) do
    out[i] = pin
  end
  return out
end

function M.prepend(list, pin)
  local out = { pin }
  for _, p in ipairs(list) do
    table.insert(out, p)
  end
  return out
end

function M.indexOf(list, id)
  for i, pin in ipairs(list) do
    if pin.id == id then
      return i
    end
  end
  return nil
end

-- Text dedup is exact string equality.
function M.findText(list, text)
  for i, pin in ipairs(list) do
    if pin.kind == "text" and pin.text == text then
      return i
    end
  end
  return nil
end

function M.findSha(list, sha)
  for i, pin in ipairs(list) do
    if pin.kind == "image" and pin.sha256 == sha then
      return i
    end
  end
  return nil
end

function M.moveToTop(list, index)
  local out = copy(list)
  local pin = table.remove(out, index)
  if pin == nil then
    return copy(list)
  end
  return M.prepend(out, pin)
end

-- Returns (newList, removed).
function M.remove(list, id)
  local out = {}
  local removed = false
  for _, pin in ipairs(list) do
    if pin.id == id then
      removed = true
    else
      table.insert(out, pin)
    end
  end
  return out, removed
end

local function isHex64(s)
  return type(s) == "string" and #s == 64 and s:find("^[0-9a-f]+$") ~= nil
end

local function decodeText(rec)
  if type(rec.text) ~= "string" or type(rec.created) ~= "number" then
    return nil
  end
  return { id = rec.id, kind = "text", text = rec.text, created = rec.created }
end

local function decodeImage(rec)
  if type(rec.file) ~= "string" or type(rec.created) ~= "number" then
    return nil
  end
  local ext = rec.file:match("%.(%a+)$")
  if M.imageFile(rec.id, ext) ~= rec.file or rec.mime ~= M.EXT_MIME[ext] then
    return nil
  end
  if not isHex64(rec.sha256) or type(rec.size) ~= "number" or rec.size < 0 or rec.size ~= math.floor(rec.size) then
    return nil
  end
  return {
    id = rec.id,
    kind = "image",
    file = rec.file,
    mime = rec.mime,
    size = rec.size,
    sha256 = rec.sha256,
    created = rec.created,
  }
end

-- Strict single-record decode: nil for anything off-schema. Paths are never
-- trusted: an image file must be exactly the canonical name for its id.
local function decodeRecord(rec)
  if type(rec) ~= "table" or not M.isValidId(rec.id) then
    return nil
  end
  if rec.kind == "text" then
    return decodeText(rec)
  elseif rec.kind == "image" then
    return decodeImage(rec)
  end
  return nil
end

local function isList(t)
  local n = 0
  for _ in pairs(t) do
    n += 1
  end
  return n == #t
end

-- Returns (validList, invalidCount), or (nil, reason) when the whole document
-- is unusable (wrong version, pins not a list).
function M.decode(data)
  if type(data) ~= "table" or data.version ~= M.VERSION then
    return nil, "version"
  end
  if type(data.pins) ~= "table" or not isList(data.pins) then
    return nil, "pins"
  end
  local out, seen, invalid = {}, {}, 0
  for _, rec in ipairs(data.pins) do
    local pin = decodeRecord(rec)
    if pin == nil or seen[pin.id] then
      invalid += 1
    else
      seen[pin.id] = true
      table.insert(out, pin)
    end
  end
  return out, invalid
end

function M.encode(list)
  return { version = M.VERSION, pins = copy(list) }
end

return M
