--!nonstrict
-- FIFO job queue: one job runs at a time. A job is a function(ctx) with
--   ctx.done()     end the job (idempotent)
--   ctx.guard(fn)  wrap an async callback: it runs only while the job is
--                  alive, and an error in it is logged and ends the job
--   ctx.alive()    false once the job has ended (done, error or expired)
-- deps: now() -> ms, log(msg), maxJobMs.
local M = {}
M.__index = M

function M.new(deps)
  return setmetatable({ deps = deps, items = {}, current = nil, pumping = false }, M)
end

function M:finish(job)
  if not job.alive then
    return
  end
  job.alive = false
  if self.current == job then
    self.current = nil
  end
  self:pump()
end

function M:start(fn)
  local job = { alive = true, startedAt = self.deps.now() }
  local ctx = {}
  function ctx.done()
    self:finish(job)
  end
  function ctx.alive()
    return job.alive
  end
  function ctx.guard(cb)
    return function(...)
      if not job.alive then
        return
      end
      local ok, err = pcall(cb, ...)
      if not ok then
        self.deps.log("job callback failed: " .. tostring(err))
        self:finish(job)
      end
    end
  end
  self.current = job
  local ok, err = pcall(fn, ctx)
  if not ok then
    self.deps.log("job failed to start: " .. tostring(err))
    self:finish(job)
  end
end

-- Runs queued jobs until one stays open; reentrant calls are absorbed.
function M:pump()
  if self.pumping then
    return
  end
  self.pumping = true
  while self.current == nil and #self.items > 0 do
    self:start(table.remove(self.items, 1))
  end
  self.pumping = false
end

function M:push(fn)
  table.insert(self.items, fn)
  self:pump()
end

-- Watchdog, called from update(): ends a job that has hung past maxJobMs so
-- its late callbacks are ignored and the queue keeps moving.
function M:expire()
  local job = self.current
  if job ~= nil and self.deps.now() - job.startedAt > self.deps.maxJobMs then
    self.deps.log("job expired after " .. tostring(self.deps.maxJobMs) .. " ms")
    self:finish(job)
  end
end

return M
