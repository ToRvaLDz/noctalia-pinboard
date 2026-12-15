--!nonstrict
local T = require("./assert")
local clip = require("../pinboard/lib/clipboard")

local function ok(stdout)
  return { ok = true, exitCode = 0, stdout = stdout, stderr = "", timedOut = false }
end

T.test("parseMediaType is case-insensitive and keeps parameters", function()
  local m = clip.parseMediaType("Text/Plain; Charset=UTF-8")
  T.eq({ m.type, m.subtype, m.params.charset, m.raw }, { "text", "plain", "utf-8", "Text/Plain; Charset=UTF-8" })
  local q = clip.parseMediaType('text/plain;charset="utf-8"')
  T.eq(q.params.charset, "utf-8")
end)

T.test("parseMediaType ignores lines without a slash", function()
  T.eq(clip.parseMediaType("UTF8_STRING"), nil)
  T.eq(clip.parseMediaType("  "), nil)
  T.eq(clip.parseMediaType("/"), nil)
end)

T.test("text offers are ranked utf-8, then no charset, then other plain", function()
  local out = clip.decide(true, ok("text/plain;charset=latin1\ntext/plain\ntext/plain;charset=utf-8\n"))
  T.eq(out, { outcome = "text", mime = "text/plain;charset=utf-8" })
  out = clip.decide(true, ok("text/plain;charset=latin1\ntext/plain\n"))
  T.eq(out, { outcome = "text", mime = "text/plain" })
  out = clip.decide(true, ok("TEXT/PLAIN;charset=latin1\n"))
  T.eq(out, { outcome = "text", mime = "TEXT/PLAIN;charset=latin1" })
end)

T.test("text wins over an image offered by the same source", function()
  local out = clip.decide(true, ok("image/png\ntext/plain\n"))
  T.eq(out.outcome, "text")
end)

T.test("image offers are ranked png, jpeg or jpg, webp, gif", function()
  T.eq(clip.decide(true, ok("image/gif\nimage/webp\nimage/jpeg\nimage/png\n")), { outcome = "image", mime = "image/png", ext = "png" })
  T.eq(clip.decide(true, ok("image/gif\nimage/webp\nimage/jpeg\n")), { outcome = "image", mime = "image/jpeg", ext = "jpg" })
  T.eq(clip.decide(true, ok("image/gif\nimage/jpg\n")), { outcome = "image", mime = "image/jpg", ext = "jpg" })
  T.eq(clip.decide(true, ok("image/gif\nimage/webp\n")), { outcome = "image", mime = "image/webp", ext = "webp" })
  T.eq(clip.decide(true, ok("image/gif\n")), { outcome = "image", mime = "image/gif", ext = "gif" })
end)

T.test("decide without wl-paste falls back", function()
  T.eq(clip.decide(false, nil).outcome, "fallback")
end)

T.test("decide maps a failed or timed-out list-types to failed", function()
  T.eq(clip.decide(true, nil).outcome, "failed")
  T.eq(clip.decide(true, { ok = false }).outcome, "failed")
  T.eq(clip.decide(true, { ok = true, timedOut = true, exitCode = 0, stdout = "text/plain" }).outcome, "failed")
  T.eq(clip.decide(true, { ok = true, exitCode = 1, stdout = "", stderr = "boom" }).outcome, "failed")
end)

T.test("decide maps 'Nothing is copied' and blank output to empty", function()
  T.eq(clip.decide(true, { ok = true, exitCode = 1, stdout = "", stderr = "Nothing is copied\n" }).outcome, "empty")
  T.eq(clip.decide(true, ok("")).outcome, "empty")
  T.eq(clip.decide(true, ok(" \n\n")).outcome, "empty")
end)

T.test("decide maps only unrecognised types to nothing", function()
  T.eq(clip.decide(true, ok("TARGETS\nUTF8_STRING\napplication/x-foo\nimage/svg+xml\n")).outcome, "nothing")
end)

T.test("shellQuote single-quotes and escapes embedded quotes", function()
  T.eq(clip.shellQuote("abc"), "'abc'")
  T.eq(clip.shellQuote("a'b"), "'a'\\''b'")
  T.eq(clip.shellQuote("$(rm -rf x); `y` \"z\""), "'$(rm -rf x); `y` \"z\"'")
  T.eq(clip.shellQuote(""), "''")
end)

T.test("pasteToFileCmd for text matches the hand-written literal", function()
  T.eq(
    clip.pasteToFileCmd("text", "text/plain;charset=utf-8", "/d/images/.incoming-x.txt"),
    "exec wl-paste --no-newline --type 'text/plain;charset=utf-8' > '/d/images/.incoming-x.txt'"
  )
end)

T.test("pasteToFileCmd for an image matches the hand-written literal", function()
  T.eq(
    clip.pasteToFileCmd("image", "image/png", "/d/images/.incoming-x"),
    "exec wl-paste --type 'image/png' > '/d/images/.incoming-x'"
  )
end)

