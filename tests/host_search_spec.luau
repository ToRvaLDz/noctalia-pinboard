--!nonstrict
-- The search of the pinned items from the panel's keystroke to the service's answer
-- and back, through the fake host: the request and answer keys, what the rows do
-- meanwhile, and which answers the panel drops. The chain over the texts is
-- tests/search_spec.luau. Run it through tests/run.sh, which hands the entry
-- sources in.
local T = require("./assert")
local FakeHost = require("./fake_host")

local ENTRIES = FakeHost.args(...)

local A = "1a-00000001"
local B = "1b-00000002"
local C = "1c-00000003"
local SEARCH_KEY = "pinboard.search"
local RESULT_KEY = "pinboard.search_result"

local function text(id, body)
  return FakeHost.textPin(id, body)
end

local function bootOpen(list)
  local h = FakeHost.new(ENTRIES)
  h:seedPins(list)
  local svc = h:start("service")
  local pnl = h:start("panel")
  h:drain()
  pnl:open()
  h:drain()
  return h, svc, pnl
end

local function typeQuery(pnl, query)
  pnl:type(pnl:keys("search:")[1], query)
end

local function rowIds(pnl)
  local out = {}
  for i, key in ipairs(pnl:keys("row:")) do
    out[i] = key:sub(5)
  end
  return out
end

local function shows(pnl, needle)
  for _, label in ipairs(pnl:texts()) do
    if label == needle then
      return true
    end
  end
  return false
end

-- A search answer put on the key, as the service does.
local function answer(h, svc, fields)
  local result = { src = "panel", req = svc.nc.state.get(SEARCH_KEY).seq, rev = h:snapshot().rev, ids = {} }
  for k, v in pairs(fields) do
    result[k] = v
  end
  svc.nc.state.set(RESULT_KEY, result)
  h:drain()
end

T.test("a match at the end of a 1 MiB text is found, far past its summary", function()
  local h, _, pnl = bootOpen({ text(A, string.rep("a", 1048570) .. "needle"), text(B, "beta") })
  typeQuery(pnl, "NEEDLE")
  h:drain()
  T.eq(rowIds(pnl), { A })
end)

T.test("the request carries the query, a growing seq and the panel as src", function()
  local h, _, pnl = bootOpen({ text(A, "alpha") })
  typeQuery(pnl, "al")
  h:drain()
  T.eq(pnl.nc.state.get(SEARCH_KEY), { query = "al", seq = 1, src = "panel" })
  typeQuery(pnl, "alp")
  h:drain()
  T.eq(pnl.nc.state.get(SEARCH_KEY), { query = "alp", seq = 2, src = "panel" })
  h:reload("panel")
  h:drain()
  typeQuery(pnl, "x")
  h:drain()
  T.eq(pnl.nc.state.get(SEARCH_KEY).seq, 3, "a reload does not start over")
end)

