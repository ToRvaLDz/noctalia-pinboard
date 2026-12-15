--!nonstrict
-- The UI half of the fake host: the host's `ui.*` prelude, a reader that sees a
-- rendered tree the way the host does (child cap, depth cap, callback props),
-- and a driver that acts on that tree the way the shell would. Every rule is
-- read from noctalia-v5 at tag v5.7.0 (git show v5.7.0:<file>); a host upgrade
-- means rechecking the cited lines.
local M = {}

-- v5.7.0:src/scripting/ui_prelude.h:12-41, copied verbatim: the host runs this
-- in every plugin thread before the entry loads. Constructors are plain table
-- taggers: { type, props or {}, children or {} } (line 15).
M.PRELUDE = [[
ui = {}
local function ctor(t)
  return function(props, children)
    return { type = t, props = props or {}, children = children or {} }
  end
end
ui.column = ctor("column")
ui.row = ctor("row")
ui.box = ctor("box")
ui.label = ctor("label")
ui.fillLabel = ctor("fill_label")
ui.glyph = ctor("glyph")
ui.image = ctor("image")
ui.colorPicker = ctor("color_picker")
ui.pixelStream = ctor("pixel_stream")
ui.separator = ctor("separator")
ui.spacer = ctor("spacer")
ui.progress = ctor("progress")
ui.ring = ctor("ring")
ui.button = ctor("button")
ui.graph = ctor("graph")
ui.input = ctor("input")
ui.markdown = ctor("markdown")
ui.select = ctor("select")
ui.segmented = ctor("segmented")
ui.slider = ctor("slider")
ui.toggle = ctor("toggle")
ui.scroll = ctor("scroll")
ui.dragSource = ctor("drag_source")
ui.dropZone = ctor("drop_zone")
]]

-- Runs the prelude inside an entry's env, as the host does for each thread.
function M.install(env)
  local chunk = loadstring(M.PRELUDE, "=ui_prelude")
  setfenv(chunk, env)
  chunk()
end

-- v5.7.0:src/scripting/plugin_bindings.cpp:397-398: at most 32 levels, at most
-- 256 children per node.
local MAX_DEPTH = 32
local MAX_CHILDREN = 256

-- Reads a rendered tree: plugin_bindings.cpp:551-638 (readUiTreeNode).
--   * a node deeper than MAX_DEPTH is dropped (555-558; the root is depth 0,
--     see 653), so the first node cut is at depth 33;
--   * children past MAX_CHILDREN are dropped (618-623);
--   * a callback prop may be a function or the name of a plugin global (598).
-- Returns { root, dropped, cut, byKey, keys }: `dropped` counts children past
-- the cap, `cut` counts nodes past the depth limit, `keys` lists the keys in
-- tree order. The first node with a given key wins.
function M.read(tree)
  if type(tree) ~= "table" then
    error("panel.render: expected a table", 2)
  end
  local out = { dropped = 0, cut = 0, byKey = {}, keys = {} }

  local function readNode(src, depth)
    if depth > MAX_DEPTH then
      out.cut += 1
      return nil
    end
    if type(src) ~= "table" or type(src.type) ~= "string" or src.type == "" then
      return nil
    end
    local node = { type = src.type, props = {}, children = {} }
    for name, value in pairs(type(src.props) == "table" and src.props or {}) do
      node.props[name] = value
    end
    local key = node.props.key
    if type(key) == "string" and out.byKey[key] == nil then
      out.byKey[key] = node
      table.insert(out.keys, key)
    end
    local kids = type(src.children) == "table" and src.children or {}
    local count = math.min(#kids, MAX_CHILDREN)
    out.dropped += #kids - count
    for i = 1, count do
      local child = readNode(kids[i], depth + 1)
      if child ~= nil then
        table.insert(node.children, child)
      end
    end
    return node
  end

  out.root = readNode(tree, 0)
  return out
end

-- The driver. `rt` is the panel runtime of the fake host: it provides
-- rt.ui (the last read tree), rt.env (the VM's globals) and rt:post(fn, opts).
-- An action is only enqueued; the callback runs on the next drain, with the
-- argument shapes the shell passes:
--   click       onClick()                     ui_tree_reconciler.cpp:1052-1058
--                                             (drag source: 1641-1643)
--   rightClick  onRightClick()                ui_tree_reconciler.cpp:2142-2144
--   type        onChange(value)               ui_tree_reconciler.cpp:2443-2446
--   drag        onDrop(payload, zone.value)   ui_tree_reconciler.cpp:1663-1665
--               and the drop controller, accepted only when the zone lists the
--               source's dragType (741-745).
-- Only a button's right click gives the callback a pointer context, which
-- panel.openContextMenu needs (plugin_bindings.cpp:848-854): the reconciler wires
-- setOnRightClickWithPointer on buttons alone (ui_tree_reconciler.cpp:2142-2155),
-- while a left click (1052-1058, drag source 1641-1643) and a drop (1663-1665)
-- pass the bare callback name. A right click on any other node is refused by the
-- driver: the host wires onRightClick on buttons only. (A pixel stream also takes
-- an onRightClick, without a pointer context; the plugin uses none, so the fake
-- leaves pixel streams out on purpose.)
function M.driver(rt)
  local drv = {}

  local function node(key)
    local read = rt.ui
    local found = read ~= nil and read.byKey[key] or nil
    if found == nil then
      error("no node with key '" .. tostring(key) .. "' in the rendered tree", 3)
    end
    return found
  end

  local function handler(found, prop, key)
    local cb = found.props[prop]
    if type(cb) == "string" then
      cb = rt.env[cb]
    end
    if type(cb) ~= "function" then
      error("node '" .. tostring(key) .. "' has no " .. prop .. " handler", 3)
    end
    return cb
  end

  function drv.click(key)
    local cb = handler(node(key), "onClick", key)
    rt:post(function()
      cb()
    end)
  end

  function drv.rightClick(key)
    local found = node(key)
    if found.type ~= "button" then
      error("node '" .. tostring(key) .. "' is a " .. found.type .. ", not a button: the host wires onRightClick on buttons only", 2)
    end
    local cb = handler(found, "onRightClick", key)
    rt:post(function()
      cb()
    end, { pointer = true })
  end

  function drv.type(key, text)
    local cb = handler(node(key), "onChange", key)
    rt:post(function()
      cb(text)
    end)
  end

  function drv.drag(sourceKey, zoneKey)
    local source, zone = node(sourceKey), node(zoneKey)
    local dragType = source.props.dragType
    local accepted = false
    for _, accept in ipairs(type(zone.props.accepts) == "table" and zone.props.accepts or {}) do
      accepted = accepted or accept == dragType
    end
    if not accepted then
      error("drop zone '" .. zoneKey .. "' does not accept drag type " .. tostring(dragType), 2)
    end
    local cb = handler(zone, "onDrop", zoneKey)
    local payload, value = source.props.payload, zone.props.value
    rt:post(function()
      cb(payload, value)
    end)
  end

  return drv
end

return M