T.test("pasteToFileCmd quotes a path or mime holding a single quote", function()
  T.eq(
    clip.pasteToFileCmd("image", "image/png", "/d/it's/.incoming-x"),
    "exec wl-paste --type 'image/png' > '/d/it'\\''s/.incoming-x'"
  )
  T.eq(
    clip.pasteToFileCmd("text", "text/plain'; id; '", "/p"),
    "exec wl-paste --no-newline --type 'text/plain'\\''; id; '\\''' > '/p'"
  )
end)

T.test("copyFromFileCmd feeds the file to wl-copy with the given mime", function()
  T.eq(
    clip.copyFromFileCmd("image/png", "/d/images/a.png"),
    "exec wl-copy --type 'image/png' < '/d/images/a.png'"
  )
end)

T.test("copyFromFileCmd quotes a path or mime holding a single quote", function()
  T.eq(
    clip.copyFromFileCmd("image/png", "/d/it's/a.png"),
    "exec wl-copy --type 'image/png' < '/d/it'\\''s/a.png'"
  )
  T.eq(
    clip.copyFromFileCmd("image/png'; id; '", "/p"),
    "exec wl-copy --type 'image/png'\\''; id; '\\''' < '/p'"
  )
end)

T.test("parseSha256 reads the leading 64-hex digest of sha256sum output", function()
  local sha = string.rep("0123456789abcdef", 4)
  T.eq(clip.parseSha256(sha .. "  /d/images/.incoming-x\n"), sha)
  T.eq(clip.parseSha256(string.upper(sha) .. "  f\n"), string.lower(sha))
end)

T.test("parseSha256 rejects short, long, non-hex and empty output", function()
  local sha = string.rep("a", 64)
  T.eq(clip.parseSha256(""), nil)
  T.eq(clip.parseSha256(nil), nil)
  T.eq(clip.parseSha256(string.rep("a", 63) .. " f"), nil)
  T.eq(clip.parseSha256(sha .. "a  f"), nil)
  T.eq(clip.parseSha256(string.rep("g", 64) .. "  f"), nil)
  T.eq(clip.parseSha256("sha256sum: x: No such file"), nil)
end)

local MIB = 1048576

T.test("exceedsLimit is strict at the boundary", function()
  T.falsy(clip.exceedsLimit(MIB, MIB))
  T.truthy(clip.exceedsLimit(MIB + 1, MIB))
  T.falsy(clip.exceedsLimit(0, MIB))
end)

T.test("formatMb rounds up to one decimal and drops a zero decimal", function()
  T.eq(clip.formatMb(10 * MIB), "10")
  T.eq(clip.formatMb(MIB), "1")
  T.eq(clip.formatMb(MIB + 1), "1.1")
  T.eq(clip.formatMb(math.floor(1.5 * MIB)), "1.5")
  T.eq(clip.formatMb(0), "0")
end)

T.test("imageLimitBytes converts MiB and falls back to 10 on bad values", function()
  T.eq(clip.imageLimitBytes(1), MIB)
  T.eq(clip.imageLimitBytes(100), 100 * MIB)
  T.eq(clip.imageLimitBytes(10), 10 * MIB)
  for _, bad in ipairs({ 0, 101, -3, 1.5, "5", true }) do
    T.eq(clip.imageLimitBytes(bad), 10 * MIB, tostring(bad))
  end
  T.eq(clip.imageLimitBytes(nil), 10 * MIB)
end)

T.test("acceptText rejects nil, empty and whitespace-only text", function()
  T.eq(clip.acceptText(nil), "empty")
  T.eq(clip.acceptText(""), "empty")
  T.eq(clip.acceptText(" \t\r\n "), "empty")
end)

T.test("acceptText caps at exactly 1 MiB", function()
  T.eq(clip.acceptText(string.rep("a", MIB)), "ok")
  T.eq(clip.acceptText(string.rep("a", MIB + 1)), "too_large")
  T.eq(clip.MAX_TEXT_BYTES, MIB)
end)

T.test("acceptText finds one letter behind a long blank start, and a blank text of the full size empty", function()
  T.eq(clip.acceptText(string.rep(" \n", MIB / 2 - 1) .. "x"), "ok")
  T.eq(clip.acceptText(string.rep(" ", MIB)), "empty")
end)

T.test("acceptText looks at the size first: no scan of a text over the limit, blank or not", function()
  T.eq(clip.acceptText(string.rep(" ", MIB + 1)), "too_large")
end)

T.test("acceptText accepts valid UTF-8 and rejects invalid bytes", function()
  T.eq(clip.acceptText("caffè ✓"), "ok")
  T.eq(clip.acceptText("line\n"), "ok")
  T.eq(clip.acceptText("\xff\xfe"), "not_utf8")
end)

T.finish()
