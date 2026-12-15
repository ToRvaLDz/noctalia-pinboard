--!nonstrict
-- Selezione job: reads the primary selection through wl-paste and creates one
-- NoteCard from it, at the top of the Bacheca. Runs inside a queue job (ctx);
-- the async callback goes through ctx.guard and every exit path ends in
-- ctx.done().
-- d: nc, notesStore, notes, pins, rand, notify(key, subst, isError),
--    publishNotes().
local M = {}

-- The selection is stored byte for byte, but the host trims trailing \n and \r
-- from a command's stdout (noctalia-v5 v5.7.0, system/process.cpp:84-88, :588).
-- printf adds a last byte that is never a line ending, so nothing is trimmed;
-- read() removes it again. wl-paste copies through a child it waits for before
-- it exits, so printf always writes last, and && skips it when wl-paste fails.
-- The string is a constant run by /bin/sh -c (luau_host.cpp:302-307): no
-- selection text ever reaches a shell.
M.SENTINEL = "."
M.COMMAND = "wl-paste --primary --no-newline && printf " .. M.SENTINEL
M.TIMEOUT_MS = 5000

-- What wl-paste prints on stderr for an empty selection (the rule clip.decide uses).
local NOTHING_COPIED = "Nothing is copied"

local function hasNul(s)
  return s:find("\0", 1, true) ~= nil
end

-- Classifies a command result. Returns "ok", text, or one of "empty",
-- "too_large", "not_text", "failed". Order: timeout, exit code, truncated,
-- sentinel, size, empty, text. A truncated stdout lost its tail, sentinel
-- included, and means the selection was over the host's capture limit.
function M.read(result, maxBytes)
  if result == nil or result.ok == false or result.timedOut then
    return "failed"
  end
  if result.exitCode ~= 0 then
    if (result.stderr or ""):find(NOTHING_COPIED, 1, true) then
      return "empty"
    end
    return "failed"
  end
  if result.stdoutTruncated then
    return "too_large"
  end
  local stdout = result.stdout
  if type(stdout) ~= "string" or stdout:sub(-#M.SENTINEL) ~= M.SENTINEL then
    return "failed"
  end
  local text = stdout:sub(1, #stdout - #M.SENTINEL)
  if #text > maxBytes then
    return "too_large"
  elseif not text:find("%S") then
    return "empty"
  elseif hasNul(text) or utf8.len(text) == nil then
    return "not_text"
  end
  return "ok", text
end

return M
