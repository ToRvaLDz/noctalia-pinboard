--!nonstrict
-- The store stopped after every file operation of a migration, a start, a
-- create, a delete, an Undo and a move, then started again (a crash) or loaded
-- again by the same process (a job killed by the host). No text may be lost,
-- changed or doubled, and the index and the files must agree.
local T = require("./assert")
local F = require("./storage_fixture")
local pins = require("../pinboard/lib/pins")

local D = F.DIR
local A = "19b1bebd900-0000000a"
local B = "19b1bebd901-0000000b"
local C = "19b1bebd902-0000000c"
local E = "19b1bebd903-0000000e"
local V1 = D .. "/pins.json.v1"

local LIST = {
  F.text(A, "one\n\n"),
  F.image(E),
  F.text(B, "two\r\n\0 \u{1F600}"),
  F.text(C, string.rep("three ", 100)),
}
local BODIES = F.bodiesOf(LIST)
local IDS = F.ids(LIST)

-- The index, memory and the folders say the same, and no work file is left.
local function agree(p, label)
  local nc = p.nc
  local files, images = {}, {}
  for _, pin in ipairs(nc.json.decode(nc.fs[D .. "/pins.json"]).pins) do
    if pin.kind == "text" then
      files[pin.id .. ".txt"] = true
      T.eq(#(nc.fs[D .. "/texts/" .. pin.id .. ".txt"] or ""), pin.size, label .. ": the file of " .. pin.id)
    else
      images[pin.id .. ".png"] = true
    end
  end
  local function set(names)
    local out = {}
    for _, name in ipairs(names) do
      out[name] = true
    end
    return out
  end
  T.eq(F.ids(p.st.list), F.storedIds(nc), label .. ": memory and index")
  T.eq(set(nc.names(D .. "/texts")), files, label .. ": texts/")
  local there = set(nc.names(D .. "/images"))
  for name in pairs(there) do
    if p.loads > 1 and not images[name] then
      there[name] = nil -- a reload deletes no image, the next start does
    end
  end
  T.eq(there, images, label .. ": images/")
  T.eq({ nc.fs[D .. "/pins.json.tmp"], nc.fs[V1 .. ".tmp"] }, { nil, nil }, label .. ": tmp files")
end

-- Calls step(k) for k = 1, 2, ... until it returns false (nothing was stopped).
-- Returns how many times it was stopped.
local function eachCrash(step)
  local k = 1
  while step(k) do
    k += 1
    T.truthy(k < 200, "the sweep ends")
  end
  return k - 1
end

T.test("a migration stopped at every step, and again during the next start, keeps every text", function()
  local inner = 0
  local outer = eachCrash(function(k)
    local nc = F.legacy(LIST)
    nc.crashAfter(k)
    local first = F.start(nc)
    if #first.failed == 0 then
      return false
    end
    inner += eachCrash(function(j)
      local again = F.disk(nc)
      again.crashAfter(j)
      local second = F.start(again)
      local stopped = #second.failed > 0
      local last = F.start(F.disk(again))
      local label = "stopped at " .. k .. ", then at " .. j
      T.eq({ F.storedIds(last.nc), F.texts(last.nc) }, { IDS, BODIES }, label)
      T.eq(last.nc.notes, {}, label)
      agree(last, label)
      local clean = F.start(F.disk(last.nc))
      T.eq({ F.storedIds(clean.nc), F.texts(clean.nc), clean.nc.fs[V1] }, { IDS, BODIES, nil }, label .. ", one more start")
      return stopped
    end)
    return true
  end)
  T.truthy(outer >= 13 and inner > 100, "mkdirs, three texts, the copy and the index: " .. outer .. ", " .. inner)
end)

T.test("a repair from pins.json.v1 stopped at every step ends with every text", function()
  local migrated = F.legacy(LIST)
  F.start(migrated)
  migrated.fs[D .. "/texts/" .. A .. ".txt"] = "damaged"
  migrated.fs[D .. "/texts/" .. C .. ".txt"] = nil
  local stops = eachCrash(function(k)
    local nc = F.disk(migrated)
    nc.crashAfter(k)
    local p = F.start(nc)
    local last = F.start(F.disk(nc))
    T.eq({ F.storedIds(last.nc), F.texts(last.nc), last.nc.notes }, { IDS, BODIES, {} }, "stopped at " .. k)
    return #p.failed > 0
  end)
  T.truthy(stops >= 8)
end)

-- Runs act(p) on LIST, stopped after its k-th file operation, for every k. The
-- store then recovers: a restart, or the reload of the same process. check(p,
-- label, restarted) sees the recovered store. setup(p) runs before, unstopped.
local function sweep(setup, act, check)
  local function run(survives)
    return eachCrash(function(k)
      local p = F.start(F.current(LIST))
      p.survives = survives
      setup(p)
      p.nc.notes = {}
      p.nc.crashAfter(k)
      act(p)
      local stopped = #p.failed > 0
      p.nc.revive()
      if not survives then
        p = F.start(F.disk(p.nc))
      end
      local label = (survives and "reload" or "restart") .. " after " .. k
      T.eq(p.st.loaded, true, label)
      T.eq({ p.failed[2] }, {}, label .. ": the reload itself ends")
      agree(p, label)
      check(p, label, stopped, survives)
      return stopped
    end)
  end
  return run(false), run(true)
end

local function nothing() end

-- The bodies of the listed texts are the original ones.
local function untouched(p, label)
  for id, body in pairs(F.texts(p.nc)) do
    if BODIES[id] ~= nil then
      T.eq(body, BODIES[id], label .. ": " .. id)
    end
  end
end

local NEW = "19b1bebd904-0000000f"

T.test("a create stopped at every step: the text is there or not, the others are unchanged", function()
  local restarts, reloads = sweep(nothing, function(p)
    F.create(p, NEW, "fresh\n")
  end, function(p, label, stopped)
    local stored = F.storedIds(p.nc)
    local with = { NEW, table.unpack(IDS) }
    T.eq(stored, stored[1] == NEW and with or IDS, label)
    if stored[1] == NEW then
      T.eq(F.texts(p.nc)[NEW], "fresh\n", label)
    end
    T.truthy(stopped or stored[1] == NEW, label)
    untouched(p, label)
    -- the store works on: the same text again, and a delete
    F.delete(p, A)
    T.falsy(pins.indexOf(p.st.list, A), label)
    agree(p, label .. ", then a delete")
  end)
  T.eq({ restarts, reloads }, { 4, 4 })
end)

T.test("a delete stopped at every step: the pin is in its place or gone, and never comes back later", function()
  for _, id in ipairs({ A, E, C }) do
    local rest = F.ids((pins.remove(LIST, id)))
    local restarts, reloads = sweep(nothing, function(p)
      F.delete(p, id)
    end, function(p, label)
      local stored = F.storedIds(p.nc)
      T.eq(stored, #stored == #IDS and IDS or rest, label)
      untouched(p, label)
      F.create(p, NEW, "next")
      agree(p, label .. ", then a create")
      local again = F.start(F.disk(p.nc))
      T.eq(F.storedIds(again.nc), { NEW, table.unpack(stored) }, label .. ", then a start")
    end)
    T.eq({ restarts, reloads }, { 3, 3 })
  end
end)

T.test("an Undo stopped at every step keeps the text; the same process puts it back in its place", function()
  local rest = F.ids((pins.remove(LIST, B)))
  local adopted = { B, table.unpack(rest) }
  local onTop = 0
  local restarts, reloads = sweep(function(p)
    F.delete(p, B)
  end, function(p)
    F.undo(p, B)
  end, function(p, label, _, survives)
    local stored = F.storedIds(p.nc)
    if survives or #stored == #IDS and stored[1] ~= B then
      T.eq(stored, IDS, label)
    else
      T.eq(stored, adopted, label)
      onTop += 1
    end
    T.eq(F.texts(p.nc), BODIES, label)
  end)
  T.eq({ restarts, reloads }, { 3, 3 })
  T.eq(onTop, 2, "adopted when the file is back and the index is not written")
end)

T.test("an Undo of an image stopped in the same process keeps the image in its place", function()
  sweep(function(p)
    F.delete(p, E)
  end, function(p)
    F.undo(p, E)
  end, function(p, label, _, survives)
    if survives then
      T.eq(F.storedIds(p.nc), IDS, label)
    end
    T.eq(F.texts(p.nc), BODIES, label)
  end)
end)

T.test("a move stopped at every step gives the old or the new order", function()
  local moved = pins.move(LIST, C, A, "before")
  sweep(nothing, function(p)
    p.run(function(ctx, st)
      st:commit((pins.move(st.list, C, A, "before")))
      ctx.done()
    end)
  end, function(p, label)
    local stored = F.storedIds(p.nc)
    T.eq(stored, stored[1] == C and F.ids(moved) or IDS, label)
    T.eq(F.texts(p.nc), BODIES, label)
  end)
end)

T.test("a load and a save after the index was lost, stopped at every step: the image stays", function()
  local cut = F.current(LIST)
  cut.fs[D .. "/pins.json"] = cut.fs[D .. "/pins.json"]:sub(1, -5)
  local missing = F.current(LIST)
  missing.fs[D .. "/pins.json"] = nil
  local oldCut = F.legacy(LIST)
  oldCut.fs[D .. "/pins.json"] = (oldCut.fs[D .. "/pins.json"]:gsub('"sha256":"ab', '"sha256":"xx'))
  for name, from in pairs({ cut = cut, missing = missing, legacy = oldCut }) do
    for _, survives in ipairs({ false, true }) do
      local stops = eachCrash(function(k)
        local nc = F.disk(from)
        nc.crashAfter(k)
        local p = F.start(nc)
        p.survives = survives
        if #p.failed == 0 then
          F.create(p, NEW, "fresh")
        end
        local stopped = #p.failed > 0
        for start = 1, 3 do
          nc = F.disk(nc)
          F.start(nc)
          local label = name .. ", stopped at " .. k .. ", start " .. start
          local file = E .. ".png"
          T.truthy(nc.fs[D .. "/images/" .. file] == "png" or nc.fs[D .. "/recovered/" .. file] == "png", label)
          for id, body in pairs(BODIES) do
            T.eq(F.texts(nc)[id], body, label)
          end
        end
        return stopped
      end)
      T.truthy(stops >= 8)
    end
  end
end)

T.test("a text only in pins.json.v1, its record lost, a load and a save stopped at every step: it stays on disk", function()
  local from = F.legacy(LIST)
  from.failOn("write", "texts/" .. C)
  F.create(F.start(from), NEW, "fresh")
  T.eq(F.texts(from)[C], nil)
  from = F.disk(from) -- without the failure
  from.fs[D .. "/pins.json"] = "{"
  local stops = eachCrash(function(k)
    local nc = F.disk(from)
    nc.crashAfter(k)
    local p = F.start(nc)
    if #p.failed == 0 then
      F.create(p, "19b1bebd905-0000000f", "after")
    end
    for start = 1, 3 do
      nc = F.disk(nc)
      F.start(nc)
      local found = false
      for _, bytes in pairs(nc.fs) do
        found = found or bytes:find(BODIES[C], 1, true) ~= nil
      end
      T.truthy(found, "stopped at " .. k .. ", start " .. start)
    end
    return #p.failed > 0
  end)
  T.truthy(stops >= 8)
end)

-- Sequences ----------------------------------------------------------------------

T.test("a delete after a migration, then a start stopped at every step: the id never comes back", function()
  local migrated = F.legacy(LIST)
  F.delete(F.start(migrated), B)
  T.truthy(migrated.fs[V1], "the old store still has the text")
  local rest = F.ids((pins.remove(LIST, B)))
  eachCrash(function(k)
    local nc = F.disk(migrated)
    nc.crashAfter(k)
    local p = F.start(nc)
    for start = 1, 2 do
      nc = F.disk(nc)
      local again = F.start(nc)
      T.eq({ F.storedIds(nc), F.texts(nc)[B] }, { rest, nil }, "stopped at " .. k .. ", start " .. start)
      agree(again, "stopped at " .. k)
    end
    return #p.failed > 0
  end)
end)

T.test("a delete stopped before the index right after a migration, then the reload: everything is back", function()
  local p = F.start(F.legacy(LIST))
  p.survives = true
  p.nc.crashAfter(1)
  F.delete(p, B)
  T.eq({ p.failed, F.storedIds(p.nc), F.texts(p.nc), p.nc.names(D .. "/trash") }, { { "job" }, IDS, BODIES, {} })
end)

T.test("delete A, a pin stopped halfway, the reload, Undo A: A is back in its place", function()
  for k = 1, 4 do
    local p = F.start(F.current(LIST))
    p.survives = true
    F.delete(p, B)
    p.nc.crashAfter(k)
    F.create(p, NEW, "fresh")
    T.eq(p.failed, { "job" })
    F.undo(p, B)
    local stored = F.storedIds(p.nc)
    T.eq(stored, stored[1] == NEW and { NEW, table.unpack(IDS) } or IDS, "stopped at " .. k)
    agree(p, "stopped at " .. k)
  end
end)

T.test("a load that is stopped leaves a store that saves nothing", function()
  eachCrash(function(k)
    local nc = F.current(LIST)
    nc.crashAfter(k)
    local p = F.start(nc)
    if #p.failed == 0 then
      return false
    end
    nc.revive()
    nc.dirs[D .. "/texts"] = true -- the crash may come before its mkdir
    T.eq(p.st.loaded, false)
    p.st:block()
    local before = nc.fs[D .. "/pins.json"]
    F.create(p, NEW, "fresh")
    T.eq({ nc.fs[D .. "/pins.json"], F.texts(nc) }, { before, BODIES })
    return true
  end)
end)

T.finish()
