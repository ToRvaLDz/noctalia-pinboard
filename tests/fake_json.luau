--!nonstrict
-- Tiny JSON codec for the fake host: the luau CLI has none. Keys are sorted on
-- encode so stored bytes are deterministic and can be compared.
local M = {}

local ESC = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

local function encodeString(s)
  return '"' .. s:gsub('[%c"\\]', function(c)
    return ESC[c] or string.format("\\u%04x", c:byte())
  end) .. '"'
end

local function encodeNumber(v)
  if v == math.floor(v) and math.abs(v) < 2 ^ 53 then
    return string.format("%d", v)
  end
  return string.format("%.14g", v)
end

local encodeValue

local function encodeTable(v)
  local parts = {}
  if next(v) == nil or #v > 0 then
    for _, item in ipairs(v) do
      table.insert(parts, encodeValue(item))
    end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  local keys = {}
  for k in pairs(v) do
    table.insert(keys, k)
  end
  table.sort(keys)
  for _, k in ipairs(keys) do
    table.insert(parts, encodeString(k) .. ":" .. encodeValue(v[k]))
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

function encodeValue(v)
  local t = type(v)
  if t == "string" then
    return encodeString(v)
  elseif t == "number" then
    return encodeNumber(v)
  elseif t == "boolean" then
    return tostring(v)
  elseif t == "table" then
    return encodeTable(v)
  end
  return "null"
end

function M.encode(value)
  return encodeValue(value)
end

-- Parser state is (src, pos); every parse function returns (value, nextPos) or errors.
local function skip(src, pos)
  return src:find("%S", pos) or #src + 1
end

local parseValue

local function parseString(src, pos)
  local out, i = {}, pos + 1
  while true do
    local c = src:sub(i, i)
    if c == "" then
      error("unterminated string")
    elseif c == '"' then
      return table.concat(out), i + 1
    elseif c == "\\" then
      local e = src:sub(i + 1, i + 1)
      if e == "u" then
        table.insert(out, utf8.char(tonumber(src:sub(i + 2, i + 5), 16)))
        i += 6
      else
        table.insert(out, ({ n = "\n", r = "\r", t = "\t", b = "\b", f = "\f" })[e] or e)
        i += 2
      end
    else
      table.insert(out, c)
      i += 1
    end
  end
end

local function parseContainer(src, pos, close, parseItem)
  local i = skip(src, pos + 1)
  if src:sub(i, i) == close then
    return i + 1
  end
  while true do
    i = skip(src, parseItem(i))
    local c = src:sub(i, i)
    if c == close then
      return i + 1
    elseif c ~= "," then
      error("expected , or " .. close .. " at " .. i)
    end
    i = skip(src, i + 1)
  end
end

local function parseObject(src, pos)
  local obj = {}
  local nextPos = parseContainer(src, pos, "}", function(i)
    if src:sub(i, i) ~= '"' then
      error("expected key at " .. i)
    end
    local key, after = parseString(src, i)
    after = skip(src, after)
    if src:sub(after, after) ~= ":" then
      error("expected : at " .. after)
    end
    local value, valueEnd = parseValue(src, skip(src, after + 1))
    obj[key] = value
    return valueEnd
  end)
  return obj, nextPos
end

local function parseArray(src, pos)
  local arr = {}
  local nextPos = parseContainer(src, pos, "]", function(i)
    local value, valueEnd = parseValue(src, i)
    table.insert(arr, value)
    return valueEnd
  end)
  return arr, nextPos
end

function parseValue(src, pos)
  local c = src:sub(pos, pos)
  if c == "{" then
    return parseObject(src, pos)
  elseif c == "[" then
    return parseArray(src, pos)
  elseif c == '"' then
    return parseString(src, pos)
  end
  for word, value in pairs({ ["true"] = true, ["false"] = false }) do
    if src:sub(pos, pos + #word - 1) == word then
      return value, pos + #word
    end
  end
  if src:sub(pos, pos + 3) == "null" then
    return nil, pos + 4
  end
  local num = src:match("^-?%d+%.?%d*[eE]?[+-]?%d*", pos)
  if num == nil or num == "" then
    error("unexpected input at " .. pos)
  end
  return tonumber(num), pos + #num
end

-- Returns (value, nil) or (nil, err), like noctalia.json.decode.
function M.decode(src)
  local ok, value, nextPos = pcall(parseValue, src, skip(src, 1))
  if not ok then
    return nil, tostring(value)
  end
  if skip(src, nextPos) <= #src then
    return nil, "trailing characters"
  end
  return value, nil
end

return M
