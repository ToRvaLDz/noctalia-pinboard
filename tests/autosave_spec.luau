--!nonstrict
local T = require("./assert")
local autosave = require("../pinboard/lib/autosave")

local ID = "19b1bebd900-0000000a"
local LIMITS = { title = 256, body = 65536, colors = { "yellow", "green", "teal", "blue", "purple", "pink" } }

local function fresh(over)
  local args = {
    id = ID,
    create = false,
    draft = { title = "t", body = "b", color = "yellow" },
    seq = 0,
    limits = LIMITS,
  }
  for k, v in pairs(over or {}) do
    args[k] = v
  end
  return autosave.new(args)
end

local function typed(state, field, value, now, gen)
  local out, outcome = autosave.change(state, { field = field, value = value, gen = gen or state.gens[field] }, now)
  return out, outcome
end

T.test("new starts clean: nothing pending, nothing to flush, not saved", function()
  local s = fresh()
  T.eq(s.draft, { title = "t", body = "b", color = "yellow" })
  T.falsy(autosave.pending(s))
  T.falsy(autosave.needsFlush(s))
  T.falsy(autosave.isSaved(s))
  T.falsy(autosave.due(s, 1e9, 800))
end)

T.test("change takes a new title, body or colour and returns a new state", function()
  local s = fresh()
  local out, outcome = typed(s, "title", "new", 1000)
  T.eq({ out.draft.title, outcome }, { "new", "accepted" })
  T.eq(s.draft.title, "t", "the input state is untouched")
  out, outcome = typed(out, "body", "text", 1100)
  T.eq({ out.draft.body, outcome }, { "text", "accepted" })
  out, outcome = typed(out, "color", "pink", 1200, nil)
  T.eq({ out.draft.color, outcome }, { "pink", "accepted" })
  T.eq(out.draft, { title = "new", body = "text", color = "pink" })
end)

T.test("an equal value is not a change: the same state comes back", function()
  local s = fresh()
  for _, case in ipairs({ { "title", "t" }, { "body", "b" }, { "color", "yellow" } }) do
    local out, outcome = typed(s, case[1], case[2], 1000)
    T.eq(outcome, "unchanged", case[1])
    T.truthy(out == s, case[1])
  end
  T.falsy(autosave.pending(s))
end)

T.test("an event from a replaced input is ignored", function()
  local s = fresh()
  local out, outcome = autosave.change(s, { field = "body", value = "late", gen = s.gens.body + 1 }, 1000)
  T.eq(outcome, "stale")
  T.truthy(out == s)
  out, outcome = autosave.change(s, { field = "body", value = "late", gen = s.gens.body - 1 }, 1000)
  T.eq(outcome, "stale")
end)

