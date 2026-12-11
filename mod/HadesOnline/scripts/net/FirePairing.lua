--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- DESIGN.md 6.1 decision 18 (0.4.1): the owner's PC is the authority for weapon
-- fires. Every weapon fire of a player's own hero is announced with a reliable
-- HeroFire {p, n, w, a, t} (fire number, weapon name, angle in degrees, sender
-- time on the input clock). The receiver pairs each announced fire with a fire
-- its puppet made by replaying the input (same weapon name, puppet fire time
-- within WINDOW_MS of the time the owner's input of that moment is played
-- here); an announced fire left unpaired after the window is forced on the
-- puppet (FireWeaponFromUnit, the owner's angle). A puppet fire that no
-- announced fire claims within the window (plus GRACE_MS for a late message)
-- is an "extra" fire: it cannot be taken back, it is only counted.
--
-- Pure Lua (no game functions): the game (SyncHero.lua) and net_selftest use it.
-- Times are milliseconds on one clock (the game: OnlineInputClockMs()).
--

local FirePairing = {}
FirePairing.__index = FirePairing

FirePairing.WINDOW_MS = 300  -- owner fire vs. puppet fire, both on this PC's clock
FirePairing.GRACE_MS = 500   -- a puppet fire waits this much longer for a late HeroFire
FirePairing.ECHO_MS = 500    -- a forced fire's own OnWeaponFired comes within this
FirePairing.STALE_MS = 3000  -- announced fires older than this are dropped, not forced
FirePairing.MAX_PENDING = 64

function FirePairing.new(opts)
	opts = opts or {}
	local self = setmetatable({}, FirePairing)
	self.window = opts.windowMs or FirePairing.WINDOW_MS
	self.grace = opts.graceMs or FirePairing.GRACE_MS
	self.pending = {}  -- announced, not yet paired: { n, w, a, at (expected local time), recv }
	self.puppet = {}   -- puppet fires not yet claimed: { w, at }
	self.echoes = {}   -- forced fires whose OnWeaponFired is still to come: { w, at }
	self.seen = {}     -- fire numbers already received (duplicates)
	self.stats = { received = 0, paired = 0, forced = 0, notForced = 0, stale = 0, extra = 0, puppetFires = 0,
		duplicates = 0, sumDelta = 0, maxDelta = 0 }
	return self
end

local function closest(list, w, at, window)
	local best, bestD
	for i, e in ipairs(list) do
		if e.w == w then
			local d = math.abs(e.at - at)
			if d <= window and (not bestD or d < bestD) then best, bestD = i, d end
		end
	end
	return best, bestD
end

function FirePairing:Paired(delta)
	local s = self.stats
	s.paired = s.paired + 1
	s.sumDelta = s.sumDelta + delta
	if delta > s.maxDelta then s.maxDelta = delta end
end

-- A HeroFire arrived. expectedAt: when the owner's input of the fire moment is
-- played on this PC (nil = unknown: now). senderT: the message's t; n and t
-- together are the duplicate key (the owner's fire numbers restart at 1 when
-- its Lua state is rebuilt on a map load).
function FirePairing:OwnerFire(n, w, a, expectedAt, now, senderT)
	n = tonumber(n)
	if n then
		local key = tostring(n) .. "@" .. tostring(senderT)
		if self.seen[key] then
			self.stats.duplicates = self.stats.duplicates + 1
			return "duplicate"
		end
		self.seen[key] = now
		self.seenCount = (self.seenCount or 0) + 1
		if self.seenCount > 512 then -- memory bound: forget keys older than a minute
			self.seenCount = 0
			for k, at in pairs(self.seen) do
				if now - at > 60000 then self.seen[k] = nil else self.seenCount = self.seenCount + 1 end
			end
		end
	end
	self.stats.received = self.stats.received + 1
	local at = tonumber(expectedAt) or now
	local i, d = closest(self.puppet, w, at, self.window)
	if i then
		table.remove(self.puppet, i)
		self:Paired(d)
		return "paired"
	end
	self.pending[#self.pending + 1] = { n = n, w = w, a = a, at = at, recv = now }
	while #self.pending > FirePairing.MAX_PENDING do
		table.remove(self.pending, 1)
		self.stats.stale = self.stats.stale + 1
	end
	return "pending"
end

-- The puppet fired weapon w (OnWeaponFired), at time now.
function FirePairing:PuppetFire(w, now)
	-- our own forced fire coming back: not a puppet fire
	for i, e in ipairs(self.echoes) do
		if e.w == w and now - e.at <= FirePairing.ECHO_MS then
			table.remove(self.echoes, i)
			return "echo"
		end
	end
	self.stats.puppetFires = self.stats.puppetFires + 1
	local i, d = closest(self.pending, w, now, self.window)
	if i then
		table.remove(self.pending, i)
		self:Paired(d)
		return "paired"
	end
	self.puppet[#self.puppet + 1] = { w = w, at = now }
	return "unclaimed"
end

-- Announced fires whose window has passed: the caller forces them (or not) and
-- reports with Forced(entry, ok). Unclaimed puppet fires past window + grace
-- become "extra".
function FirePairing:Due(now)
	local out = {}
	local keep = {}
	for _, e in ipairs(self.pending) do
		if now - e.recv > FirePairing.STALE_MS and now - e.at > FirePairing.STALE_MS then
			self.stats.stale = self.stats.stale + 1
		elseif now > e.at + self.window then
			out[#out + 1] = e
		else
			keep[#keep + 1] = e
		end
	end
	self.pending = keep
	local pk = {}
	for _, e in ipairs(self.puppet) do
		if now > e.at + self.window + self.grace then
			self.stats.extra = self.stats.extra + 1
		else
			pk[#pk + 1] = e
		end
	end
	self.puppet = pk
	local ek = {}
	for _, e in ipairs(self.echoes) do
		if now - e.at <= FirePairing.ECHO_MS then ek[#ek + 1] = e end
	end
	self.echoes = ek
	return out
end

-- The caller tried to force entry e at time now (ok = the fire call was made).
function FirePairing:Forced(e, ok, now)
	if ok then
		self.stats.forced = self.stats.forced + 1
		self.echoes[#self.echoes + 1] = { w = e.w, at = now }
	else
		self.stats.notForced = self.stats.notForced + 1
	end
end

-- "owner fires N: paired P, forced F (not forced X, stale S), puppet fires Q (extra E)"
function FirePairing:StatsText()
	local s = self.stats
	return string.format("HeroFire received %d: paired %d (avg %.0f ms, max %.0f), forced %d, not forced %d, stale %d, "
		.. "duplicates %d; puppet fires %d, extra %d; waiting %d/%d", s.received, s.paired,
		s.paired > 0 and s.sumDelta / s.paired or 0, s.maxDelta, s.forced, s.notForced, s.stale, s.duplicates,
		s.puppetFires, s.extra, #self.pending, #self.puppet)
end

return FirePairing
