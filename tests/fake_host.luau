--!nonstrict
-- Stub: the fake Noctalia host lands with the next commit. Every entry point
-- raises, so host_rules_spec.luau is red until the real one replaces this.
local M = {}

function M.args(...)
  error("fake host: not implemented", 2)
end

function M.new(entries)
  error("fake host: not implemented", 2)
end

return M
