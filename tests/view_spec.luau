--!nonstrict
local T = require("./assert")
local view = require("../pinboard/lib/view")

local ELLIPSIS = "…"

T.test("preview skips leading whitespace", function()
  T.eq(view.preview("  \n\t hello world"), "hello world")
  T.eq(view.preview(string.rep(" ", 300) .. "words after the gap"), "words after the gap")
end)

T.test("preview of whitespace only is empty", function()
  T.eq(view.preview(" \n\t "), "")
  T.eq(view.preview(""), "")
end)

T.test("preview turns CRLF into LF and tabs into spaces", function()
  T.eq(view.preview("a\r\nb\tc\r\n"), "a\nb c\n")
end)

T.test("preview cuts at 500 code points and marks the cut", function()
  T.eq(view.preview(string.rep("a", 500)), string.rep("a", 500))
  T.eq(view.preview(string.rep("a", 501)), string.rep("a", 500) .. ELLIPSIS)
end)

T.test("preview cuts on a code point boundary", function()
  local out = view.preview(string.rep("é", 600))
  T.eq(out, string.rep("é", 500) .. ELLIPSIS)
  T.eq(utf8.len(out), 501)
end)

T.test("preview of a long text after leading whitespace is never empty", function()
  local out = view.preview(string.rep("\n", 800) .. string.rep("b", 900))
  T.eq(out, string.rep("b", 500) .. ELLIPSIS)
end)

T.test("preview of a 1 MiB text stays bounded", function()
  local out = view.preview(string.rep("x", 1048576))
  T.eq(utf8.len(out), 501)
end)
T.finish()
