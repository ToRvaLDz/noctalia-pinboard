--!nonstrict
local T = require("./assert")
local Search = require("../pinboard/lib/search")

-- needle ----------------------------------------------------------------------

T.test("needle trims and folds ASCII case", function()
  T.eq(Search.needle("  ABC \n"), "abc")
  T.eq(Search.needle(" \t\n "), "")
  T.eq(Search.needle(""), "")
  T.eq(Search.needle("a  B"), "a  b")
  T.eq(Search.needle("É"), "É")
end)

T.test("trim keeps the case and the inner whitespace", function()
  T.eq(Search.trim("\v Two  Words\r\n"), "Two  Words")
end)

-- The chain over the texts ------------------------------------------------------

local function text(id, s)
  return { id = id, kind = "text", body = s }
end

local function image(id)
  return { id = id, kind = "image" }
end

-- A search over `list` whose reads are kept until release(); env records what
-- it answered and how many reads were in flight at most.
local function make(list)
  local env = { list = list, rev = 1, answers = {}, reads = {}, logs = {}, most = 0, now = 0, refuse = false }
  env.search = Search.new({
    list = function()
      return env.list
    end,
    rev = function()
      return env.rev
    end,
    read = function(pin, cb)
      if env.refuse then
        return false
      end
      table.insert(env.reads, { pin = pin, cb = cb })
      env.most = math.max(env.most, #env.reads)
      return true
    end,
    answer = function(result)
      table.insert(env.answers, result)
    end,
    now = function()
      return env.now
    end,
    log = function(msg)
      table.insert(env.logs, msg)
    end,
  })
  -- Delivers one read; text false: it failed.
  function env.release()
    local read = table.remove(env.reads, 1)
    read.cb(read.pin.body or nil)
  end
  function env.releaseAll()
    while #env.reads > 0 do
      env.release()
    end
  end
  function env.ask(query, seq)
    env.search:request({ query = query, seq = seq or 1, src = "panel" })
  end
  -- The ids a whole search for `query` answers.
  function env.find(query)
    env.ask(query)
    env.releaseAll()
    return env.answers[#env.answers].ids
  end
  return env
end

T.test("a search matches text pins case-insensitively, trims the query and leaves images out", function()
  local env = make({ text("a", "Hello ABC"), image("b"), text("c", "nothing"), text("d", "xabcx") })
  T.eq(env.find("ABC"), { "a", "d" })
  T.eq(env.find("  abc "), { "a", "d" })
  T.eq(env.find("zzz"), {})
end)

T.test("a search treats pattern characters literally", function()
  local env = make({ text("a", "100% sure"), text("b", "a.c"), text("c", "abc"), text("d", "f(x)") })
  T.eq(env.find("%"), { "a" })
  T.eq(env.find("a.c"), { "b" })
  T.eq(env.find("(x)"), { "d" })
  T.eq(env.find("%s"), {})
end)

T.test("a search folds ASCII case only", function()
  local env = make({ text("a", "École") })
  T.eq(env.find("école"), {})
  T.eq(env.find("cole"), { "a" })
end)

T.test("a search keeps the list order and finds a match at the very end of a long text", function()
  local env = make({ text("c", "x"), text("a", string.rep("y", 1048575) .. "x"), text("b", "x") })
  T.eq(env.find("x"), { "c", "a", "b" })
end)

T.test("the answer echoes src and seq and carries the rev the search started on", function()
  local env = make({ text("a", "x") })
  env.rev = 7
  env.ask("x", 42)
  env.releaseAll()
  T.eq(env.answers, { { src = "panel", req = 42, rev = 7, ids = { "a" } } })
end)

T.test("a list without a text is answered at once", function()
  local env = make({ image("b") })
  env.ask("x")
  T.eq({ #env.reads, env.answers[1].ids }, { 0, {} })
end)

T.test("one read is in flight, however many requests come", function()
  local env = make({ text("a", "one"), text("b", "two"), text("c", "three") })
  for seq = 1, 5 do
    env.ask(string.rep("t", 1) .. (seq == 5 and "w" or ""), seq)
  end
  T.eq(#env.reads, 1)
  env.releaseAll()
  T.eq(env.most, 1)
  T.eq(env.answers, { { src = "panel", req = 5, rev = 1, ids = { "b" } } }, "only the newest is answered")
end)

T.test("a newer request stops the older one in the middle of the list", function()
  local env = make({ text("a", "alpha"), text("b", "alpha beta"), text("c", "beta") })
  env.ask("alpha", 1)
  env.release()
  env.ask("beta", 2)
  env.releaseAll()
  T.eq(env.answers, { { src = "panel", req = 2, rev = 1, ids = { "b", "c" } } })
end)

T.test("an empty or blank query stops the search and is not answered", function()
  for _, blank in ipairs({ "", " \n" }) do
    local env = make({ text("a", "alpha"), text("b", "alpha") })
    env.ask("alpha", 1)
    env.ask(blank, 2)
    env.releaseAll()
    T.eq(env.answers, {})
  end
end)

T.test("a list that changes during a search starts it over on the new list", function()
  local env = make({ text("a", "x"), text("b", "x") })
  env.ask("x", 3)
  env.release()
  env.list, env.rev = { text("n", "x"), text("b", "x") }, 2
  env.search:listChanged()
  env.releaseAll()
  T.eq(env.answers, { { src = "panel", req = 3, rev = 2, ids = { "n", "b" } } })
  env.search:listChanged()
  T.eq(#env.reads, 0, "an answered search is over")
end)

T.test("a text that cannot be read is left out and logged by id", function()
  local env = make({ text("a", "x"), text("gone", false), text("b", "x") })
  T.eq(env.find("x"), { "a", "b" })
  T.eq(env.answers[1].partial, true, "the answer says that it is not complete")
  T.eq(#env.logs, 1)
  T.truthy(env.logs[1]:find("gone", 1, true))
end)

T.test("a match that is stopped ends the search at once: logged by id, the answer is partial", function()
  local env = make({ text("a", "x"), text("bad", {}), text("c", "x") }) -- string.lower raises on a table
  env.ask("x")
  env.release()
  env.release()
  T.eq(env.answers, { { src = "panel", req = 1, rev = 1, ids = { "a" }, partial = true } })
  T.eq({ #env.reads, #env.logs }, { 0, 1 })
  T.truthy(env.logs[1]:find("bad", 1, true))
  T.falsy(env.logs[1]:find("invalid argument", 1, true), "the error is not logged")
  T.eq(env.find("a"), {}, "the next search runs")
end)

T.test("the limit of a query is 256 bytes", function()
  T.eq(Search.MAX_QUERY_BYTES, 256)
end)

T.test("a refused read is tried again at the next tick", function()
  local env = make({ text("a", "x") })
  env.refuse = true
  env.ask("x")
  env.search:tick()
  T.eq({ #env.reads, #env.answers }, { 0, 0 })
  env.refuse = false
  env.search:tick()
  env.releaseAll()
  T.eq(env.answers[1].ids, { "a" })
end)

T.test("a read whose answer never comes does not block the search for ever", function()
  local env = make({ text("a", "x"), text("b", "x") })
  env.ask("x")
  local lost = table.remove(env.reads, 1)
  env.now = 1000
  env.search:tick()
  T.eq(#env.reads, 0, "still waiting")
  env.now = 60000
  env.search:tick()
  T.eq(#env.reads, 1, "asked again")
  lost.cb("x")
  T.eq(#env.reads, 1, "the late answer does nothing")
  env.releaseAll()
  T.eq(env.answers, { { src = "panel", req = 1, rev = 1, ids = { "a", "b" } } })
end)

T.test("a request that is not well formed or too long is rejected, logged without its query, and stops nothing", function()
  local env = make({ text("a", "secret") })
  local bad = {
    7,
    {},
    { query = "secret", src = "panel" },
    { query = "secret", seq = 1 },
    { query = 5, seq = 1, src = "panel" },
    { query = string.rep("s", Search.MAX_QUERY_BYTES + 1), seq = 1, src = "panel" },
  }
  for _, payload in ipairs(bad) do
    env.search:request(payload)
  end
  T.eq({ #env.reads, #env.answers, #env.logs }, { 0, 0, #bad })
  for _, line in ipairs(env.logs) do
    T.falsy(line:find("secret", 1, true))
  end
  env.ask(string.rep("s", Search.MAX_QUERY_BYTES))
  T.eq(#env.reads, 1, "the limit itself is accepted")
end)

T.finish()
