--!nonstrict
local T = require("./assert")
local Queue = require("../pinboard/lib/queue")
local fakeNc = require("./fake_nc")

-- opts.later: how a job is started (default: at once, through the fake's own
-- loop); opts.onFail.
local function make(opts)
  opts = opts or {}
  local clock = { now = 0 }
  local logs = {}
  local q = Queue.new({
    later = opts.later or fakeNc.new().later,
    onFail = opts.onFail,
    now = function()
      return clock.now
    end,
    log = function(msg)
      table.insert(logs, msg)
    end,
    maxJobMs = 1000,
  })
  return q, clock, logs
end

T.test("jobs run one at a time in FIFO order", function()
  local q = make()
  local order, ctxs = {}, {}
  for i = 1, 3 do
    q:push(function(ctx)
      table.insert(order, i)
      ctxs[i] = ctx
    end)
  end
  T.eq(order, { 1 })
  ctxs[1].done()
  T.eq(order, { 1, 2 })
  ctxs[2].done()
  T.eq(order, { 1, 2, 3 })
end)

T.test("a job that finishes synchronously lets the next one run", function()
  local q = make()
  local order = {}
  for i = 1, 3 do
    q:push(function(ctx)
      table.insert(order, i)
      ctx.done()
    end)
  end
  T.eq(order, { 1, 2, 3 })
end)