T.test("a title at exactly the cap is accepted and one byte over is refused", function()
  local s = fresh()
  local out, outcome = typed(s, "title", string.rep("t", 256), 1000)
  T.eq({ #out.draft.title, outcome }, { 256, "accepted" })
  out, outcome = typed(s, "title", string.rep("t", 257), 1000)
  T.eq(outcome, "toolong")
  T.eq(out.draft, s.draft)
end)

T.test("a body at exactly the cap is accepted and one byte over is refused", function()
  local s = fresh()
  local out, outcome = typed(s, "body", string.rep("b", 65536), 1000)
  T.eq({ #out.draft.body, outcome }, { 65536, "accepted" })
  out, outcome = typed(s, "body", string.rep("b", 65537), 1000)
  T.eq(outcome, "toolong")
  T.eq(out.draft, s.draft)
end)

T.test("the caps count bytes, not characters", function()
  local s = fresh()
  T.eq(select(2, typed(s, "title", string.rep("é", 128), 1000)), "accepted")
  T.eq(select(2, typed(s, "title", string.rep("é", 129), 1000)), "toolong")
end)

T.test("an over-cap text keeps the accepted draft, replaces the input and adds no pending save", function()
  local s = typed(fresh(), "body", "kept", 1000)
  autosave.flushed(s, 1)
  local out, outcome = typed(s, "body", string.rep("b", 65537), 2000)
  T.eq(outcome, "toolong")
  T.eq(out.draft.body, "kept")
  T.eq(out.gens.body, s.gens.body + 1)
  T.eq(out.gens.title, s.gens.title)
  T.eq(out.dirtyAt, s.dirtyAt, "the pending timer is not restarted")
  -- the event that came from the replaced input is now stale
  T.eq(select(2, autosave.change(out, { field = "body", value = "x", gen = s.gens.body }, 2100)), "stale")
end)

T.test("a colour that is not a preset key is refused", function()
  local s = fresh()
  T.eq(select(2, typed(s, "color", "magenta", 1000)), "unchanged")
  T.eq(select(2, typed(s, "color", 5, 1000)), "unchanged")
  T.eq(select(2, typed(s, "title", 5, 1000)), "unchanged")
end)

T.test("due holds at 800 ms after the last change, not at 799", function()
  local s = typed(fresh(), "title", "x", 1000)
  T.truthy(autosave.pending(s))
  T.falsy(autosave.due(s, 1799, 800))
  T.truthy(autosave.due(s, 1800, 800))
  T.truthy(autosave.due(s, 5000, 800))
end)

T.test("every change restarts the 800 ms wait", function()
  local s = typed(fresh(), "title", "x", 1000)
  s = typed(s, "body", "y", 1500)
  T.falsy(autosave.due(s, 2299, 800))
  T.truthy(autosave.due(s, 2300, 800))
end)

T.test("a colour change starts the wait like typing does", function()
  local s = typed(fresh(), "color", "teal", 1000)
  T.falsy(autosave.due(s, 1799, 800))
  T.truthy(autosave.due(s, 1800, 800))
end)

T.test("flushed clears the pending save and records the seq sent", function()
  local s = typed(fresh(), "title", "x", 1000)
  local out = autosave.flushed(s, 4)
  T.falsy(autosave.pending(out))
  T.falsy(autosave.due(out, 1e9, 800))
  T.eq(out.sentSeq, 4)
  T.truthy(autosave.pending(s), "the input state is untouched")
end)

T.test("payload is the whole accepted draft with the id, create flag and seq", function()
  local s = typed(typed(fresh({ create = true }), "title", "x", 1000), "color", "blue", 1100)
  T.eq(autosave.payload(s, 9), { id = ID, title = "x", body = "b", color = "blue", create = true, seq = 9 })
end)

T.test("create stays true until the id is published", function()
  local s = typed(fresh({ create = true }), "title", "x", 1000)
  s = autosave.flushed(s, 1)
  T.truthy(autosave.payload(s, 2).create)
  local other = autosave.confirmed(s, { id = "19b1bebd999-000000ff", seq = 1 })
  T.truthy(autosave.payload(other, 2).create, "another card's summary changes nothing")
  s = autosave.confirmed(s, nil)
  T.truthy(autosave.payload(s, 2).create, "an id that is not published yet")
  s = autosave.confirmed(s, { id = ID, seq = 1 })
  T.falsy(autosave.payload(s, 2).create)
end)

T.test("Saved only when nothing is pending and the published seq is the last seq sent", function()
  local s = typed(fresh(), "title", "x", 1000)
  T.falsy(autosave.isSaved(s), "pending")
  s = autosave.flushed(s, 3)
  T.falsy(autosave.isSaved(s), "sent, not echoed")
  s = autosave.confirmed(s, { id = ID, seq = 2 })
  T.falsy(autosave.isSaved(s), "an older echo")
  s = autosave.confirmed(s, { id = ID, seq = 3 })
  T.truthy(autosave.isSaved(s))
  s = typed(s, "body", "more", 5000)
  T.falsy(autosave.isSaved(s), "a new change is pending again")
end)

T.test("a stale echo after a later flush does not read as saved", function()
  local s = typed(fresh(), "title", "x", 1000)
  s = autosave.flushed(s, 3)
  s = autosave.confirmed(s, { id = ID, seq = 3 })
  s = typed(s, "title", "y", 2000)
  s = autosave.flushed(s, 4)
  T.falsy(autosave.isSaved(s))
  T.truthy(autosave.needsFlush(s))
  s = autosave.confirmed(s, { id = ID, seq = 4 })
  T.truthy(autosave.isSaved(s))
  T.falsy(autosave.needsFlush(s))
end)

T.test("needsFlush holds for a pending change and for a save that was never echoed", function()
  local s = typed(fresh(), "title", "x", 1000)
  T.truthy(autosave.needsFlush(s))
  s = autosave.flushed(s, 1)
  T.truthy(autosave.needsFlush(s), "unconfirmed: a way out resends, which retries a failed create")
  s = autosave.confirmed(s, { id = ID, seq = 1 })
  T.falsy(autosave.needsFlush(s))
end)

T.test("a new card nobody typed in has nothing to flush", function()
  local s = fresh({ create = true })
  T.falsy(autosave.needsFlush(s))
  T.falsy(autosave.pending(s))
end)

T.test("an open card's own seq echo does not count as a save sent", function()
  local s = fresh({ seq = 7 })
  T.falsy(autosave.needsFlush(s))
  T.falsy(autosave.isSaved(s))
end)

T.test("cancel drops the pending save and keeps the draft", function()
  local s = typed(fresh(), "title", "x", 1000)
  local out = autosave.cancel(s)
  T.falsy(autosave.pending(out))
  T.falsy(autosave.needsFlush(out))
  T.eq(out.draft.title, "x")
  T.truthy(autosave.pending(s))
end)

T.test("the draft stays within the caps through any sequence of events", function()
  local s = fresh()
  for _, size in ipairs({ 10, 65537, 65536, 70000, 5 }) do
    s = typed(s, "body", string.rep("b", size), 1000)
    T.truthy(#s.draft.body <= 65536)
  end
  T.eq(#s.draft.body, 5)
end)

T.test("acceptsAnswer wants the panel as writer and the latest request's id and req", function()
  local req = { id = ID, req = 7 }
  T.truthy(autosave.acceptsAnswer(req, { id = ID, src = "panel", req = 7, body = "x", seq = 0 }))
  T.falsy(autosave.acceptsAnswer(req, { id = ID, src = "panel", req = 6 }), "an old request")
  T.falsy(autosave.acceptsAnswer(req, { id = ID, src = "panel", req = 8 }))
  T.falsy(autosave.acceptsAnswer(req, { id = "19b1bebd999-000000ff", src = "panel", req = 7 }))
  T.falsy(autosave.acceptsAnswer(req, { id = ID, src = "other", req = 7 }))
  T.falsy(autosave.acceptsAnswer(req, { id = ID, req = 7 }))
  T.falsy(autosave.acceptsAnswer(nil, { id = ID, src = "panel", req = 7 }))
  T.falsy(autosave.acceptsAnswer(req, nil))
  T.falsy(autosave.acceptsAnswer(req, "x"))
end)

T.finish()
