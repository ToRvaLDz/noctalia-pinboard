--!nonstrict
-- A fake Noctalia host that runs the real service.luau, panel.luau, widget.luau
-- and tile.luau.
--
-- Each entry is compiled with loadstring and given a private env (setfenv)
-- holding a fake `noctalia`, `ui`, `panel` and `require`, so the entry runs
-- unchanged. Several runtimes share one plugin: one state store, one clock,
-- one disk (tests/fake_nc.luau), one set of process, notification and
-- clipboard records. Time only moves through h:advance, and nothing runs
-- except inside h:drain: a callback never fires inline.
--
-- Every faked rule is read from noctalia-v5 at tag v5.7.0 and cited as
-- <file>:<line> (git -C noctalia-v5 show v5.7.0:<file>); a host upgrade means
-- rechecking the cited lines. The exception is the clipboard history, which
-- v5.7.0 does not have: its rules cite [API], the local branch commit
-- e0863556c of noctalia-clipboard-history (5.8.0 plus three commits). Where
-- the fake differs from the host on purpose the comment says so. What it does
-- not model: real thread interleaving, the 64-event mailbox, coalescing of
-- calls other than `update`, the 25 ms call budget itself (h:opsPerCallback
-- only groups the file calls per callback) and the unhealthy state, the accept
-- throttle of update(), time zones and locales (formatTime is UTC and C
-- locale), and what a killed process left behind (a spec scripts that through
-- the runner's effects).
local FakeNc = require("./fake_nc")
local Json = require("./fake_json")
local FakeUi = require("./fake_ui")
local pinsModel = require("../pinboard/lib/pins")
local viewLib = require("../pinboard/lib/view")

local M = {}
M.__index = M

-- The message of the host's budget interrupt (luau_host.cpp:3626-3631).
local KILLED = "exceeded its CPU budget"

local MISSING = "entry sources missing: run tests/run.sh"

-- The plugin id of pinboard/plugin.toml; a panel is addressed <id>:<entry id>.
local PLUGIN_ID = "torvaldz/pinboard"

-- luau_host.cpp:69-71 (timeout range), 73-74 (caps).
local MIN_TIMEOUT_MS = 50
local MAX_TIMEOUT_MS = 60000
local DEFAULT_TIMEOUT_MS = 5000
local MAX_PENDING_PER_RUNTIME = 8
local MAX_PROCESSES = 32
-- A host call that goes beyond this many events in one drain is a loop.
local MAX_DRAIN_EVENTS = 1000

-- notification_manager.h:35, luau_host.cpp:88-90, plugin_bindings.cpp:707-711.
local MAX_NOTIFY_ACTIONS = 6
local MAX_ID_BYTES = 128
local MAX_LABEL_BYTES = 512
local MAX_CALLBACK_BYTES = 128
local MAX_MENU_ITEMS = 64

-- The globals a Luau plugin sees besides the host's own.
local STD = {
  "assert", "error", "getmetatable", "ipairs", "next", "pairs", "pcall", "rawequal", "rawget", "rawlen", "rawset",
  "select", "setmetatable", "tonumber", "tostring", "type", "typeof", "xpcall", "string", "table", "math", "utf8",
  "bit32", "coroutine", "buffer",
}

-- The per-runtime cap on async reads, shared by readFileAsync and
-- clipboardEntryText; a slot frees when its callback runs (luau_host.cpp:75,
-- 2900, 3556-3560; [API] luau_host.cpp:74, 4054-4061).
local MAX_ASYNC_FILE_READS = 4

-- A panel's update() timer: plugin_panel.cpp:33.
local SECOND_TICK_MS = 1000

-- The clipboard history ([API] luau_host.cpp:1071-1130; the four error strings
-- script_runtime.cpp:239-262; the 200-byte preview clipboard_service.cpp:49,
-- 2210-2238 at v5.7.0, unchanged on the branch).
local PREVIEW_BYTES = 200
local HISTORY_ERRORS = {
  disabled = "clipboard history is disabled",
  missing = "no such clipboard entry",
  image = "clipboard entry is an image",
  unreadable = "cannot read clipboard entry",
}

-- buildTextPreview: the longest run of whole UTF-8 sequences within 200 bytes,
-- with line breaks and tabs turned into spaces.
local function previewOf(text)
  local limit = math.min(#text, PREVIEW_BYTES)
  local safe, i = 0, 1
  while i <= limit do
    local b = text:byte(i)
    local len = 1
    if b >= 0xF0 and b < 0xF8 then
      len = 4
    elseif b >= 0xE0 and b < 0xF0 then
      len = 3
    elseif b >= 0xC0 and b < 0xE0 then
      len = 2
    end
    if i - 1 + len > limit then
      break
    end
    safe = i - 1 + len
    i += len
  end
  return (text:sub(1, safe):gsub("[\n\r\t]", " "))
end

local RESULT_DEFAULTS = {
  exitCode = 0,
  stdout = "",
  stderr = "",
  timedOut = false,
  stdoutTruncated = false,
  stderrTruncated = false,
}

local function copyMap(t)
  local out = {}
  for k, v in pairs(t) do
    out[k] = v
  end
  return out
end

local function parentOf(path)
  return path:match("^(.*)/[^/]+$")
end

-- luau_host.cpp:1634-1639: a whole number prints without decimals, anything
-- else as std::to_string does (six).
local function numberText(n)
  if n == math.floor(n) and math.abs(n) < 2 ^ 63 then
    return string.format("%d", n)
  end
  return string.format("%f", n)
end

-- Marks a directory and every ancestor (std::filesystem::create_directories).
local function markDirs(dirs, path)
  local cur = ""
  for segment in path:gmatch("[^/]+") do
    cur = cur .. "/" .. segment
    dirs[cur] = true
  end
end

-- Entries ---------------------------------------------------------------

-- The entry kind of each runner name: widget is the bar widget ([[widget]]),
-- tile the control-center tile ([[shortcut]]); anything else is a service.
local ENTRY_KINDS = { panel = "panel", widget = "widget", tile = "shortcut" }

-- The entries the runner passes on the command line: -a service <src> panel
-- <src> widget <src> tile <src>. A bare `luau tests/host_*_spec.luau` has none
-- and fails right here.
function M.args(...)
  local args = { ... }
  local entries = {}
  for i = 1, #args, 2 do
    local name, src = args[i], args[i + 1]
    if type(name) == "string" and type(src) == "string" then
      entries[name] = {
        src = src,
        kind = ENTRY_KINDS[name] or "service",
        chunk = "@pinboard/" .. name .. ".luau",
      }
    end
  end
  if next(entries) == nil then
    error(MISSING, 2)
  end
  return entries
end

-- entries: name -> { src, kind = "service" | "panel", chunk }.
function M.new(entries)
  if type(entries) ~= "table" or next(entries) == nil then
    error(MISSING, 2)
  end
  local self = setmetatable({
    entries = entries,
    nc = FakeNc.new(), -- disk, failure injection, clock, commands, clipboard
    runtimes = {},
    order = {},
    rr = 0,
    state = {}, -- key -> JSON text (R1)
    watchers = {}, -- key -> list of { rt, hostId, cb }
    procs = {}, -- processes that have not been delivered yet
    inflight = 0, -- processes in flight across the plugin (R4)
    nextHostId = 1000,
    runner = nil, -- function(cmd, fs, timeoutMs) -> result | false | "hold" | { hang = true }
    runs = {}, -- every runAsync call, started or refused
    fileOps = {}, -- ordered { op, path, to?, ok } of every mutating file call (R10)
    opEvents = {}, -- parallel to fileOps: the number of the host callback each call ran in
    eventNo = 0, -- the callback running now: one per mailbox event (script_runtime.cpp:717-760)
    notes = {}, -- every notification shown
    copies = {}, -- every successful copyToClipboard
    warnings = {},
    violations = {}, -- host contract errors, re-raised by the next drain
    clipboardOk = true,
    kill = nil, -- the armed budget kill, see killAfter
    -- the history API: { kind = "missing" } (both functions read as nil, the
    -- default), { kind = "disabled" } (clipboardHistory() returns nil) or
    -- { kind = "list", entries }, see setHistory
    history = { kind = "missing" },
    historyImages = false, -- clipboardCopyEntry and ui.image clipboardEntry, see withHistoryImages
    entryCopies = {}, -- every clipboardCopyEntry id, in call order
    settingsOpens = {}, -- one row per noctalia.openSettings call
    holdReads = false, -- hold the answers of clipboardEntryText, see holdEntryReads
    heldReads = {}, -- { rt, hostId, deliver } in call order
    timeFormat = "{:%H:%M}", -- what noctalia.timeFormat() answers
    dataDir = "/data/torvaldz/pinboard",
    -- plugin.toml [[setting]] defaults
    settings = { max_image_mb = 10, export_dir = "~/Documents/Pinboard" },
    -- [[widget.setting]] defaults: seeded into widget runtimes only
    -- (plugin_manifest.cpp:474-523; manifest.mdx "Settings schema")
    widgetSettings = { show_count = false },
    home = "/home/torvaldz", -- $HOME as the host reads it for expandPath; nil or "" is unset
    config = {},
  }, M)
  self.nc.commands["wl-copy"] = true
  return self
end

-- Contract violations -------------------------------------------------------

-- A host call the real host rejects (luaL_error): raised into the entry, and
-- recorded, because an entry's pcall (the job queue wraps every job in one)
-- would swallow it. h:drain raises whatever is still recorded.
local function violation(h, msg)
  table.insert(h.violations, msg)
  error(msg, 3)
end

function M:takeViolations()
  local list = self.violations
  self.violations = {}
  return list
end

function M:_assertClean()
  if #self.violations > 0 then
    local list = self:takeViolations()
    error("host contract violations:\n  " .. table.concat(list, "\n  "), 0)
  end
end

-- Runtime ---------------------------------------------------------------

local Runtime = {}
Runtime.__index = Runtime

function Runtime:post(fn, opts)
  table.insert(self.mailbox, {
    fn = fn,
    hostId = opts ~= nil and opts.hostId or self.hostId,
    pointer = opts ~= nil and opts.pointer == true,
  })
end

-- The panel's second timer (plugin_panel.cpp:265, 278, 347-357, 386-390): it
-- runs only while the panel is open and asked for ticks with
-- panel.setWantsSecondTicks, starts when the panel opens or the flag is set,
-- and stops on close. restart: the flag was just set, which starts the timer
-- over (startRepeating).
function Runtime:_syncSecondTicks(restart)
  local on = self.wantsSecondTicks and self.isOpen
  if not on then
    self.secondTickAt = nil
  elseif restart or self.secondTickAt == nil then
    self.secondTickAt = self.h.nc.time + SECOND_TICK_MS
  end
end

-- A panel close is a request; the panel closes after the call and onClose is
-- enqueued next (plugin_bindings.cpp:700-704, plugin_panel.cpp:283-286).
function Runtime:_applyClose()
  if not self.closeRequested then
    return
  end
  self.closeRequested = false
  if self.isOpen then
    self.isOpen = false
    self:_syncSecondTicks(false)
    self:post(function()
      local onClose = self.env.onClose
      if type(onClose) == "function" then
        onClose()
      end
    end)
  end
end

-- The user dismisses the panel (a click outside, Escape): it closes and
-- onClose is enqueued, the same path a panel.close() request takes
-- (plugin_panel.cpp:283-286). A closed panel is left alone.
function Runtime:dismiss()
  self.closeRequested = true
  self:_applyClose()
end

-- One event. A result or event of an older VM carries the old hostId and
-- reaches no callback (script_runtime.cpp:774-791). An error is re-raised to
-- the spec, which is stricter than the host (it logs and carries on).
function Runtime:_runOne()
  local ev = table.remove(self.mailbox, 1)
  if ev.hostId ~= self.hostId then
    return
  end
  self.h.eventNo += 1
  self.pointer = ev.pointer
  local ok, err = pcall(ev.fn)
  self.pointer = false
  self:_applyClose()
  local toggles = self.toggles
  self.toggles = {}
  -- a budget kill outside any pcall ends the callback: the host logs it and
  -- carries on (luau_host.cpp callWithBudget)
  if not ok and tostring(err):find(KILLED, 1, true) == nil then
    error(err, 0)
  end
  -- togglePanel is a side effect applied after the callback returned
  -- (script_runtime.cpp:216-221; luau_host.cpp:778-786, 3790-3796)
  for _, entry in ipairs(toggles) do
    self.h:_togglePanel(entry)
  end
end

-- Calls a global of the current VM now, outside the mailbox.
function Runtime:call(name, ...)
  local fn = self.env[name]
  if type(fn) ~= "function" then
    error("no global function " .. tostring(name), 2)
  end
  return fn(...)
end

-- An IPC message: onIpc(event, payload) (the entries read payload as text).
function Runtime:ipc(event, payload)
  self:post(function()
    self:call("onIpc", event, payload or "")
  end)
end

-- The host's update timer. An update already queued absorbs the next one
-- (script_runtime.cpp:495-503).
function Runtime:tick()
  if type(self.env.update) ~= "function" or self.updateQueued then
    return
  end
  self.updateQueued = true
  self:post(function()
    self.updateQueued = false
    local update = self.env.update
    if type(update) == "function" then
      update()
    end
  end)
end

-- Opening the panel enqueues onOpen(context), "" when there is none
-- (plugin_panel.cpp:260-263, 570).
function Runtime:open(context)
  local given = context or ""
  self.isOpen = true
  self.openGen += 1
  self.openContext = given
  self:_syncSecondTicks(true)
  self:post(function()
    local onOpen = self.env.onOpen
    if type(onOpen) == "function" then
      onOpen(given)
    end
  end)
end

-- One display frame. A panel that asked for them (panel.setNeedsFrameTick) and
-- is open gets onFrameTick(deltaMs) with the delta as the text of "{:.3F}", and
-- frames that pile up before the script runs collapse into the latest one
-- (plugin_panel.cpp:299-309; the flag: plugin_bindings.cpp:672-676, 866).
function Runtime:frame(deltaMs)
  if not self.needsFrameTick or not self.isOpen then
    return
  end
  if self.framePending ~= nil then
    self.framePending.delta = deltaMs
    return
  end
  local pending = { delta = deltaMs }
  self.framePending = pending
  self:post(function()
    self.framePending = nil
    local onFrameTick = self.env.onFrameTick
    if type(onFrameTick) == "function" then
      onFrameTick(string.format("%.3f", pending.delta))
    end
  end)
end

-- Chooses an item of the open context menu. The click is ignored unless the
-- panel is open and still in the open generation that showed the menu
-- (plugin_panel.cpp:454-471); otherwise onActivate(itemId, context?) is
-- enqueued, found by name in the current VM.
function Runtime:menu(itemId)
  local menu = self.menuRequest
  if menu == nil then
    error("no context menu was opened", 2)
  end
  local known = false
  for _, item in ipairs(menu.items) do
    known = known or item.id == itemId
  end
  if not known then
    error("the menu has no item '" .. tostring(itemId) .. "'", 2)
  end
  if not self.isOpen or menu.openGen ~= self.openGen then
    return
  end
  self:post(function()
    local fn = self.env[menu.onActivate]
    if type(fn) ~= "function" then
      error("context menu: no global function " .. menu.onActivate)
    end
    if menu.context ~= nil then
      fn(itemId, menu.context)
    else
      fn(itemId)
    end
  end)
end

-- The bar widget calls onClick (left) and onRightClick (right)
-- (plugin_widget.cpp:160-179); the tile calls the same two
-- (plugin_shortcut.cpp:238-248). A widget's middle click is the host's own
-- settings binding and never reaches the script (widget_gesture_defaults.cpp
-- :14-18); the tile has no middle click. The call is only enqueued and takes
-- no arguments; a global the script does not define is skipped.
local POINTER_CALLS = {
  widget = { left = "onClick", right = "onRightClick" },
  shortcut = { left = "onClick", right = "onRightClick" },
}

function Runtime:tap(button)
  local calls = POINTER_CALLS[self.entry.kind]
  if calls == nil then
    error("tap: the " .. self.entry.kind .. " entry has no pointer calls", 2)
  end
  if button == "middle" and self.entry.kind == "widget" then
    return
  end
  local name = calls[button]
  if name == nil then
    error("tap: unknown button '" .. tostring(button) .. "'", 2)
  end
  self:post(function()
    local fn = self.env[name]
    if type(fn) == "function" then
      fn()
    end
  end)
end

function Runtime:click(key)
  self.drv.click(key)
end

function Runtime:rightClick(key)
  self.drv.rightClick(key)
end

-- The pointer enters (on) or leaves a node that has an onHover handler.
function Runtime:hover(key, on)
  self.drv.hover(key, on)
end

function Runtime:type(key, text)
  self.drv.type(key, text)
end

function Runtime:drag(sourceKey, zoneKey)
  self.drv.drag(sourceKey, zoneKey)
end

-- The node with this key in the last rendered tree, as the host reads it.
function Runtime:find(key)
  return self.ui ~= nil and self.ui.byKey[key] or nil
end

-- Keys in tree order, optionally only those starting with `prefix`.
function Runtime:keys(prefix)
  local out = {}
  for _, key in ipairs(self.ui ~= nil and self.ui.keys or {}) do
    if prefix == nil or key:sub(1, #prefix) == prefix then
      table.insert(out, key)
    end
  end
  return out
end

-- The text of every label in the last rendered tree, in tree order.
function Runtime:texts()
  local out = {}
  local function walk(node)
    if node.type == "label" and node.props.text ~= nil then
      table.insert(out, node.props.text)
    end
    for _, child in ipairs(node.children) do
      walk(child)
    end
  end
  if self.ui ~= nil and self.ui.root ~= nil then
    walk(self.ui.root)
  end
  return out
end

-- The noctalia table ---------------------------------------------------

local function requiredString(h, value, maxBytes, api, what)
  if type(value) ~= "string" or #value == 0 or #value > maxBytes then
    violation(h, string.format("%s: %s must contain 1..%d bytes", api, what, maxBytes))
  end
  return value
end

local function checkContext(h, context, api)
  local t = type(context)
  if t ~= "nil" and t ~= "boolean" and t ~= "number" and t ~= "string" then
    violation(h, api .. ": options.context must be a string, number, boolean, or nil")
  end
end

-- R6 notify / notifyError options (luau_host.cpp:877-942).
local function readNotifyOptions(h, options, api)
  if options == nil then
    return nil
  end
  if type(options) ~= "table" then
    violation(h, api .. ": bad argument #3 (table expected)")
  end
  local actions = type(options.actions) == "table" and options.actions or {}
  local count = #actions
  if count < 1 or count > MAX_NOTIFY_ACTIONS then
    violation(h, string.format("%s: options.actions must be an array of 1..%d actions", api, MAX_NOTIFY_ACTIONS))
  end
  local out, seen = { actions = {} }, {}
  for i = 1, count do
    local action = actions[i]
    if type(action) ~= "table" then
      violation(h, string.format("%s: actions[%d] must be a table", api, i))
    end
    local id = requiredString(h, action.id, MAX_ID_BYTES, api, string.format("actions[%d].id", i))
    if id == "inline-reply" then
      violation(h, string.format('%s: actions[%d].id "inline-reply" is reserved', api, i))
    end
    if seen[id] then
      violation(h, string.format('%s: duplicate action id "%s"', api, id))
    end
    seen[id] = true
    local label = requiredString(h, action.label, MAX_LABEL_BYTES, api, string.format("actions[%d].label", i))
    table.insert(out.actions, { id = id, label = label })
  end
  out.onAction = requiredString(h, options.onAction, MAX_CALLBACK_BYTES, api, "options.onAction")
  checkContext(h, options.context, api)
  out.context = options.context
  return out
end

-- panel.openContextMenu (plugin_bindings.cpp:735-859): returns false without a
-- pointer context, which only a pointer-driven callback has (848-854).
local function openContextMenu(h, rt, request)
  local api = "panel.openContextMenu"
  if type(request) ~= "table" then
    violation(h, api .. ": bad argument #1 (table expected)")
  end
  if type(request.onActivate) ~= "string" then
    violation(h, api .. ": onActivate must be a string")
  end
  requiredString(h, request.onActivate, MAX_CALLBACK_BYTES, api, "onActivate")
  local t = type(request.context)
  if t ~= "nil" and t ~= "boolean" and t ~= "number" and t ~= "string" then
    violation(h, api .. ": context must be a string, number, boolean, or nil")
  end
  if type(request.items) ~= "table" then
    violation(h, api .. ": items must be an array")
  end
  if #request.items < 1 or #request.items > MAX_MENU_ITEMS then
    violation(h, string.format("%s: items must contain 1..%d entries", api, MAX_MENU_ITEMS))
  end
  local items, ids, actionable = {}, {}, false
  for i, item in ipairs(request.items) do
    if type(item) ~= "table" then
      violation(h, string.format("%s: items[%d] must be a table", api, i))
    end
    if item.kind == nil or item.kind == "item" then
      local id = requiredString(h, item.id, MAX_ID_BYTES, api, string.format("items[%d].id", i))
      requiredString(h, item.label, MAX_LABEL_BYTES, api, string.format("items[%d].label", i))
      if ids[id] then
        violation(h, string.format("%s: duplicate item id '%s'", api, id))
      end
      ids[id] = true
      actionable = actionable or item.enabled ~= false
      table.insert(items, { id = id, label = item.label })
    end
  end
  if not actionable then
    violation(h, api .. ": items must contain at least one enabled action")
  end
  if not rt.pointer then
    return false
  end
  rt.menuRequest = {
    items = items,
    onActivate = request.onActivate,
    context = request.context,
    openGen = rt.openGen,
  }
  return true
end

-- The process half of runAsync (luau_host.cpp:300-337, 2857-2897).
local function clampTimeout(timeout)
  if type(timeout) ~= "number" or timeout ~= timeout or timeout == math.huge or timeout == -math.huge then
    return DEFAULT_TIMEOUT_MS
  end
  return math.floor(math.max(MIN_TIMEOUT_MS, math.min(MAX_TIMEOUT_MS, timeout)))
end

local function argvOf(h, cmd)
  if type(cmd) == "string" then
    -- a string runs through /bin/sh -c (302-307); an empty one has no argv
    return #cmd > 0 and { "/bin/sh", "-c", cmd } or {}
  elseif type(cmd) == "table" then
    local argv = {}
    for _, part in ipairs(cmd) do
      if type(part) ~= "string" then
        violation(h, "noctalia.runAsync: argv entries must be strings")
      end
      table.insert(argv, part)
    end
    return argv
  end
  violation(h, "bad argument #1 to 'runAsync' (expected a shell command string or argv table)")
end

local function startProcess(h, rt, hostId, cmd, cb, timeout)
  local argv = argvOf(h, cmd)
  if cb == nil then
    -- detached: true or false, never a callback, no slot (314-318). The runner
    -- is not consulted; no entry uses this form.
    table.insert(h.runs, { cmd = cmd, argv = argv, detached = true, rt = rt.name })
    return #argv > 0 and argv[1] ~= ""
  end
  if type(cb) ~= "function" then
    violation(h, "bad argument #2 to 'runAsync' (function expected)")
  end
  local ms = clampTimeout(timeout)
  local run = { cmd = cmd, argv = argv, timeout = ms, rt = rt.name, started = false }
  table.insert(h.runs, run)
  -- the two caps, at two scopes: callbacks pending in this runtime (2861), and
  -- processes alive across the plugin (2865-2874)
  if #argv == 0 or argv[1] == "" or rt.pending >= MAX_PENDING_PER_RUNTIME or h.inflight >= MAX_PROCESSES then
    return false
  end
  local script = nil
  if h.runner ~= nil then
    script = h.runner(cmd, h.nc, ms)
  end
  if script == false then
    return false -- could not start
  end
  run.started = true
  rt.pending += 1
  h.inflight += 1
  local now = h.nc.time
  local proc = { rt = rt, hostId = hostId, cb = cb, deadline = now + ms }
  if script == "hold" then
    proc.kind = "hold"
  elseif type(script) == "table" and script.hang then
    -- R5: ended when the clock reaches the deadline, see M:_expireHangs
    proc.kind = "hang"
    proc.effects = script.effects
  else
    proc.kind = "run"
    proc.ready = true
    proc.effects = type(script) == "table" and script.effects or nil
    proc.result = M.result(script)
  end
  table.insert(h.procs, proc)
  return true
end

-- The result table the callback gets (luau_host.cpp:3539-3545); `partial`
-- overrides the defaults, scripting keys are dropped.
function M.result(partial)
  local out = copyMap(RESULT_DEFAULTS)
  for k, v in pairs(type(partial) == "table" and partial or {}) do
    if k ~= "effects" and k ~= "hang" then
      out[k] = v
    end
  end
  return out
end

-- Delivers every process that has ended. The effects ran at exit; the process
-- count drops now (process.cpp exit, luau_host.cpp:2887); the callback is only
-- enqueued, and its runtime slot frees when it runs (3530). A result of an old
-- VM reaches no callback, yet it still ended and counted (script_runtime.cpp
-- :775-777; luau_host.cpp:2884-2889: a reload kills no process).
function M:settle()
  local i = 1
  while i <= #self.procs do
    local proc = self.procs[i]
    if proc.ready then
      table.remove(self.procs, i)
      if proc.effects ~= nil then
        proc.effects(self.nc)
      end
      self.inflight -= 1
      local rt = proc.rt
      if rt.hostId == proc.hostId then
        rt:post(function()
          rt.pending -= 1
          proc.cb(proc.result)
        end, { hostId = proc.hostId })
      end
    else
      i += 1
    end
  end
end

-- Processes held by the runner, waiting for h:release.
function M:held()
  local count = 0
  for _, proc in ipairs(self.procs) do
    if proc.kind == "hold" and not proc.ready then
      count += 1
    end
  end
  return count
end

-- Ends a held process: opts.result (merged over the defaults), opts.effects
-- (run at exit), opts.which (the nth held one, default the oldest).
function M:release(opts)
  opts = opts or {}
  local nth = opts.which or 1
  for _, proc in ipairs(self.procs) do
    if proc.kind == "hold" and not proc.ready then
      nth -= 1
      if nth == 0 then
        proc.ready = true
        proc.result = M.result(opts.result)
        proc.effects = opts.effects
        return
      end
    end
  end
  error("no held process to release", 2)
end

-- R5: a hang is ended once the clock reaches start + the clamped timeout.
-- Result { timedOut = true, exitCode = 143 }: SIGTERM then SIGKILL to the
-- whole process group (process.cpp:343-360, group set at 475), timedOut
-- (539), exit code 128 + signal (304-311). The kill rolls nothing back, so
-- the fake applies exactly the effects the runner scripted and invents none.
function M:_expireHangs()
  for _, proc in ipairs(self.procs) do
    if proc.kind == "hang" and not proc.ready and proc.deadline <= self.nc.time then
      proc.ready = true
      proc.result = M.result({ timedOut = true, exitCode = 128 + 15 })
    end
  end
end

function M:_nextDue(limit)
  local best = nil
  local function consider(at)
    if at <= limit and (best == nil or at < best) then
      best = at
    end
  end
  for _, rt in ipairs(self.order) do
    if rt.interval ~= nil then
      consider(rt.nextTick)
    end
    if rt.secondTickAt ~= nil then
      consider(rt.secondTickAt)
    end
  end
  for _, proc in ipairs(self.procs) do
    if proc.kind == "hang" and not proc.ready then
      consider(proc.deadline)
    end
  end
  return best
end

-- Moves the clock to now + ms, one due moment at a time: a tick at every whole
-- multiple of a runtime's interval (counted from when it was set), a panel's
-- second tick (every 1000 ms from its open), or a process deadline. At each moment it enqueues update() for the ticking runtimes, ends
-- the due hangs and drains, so callbacks see nowMs at that moment.
function M:advance(ms)
  local target = self.nc.time + ms
  while true do
    local at = self:_nextDue(target)
    if at == nil then
      break
    end
    self.nc.time = at
    for _, rt in ipairs(self.order) do
      if rt.interval ~= nil and rt.nextTick == at then
        rt.nextTick += rt.interval
        rt:tick()
      end
      if rt.secondTickAt == at then
        rt.secondTickAt += SECOND_TICK_MS
        rt:tick()
      end
    end
    self:_expireHangs()
    self:drain()
  end
  self.nc.time = target
end

-- The host's update timer for one runtime (or all), without a drain.
function M:tick(name)
  if name ~= nil then
    self.runtimes[name]:tick()
    return
  end
  for _, rt in ipairs(self.order) do
    rt:tick()
  end
end

function M:_pick()
  local n = #self.order
  for i = 1, n do
    local idx = (self.rr + i - 1) % n + 1
    if #self.order[idx].mailbox > 0 then
      self.rr = idx
      return self.order[idx]
    end
  end
  return nil
end

-- Runs events until every mailbox is empty: round-robin between runtimes, FIFO
-- within one. The host uses threads; a spec asserts only orders the protocol
-- guarantees. Raises on a loop, on an error inside a callback, and on any host
-- contract violation recorded since the last drain.
function M:drain()
  local events = 0
  while true do
    self:settle()
    for _, rt in ipairs(self.order) do
      rt:_applyClose()
    end
    local rt = self:_pick()
    if rt == nil then
      break
    end
    events += 1
    if events > MAX_DRAIN_EVENTS then
      error(string.format("drain did not settle after %d events (an event loop?)", MAX_DRAIN_EVENTS), 2)
    end
    rt:_runOne()
  end
  self:_assertClean()
end

-- Files -------------------------------------------------------------------

function M:putFile(path, bytes)
  local parent = parentOf(path)
  if parent ~= nil then
    markDirs(self.nc.dirs, parent)
  end
  self.nc.fs[path] = bytes
end

function M:file(path)
  return self.nc.fs[path]
end

function M:resetOps()
  self.fileOps = {}
  self.opEvents = {}
end

-- How many mutating file calls of kind `op` (every kind when nil) each host
-- callback made, in order, leaving out the callbacks that made none. The host
-- gives every mailbox event its own 25 ms CPU budget (script_runtime.cpp:54,
-- 639-646; luau_host.cpp:3500-3518, 4009-4015), so a spec that bounds this
-- bounds the work one budget has to cover.
function M:opsPerCallback(op)
  local counts, order = {}, {}
  for i, entry in ipairs(self.fileOps) do
    if op == nil or entry.op == op then
      local event = self.opEvents[i]
      if counts[event] == nil then
        counts[event] = 0
        table.insert(order, event)
      end
      counts[event] += 1
    end
  end
  local out = {}
  for i, event in ipairs(order) do
    out[i] = counts[event]
  end
  return out
end

function M:setConfig(key, value)
  self.config[key] = value
end

-- State (R1, R2) ----------------------------------------------------------

-- noctalia.state.set: the value is stored as a JSON copy and every watcher of
-- the key, in every runtime of the plugin and the setter's own, gets one
-- event per set carrying that set's JSON. There is no dedupe
-- (luau_host.cpp:1946-1956, plugin_state_store.cpp:12-30). A watcher only
-- enqueues onto its runtime's mailbox (script_runtime.cpp:639-646, 981-985).
function M:_stateSet(key, json)
  self.state[key] = json
  for _, watcher in ipairs(copyMap(self.watchers[key] or {})) do
    watcher.rt:post(function()
      -- the callback gets a freshly decoded copy (luau_host.cpp:3500-3518)
      watcher.cb((Json.decode(json)))
    end, { hostId = watcher.hostId })
  end
end

function M:_removeWatchers(rt)
  for key, list in pairs(self.watchers) do
    local kept = {}
    for _, watcher in ipairs(list) do
      if watcher.rt ~= rt then
        table.insert(kept, watcher)
      end
    end
    self.watchers[key] = kept
  end
end

-- Load, start and reload -----------------------------------------------

-- Clipboard history ([API] = noctalia-clipboard-history e0863556c) ----------

-- The history is missing (the default: both functions read as nil, a host
-- without the API), disabled (the functions exist, clipboardHistory() returns
-- nil and every read fails with "clipboard history is disabled"), or a list.
-- An entry is { id, text } or { id, image = true, size?, mime? }, plus
-- pinned?, at? (capturedAtMs, the clock by default) and unreadable? (its
-- decrypt fails). The list is in the order the API answers: the spec writes
-- it as the host would, locked entries first.
function M:historyMissing()
  self.history = { kind = "missing" }
end

function M:historyDisabled()
  self.history = { kind = "disabled" }
end

function M:setHistory(entries)
  local seen = {}
  for i, entry in ipairs(entries) do
    if type(entry.id) ~= "string" or entry.id == "" or seen[entry.id] then
      error("setHistory: entry " .. i .. " needs a unique non-empty id", 2)
    end
    seen[entry.id] = true
    if entry.image ~= true and type(entry.text) ~= "string" then
      error("setHistory: entry " .. entry.id .. " needs a text or image = true", 2)
    end
  end
  local copy = {}
  for i, entry in ipairs(entries) do
    copy[i] = copyMap(entry)
  end
  self.history = { kind = "list", entries = copy }
end

-- A host with the history images (noctalia-clipboard-history 3a70246d5):
-- clipboardCopyEntry exists while the history does. Without it the member reads
-- as nil, as on a build of the history API from before 3a70246d5.
function M:withHistoryImages(on)
  self.historyImages = on ~= false
end

-- Keeps the answers of clipboardEntryText until h:releaseEntryReads, so a spec
-- can let other events run first. A held read keeps its slot.
function M:holdEntryReads(on)
  self.holdReads = on ~= false
end

function M:heldEntryReads()
  return #self.heldReads
end

-- Delivers the oldest `count` held answers (all by default): each is enqueued
-- like any callback and runs on the next drain. The answer was fixed at the
-- call, whatever the history became meanwhile.
function M:releaseEntryReads(count)
  local n = count or #self.heldReads
  if n > #self.heldReads then
    error("releaseEntryReads: only " .. #self.heldReads .. " reads are held", 2)
  end
  for _ = 1, n do
    local held = table.remove(self.heldReads, 1)
    held.rt:post(held.deliver, { hostId = held.hostId })
  end
end

-- [API] luau_host.cpp:1078-1101.
local function historyList(h)
  if h.history.kind ~= "list" then
    return nil
  end
  local out = {}
  for i, entry in ipairs(h.history.entries) do
    local isImage = entry.image == true
    out[i] = {
      id = entry.id,
      mimeType = entry.mime or (isImage and "image/png" or "text/plain"),
      preview = isImage and "" or previewOf(entry.text),
      byteSize = isImage and (entry.size or 0) or #entry.text,
      capturedAtMs = entry.at or h.nc.time,
      isImage = isImage,
      pinned = entry.pinned == true,
    }
  end
  return out
end

-- The lookup of a read, as the host's main thread answers it
-- ([API] script_runtime.cpp:239-262): (text, nil) or (nil, error).
local function historyAnswer(h, id)
  if h.history.kind ~= "list" then
    return nil, HISTORY_ERRORS.disabled
  end
  for _, entry in ipairs(h.history.entries) do
    if entry.id == id then
      if entry.image == true then
        return nil, HISTORY_ERRORS.image
      elseif entry.unreadable == true then
        return nil, HISTORY_ERRORS.unreadable
      end
      return entry.text, nil
    end
  end
  return nil, HISTORY_ERRORS.missing
end

-- [API] luau_host.cpp:1103-1130. An empty id raises; the call returns false
-- when the runtime already has 4 reads outstanding (the cap readFileAsync
-- shares). The answer reaches the callback through the mailbox, like a file read.
function M:_historyBindings(rt, hostId)
  local h = self
  return {
    clipboardHistory = function()
      return historyList(h)
    end,
    -- luau_host.cpp luau_clipboardCopyEntry: false for an empty id, else true;
    -- the copy itself runs on the main thread after the callback
    clipboardCopyEntry = function(id)
      if type(id) ~= "string" then
        violation(h, "bad argument #1 to 'clipboardCopyEntry' (string expected)")
      end
      if id == "" then
        return false
      end
      table.insert(h.entryCopies, id)
      return true
    end,
    clipboardEntryText = function(id, cb)
      if type(id) ~= "string" then
        violation(h, "bad argument #1 to 'clipboardEntryText' (string expected)")
      elseif id == "" then
        violation(h, "bad argument #1 to 'clipboardEntryText' (expected a non-empty clipboard entry id)")
      elseif type(cb) ~= "function" then
        violation(h, "bad argument #2 to 'clipboardEntryText' (function expected)")
      end
      local counted = hostId == rt.hostId
      if counted and rt.fileReads >= MAX_ASYNC_FILE_READS then
        return false
      end
      if counted then
        rt.fileReads += 1
      end
      -- the host looks the entry up right after the calling callback returns
      -- ([API] script_runtime.cpp:239-262); the mailbox only delays the delivery
      local text, err = historyAnswer(h, id)
      local function deliver()
        if counted then
          rt.fileReads -= 1
        end
        if text ~= nil then
          cb(text, nil)
        else
          cb(nil, err)
        end
      end
      if h.holdReads then
        table.insert(h.heldReads, { rt = rt, hostId = hostId, deliver = deliver })
      else
        rt:post(deliver, { hostId = hostId })
      end
      return true
    end,
  }
end

-- noctalia.formatTime (luau_host.cpp:1110-1137 over time_format.cpp:405-418,
-- 70-88, 226-279). Only strftime-style patterns are modelled, plain or inside
-- "{:...}" fields, and only the specifiers below: anything else raises, so a
-- plugin that picks a pattern the fake cannot check is noticed. Unlike the host
-- it is UTC and the C locale (the harness has no zone).
local STRFTIME_SPECS = { H = true, M = true, S = true, d = true, m = true, b = true, B = true, Y = true, y = true, a = true, A = true, I = true, p = true }

local function strftimeUtc(h, spec, seconds)
  local out, i = {}, 1
  while i <= #spec do
    local c = spec:sub(i, i)
    if c ~= "%" or i == #spec then
      table.insert(out, c)
      i += 1
    else
      local nextChar = spec:sub(i + 1, i + 1)
      local flag = nil
      if nextChar == "-" and i + 2 <= #spec then
        flag = "-"
        nextChar = spec:sub(i + 2, i + 2)
      end
      local width = flag == "-" and 3 or 2
      if nextChar == "%" and flag == nil then
        table.insert(out, "%")
      elseif nextChar == "e" and flag == nil then
        table.insert(out, string.format("%2d", os.date("!*t", seconds).day))
      elseif flag == "-" and (nextChar == "d" or nextChar == "H" or nextChar == "m" or nextChar == "I") then
        local t = os.date("!*t", seconds)
        local value = ({ d = t.day, H = t.hour, m = t.month, I = (t.hour + 11) % 12 + 1 })[nextChar]
        table.insert(out, tostring(value))
      elseif flag == nil and STRFTIME_SPECS[nextChar] then
        table.insert(out, os.date("!%" .. nextChar, seconds))
      else
        violation(h, "formatTime: the fake does not model %" .. (flag or "") .. nextChar)
      end
      i += width
    end
  end
  return table.concat(out)
end

local function formatUtc(h, pattern, seconds)
  local fmt = pattern:gsub("\\n", "\n")
  if fmt == "" then
    return ""
  end
  local usesCompat = fmt:find("%-", 1, true) ~= nil or (fmt:find("%", 1, true) ~= nil and (fmt:find("{", 1, true) == nil or fmt:find("{:", 1, true) ~= nil))
  if not usesCompat then
    violation(h, "formatTime: the fake models only strftime-style patterns")
  end
  if fmt:find("{", 1, true) == nil then
    return strftimeUtc(h, fmt, seconds)
  end
  local out, i = {}, 1
  while i <= #fmt do
    local two = fmt:sub(i, i + 1)
    if two == "{{" or two == "}}" then
      table.insert(out, fmt:sub(i, i))
      i += 2
    elseif fmt:sub(i, i) ~= "{" then
      table.insert(out, fmt:sub(i, i))
      i += 1
    else
      local close = fmt:find("}", i + 1, true)
      local colon = close ~= nil and fmt:find(":", i + 1, true) or nil
      local percent = colon ~= nil and fmt:find("%", colon + 1, true) or nil
      if close == nil or colon == nil or colon > close or percent == nil or percent > close then
        violation(h, "formatTime: the fake models only {:%...} fields")
      end
      table.insert(out, strftimeUtc(h, fmt:sub(percent, close - 1), seconds))
      i = close + 1
    end
  end
  return table.concat(out)
end

-- Everything an entry can call. Each VM gets its own table, built for its own
-- hostId; the strict metatable makes any member that is not faked raise.
function M:_bindings(rt, hostId)
  local h = self
  local nc = {}

  -- R1/R2 state: set, get (a decoded copy, or nil; luau_host.cpp:1958-1977),
  -- watch (no initial event: plugin_state_store.cpp:45-49).
  nc.state = {
    set = function(key, ...)
      if type(key) ~= "string" then
        violation(h, "bad argument #1 to 'set' (string expected)")
      end
      local value = ...
      h:_stateSet(key, Json.encode(value))
    end,
    get = function(key)
      if type(key) ~= "string" then
        violation(h, "bad argument #1 to 'get' (string expected)")
      end
      table.insert(rt.reads, key)
      local json = h.state[key]
      if json == nil then
        return nil
      end
      return (Json.decode(json))
    end,
    watch = function(key, cb)
      if type(key) ~= "string" or type(cb) ~= "function" then
        violation(h, "bad argument to 'watch' (string, function expected)")
      end
      h.watchers[key] = h.watchers[key] or {}
      table.insert(h.watchers[key], { rt = rt, hostId = hostId, cb = cb })
    end,
  }

  -- R4 runAsync (luau_host.cpp:300-337): string (/bin/sh -c), argv table, or
  -- no callback for detached.
  nc.runAsync = function(cmd, cb, timeout)
    return startProcess(h, rt, hostId, cmd, cb, timeout)
  end

  -- R6 notifications (luau_host.cpp:944-966). A click is h:action.
  -- Stricter than the host on purpose: title and body must be strings here,
  -- while the host's luaL_checkstring/optstring also accept numbers (945-946).
  local function notifier(kind, api)
    return function(title, body, options)
      if type(title) ~= "string" then
        violation(h, api .. ": bad argument #1 (string expected)")
      end
      if body ~= nil and type(body) ~= "string" then
        violation(h, api .. ": bad argument #2 (string expected)")
      end
      local parsed = readNotifyOptions(h, options, api)
      table.insert(h.notes, {
        kind = kind,
        title = title,
        body = body or "",
        options = parsed,
        rt = rt.name,
      })
    end
  end
  nc.notify = notifier("info", "noctalia.notify")
  nc.notifyError = notifier("error", "noctalia.notifyError")

  -- R7 (luau_host.cpp:968-985): false when the text or the mime is empty.
  -- Stricter than the host on purpose: both must be strings, while the host's
  -- luaL_checkstring also accepts numbers (968-972).
  nc.copyToClipboard = function(text, mime)
    if type(text) ~= "string" or type(mime) ~= "string" then
      violation(h, "bad argument to 'copyToClipboard' (string expected)")
    end
    if #text == 0 or #mime == 0 or not h.clipboardOk then
      return false
    end
    table.insert(h.copies, { text = text, mime = mime })
    return true
  end

  -- R10 files. Shapes: a value, or (false|nil, err). Every mutating call is
  -- traced, failed or not.
  local function trace(op, path, ok, to)
    local entry = { op = op, path = path, ok = ok == true }
    entry.to = to
    table.insert(h.fileOps, entry)
    table.insert(h.opEvents, h.eventNo)
  end
  nc.readFile = function(path) -- luau_host.cpp:1329
    return h.nc.readFile(path)
  end
  -- luau_host.cpp:1391: O_CREAT | O_TRUNC (1405), so a missing directory fails.
  nc.writeFile = function(path, contents)
    local parent = parentOf(path)
    local ok, err
    if parent ~= nil and parent ~= "" and not h.nc.dirs[parent] then
      ok, err = false, "cannot open file for writing"
    else
      ok, err = h.nc.writeFile(path, contents)
    end
    trace("write", path, ok)
    if ok then
      return true
    end
    return false, err
  end
  nc.mkdirAll = function(path) -- luau_host.cpp:1431: every ancestor
    local ok, err = h.nc.mkdirAll(path)
    if ok then
      markDirs(h.nc.dirs, path)
    end
    trace("mkdir", path, ok)
    if ok then
      return true
    end
    return false, err
  end
  nc.removeFile = function(path) -- luau_host.cpp:1458
    local ok, err = h.nc.removeFile(path)
    trace("remove", path, ok)
    if ok then
      return true
    end
    return false, err
  end
  nc.renameFile = function(from, to) -- luau_host.cpp:1484
    local parent = parentOf(to)
    local ok, err
    if parent ~= nil and parent ~= "" and not h.nc.dirs[parent] then
      ok, err = false, h.nc.noEntry
    else
      ok, err = h.nc.renameFile(from, to)
    end
    trace("rename", from, ok, to)
    if ok then
      return true
    end
    return false, err
  end
  nc.fileInfo = function(path) -- luau_host.cpp:1509
    return h.nc.fileInfo(path)
  end
  nc.fileExists = function(path) -- luau_host.cpp:1551
    return h.nc.fileExists(path)
  end
  nc.listDir = function(path) -- luau_host.cpp:1565: files and directories
    local names, err = h.nc.listDir(path)
    if names == nil then
      return nil, err
    end
    local out = copyMap(names)
    for dir in pairs(h.nc.dirs) do
      if parentOf(dir) == path then
        table.insert(out, dir:match("[^/]+$"))
      end
    end
    table.sort(out)
    return out, nil
  end
  -- luau_host.cpp:1352, 2899-2930, 3550-3575: delivered through the mailbox.
  -- At most MAX_ASYNC_FILE_READS are outstanding per runtime (2900), shared with
  -- clipboardEntryText; false when full. The slot frees when the callback runs.
  nc.readFileAsync = function(path, cb)
    if type(path) ~= "string" or type(cb) ~= "function" then
      violation(h, "bad argument to 'readFileAsync' (string, function expected)")
    end
    -- a call from a VM that was reloaded away is never delivered and holds no slot
    local counted = hostId == rt.hostId
    if counted and rt.fileReads >= MAX_ASYNC_FILE_READS then
      return false
    end
    if counted then
      rt.fileReads += 1
    end
    rt:post(function()
      if counted then
        rt.fileReads -= 1
      end
      local contents, err = h.nc.readFile(path)
      cb(contents, err)
    end, { hostId = hostId })
    return true
  end
  -- luau_host.cpp:1606-1630: creates the directory and returns it.
  -- nil and an error when it cannot be created (h.noDataDir).
  nc.pluginDataDir = function()
    if h.noDataDir then
      return nil, "cannot create the data dir"
    end
    markDirs(h.nc.dirs, h.dataDir)
    return h.dataDir
  end

  -- R11 other bindings.
  -- An entry-level setting (a widget's show_count) takes its override from the
  -- instance (rt.config) only, a plugin-level one from the plugin (h.config)
  -- only: seedEntrySettings reads the entry's declared fields and
  -- mergePluginSettings the plugin's, skipping keys the entry declared
  -- (plugin_manifest.cpp:944-958, 1109-1120). An override of the other scope is
  -- ignored.
  nc.getConfig = function(key) -- plugin_bindings.cpp:903-925
    local entryDefault = nil
    if rt.entry.kind == "widget" then
      entryDefault = h.widgetSettings[key]
    end
    if entryDefault ~= nil then
      if rt.config[key] ~= nil then
        return rt.config[key]
      end
      return entryDefault
    end
    local default = h.settings[key]
    if default == nil then
      table.insert(h.warnings, "plugin read undeclared setting '" .. tostring(key) .. "'")
      return nil
    end
    if h.config[key] ~= nil then
      return h.config[key]
    end
    return default
  end
  -- luau_host.cpp:778-786: a panel id, applied after the callback. Stricter
  -- than the host on purpose: an id that is not a started panel of this plugin
  -- raises here. The host only logs a warning and opens nothing
  -- (application_services.cpp:743 hands the id to PanelManager::togglePanel,
  -- panel_manager.cpp:1851-1866, whose openPanel finds no such panel and
  -- returns at 673-677).
  nc.togglePanel = function(panelId)
    if type(panelId) ~= "string" then
      violation(h, "bad argument #1 to 'togglePanel' (string expected)")
    end
    local prefix = PLUGIN_ID .. ":"
    local entry = panelId:sub(1, #prefix) == prefix and panelId:sub(#prefix + 1) or nil
    local target = entry ~= nil and h.entries[entry] or nil
    if target == nil or target.kind ~= "panel" or h.runtimes[entry] == nil then
      violation(h, "togglePanel: no started panel '" .. panelId .. "'")
    end
    table.insert(rt.toggles, entry)
  end
  -- luau_host.cpp luau_openSettings: no arguments; the host opens the calling
  -- plugin's own settings page and closes any open panel (plugin API level 15)
  nc.openSettings = function(...)
    if select("#", ...) > 0 then
      violation(h, "openSettings takes no arguments")
    end
    table.insert(h.settingsOpens, rt.entry.kind)
  end
  nc.log = function(msg) -- luau_host.cpp:290-297
    if type(msg) == "number" then
      msg = tostring(msg) -- luaL_checkstring converts numbers
    end
    if type(msg) ~= "string" then
      violation(h, "bad argument #1 to 'log' (string expected)")
    end
    table.insert(rt.logs, msg)
  end
  -- luau_host.cpp:1667-1676. On purpose unlike the host: it returns the key
  -- (translations are not under test) and records the substitutions.
  nc.tr = function(key, subst)
    table.insert(rt.trCalls, { key = key, subst = subst })
    return key
  end
  -- luau_host.cpp:1102-1108 over FileUtils::expandUserPath (lib/util/file_utils.h
  -- :47-60): a leading "~" or "~/" becomes $HOME; "~user", variables and plain
  -- paths stay, and so does every path while HOME is unset or empty.
  nc.expandPath = function(path)
    if type(path) ~= "string" then
      violation(h, "bad argument #1 to 'expandPath' (string expected)")
    end
    local home = h.home
    if path:sub(1, 1) ~= "~" or home == nil or home == "" then
      return path
    elseif #path == 1 then
      return home
    elseif path:sub(2, 2) == "/" then
      return home .. "/" .. path:sub(3)
    end
    return path
  end
  -- luau_host.cpp:1678-1696 (numberToString 1634-1639, substitutions 1642-1664):
  -- the count joins the substitutions as text, and the key picks <key>.one or
  -- <key>.other when the translations have it. Like tr, this returns the key and
  -- records the call; "plural" marks it.
  nc.trp = function(key, count, subst)
    if type(key) ~= "string" then
      violation(h, "bad argument #1 to 'trp' (string expected)")
    end
    if type(count) ~= "number" then
      violation(h, "bad argument #2 to 'trp' (number expected)")
    end
    local text = {}
    for k, v in pairs(type(subst) == "table" and subst or {}) do
      if type(k) == "string" then
        if type(v) == "string" then
          text[k] = v
        elseif type(v) == "number" then
          text[k] = numberText(v)
        elseif type(v) == "boolean" then
          text[k] = tostring(v)
        end
      end
    end
    text.count = numberText(count)
    table.insert(rt.trCalls, { key = key, plural = true, count = count, subst = text })
    return key
  end
  nc.commandExists = function(name) -- luau_host.cpp:366
    return h.nc.commands[name] == true
  end
  nc.nowMs = function() -- luau_host.cpp:630
    return h.nc.time
  end
  -- luau_host.cpp:1110-1137: unix seconds (the current time when nil), and an
  -- optional zone name, which the fake does not model. timeFormat answers the
  -- shell's clock pattern, "{:%H:%M}" by default (1139-1147).
  nc.formatTime = function(pattern, seconds, zone)
    if type(pattern) ~= "string" then
      violation(h, "bad argument #1 to 'formatTime' (string expected)")
    end
    if seconds ~= nil and (type(seconds) ~= "number" or seconds ~= seconds or math.abs(seconds) == math.huge) then
      violation(h, "bad argument #2 to 'formatTime' (expected finite unix timestamp)")
    end
    if zone ~= nil and zone ~= "" and zone ~= "UTC" then
      violation(h, "formatTime: the fake models only UTC")
    end
    return formatUtc(h, pattern, math.floor((seconds or h.nc.time / 1000)))
  end
  nc.timeFormat = function()
    return h.timeFormat ~= "" and h.timeFormat or "{:%H:%M}"
  end
  nc.clipboardText = function() -- luau_host.cpp:1077
    return h.nc.clipboard
  end
  nc.json = { -- luau_host.cpp:2431-2473
    encode = function(value)
      return Json.encode(value)
    end,
    decode = function(text)
      local value, err = Json.decode(text)
      if err ~= nil then
        return nil, err
      end
      return value
    end,
  }
  -- luau_host.cpp:1166-1172; the tick counts from when the interval is set.
  -- Stricter than the host on purpose in a panel: a panel host never reads the
  -- interval and ticks only after panel.setWantsSecondTicks, on a 1000 ms timer
  -- (plugin_panel.cpp:347-357; script_runtime.cpp:306, 500-503), so a panel
  -- that relied on it would pass here on a mechanism the host lacks.
  nc.setUpdateInterval = function(ms)
    if type(ms) ~= "number" then
      violation(h, "bad argument #1 to 'setUpdateInterval' (number expected)")
    end
    if rt.entry.kind == "panel" then
      violation(h, "setUpdateInterval does nothing in a panel: use panel.setWantsSecondTicks")
    end
    if hostId ~= rt.hostId then
      return
    end
    local whole = math.floor(ms)
    if whole <= 0 then
      rt.interval, rt.nextTick = nil, nil
    else
      rt.interval, rt.nextTick = whole, h.nc.time + whole
    end
  end

  -- The history API exists only on a host that has it: while the history is
  -- missing both members read as nil, and a script detects them at call time.
  local history = h:_historyBindings(rt, hostId)
  nc = h:_killable(rt, nc, "")
  nc.state = h:_killable(rt, nc.state, "state.")
  nc.json = h:_killable(rt, nc.json, "json.")
  return setmetatable(nc, {
    __index = function(_, member)
      if member == "clipboardHistory" or member == "clipboardEntryText" then
        if h.history.kind == "missing" then
          return nil
        end
        return history[member]
      end
      if member == "clipboardCopyEntry" then
        if h.history.kind == "missing" or not h.historyImages then
          return nil
        end
        return history[member]
      end
      violation(h, "unfaked host call noctalia." .. tostring(member))
    end,
  })
end

-- panel.* (plugin_bindings.cpp:640-705, 861-868).
function M:_panelBindings(rt)
  local h = self
  return {
    render = function(tree)
      rt.ui = FakeUi.read(tree)
      rt.renders += 1
    end,
    close = function()
      rt.closeRequested = true
    end,
    openContextMenu = function(request)
      return openContextMenu(h, rt, request)
    end,
    -- plugin_bindings.cpp:672-676, 866: the flag; ticks only reach an open panel.
    setNeedsFrameTick = function(needs)
      rt.needsFrameTick = needs ~= nil and needs ~= false
    end,
    -- plugin_bindings.cpp:662-668, 865; plugin_panel.cpp:347-357, 386-390. The
    -- host applies the flag after the callback returns; the fake applies it at
    -- the call, which a spec cannot tell apart.
    setWantsSecondTicks = function(wants)
      rt.wantsSecondTicks = wants ~= nil and wants ~= false
      rt:_syncSecondTicks(true)
    end,
  }
end

-- What a bar widget shows, as the host keeps it: no text hides the label
-- (plugin_widget.cpp:418-429); setGlyph shows the glyph (431-453). A tooltip
-- is a string or rows; an empty string, nil or no rows clears it
-- (plugin_bindings.cpp:147-190, plugin_widget.cpp:495-516).
local function widgetPresentation(previous)
  return { text = "", tooltip = previous ~= nil and previous.tooltip or nil }
end

local function tooltipOf(h, value)
  if value == nil or value == "" then
    return nil
  elseif type(value) == "string" then
    return value
  elseif type(value) ~= "table" then
    violation(h, "barWidget.setTooltip: expected string, row table, or nil")
  end
  local rows = {}
  for _, row in ipairs(value) do
    if type(row) == "table" then
      local key, text = row.key or row[1] or "", row.value or row[2] or ""
      if key ~= "" or text ~= "" then
        table.insert(rows, { key = key, value = text })
      end
    end
  end
  return #rows > 0 and rows or nil
end

-- barWidget.* (plugin_bindings.cpp:254-270). Only what the plugin's widget
-- needs is faked and every other member raises, so a render() tree or an image
-- is noticed (the mockup gate of the plan rests on the widget never drawing its
-- own tree). The patch is recorded at the call; the host applies it after the
-- callback, which a spec cannot tell apart. Stricter than the host on purpose:
-- setText and setGlyph take strings only (luaL_checklstring also accepts
-- numbers, 38-55).
function M:_widgetBindings(rt)
  local h = self
  local function checkString(value, api)
    if type(value) ~= "string" then
      violation(h, "barWidget." .. api .. ": bad argument #1 (string expected)")
    end
    return value
  end
  return setmetatable({
    setText = function(text)
      rt.shown.text = checkString(text, "setText")
    end,
    setGlyph = function(name)
      rt.shown.glyph = checkString(name, "setGlyph")
    end,
    setTooltip = function(value)
      rt.shown.tooltip = tooltipOf(h, value)
    end,
    clearTooltip = function()
      rt.shown.tooltip = nil
    end,
  }, {
    __index = function(_, member)
      violation(h, "unfaked host call barWidget." .. tostring(member))
    end,
  })
end

-- shortcut.* (plugin_bindings.cpp:274-321): one icon sets both states.
function M:_shortcutBindings(rt)
  local h = self
  return setmetatable({
    setLabel = function(label)
      if type(label) ~= "string" then
        violation(h, "shortcut.setLabel: bad argument #1 (string expected)")
      end
      rt.shown.label = label
    end,
    setIcon = function(on, off)
      if type(on) ~= "string" then
        violation(h, "shortcut.setIcon: bad argument #1 (string expected)")
      end
      rt.shown.iconOn = on
      rt.shown.iconOff = type(off) == "string" and off or on
    end,
    setActive = function(active)
      rt.shown.active = active ~= nil and active ~= false
    end,
    setEnabled = function(enabled)
      rt.shown.enabled = enabled ~= nil and enabled ~= false
    end,
  }, {
    __index = function(_, member)
      violation(h, "unfaked host call shortcut." .. tostring(member))
    end,
  })
end

-- The CPU budget's kill, scripted: the next call of noctalia.<api> in runtime
-- `name` (for which match(...) holds, when given) completes and then raises
-- once, as interruptIfBudgetExceeded does at the first step of the script after
-- a native call that overran (luau_host.cpp:3616-3632). The interrupt turns the
-- budget off, so what runs after a pcall caught it is not stopped again.
function M:killAfter(name, api, match)
  self.kill = { name = name, api = api, match = match }
end

function M:_checkKill(rt, api, ...)
  local kill = self.kill
  if kill ~= nil and kill.name == rt.name and kill.api == api and (kill.match == nil or kill.match(...)) then
    self.kill = nil
    error(KILLED, 0)
  end
end

-- `members` with every function followed by the check above.
function M:_killable(rt, members, prefix)
  local out = {}
  for member, value in pairs(members) do
    out[member] = value
    if type(value) == "function" then
      out[member] = function(...)
        local results = table.pack(value(...))
        self:_checkKill(rt, prefix .. member, ...)
        return table.unpack(results, 1, results.n)
      end
    end
  end
  return out
end

-- R9 (luau_host.cpp:4122-4126): a relative path ending in .luau; only the
-- plugin's own ./lib modules exist. They map to ../pinboard/lib/<name> of the
-- CLI, shared by every runtime (the libs are stateless).
function M:_require(path)
  if
    type(path) ~= "string"
    or (path:sub(1, 2) ~= "./" and path:sub(1, 3) ~= "../")
    or path:sub(-5) ~= ".luau"
  then
    violation(self, "require path must be relative and end in .luau")
  end
  local name = path:match("^%./lib/([%w_]+)%.luau$")
  if name == nil then
    violation(self, "cannot load module " .. path)
  end
  local ok, mod = pcall(function()
    return require("../pinboard/lib/" .. name)
  end)
  if not ok then
    violation(self, "cannot load module " .. path .. ": " .. tostring(mod))
  end
  return mod
end

-- Builds the VM of a runtime: new hostId (luau_host.cpp:2667), new env, the
-- entry loaded over the same store and disk.
function M:_load(rt)
  self.nextHostId += 1
  rt.hostId = self.nextHostId
  rt.pending = 0
  rt.interval, rt.nextTick = nil, nil
  rt.updateQueued = false
  -- a new VM has no pending reads, and a hot reload resets the tick opt-in
  -- (plugin_panel.cpp:562-572); the script declares it again when it loads
  rt.fileReads = 0
  rt.wantsSecondTicks, rt.secondTickAt = false, nil
  rt.ui = nil
  local env = {}
  for _, name in ipairs(STD) do
    env[name] = _G[name]
  end
  rt.env = env
  rt.nc = self:_bindings(rt, rt.hostId)
  env.noctalia = rt.nc
  env.require = function(path)
    return self:_require(path)
  end
  FakeUi.install(env)
  if rt.entry.kind == "panel" then
    env.panel = self:_panelBindings(rt)
  elseif rt.entry.kind == "widget" then
    -- a script reload clears the glyph and the label (plugin_widget.cpp
    -- :891-924) and keeps the tooltip
    rt.shown = widgetPresentation(rt.shown)
    env.barWidget = self:_widgetBindings(rt)
  elseif rt.entry.kind == "shortcut" then
    -- a script reload resets the tile's presentation (plugin_shortcut.cpp
    -- :152-181)
    rt.shown = { label = "", iconOn = "circle", iconOff = "circle", active = false, enabled = true }
    env.shortcut = self:_shortcutBindings(rt)
  end
  local chunk, err = loadstring(rt.entry.src, rt.entry.chunk)
  if chunk == nil then
    error("cannot compile " .. rt.name .. ": " .. tostring(err), 0)
  end
  setfenv(chunk, env)
  chunk()
end

-- opts.as names this runtime when the entry has more than one instance (two
-- bar widgets on two monitors); opts.config holds the instance's own settings.
function M:start(name, opts)
  local entry = self.entries[name]
  if entry == nil then
    error("no entry named " .. tostring(name), 2)
  end
  local as = opts ~= nil and opts.as or name
  if self.runtimes[as] ~= nil then
    error("a runtime named " .. tostring(as) .. " is already running", 2)
  end
  local rt = setmetatable({
    h = self,
    name = as,
    entry = entry,
    config = copyMap(opts ~= nil and opts.config or {}),
    toggles = {},
    reads = {}, -- every key this runtime read with state.get, in order
    mailbox = {},
    logs = {},
    trCalls = {},
    hostId = 0,
    pending = 0,
    isOpen = false,
    openGen = 0,
    openContext = "",
    pointer = false,
    renders = 0,
    updateQueued = false,
    closeRequested = false,
  }, Runtime)
  rt.drv = FakeUi.driver(rt)
  self.runtimes[as] = rt
  table.insert(self.order, rt)
  self:_load(rt)
  self:_assertClean()
  return rt
end

-- The toggle of a panel: it opens, or closes when it is open. The control
-- center it would replace is not modelled (panel_manager.cpp:665-671,
-- 1851-1866: one active slot), so a spec closes the panel itself first.
function M:_togglePanel(entry)
  local target = self.runtimes[entry]
  if target.isOpen then
    target.closeRequested = true
    target:_applyClose()
  else
    target:open()
  end
end

-- R3 reload, step by step (script_runtime.cpp):
--  1. the generation goes up and the mailbox is cleared (530-543);
--  2. the old VM's watchers go, onExit(0, "reload") is called if the entry
--     defines it, and the VM is dropped (1091-1115);
--  3. a new host with a new hostId loads the entry again (959; luau_host.cpp
--     :2667), over the same store and disk;
--  4. late async results of the old hostId reach no callback (775-790);
--  5. processes the old VM started keep running and keep counting (luau_host
--     .cpp:2884-2889), see M:settle;
--  6. a notification click calls the onAction global by name in the current VM
--     (668-678, 1281-1292), see M:action.
-- An open panel is told to open again with its context (plugin_panel.cpp
-- :568-571). The context menu popup lives in the panel, so it survives.
function M:reload(name)
  local rt = self.runtimes[name]
  if rt == nil then
    error("no runtime named " .. tostring(name), 2)
  end
  rt.mailbox = {}
  rt.updateQueued = false
  rt.framePending = nil
  self:_removeWatchers(rt)
  local onExit = rt.env.onExit
  if type(onExit) == "function" then
    onExit(0, "reload")
  end
  self:_removeWatchers(rt)
  rt.mailbox = {}
  self:_load(rt)
  if rt.isOpen then
    rt:post(function()
      local onOpen = rt.env.onOpen
      if type(onOpen) == "function" then
        onOpen(rt.openContext)
      end
    end)
  end
  self:_assertClean()
  return rt
end

-- Clicks an action button of a notification (an element of h.notes, or its
-- index): the named global of the owning runtime's current VM is enqueued with
-- (actionId, context?) (script_runtime.cpp:668-678, 1281-1292).
function M:action(note, actionId)
  if type(note) == "number" then
    note = self.notes[note]
  end
  if note == nil or note.options == nil then
    error("the notification has no actions", 2)
  end
  local found = false
  for _, action in ipairs(note.options.actions) do
    found = found or action.id == actionId
  end
  if not found then
    error("the notification has no action '" .. tostring(actionId) .. "'", 2)
  end
  local rt = self.runtimes[note.rt]
  local options = note.options
  rt:post(function()
    local fn = rt.env[options.onAction]
    if type(fn) ~= "function" then
      error("notification: no global function " .. options.onAction)
    end
    if options.context ~= nil then
      fn(actionId, options.context)
    else
      fn(actionId)
    end
  end)
end

-- Fixtures of the pinboard plugin ---------------------------------------

-- A pin for seedPins: the record plus its whole text, which the index never has.
function M.textPin(id, text)
  return { id = id, kind = "text", text = text, created = 1 }
end

function M.imagePin(id)
  return {
    id = id,
    kind = "image",
    file = "images/" .. id .. ".png",
    mime = "image/png",
    size = 3,
    sha256 = string.rep("ab", 32),
    created = 1,
  }
end

-- Writes pins.json as the service stores it, and the file of every pin.
function M:seedPins(list)
  local records = {}
  for i, pin in ipairs(list) do
    records[i] = pin
    if pin.kind == "text" then
      records[i] = pinsModel.textRecord(pin.id, pin.created, pin.text, viewLib.summaryPreview(pin.text))
    end
    self:putFile(self.dataDir .. "/" .. pinsModel.payload(pin).rel, pin.text or "png")
  end
  self:putFile(self.dataDir .. "/pins.json", Json.encode({ version = 2, pins = records }))
end

-- Writes a version 1 store, with the texts in pins.json. Returns its bytes.
function M:seedLegacyPins(list)
  local bytes = Json.encode({ version = 1, pins = list })
  self:putFile(self.dataDir .. "/pins.json", bytes)
  for _, pin in ipairs(list) do
    if pin.kind == "image" then
      self:putFile(self.dataDir .. "/" .. pin.file, "png")
    end
  end
  return bytes
end

-- Puts a value into the state store before any entry starts (no watchers yet).
function M:setState(key, value)
  self:_stateSet(key, Json.encode(value))
end

-- The published snapshot, decoded (nil before the first publish).
function M:snapshot()
  local json = self.state["pinboard.snapshot"]
  return json ~= nil and (Json.decode(json)) or nil
end

-- The ids stored in pins.json, top first.
function M:storedIds()
  local bytes = self.nc.fs[self.dataDir .. "/pins.json"]
  local ids = {}
  for i, pin in ipairs((bytes ~= nil and Json.decode(bytes) or { pins = {} }).pins) do
    ids[i] = pin.id
  end
  return ids
end

-- The whole texts of the stored text pins, top first: pins.json for the order,
-- texts/ for the bytes, never the snapshot.
function M:storedTexts()
  local out = {}
  for _, id in ipairs(self:storedIds()) do
    local bytes = self.nc.fs[self.dataDir .. "/texts/" .. id .. ".txt"]
    if bytes ~= nil then
      table.insert(out, bytes)
    end
  end
  return out
end

return M
