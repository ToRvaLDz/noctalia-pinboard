--!nonstrict
local T = require("./assert")
local Queue = require("../pinboard/lib/queue")

local function make()
  local clock = { now = 0 }
  local logs = {}
  local q = Queue.new({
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

T.finish()
