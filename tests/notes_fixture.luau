--!nonstrict
-- Shared fixtures of the NoteCard store specs: a fake host with a data dir, cards
-- and an order file on it, and a store loaded through a real queue.
local fakeNc = require("./fake_nc")
local notes = require("../pinboard/lib/notes")
local Queue = require("../pinboard/lib/queue")
local NotesStore = require("../pinboard/lib/notes_store")

local F = {}

local D = "/d"
local A = "19b1bebd900-0000000a"
local B = "19b1bebd901-0000000b"
local C = "19b1bebd902-0000000c"
local E = "19b1bebd904-0000000e"
F.D, F.A, F.B, F.C, F.E = D, A, B, C, E

local function card(id, over)
  local c = { id = id, title = "T " .. id:sub(-1), body = "body " .. id:sub(-1), color = "green", created = 100, updated = 200 }
  for k, v in pairs(over or {}) do
    c[k] = v
  end
  return c
end

local function put(nc, rel, bytes)
  nc.fs[D .. "/" .. rel] = bytes
end

local function putCard(nc, c)
  put(nc, "notes/" .. c.id .. ".json", nc.json.encode(notes.encodeCard(c)))
end

local function putOrder(nc, ids)
  put(nc, "notes-order.json", nc.json.encode(notes.encodeOrder(ids)))
end

-- A fresh fake host (data dir, notes/ and trash/ present) plus a store.
-- opts.fresh = true leaves notes/ and trash/ uncreated.
local function setup(opts)
  local nc = fakeNc.new()
  nc.dirs[D] = true
  if not (opts and opts.fresh) then
    nc.dirs[D .. "/notes"] = true
    nc.dirs[D .. "/trash"] = true
  end
  local st = NotesStore.new({ nc = nc, notes = notes, dir = D, nowMs = nc.nowMs, log = nc.log, notify = nc.notify })
  return nc, st
end

-- Runs the load job through a real queue so guards and ctx behave as live.
local function runLoad(st, nc)
  local q = Queue.new({ now = nc.nowMs, log = nc.log, later = nc.later, maxJobMs = 60000 })
  local finished = false
  q:push(function(ctx)
    st:load(ctx, function()
      finished = true
      ctx.done()
    end)
  end)
  return finished
end

local function ids(list)
  local out = {}
  for i, s in ipairs(list) do
    out[i] = s.id
  end
  return out
end

local function orderOnDisk(nc)
  local raw = nc.fs[D .. "/notes-order.json"]
  if raw == nil then
    return nil
  end
  return notes.decodeOrder(nc.json.decode(raw))
end

local function noteKeys(nc)
  local out = {}
  for i, n in ipairs(nc.notes) do
    out[i] = n.key
  end
  return out
end

local function names(nc, rel)
  return nc.names(rel == "" and D or D .. "/" .. rel)
end

local function gen(n)
  return string.format("19b1bebd%03x-%08x", n, n)
end

local function newStore(nc)
  return NotesStore.new({ nc = nc, notes = notes, dir = D, nowMs = nc.nowMs, log = nc.log, notify = nc.notify })
end

-- Loads A, B, C (top first) and returns the fake host and the store.
local function loaded()
  local nc, st = setup()
  for _, id in ipairs({ A, B, C }) do
    putCard(nc, card(id))
  end
  putOrder(nc, { A, B, C })
  runLoad(st, nc)
  nc.notes = {}
  return nc, st
end

local function onDisk(nc, id)
  local raw = nc.fs[D .. "/notes/" .. id .. ".json"]
  return raw ~= nil and notes.decodeCard(nc.json.decode(raw), id) or nil
end

local function fields(title, body, color)
  return { title = title, body = body, color = color or "blue" }
end

local function payload(id, over)
  local p = { id = id, title = "t", body = "b", color = "pink", create = true }
  for k, v in pairs(over or {}) do
    p[k] = v
  end
  return p
end

F.card, F.put, F.putCard, F.putOrder, F.setup, F.runLoad = card, put, putCard, putOrder, setup, runLoad
F.ids, F.orderOnDisk, F.noteKeys, F.names, F.gen = ids, orderOnDisk, noteKeys, names, gen
F.newStore, F.loaded, F.onDisk, F.fields, F.payload = newStore, loaded, onDisk, fields, payload

return F
