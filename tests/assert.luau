--!nonstrict
-- Minimal test harness: a failing test makes finish() raise, so `luau` exits 1.
local T = { failures = 0, total = 0 }

local function show(v, depth)
  depth = depth or 0
  if type(v) == "string" then
    return string.format("%q", v)
  end
  if type(v) ~= "table" or depth > 4 then
    return tostring(v)
  end
  local keys = {}
  for k in pairs(v) do
    table.insert(keys, k)
  end
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  local parts = {}
  for _, k in ipairs(keys) do
    table.insert(parts, tostring(k) .. "=" .. show(v[k], depth + 1))
  end
  return "{" .. table.concat(parts, ", ") .. "}"
end
T.show = show

local function deepEq(a, b)
  if type(a) ~= type(b) then
    return false
  end
  if type(a) ~= "table" then
    return a == b
  end
  for k, v in pairs(a) do
    if not deepEq(v, b[k]) then
      return false
    end
  end
  for k in pairs(b) do
    if a[k] == nil then
      return false
    end
  end
  return true
end
T.deepEq = deepEq

function T.test(name, fn)
  T.total += 1
  local ok, err = pcall(fn)
  if ok then
    print("ok   " .. name)
  else
    T.failures += 1
    print("FAIL " .. name .. "\n     " .. tostring(err))
  end
end

-- eq(actual, expected, label?)
function T.eq(actual, expected, label)
  if not deepEq(actual, expected) then
    error((label or "eq") .. ": expected " .. show(expected) .. ", got " .. show(actual), 2)
  end
end

function T.truthy(v, label)
  if not v then
    error((label or "truthy") .. ": got " .. show(v), 2)
  end
end

function T.falsy(v, label)
  if v then
    error((label or "falsy") .. ": got " .. show(v), 2)
  end
end

function T.finish()
  print(string.format("%d tests, %d failed", T.total, T.failures))
  if T.failures > 0 then
    error(T.failures .. " failing", 0)
  end
end

return T
