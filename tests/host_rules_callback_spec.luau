--!nonstrict
-- Self-spec of the fake host's per-callback grouping of file calls
-- (h:opsPerCallback): the host gives each mailbox event its own CPU budget, so
-- the export specs can bound the work of one callback. Kept apart from
-- host_rules_spec.luau, which is past the file size rule.
local T = require("./assert")
local FakeHost = require("./fake_host")

local function mk(entries)
  local map = {}
  for name, src in pairs(entries) do
    map[name] = { src = src, kind = "service", chunk = "@inline/" .. name .. ".luau" }
  end
  return FakeHost.new(map)
end

-- Two writes, then a state.set whose own watcher does two more writes: the
-- watcher is a new event with a new budget (plugin_state_store.cpp:12-30,
-- script_runtime.cpp:639-646), also when the value set is equal to the last.
local CHAIN = [[
local left = 2
noctalia.mkdirAll("/d")
noctalia.state.watch("k", function()
  noctalia.writeFile("/d/w" .. left, "x")
  noctalia.writeFile("/d/v" .. left, "x")
  left -= 1
  if left > 0 then
    noctalia.state.set("k", { n = 1 })
  end
end)
function kick()
  noctalia.writeFile("/d/a", "x")
  noctalia.writeFile("/d/b", "x")
  noctalia.state.set("k", { n = 1 })
end
]]

T.test("opsPerCallback: calls of one callback are grouped, a set's watcher is the next callback", function()
  local h = mk({ a = CHAIN })
  local a = h:start("a")
  h:resetOps()
  a:post(function()
    a:call("kick")
  end)
  h:drain()
  T.eq(h:opsPerCallback("write"), { 2, 2, 2 })
  T.eq(h:opsPerCallback(), { 2, 2, 2 })
  T.eq(h:opsPerCallback("mkdir"), {})
end)

T.test("opsPerCallback: resetOps clears the grouping, and a kind filter leaves other calls out", function()
  local h = mk({ a = "" })
  local nc = h:start("a").nc
  nc.mkdirAll("/d")
  nc.writeFile("/d/t", "x")
  nc.renameFile("/d/t", "/d/f")
  T.eq(h:opsPerCallback("rename"), { 1 })
  T.eq(h:opsPerCallback(), { 3 })
  h:resetOps()
  T.eq(h:opsPerCallback(), {})
end)

-- The scripted budget kill ---------------------------------------------------

local KILLED = [[
function caught()
  local ok = pcall(function()
    noctalia.writeFile("/d/first", "x")
    noctalia.writeFile("/d/second", "x")
  end)
  noctalia.writeFile("/d/" .. tostring(ok), "x")
end
function uncaught()
  noctalia.writeFile("/d/third", "x")
  noctalia.writeFile("/d/fourth", "x")
end
]]

T.test("killAfter: the named call completes, then raises once; the rest of the callback is not stopped again", function()
  local h = mk({ a = KILLED })
  h.nc.dirs["/d"] = true
  local a = h:start("a")
  h:killAfter("a", "writeFile")
  a:post(a.env.caught)
  h:drain()
  T.eq(h.nc.names("/d"), { "false", "first" })
end)

T.test("killAfter: outside a pcall the callback ends and the host carries on", function()
  local h = mk({ a = KILLED })
  h.nc.dirs["/d"] = true
  local a = h:start("a")
  h:killAfter("a", "writeFile", function(path)
    return path == "/d/third"
  end)
  a:post(a.env.uncaught)
  a:post(a.env.caught)
  h:drain()
  T.eq(h.nc.names("/d"), { "first", "second", "third", "true" })
end)

T.finish()
