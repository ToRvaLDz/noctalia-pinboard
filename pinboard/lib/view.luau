--!nonstrict
-- Pure view helpers for the panel: previews, search, drag slots, the command
-- seq and the pane layout. No host access and no requires: the host's `ui`
-- table is passed in where a tree is built.
local M = {}

-- A safety bound only: the label's maxLines = 2 makes the visible cut.
M.PREVIEW_MAX_CHARS = 500
local ELLIPSIS = "…"

-- What a row label shows for a text pin. Leading whitespace is skipped first,
-- then the text is cut at PREVIEW_MAX_CHARS code points (only that much is
-- copied, so a 1 MiB text never reaches a label), CRLF becomes LF and tabs
-- become spaces.
function M.preview(text)
  local first = text:find("%S")
  if first == nil then
    return ""
  end
  -- utf8.offset raises when `first` is a continuation byte; stored pins are
  -- valid UTF-8, so this only guards against a bad text reaching the panel:
  -- fall back to a cut by bytes.
  local ok, cutAt = pcall(utf8.offset, text, M.PREVIEW_MAX_CHARS + 1, first)
  if not ok then
    cutAt = first + M.PREVIEW_MAX_CHARS < #text + 1 and first + M.PREVIEW_MAX_CHARS or nil
  end
  local shown = cutAt ~= nil and text:sub(first, cutAt - 1) or text:sub(first)
  shown = shown:gsub("\r\n", "\n"):gsub("\t", " ")
  if cutAt ~= nil and cutAt <= #text then
    shown ..= ELLIPSIS
  end
  return shown
end

-- The preview as one paragraph, for a box of a fixed height: the host's maxLines
-- counts the lines of each paragraph (pango_layout_set_height), so a text with
-- line breaks would draw more lines than that and leave the box.
function M.flatPreview(text)
  local flat = M.preview(text):gsub("\u{2029}", "\n"):gsub("%s*[\r\n]%s*", " ")
  return flat
end

local function trim(s)
  local r = s:gsub("^%s+", "")
  r = r:gsub("%s+$", "")
  return r
end

-- id -> lowercase text of every text pin. Built once per snapshot rev, so a
-- keystroke only runs plain finds. Case folding is ASCII only.
function M.buildIndex(pins)
  local index = {}
  for _, pin in ipairs(pins) do
    if pin.kind == "text" then
      index[pin.id] = string.lower(pin.text)
    end
  end
  return index
end

-- An empty query shows everything. Otherwise only text pins that contain the
-- query (plain find, so pattern characters are literal); images are hidden.
function M.filter(pins, index, query)
  local needle = string.lower(trim(query))
  if needle == "" then
    return pins
  end
  local out = {}
  for _, pin in ipairs(pins) do
    local haystack = index[pin.id]
    if haystack ~= nil and haystack:find(needle, 1, true) ~= nil then
      table.insert(out, pin)
    end
  end
  return out
end

-- Drop zone values around the rows: one gap before each row and one after the
-- last, in the form pins.parseCommand reads as the move argument.
function M.dropSlots(ids)
  local slots = {}
  for _, id in ipairs(ids) do
    table.insert(slots, "before:" .. id)
  end
  if #ids > 0 then
    table.insert(slots, "after:" .. ids[#ids])
  end
  return slots
end

-- The host reads at most 256 children per node and drops the rest
-- (kUiTreeMaxChildren), so a longer list is grouped into nested columns of at
-- most CHILD_LIMIT children, recursively until the top level fits. The groups
-- are plain columns (default gap 0, stretch), so the layout is the same as
-- one flat list. Group keys are "<prefix>:<n>" at their level.
M.CHILD_LIMIT = 256

function M.capChildren(ui, children, prefix)
  if #children <= M.CHILD_LIMIT then
    return children
  end
  local groups = {}
  for start = 1, #children, M.CHILD_LIMIT do
    local slice = table.move(children, start, math.min(start + M.CHILD_LIMIT - 1, #children), 1, {})
    table.insert(groups, ui.column({ key = prefix .. ":" .. (#groups + 1) }, slice))
  end
  return M.capChildren(ui, groups, prefix .. "+")
end

-- The seq for this writer's next command. The stored command outlives a
-- plugin reload, so continuing from it keeps a new seq above the ones already
-- sent, which matters to the answer of note-new and note-open (the service
-- runs every command, so a repeated seq never drops one); another writer's
-- seq says nothing.
function M.nextSeq(stored, src, localSeq)
  local last = localSeq
  if type(stored) == "table" and (stored.src or "") == src then
    local seq = stored.seq
    if type(seq) == "number" and seq >= 1 and seq < math.huge and seq == math.floor(seq) then
      last = math.max(localSeq, seq)
    end
  end
  return last + 1
end

-- The single presence rule of the history column hook: nil and false mean
-- "no column". paneRoot and the panel's render both ask this, and nothing else
-- compares the hook's value.
function M.hasHistory(history)
  return history ~= nil and history ~= false
end

-- Pane arithmetic, host-verified (panel_manager.cpp: the host insets every
-- decorated panel's content by Style::panelPadding on each side):
--   760 (PANEL_WIDTH, plugin.toml) - 2 x 14 (HOST_PANEL_PADDING) = 732 content
--   with the history column: 300 + 12 + 420 = 732
--   without it: the row has one child, no gap applies, the tabs pane is 732
-- The documentation constants are checked against plugin.toml in Verify; the
-- root adds no padding of its own.
M.PANEL_WIDTH = 760
M.HOST_PANEL_PADDING = 14
M.HISTORY_WIDTH = 300
M.PANE_GAP = 12

-- The panel's root tree. historyNode is whatever the history hook returned
-- (nil or false: no column); tabsNode is the tabs pane content. `ui` is the
-- host's constructor table, injected so this stays pure.
function M.paneRoot(ui, historyNode, tabsNode)
  local children = {}
  if M.hasHistory(historyNode) then
    table.insert(children, ui.column({ width = M.HISTORY_WIDTH }, { historyNode }))
  end
  table.insert(children, ui.column({ flexGrow = 1 }, { tabsNode }))
  return ui.row({ flexGrow = 1, gap = M.PANE_GAP }, children)
end

-- Columns of the NoteCard grid: the history column takes space, so there are 2
-- with it and 3 without (the same presence rule as paneRoot).
function M.bachecaColumns(historyNode)
  return M.hasHistory(historyNode) and 2 or 3
end

-- Cuts `items` into rows of `columns` (at least 1); the last row may be short.
function M.gridRows(items, columns)
  local size = math.max(1, math.floor(columns))
  local rows = {}
  for start = 1, #items, size do
    table.insert(rows, table.move(items, start, math.min(start + size - 1, #items), 1, {}))
  end
  return rows
end

-- The move argument for dropping card `fromId` on card `toId`, in the order
-- `ids` as shown: "before:<to>" when moving backward, "after:<to>" when moving
-- forward. Nil on itself or for an id that is not listed.
function M.gridDropArg(ids, fromId, toId)
  local from, to = nil, nil
  for i, id in ipairs(ids) do
    if id == fromId then
      from = i
    end
    if id == toId then
      to = i
    end
  end
  if from == nil or to == nil or from == to then
    return nil
  end
  return (from > to and "before:" or "after:") .. toId
end

return M
