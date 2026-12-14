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

T.finish()
