--!nonstrict
local T = require("./assert")
local historyView = require("../pinboard/lib/history_view")

-- Every constructor returns its props and children as they are: enough to find
-- the handlers of a tree.
local fakeUi = setmetatable({}, {
  __index = function()
    return function(props, children)
      return { props = props, children = children or {} }
    end
  end,
})

local KIT = {
  ui = fakeUi,
  tr = function(key)
    return key
  end,
  trp = function(key)
    return key
  end,
  view = {
    capChildren = function(_, children)
      return children
    end,
  },
}

local function handlersOf(node, out)
  if node.props.onClick ~= nil then
    table.insert(out, node.props.onClick)
  end
  for _, child in ipairs(node.children) do
    handlersOf(child, out)
  end
  return out
end

-- The host keeps the handlers of the last render after the panel closes, so a
-- handler that held its row model would keep the preview in memory.
T.test("the handlers hold the id of their entry, not its row model", function()
  local row = { id = "e1", isImage = false, locked = true, text = "a secret", time = "10:00" }
  local calls = {}
  local node = historyView.column(KIT, { rows = { row }, hidden = 0 }, {
    copy = function(id)
      table.insert(calls, "copy " .. id)
    end,
    pin = function(id)
      table.insert(calls, "pin " .. id)
    end,
  })
  local handlers = handlersOf(node, {})
  row.id = "read from the model"
  for _, handler in ipairs(handlers) do
    handler()
  end
  T.eq(calls, { "copy e1", "copy e1", "pin e1" }, "the row, its lock and the pin button")
end)

T.finish()
