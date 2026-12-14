--!nonstrict
-- Pure clipboard rules: MIME parsing, list-types outcome, shell-safe paste
-- commands, size and text limits. No host access, no requires.
local M = {}

local IMAGE_RANK = { png = 1, jpeg = 2, jpg = 2, webp = 3, gif = 4 }
local IMAGE_EXT = { png = "png", jpeg = "jpg", jpg = "jpg", webp = "webp", gif = "gif" }

local function trim(s)
  local r = s:gsub("^%s+", "")
  r = r:gsub("%s+$", "")
  return r
end

-- "Text/Plain; charset=UTF-8" -> { type, subtype, params, raw }; nil without a "/".
function M.parseMediaType(line)
  local raw = trim(line)
  local head, rest = raw:match("^([^;]*)(.*)$")
  local mtype, subtype = trim(head):lower():match("^([^/%s]+)/([^/%s]+)$")
  if mtype == nil then
    return nil
  end
  local params = {}
  for key, value in rest:gmatch(";%s*([^=;%s]+)%s*=%s*([^;]*)") do
    local v = trim(value):gsub('^"(.*)"$', "%1")
    params[key:lower()] = v:lower()
  end
  return { type = mtype, subtype = subtype, params = params, raw = raw }
end

local function textRank(media)
  local charset = media.params.charset
  if charset == "utf-8" or charset == "utf8" then
    return 1
  elseif charset == nil then
    return 2
  end
  return 3
end

local function better(current, rank)
  return current == nil or rank < current.rank
end

-- Picks the best text offer, else the best image offer, from list-types output.
local function choose(stdout)
  local text, image
  for line in stdout:gmatch("[^\r\n]+") do
    local media = M.parseMediaType(line)
    if media ~= nil and media.type == "text" and media.subtype == "plain" then
      local rank = textRank(media)
      if better(text, rank) then
        text = { rank = rank, mime = media.raw }
      end
    elseif media ~= nil and media.type == "image" and IMAGE_RANK[media.subtype] ~= nil then
      local rank = IMAGE_RANK[media.subtype]
      if better(image, rank) then
        image = { rank = rank, mime = media.raw, ext = IMAGE_EXT[media.subtype] }
      end
    end
  end
  if text ~= nil then
    return { outcome = "text", mime = text.mime }
  elseif image ~= nil then
    return { outcome = "image", mime = image.mime, ext = image.ext }
  end
  return { outcome = "nothing" }
end

-- Outcome of `wl-paste --list-types`. listResult is the host CommandResult
-- with ok = false when the process could not start (nil counts the same).
function M.decide(hasWlPaste, listResult)
  if not hasWlPaste then
    return { outcome = "fallback" }
  end
  if listResult == nil or listResult.ok == false or listResult.timedOut then
    return { outcome = "failed" }
  end
  if listResult.exitCode ~= 0 then
    if (listResult.stderr or ""):find("Nothing is copied", 1, true) then
      return { outcome = "empty" }
    end
    return { outcome = "failed" }
  end
  local stdout = listResult.stdout or ""
  if trim(stdout) == "" then
    return { outcome = "empty" }
  end
  return choose(stdout)
end

return M