T.test("until the answer the rows stay, without drop zones, and no match is claimed", function()
  local h, _, pnl = bootOpen({ text(A, "alpha"), text(B, "beta") })
  typeQuery(pnl, "zzz")
  pnl:_runOne()
  T.eq(rowIds(pnl), { A, B })
  T.eq({ #pnl:keys("gap:"), #pnl:keys("drag:") }, { 0, 0 }, "reordering is off while searching")
  T.falsy(shows(pnl, "panel.no_match"))
  h:drain()
  T.eq(rowIds(pnl), {})
  T.truthy(shows(pnl, "panel.no_match"))
end)

T.test("an answer for an older request is dropped", function()
  local h, svc, pnl = bootOpen({ text(A, "alpha"), text(B, "beta") })
  typeQuery(pnl, "alpha")
  h:drain()
  T.eq(rowIds(pnl), { A })
  answer(h, svc, { req = svc.nc.state.get(SEARCH_KEY).seq - 1, ids = { B } })
  T.eq(rowIds(pnl), { A })
end)

T.test("an answer for another list is dropped", function()
  local h, svc, pnl = bootOpen({ text(A, "alpha"), text(B, "beta") })
  typeQuery(pnl, "alpha")
  h:drain()
  answer(h, svc, { rev = h:snapshot().rev - 1, ids = { B } })
  T.eq(rowIds(pnl), { A })
end)

T.test("an answer for another writer is dropped", function()
  local h, svc, pnl = bootOpen({ text(A, "alpha"), text(B, "beta") })
  typeQuery(pnl, "alpha")
  h:drain()
  answer(h, svc, { src = "other", ids = { B } })
  T.eq(rowIds(pnl), { A })
end)

T.test("a list that changes during a search is searched again", function()
  local h, svc, pnl = bootOpen({ text(A, "one x"), text(B, "two x"), text(C, "three") })
  typeQuery(pnl, "x")
  h:drain()
  T.eq(rowIds(pnl), { A, B })
  svc:ipc("delete", A)
  h:drain()
  T.eq(rowIds(pnl), { B })
  h:action(h.notes[1], "undo")
  h:drain()
  T.eq(rowIds(pnl), { A, B }, "the restored one is found too")
end)

T.test("closing the panel sends an empty query, and opening it again shows every row", function()
  local h, _, pnl = bootOpen({ text(A, "alpha"), text(B, "beta") })
  typeQuery(pnl, "alpha")
  h:drain()
  pnl:dismiss()
  h:drain()
  T.eq(pnl.nc.state.get(SEARCH_KEY).query, "")
  pnl:open()
  h:drain()
  T.eq(rowIds(pnl), { A, B })
  T.eq(#pnl:keys("gap:"), 3)
end)

T.test("a blank query is no search: nothing is sent and the rows can be moved", function()
  local h, _, pnl = bootOpen({ text(A, "alpha"), text(B, "beta") })
  typeQuery(pnl, "  ")
  h:drain()
  T.eq(pnl.nc.state.get(SEARCH_KEY), nil)
  T.eq(#pnl:keys("gap:"), 3)
end)

T.test("a query over the limit is never sent: the panel says it is too long, also after the list changed", function()
  local h, svc, pnl = bootOpen({ text(A, "alpha"), text(B, string.rep("a", 5000)) })
  typeQuery(pnl, "alpha")
  h:drain()
  local function saysTooLong()
    T.eq(pnl.nc.state.get(SEARCH_KEY).query, "", "nothing is searched")
    T.eq({ shows(pnl, "panel.query_too_long"), shows(pnl, "panel.no_match"), #rowIds(pnl) }, { true, false, 0 })
  end
  typeQuery(pnl, string.rep("a", 257))
  h:drain()
  saysTooLong()
  svc:ipc("delete", A)
  h:drain()
  saysTooLong()
  typeQuery(pnl, string.rep("a", 256))
  pnl:_runOne()
  T.falsy(shows(pnl, "panel.query_too_long"), "gone with the next key")
  h:drain()
  T.eq(rowIds(pnl), { B }, "the limit itself is searched")
end)

T.test("a search that could not read every text says so, with and without rows", function()
  local h, _, pnl = bootOpen({ text(A, "alpha"), text(B, "beta") })
  h.nc.fs[h.dataDir .. "/texts/" .. B .. ".txt"] = nil
  typeQuery(pnl, "alpha")
  h:drain()
  T.eq({ rowIds(pnl), shows(pnl, "panel.search_incomplete") }, { { A }, true })
  typeQuery(pnl, "zzz")
  h:drain()
  T.eq({ shows(pnl, "panel.search_incomplete"), shows(pnl, "panel.no_match") }, { true, false })
  typeQuery(pnl, "")
  h:drain()
  T.eq({ rowIds(pnl), shows(pnl, "panel.search_incomplete") }, { { A, B }, false })
end)

T.test("a fast typist gets the rows of the last query only", function()
  local h, _, pnl = bootOpen({ text(A, "abc"), text(B, "ab"), text(C, "a") })
  for _, query in ipairs({ "a", "ab", "abc" }) do
    typeQuery(pnl, query)
  end
  h:drain()
  T.eq(rowIds(pnl), { A })
  T.eq(pnl.nc.state.get(RESULT_KEY), { src = "panel", req = 3, rev = h:snapshot().rev, ids = { A } })
end)

T.finish()