T.test("an error at job start is logged and the queue moves on", function()
  local q, _, logs = make()
  local ran = false
  q:push(function()
    error("boom")
  end)
  q:push(function(ctx)
    ran = true
    ctx.done()
  end)
  T.truthy(ran)
  T.eq(#logs, 1)
  T.truthy(logs[1]:find("boom"))
end)

T.test("an error in a guarded callback ends the job and the queue moves on", function()
  local q, _, logs = make()
  local cb
  local ran = false
  q:push(function(ctx)
    cb = ctx.guard(function()
      error("late boom")
    end)
  end)
  q:push(function(ctx)
    ran = true
    ctx.done()
  end)
  T.falsy(ran)
  cb()
  T.truthy(ran)
  T.truthy(logs[1]:find("late boom"))
end)

T.test("a double done does not start two jobs", function()
  local q = make()
  local started = 0
  local first
  q:push(function(ctx)
    first = ctx
  end)
  q:push(function()
    started += 1
  end)
  q:push(function()
    started += 1
  end)
  first.done()
  first.done()
  T.eq(started, 1)
end)

T.test("guard passes arguments and runs only while the job is alive", function()
  local q = make()
  local seen = {}
  local ctx1, cb
  q:push(function(ctx)
    ctx1 = ctx
    cb = ctx.guard(function(a, b)
      table.insert(seen, a .. b)
    end)
  end)
  cb("x", "y")
  T.eq(seen, { "xy" })
  ctx1.done()
  cb("z", "z")
  T.eq(seen, { "xy" })
end)

T.test("alive is true while running and false once done", function()
  local q = make()
  local ctx1
  q:push(function(ctx)
    ctx1 = ctx
  end)
  T.truthy(ctx1.alive())
  ctx1.done()
  T.falsy(ctx1.alive())
end)

T.test("expire ends a job older than maxJobMs and starts the next", function()
  local q, clock, logs = make()
  local first
  local nextRan = false
  q:push(function(ctx)
    first = ctx
  end)
  q:push(function(ctx)
    nextRan = true
    ctx.done()
  end)
  clock.now = 1000
  q:expire()
  T.falsy(nextRan)
  clock.now = 1001
  q:expire()
  T.truthy(nextRan)
  T.falsy(first.alive())
  T.eq(#logs, 1)
end)

T.test("a late callback after expire does nothing", function()
  local q, clock = make()
  local acted = false
  local cb
  q:push(function(ctx)
    cb = ctx.guard(function()
      acted = true
    end)
  end)
  clock.now = 5000
  q:expire()
  cb()
  T.falsy(acted)
end)

T.test("expire with no job or a fresh job is a no-op", function()
  local q, clock = make()
  q:expire()
  local ctx1
  q:push(function(ctx)
    ctx1 = ctx
  end)
  clock.now = 10
  q:expire()
  T.truthy(ctx1.alive())
end)

-- One job per callback -------------------------------------------------------

-- A later() that keeps the functions; callback() runs the oldest one, as one
-- host callback does.
local function manual()
  local waiting = {}
  local function later(fn)
    table.insert(waiting, fn)
  end
  local function callback()
    local fn = table.remove(waiting, 1)
    if fn ~= nil then
      fn()
    end
  end
  return later, callback, waiting
end

T.test("a job starts in a callback of its own, never in the one that pushed it or ended the last", function()
  local later, callback, waiting = manual()
  local q = make({ later = later })
  local order = {}
  for i = 1, 3 do
    q:push(function(ctx)
      table.insert(order, i)
      ctx.done()
    end)
  end
  T.eq(order, {}, "nothing starts in the pushing callback")
  for i = 1, 3 do
    callback()
    T.eq(#order, i, "one job per callback")
  end
  T.eq({ order, #waiting }, { { 1, 2, 3 }, 0 })
end)

T.test("a job that ends in an async callback leaves the next one to a callback of its own", function()
  local later, callback = manual()
  local q = make({ later = later })
  local first, ran = nil, false
  q:push(function(ctx)
    first = ctx
  end)
  q:push(function()
    ran = true
  end)
  callback()
  first.done()
  T.falsy(ran)
  callback()
  T.truthy(ran)
end)

T.test("a start that was lost is asked for again by expire", function()
  local later, callback, waiting = manual()
  local q = make({ later = later })
  local ran = 0
  q:push(function(ctx)
    ran += 1
    ctx.done()
  end)
  table.clear(waiting) -- the host dropped it
  callback()
  T.eq(ran, 0)
  q:expire()
  callback()
  callback()
  T.eq(ran, 1)
end)

-- onFail --------------------------------------------------------------------

local function failures()
  local seen = {}
  return seen, function(name)
    table.insert(seen, name or "unnamed")
  end
end

T.test("onFail hears of a job that throws at its start, in a guarded callback, or expires, with its name", function()
  local seen, onFail = failures()
  local q, clock = make({ onFail = onFail })
  q:push(function()
    error("boom")
  end, "first")
  T.eq(seen, { "first" })
  local cb
  q:push(function(ctx)
    cb = ctx.guard(function()
      error("late boom")
    end)
  end, "second")
  cb()
  T.eq(seen, { "first", "second" })
  q:push(function() end)
  clock.now = 5000
  q:expire()
  T.eq(seen, { "first", "second", "unnamed" })
end)

T.test("onFail hears of a job that throws after it called done", function()
  local seen, onFail = failures()
  local q = make({ onFail = onFail })
  local ran = false
  q:push(function(ctx)
    ctx.done()
    error("killed on the way out")
  end, "x")
  q:push(function(ctx)
    ran = true
    ctx.done()
  end)
  T.eq({ seen, ran }, { { "x" }, true })
end)

T.test("onFail stays silent for a job that ends well and for a late callback", function()
  local seen, onFail = failures()
  local q = make({ onFail = onFail })
  local cb
  q:push(function(ctx)
    cb = ctx.guard(function()
      error("too late")
    end)
    ctx.done()
  end)
  cb()
  T.eq(seen, {})
end)

T.test("a job put in front by onFail runs before the ones that waited", function()
  local order = {}
  local q
  q = make({
    onFail = function()
      q:pushFront(function(ctx)
        table.insert(order, "repair")
        ctx.done()
      end)
    end,
  })
  local cb
  q:push(function(ctx)
    cb = ctx.guard(function()
      error("boom")
    end)
  end)
  q:push(function(ctx)
    table.insert(order, "waiting")
    ctx.done()
  end)
  cb()
  T.eq(order, { "repair", "waiting" })
end)

T.test("an onFail that throws does not stop the queue", function()
  local ran = false
  local q, _, logs = make({
    onFail = function()
      error("onFail boom")
    end,
  })
  q:push(function()
    error("boom")
  end)
  q:push(function(ctx)
    ran = true
    ctx.done()
  end)
  T.truthy(ran)
  T.truthy(logs[2]:find("onFail boom", 1, true))
end)

T.finish()
