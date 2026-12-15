--!nonstrict
local T = require("./assert")
local selection = require("../pinboard/lib/selection")

local CAP = 4096

local function res(over)
  local r = { exitCode = 0, stdout = "", stderr = "", timedOut = false, stdoutTruncated = false }
  for k, v in pairs(over or {}) do
    r[k] = v
  end
  return r
end

-- What the command prints for a selection: the text, then the sentinel.
local function printed(text, over)
  over = over or {}
  over.stdout = text .. "."
  return res(over)
end

local function read(text, over)
  return selection.read(printed(text, over), CAP)
end

T.test("the command is the constant string that ends the output with a sentinel", function()
  T.eq(selection.COMMAND, "wl-paste --primary --no-newline && printf .")
  T.eq(selection.SENTINEL, ".")
  T.eq(selection.TIMEOUT_MS, 5000)
end)

T.test("read keeps every byte of the selection, trailing line endings included", function()
  T.eq({ read("hello") }, { "ok", "hello" })
  T.eq({ read("hello\n") }, { "ok", "hello\n" })
  T.eq({ read("hello\r\n") }, { "ok", "hello\r\n" })
  T.eq({ read("hello\n\n\n") }, { "ok", "hello\n\n\n" })
  T.eq({ read("\n\nhello") }, { "ok", "\n\nhello" })
  T.eq({ read("  hello  ") }, { "ok", "  hello  " })
end)

T.test("read strips exactly one sentinel: a selection that ends in a dot keeps it", function()
  T.eq({ read("end.") }, { "ok", "end." })
  T.eq({ read("wait...") }, { "ok", "wait..." })
  T.eq({ read(".") }, { "ok", "." })
end)

T.test("read refuses output without the sentinel as a failure", function()
  T.eq({ selection.read(res({ stdout = "hello\n" }), CAP) }, { "failed" })
  T.eq({ selection.read(res({ stdout = "" }), CAP) }, { "failed" })
  T.eq({ selection.read(res({ stdout = nil }), CAP) }, { "failed" })
end)

T.test("read: the size cap is 4096 bytes after the sentinel is stripped", function()
  T.eq(select(1, read(string.rep("a", CAP))), "ok")
  T.eq({ read(string.rep("a", CAP + 1)) }, { "too_large" })
  -- a multi-byte selection is measured in bytes, not characters
  T.eq({ read(string.rep("€", 1366)) }, { "too_large" })
  T.eq(select(1, read(string.rep("€", 1365))), "ok")
end)

T.test("read: truncated output means too large, before any scan of the text", function()
  T.eq({ selection.read(res({ stdout = "abc", stdoutTruncated = true }), CAP) }, { "too_large" })
  T.eq({ selection.read(res({ stdout = "\0\0", stdoutTruncated = true }), CAP) }, { "too_large" })
end)

T.test("read: no non-whitespace byte before the sentinel is empty", function()
  T.eq({ read("") }, { "empty" })
  T.eq({ read("  \n\t\r\n ") }, { "empty" })
end)

T.test("read: nothing copied is empty, any other failed exit is a failure", function()
  T.eq({ selection.read(res({ exitCode = 1, stderr = "Nothing is copied\n" }), CAP) }, { "empty" })
  T.eq({ selection.read(res({ exitCode = 1, stderr = "No selection" }), CAP) }, { "failed" })
  T.eq({ selection.read(res({ exitCode = 127 }), CAP) }, { "failed" })
  -- a non-zero exit never reads as text, whatever stdout holds
  T.eq({ selection.read(res({ exitCode = 1, stdout = "hello." }), CAP) }, { "failed" })
end)

T.test("read: a timeout is a failure, checked before the exit code", function()
  T.eq({ selection.read(res({ timedOut = true, exitCode = 143 }), CAP) }, { "failed" })
  T.eq({ selection.read(res({ timedOut = true, exitCode = 1, stderr = "Nothing is copied" }), CAP) }, { "failed" })
  T.eq({ read("hello", { timedOut = true }) }, { "failed" })
end)

T.test("read: a process that did not start, or no result, is a failure", function()
  T.eq({ selection.read(nil, CAP) }, { "failed" })
  T.eq({ selection.read(res({ ok = false }), CAP) }, { "failed" })
end)

T.test("read refuses a NUL byte or invalid UTF-8 as not text", function()
  T.eq({ read("a\0b") }, { "not_text" })
  T.eq({ read("\0") }, { "not_text" })
  T.eq({ read("a\255b") }, { "not_text" })
  T.eq({ read("\xC3") }, { "not_text" })
  T.eq({ read("caff\xC3\xA8 \xE2\x82\xAC") }, { "ok", "caffè €" })
end)

T.finish()
