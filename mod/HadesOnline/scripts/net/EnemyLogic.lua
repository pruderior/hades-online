--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- M2 stage 2 (DESIGN.md 6.1 decisions 21, 22): the pure-logic parts of the enemy
-- mirroring (SyncEnemy.lua). No game functions: the game and net_selftest use it.
--
--   * Ids: net id <-> local ObjectId table. The host assigns the net ids (one
--     counter per Lua state, never reused); a guest maps them to its mirrors.
--   * EncodeSnap / DecodeSnap: the batched EnemySnap payload, a flat array of
--     SNAP_FIELDS numbers per enemy {net id, x, y, angle, health, armour}.
--   * Track: per mirror, the received snapshot positions by time; Sample(t)
--     interpolates (render delay is the caller's), extrapolates a little, or holds.
--   * Ledger: EnemyHit accounting per player (sent / applied / refused / ...).
--   * Dist: a small value distribution (count, mean, p95, max) for the log.
--

local EnemyLogic = {}

---------------------------------------------------------------- ids

local Ids = {}
Ids.__index = Ids

function EnemyLogic.NewIds(first)
	return setmetatable({ nextId = first or 1, byNet = {}, byLocal = {}, count = 0 }, Ids)
end

-- Host: the net id of a local unit (a new one if it has none). Returns id, isNew.
function Ids:Assign(localId)
	local n = self.byLocal[localId]
	if n then return n, false end
	n = self.nextId
	self.nextId = n + 1
	self:Map(n, localId)
	return n, true
end

-- Guest: net id `net` is local unit `localId` (replaces older pairs of either).
function Ids:Map(net, localId)
	local oldLocal = self.byNet[net]
	if oldLocal ~= nil then
		self.byLocal[oldLocal] = nil
		self.count = self.count - 1
	end
	local oldNet = self.byLocal[localId]
	if oldNet ~= nil then
		self.byNet[oldNet] = nil
		self.count = self.count - 1
	end
	self.byNet[net] = localId
	self.byLocal[localId] = net
	self.count = self.count + 1
end

function Ids:Local(net) return self.byNet[net] end
function Ids:Net(localId) return self.byLocal[localId] end

function Ids:Remove(net)
	local l = self.byNet[net]
	if l == nil then return nil end
	self.byNet[net] = nil
	self.byLocal[l] = nil
	self.count = self.count - 1
	return l
end

-- Forget all pairs (a new map); the counter goes on (net ids are never reused).
function Ids:Clear()
	self.byNet, self.byLocal, self.count = {}, {}, 0
end

function Ids:Count() return self.count end

function Ids:Nets()
	local out = {}
	for n in pairs(self.byNet) do out[#out + 1] = n end
	table.sort(out)
	return out
end

---------------------------------------------------------------- snapshot codec

EnemyLogic.SNAP_FIELDS = 6 -- net id, x, y, angle, health, armour (HealthBuffer)

local function round(v) return math.floor(v + 0.5) end
local function round1(v) return math.floor(v * 10 + 0.5) / 10 end

-- list: { { n, x, y, a, h, hb }, ... } -> flat array (positions and angles whole
-- units, health to 0.1).
function EnemyLogic.EncodeSnap(list)
	local out = {}
	for _, e in ipairs(list) do
		out[#out + 1] = e.n
		out[#out + 1] = round(e.x or 0)
		out[#out + 1] = round(e.y or 0)
		out[#out + 1] = round(e.a or 0) % 360
		out[#out + 1] = round1(e.h or 0)
		out[#out + 1] = round1(e.hb or 0)
	end
	return out
end

-- flat array -> list, or nil, error.
function EnemyLogic.DecodeSnap(flat)
	if type(flat) ~= "table" then return nil, "not a table" end
	local k = EnemyLogic.SNAP_FIELDS
	if #flat % k ~= 0 then return nil, "length " .. #flat .. " is not a multiple of " .. k end
	local out = {}
	for i = 1, #flat, k do
		for j = i, i + k - 1 do
			if type(flat[j]) ~= "number" then return nil, "field " .. j .. " is not a number" end
		end
		out[#out + 1] = { n = flat[i], x = flat[i + 1], y = flat[i + 2], a = flat[i + 3], h = flat[i + 4], hb = flat[i + 5] }
	end
	return out
end

---------------------------------------------------------------- interpolation

-- The shortest turn from angle a to angle b, in degrees (-180..180].
function EnemyLogic.AngleDelta(a, b)
	local d = (b - a) % 360
	if d > 180 then d = d - 360 end
	return d
end

local function lerpAngle(a, b, f)
	return (a + EnemyLogic.AngleDelta(a, b) * f) % 360
end

local Track = {}
Track.__index = Track

-- 0.6.0: two consecutive samples further apart than this are a jump (a teleport,
-- a blink, a boss leaping off screen): Sample does not interpolate across it (the
-- position changes at once at the later sample) and does not extrapolate from it.
EnemyLogic.JUMP_DISTANCE = 200

-- max: samples kept; extrapMs: how far Sample may run past the newest sample;
-- jump: the jump distance (default EnemyLogic.JUMP_DISTANCE).
function EnemyLogic.NewTrack(max, extrapMs, jump)
	return setmetatable({ s = {}, max = max or 10, extrapMs = extrapMs or 100, jump = jump or EnemyLogic.JUMP_DISTANCE,
		jumps = 0 }, Track)
end

local function MarkJump(self, i)
	local s = self.s
	local cur, prev = s[i], s[i - 1]
	if not cur then return end
	local was = cur.jump
	cur.jump = prev ~= nil and ((cur.x - prev.x) ^ 2 + (cur.y - prev.y) ^ 2) > self.jump * self.jump or nil
	if cur.jump and not was then self.jumps = self.jumps + 1 end
end

-- Adds a sample (t in ms). Out-of-order samples are inserted in place; a sample
-- with the time of an existing one replaces it.
function Track:Push(t, x, y, a)
	local s = self.s
	local i = #s
	while i >= 1 and s[i].t > t do i = i - 1 end
	if i >= 1 and s[i].t == t then
		s[i].x, s[i].y, s[i].a = x, y, a
		MarkJump(self, i)
		MarkJump(self, i + 1)
		return
	end
	table.insert(s, i + 1, { t = t, x = x, y = y, a = a })
	MarkJump(self, i + 1)
	MarkJump(self, i + 2)
	while #s > self.max do table.remove(s, 1) end
	if s[1] then s[1].jump = nil end
end

function Track:Newest() return self.s[#self.s] end
function Track:Count() return #self.s end

-- Position at time t: x, y, a, mode. mode: "interp" (between two samples),
-- "extrap" (past the newest, at most extrapMs, along the last two samples),
-- "hold" (past that: the newest), "before" (before the oldest: the oldest),
-- nil if there is no sample.
function Track:Sample(t)
	local s = self.s
	local n = #s
	if n == 0 then return nil end
	if t <= s[1].t then return s[1].x, s[1].y, s[1].a, n == 1 and "hold" or "before" end
	for i = 2, n do
		local b = s[i]
		if t <= b.t then
			local a = s[i - 1]
			if b.jump then
				-- no interpolation across a jump: the earlier position until the later sample's time
				if t < b.t then return a.x, a.y, a.a, "jumpwait" end
				return b.x, b.y, b.a, "jump"
			end
			local f = (t - a.t) / (b.t - a.t)
			return a.x + (b.x - a.x) * f, a.y + (b.y - a.y) * f, lerpAngle(a.a, b.a, f), "interp"
		end
	end
	local last = s[n]
	if last.jump then return last.x, last.y, last.a, "hold" end
	if n >= 2 and t - last.t <= self.extrapMs then
		local prev = s[n - 1]
		local dt = last.t - prev.t
		if dt > 0 then
			local f = (t - last.t) / dt
			return last.x + (last.x - prev.x) * f, last.y + (last.y - prev.y) * f, last.a, "extrap"
		end
	end
	return last.x, last.y, last.a, "hold"
end

---------------------------------------------------------------- mirror correction

-- 0.6.0: what a mirror does with its distance `err` to the interpolated position
-- (SyncEnemy.MoveMirror). Returns action, residual error after this frame's correction:
--   "snap"  err > snap (or a jump in the stream and err > deadband): teleport there;
--   "walk"  err > deadband: engine locomotion toward it; above pull also 30% closer;
--   "stop"  err < stop while walking; "none" otherwise.
EnemyLogic.MOVE = { deadband = 30, pull = 60, stop = 12, snap = 150 }

function EnemyLogic.MoveAction(err, moving, jumped, cfg)
	cfg = cfg or EnemyLogic.MOVE
	if err > cfg.snap or (jumped and err > cfg.deadband) then return "snap", 0 end
	if err > cfg.deadband then
		if err > cfg.pull then return "pull", err * 0.7 end
		return "walk", err
	end
	if moving and err < cfg.stop then return "stop", err end
	return "none", err
end

---------------------------------------------------------------- clock

-- The host's clock on a guest: offset = local - host, estimated from the host's
-- message times as the smallest (arrival - sent) seen (least delay), drifting up
-- by DRIFT ms per second so a clock drift or a route change is followed.
local Clock = {}
Clock.__index = Clock
EnemyLogic.CLOCK_DRIFT_PER_S = 1

function EnemyLogic.NewClock()
	return setmetatable({ offset = nil, at = 0 }, Clock)
end

function Clock:Update(hostT, now)
	if type(hostT) ~= "number" then return end
	local o = now - hostT
	if self.offset == nil then
		self.offset, self.at = o, now
		return
	end
	local drift = (now - self.at) / 1000 * EnemyLogic.CLOCK_DRIFT_PER_S
	self.at = now
	self.offset = math.min(self.offset + drift, o)
end

-- Host time -> local time (now if unknown).
function Clock:Local(hostT, now)
	if type(hostT) ~= "number" or self.offset == nil then return now end
	return hostT + self.offset
end

function Clock:Reset() self.offset, self.at = nil, 0 end

---------------------------------------------------------------- hit accounting

local Ledger = {}
Ledger.__index = Ledger

EnemyLogic.HIT_KINDS = { "sent", "applied", "refused", "unknown", "puppet", "ignored" }

function EnemyLogic.NewLedger()
	return setmetatable({ players = {}, total = {} }, Ledger)
end

-- kind: sent (guest: EnemyHit sent), applied / refused / unknown (host: applied
-- to the enemy, refused by the game - e.g. invulnerable -, net id unknown or the
-- enemy dead), puppet (a puppet's hit, dealt 0), ignored (guest: a hit on a
-- mirror by something other than this PC's hero).
function Ledger:Count(player, kind, amount)
	player = player or 0
	local p = self.players[player]
	if not p then
		p = {}
		self.players[player] = p
	end
	for _, t in ipairs({ p, self.total }) do
		local c = t[kind]
		if not c then
			c = { n = 0, amount = 0 }
			t[kind] = c
		end
		c.n = c.n + 1
		c.amount = c.amount + (tonumber(amount) or 0)
	end
end

function Ledger:Get(player, kind)
	local t = player == nil and self.total or self.players[player]
	local c = t and t[kind]
	return c and c.n or 0, c and c.amount or 0
end

local function fmt(v)
	if v == math.floor(v) then return string.format("%d", v) end
	return string.format("%.1f", v)
end

function Ledger:Text(player)
	local t = player == nil and self.total or (self.players[player] or {})
	local parts = {}
	for _, k in ipairs(EnemyLogic.HIT_KINDS) do
		local c = t[k]
		if c then parts[#parts + 1] = string.format("%s %d (%s)", k, c.n, fmt(c.amount)) end
	end
	return #parts > 0 and table.concat(parts, ", ") or "none"
end

---------------------------------------------------------------- distribution

local Dist = {}
Dist.__index = Dist

function EnemyLogic.NewDist(keep)
	return setmetatable({ n = 0, sum = 0, max = 0, keep = keep or 1024, v = {} }, Dist)
end

function Dist:Add(x)
	self.n = self.n + 1
	self.sum = self.sum + x
	if x > self.max then self.max = x end
	if #self.v < self.keep then
		self.v[#self.v + 1] = x
	else
		self.v[(self.n - 1) % self.keep + 1] = x
	end
end

function Dist:Mean() return self.n > 0 and self.sum / self.n or 0 end

function Dist:Pct(p)
	if #self.v == 0 then return 0 end
	local c = {}
	for i, x in ipairs(self.v) do c[i] = x end
	table.sort(c)
	local i = math.max(1, math.min(#c, math.ceil(#c * p)))
	return c[i]
end

function Dist:Text()
	if self.n == 0 then return "n 0" end
	return string.format("n %d mean %.1f p95 %.1f max %.1f", self.n, self:Mean(), self:Pct(0.95), self.max)
end

return EnemyLogic
