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
  local cutAt = utf8.offset(text, M.PREVIEW_MAX_CHARS + 1, first)
  local shown = cutAt ~= nil and text:sub(first, cutAt - 1) or text:sub(first)
  shown = shown:gsub("\r\n", "\n"):gsub("\t", " ")
  if cutAt ~= nil and cutAt <= #text then
    shown ..= ELLIPSIS
  end
  return shown
end

return M
