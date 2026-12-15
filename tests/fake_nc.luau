--!nonstrict
-- In-memory stand-in for the host `noctalia` global, with injectable failures
-- and a scripted runAsync. Only what the pinboard libs call is implemented.
local json = require("./fake_json")

local M = {}

local function parentOf(path)
  return path:match("^(.*)/[^/]+$")
end

function M.new()
  local nc = {
    fs = {}, -- path -> bytes
    dirs = {}, -- path -> true
    notes = {}, -- { key, subst, err } recorded by the notify dependency
    logs = {},
    runs = {}, -- every runAsync: { cmd, timeout }
    config = {},
    commands = { ["wl-paste"] = true, sha256sum = true },
    clipboard = nil, -- clipboardText() result
    time = 1765700000000,
    rules = {},
    runner = nil, -- function(cmd, nc, timeoutMs) -> result | false | "hold" | nil
    held = nil, -- callback kept by a "hold" run
    mutations = 0, -- writes, renames, removes and mkdirs so far
    crashAt = nil, -- see crashAfter
    noEntry = "No such file or directory", -- the text of ENOENT
  }

  -- Failure injection: ops are read, write, rename, remove, info, list, mkdir.
  -- skip: how many matching calls succeed before the rule starts failing.
  function nc.failOn(op, pattern, skip)
    table.insert(nc.rules, { op = op, pattern = pattern, skip = skip or 0 })
  end
  function nc.clearFailures()
    nc.rules = {}
  end
  local function fails(op, path)
    for _, rule in ipairs(nc.rules) do
      if rule.op == op and path:find(rule.pattern, 1, true) then
        if rule.skip > 0 then
          rule.skip -= 1
          return false
        end
        return true
      end
    end
    return false
  end

  -- The process dies at the k-th write, rename, remove or mkdir from now: that
  -- call completes, then it and every later one raise. revive() is the next
  -- process, or the same one after a kill by the host.
  function nc.crashAfter(k)
    nc.mutations, nc.crashAt = 0, k
  end
  function nc.revive()
    nc.crashAt = nil
  end
  local function dying(op)
    return function(...)
      local dead = nc.crashAt ~= nil and nc.mutations >= nc.crashAt
      if dead then
        error("crashed")
      end
      nc.mutations += 1
      local ok, err = op(...)
      if nc.mutations == nc.crashAt then
        error("crashed")
      end
      return ok, err
    end
  end

  function nc.readFile(path)
    if fails("read", path) or nc.fs[path] == nil then
      return nil, "cannot read " .. path
    end
    return nc.fs[path], nil
  end
  function nc.readFileAsync(path, cb)
    local contents, err = nc.readFile(path)
    cb(contents, err)
    return true
  end
  function nc.writeFile(path, contents)
    if fails("write", path) then
      return false, "injected write failure"
    end
    nc.fs[path] = contents
    return true, nil
  end
  -- The error is the system's own text (ec.message(), luau_host.cpp:1497-1505),
  -- in the language of the session: the host calls setlocale (main.cpp:273). An
  -- empty path never exists, and a file renamed onto itself stays as it is.
  function nc.renameFile(from, to)
    if from ~= "" and fails("rename", from .. " " .. to) then
      return false, "Permission denied"
    elseif nc.fs[from] == nil then
      return false, nc.noEntry
    elseif from == to then
      return true, nil
    end
    nc.fs[to] = nc.fs[from]
    nc.fs[from] = nil
    return true, nil
  end
  function nc.removeFile(path)
    if fails("remove", path) or nc.fs[path] == nil then
      return false, "cannot remove " .. path
    end
    nc.fs[path] = nil
    return true, nil
  end
  function nc.fileExists(path)
    return nc.fs[path] ~= nil or nc.dirs[path] == true
  end
  function nc.fileInfo(path)
    if fails("info", path) or nc.fs[path] == nil then
      return nil, "cannot stat " .. path
    end
    return { size = #nc.fs[path], mtime = 0, isDir = false }, nil
  end
  function nc.listDir(path)
    if fails("list", path) or not nc.dirs[path] then
      return nil, "cannot list " .. path
    end
    local names = {}
    for p in pairs(nc.fs) do
      if parentOf(p) == path then
        table.insert(names, p:match("[^/]+$"))
      end
    end
    table.sort(names)
    return names, nil
  end
  function nc.mkdirAll(path)
    if fails("mkdir", path) then
      return false, "injected mkdir failure"
    end
    nc.dirs[path] = true
    return true, nil
  end

  for _, op in ipairs({ "writeFile", "renameFile", "removeFile", "mkdirAll" }) do
    nc[op] = dying(nc[op])
  end

  nc.json = { encode = json.encode, decode = json.decode }
  function nc.commandExists(name)
    return nc.commands[name] == true
  end
  function nc.clipboardText()
    return nc.clipboard
  end
  function nc.getConfig(key)
    return nc.config[key]
  end
  function nc.nowMs()
    return nc.time
  end
  function nc.log(msg)
    table.insert(nc.logs, msg)
  end

  -- The service's later(fn): runs fn in a callback of its own, first in first
  -- out, one at a time. Here it runs them in turn once the outermost call is
  -- back in this loop, so a chain never nests.
  local waiting, looping = {}, false
  function nc.later(fn)
    table.insert(waiting, fn)
    if looping then
      return
    end
    looping = true
    while #waiting > 0 do
      table.remove(waiting, 1)()
    end
    looping = false
  end

  -- The scripted process runner. A runner returns a result table, false (could
  -- not start), "hold" (callback kept in nc.held for the test to fire) or nil.
  function nc.runAsync(cmd, onResult, timeoutMs)
    table.insert(nc.runs, { cmd = cmd, timeout = timeoutMs })
    local result = { exitCode = 0, stdout = "", stderr = "", timedOut = false }
    if nc.runner ~= nil then
      local r = nc.runner(cmd, nc, timeoutMs)
      if r == false then
        return false
      elseif r == "hold" then
        nc.held = onResult
        return true
      elseif r ~= nil then
        result = r
      end
    end
    onResult(result)
    return true
  end

  -- Dependencies handed to the libs.
  function nc.notify(key, subst, isError)
    table.insert(nc.notes, { key = key, subst = subst, err = isError == true })
  end

  -- Names (not paths) of the files directly inside a directory.
  function nc.names(dir)
    return nc.listDir(dir) or {}
  end

  return nc
end

return M
