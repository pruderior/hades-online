--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- 0.6.6: the multiplayer settings (Online page, right column). Kept per PC in
-- <Saved Games>\Hades\HadesOnline\settings.txt (key=value lines, native
-- OnlineSettingsRead/Write; parsed here, never run).
--
-- The rules of the game are the host's: while connected, a guest uses the
-- host's values (the host sends "Settings" when the run starts, every 10 s
-- and on a change). The damage meter is each player's own choice.
--
--   enemyHealth  enemy health + this % per extra player (host's enemies)
--   enemyDamage  damage the enemies deal + this % per extra player (every PC:
--                an enemy's hit on a player is judged on that player's PC)
--   reviveHold   seconds a player holds Interact next to a downed player
--   reviveHealth health a revived player stands up with
--   damageMeter  1: each player's damage (total, share, this room, DPS) in the top-right list
--   outlines     width of the coloured outline around each player's hero: 2 normal, 1 thin, 3 thick, 0 off
--                (each player's own choice; off draws faster)
--   dpsWindow    seconds the DPS counts (the player list and the bosses' target choice)
--   reconnectWait seconds the game holds for a player who dropped out or stopped answering (0: never)
--   growthOnly   1: the rooms offer only rewards that make this escape stronger (boons, Poms, hearts, hammers, obols,
--                Hermes); no Darkness, gems, keys or nectar as a room's reward or in a trove (0.6.21; SyncRoom.lua)
--

local Online = ModRequire "Online.lua"

local Settings = {}

local function log(fmt, ...)
	OnlineLog(string.format("[settings] " .. fmt, ...))
end

local ORDER = { "enemyHealth", "enemyDamage", "reviveHold", "reviveHealth", "damageMeter", "outlines", "dpsWindow", "reconnectWait",
	"growthOnly" }
local CHOICES = {
	enemyHealth = { 0, 25, 50, 75, 100, 150 },
	enemyDamage = { 0, 10, 25, 50, 100 },
	reviveHold = { 1, 2, 3, 5 },
	reviveHealth = { 10, 25, 50 },
	damageMeter = { 1, 0 },
	outlines = { 2, 1, 3, 0 },
	dpsWindow = { 10, 15, 30, 5 },
	reconnectWait = { 180, 300, 120, 60, 0 },
	growthOnly = { 0, 1 },
}
local DEFAULTS = { enemyHealth = 50, enemyDamage = 0, reviveHold = 3, reviveHealth = 10, damageMeter = 1, outlines = 2, dpsWindow = 10,
	reconnectWait = 180, growthOnly = 0 }
local SHARED = { enemyHealth = true, enemyDamage = true, reviveHold = true, reviveHealth = true, dpsWindow = true,
	reconnectWait = true, growthOnly = true }

Settings.ORDER = ORDER
Settings.local_ = nil   -- this PC's own values
Settings.host = nil     -- the host's values while connected as a guest

local function Valid(key, v)
	for _, c in ipairs(CHOICES[key] or {}) do
		if c == v then return true end
	end
	return false
end

function Settings.Load()
	local values = {}
	for k, v in pairs(DEFAULTS) do values[k] = v end
	-- the old config.lua value is the default for enemy health
	local cfg = Online.Config and Online.Config.Room or nil
	local old = cfg and tonumber(cfg.EnemyHealthPerPlayer)
	if old and Valid("enemyHealth", math.floor(old * 100 + 0.5)) then values.enemyHealth = math.floor(old * 100 + 0.5) end
	local text = type(OnlineSettingsRead) == "function" and OnlineSettingsRead() or nil
	local read = 0
	if type(text) == "string" then
		for key, val in text:gmatch("([%a]+)%s*=%s*([%-%d]+)") do
			local n = tonumber(val)
			if CHOICES[key] and n and Valid(key, n) then
				values[key] = n
				read = read + 1
			end
		end
	end
	Settings.local_ = values
	log("loaded (%d value(s) from the file): %s", read, Settings.Text(values))
	return values
end

local function Local()
	return Settings.local_ or Settings.Load()
end

function Settings.Text(values)
	local parts = {}
	for _, k in ipairs(ORDER) do parts[#parts + 1] = k .. "=" .. tostring(values[k]) end
	return table.concat(parts, " ")
end

function Settings.Save()
	local values = Local()
	local lines = { "# Hades Online multiplayer settings (Online page); one key=value per line" }
	for _, k in ipairs(ORDER) do lines[#lines + 1] = k .. "=" .. tostring(values[k]) end
	if type(OnlineSettingsWrite) ~= "function" then return false end
	local ok, err = OnlineSettingsWrite(table.concat(lines, "\n") .. "\n")
	if not ok then log("cannot save: %s", tostring(err)) end
	return ok
end

-- The value in force on this PC: the host's for the shared rules while this PC is a connected guest.
function Settings.Get(key)
	local s = Online.Session
	if SHARED[key] and Settings.host and s and s.role == "guest" and s:IsConnected() and Settings.host[key] ~= nil then
		return Settings.host[key]
	end
	return Local()[key]
end

-- The next choice of one setting (Online page button).
function Settings.Cycle(key)
	local values = Local()
	local list = CHOICES[key]
	if not list then return end
	local idx = 1
	for i, c in ipairs(list) do
		if c == values[key] then idx = i end
	end
	values[key] = list[idx % #list + 1]
	Settings.Save()
	log("%s -> %s", key, tostring(values[key]))
	Settings.Broadcast("changed")
	-- 0.6.9: a setting that changes how things look now (the player outlines: SyncParty.lua)
	if Settings.OnChange then
		local ok, err = pcall(Settings.OnChange, key, values[key])
		if not ok then log("change of %s: %s", key, tostring(err)) end
	end
	return values[key]
end

-- 0.6.9: a rule of the host's (a guest uses the host's value), not this player's own choice
function Settings.IsShared(key) return SHARED[key] == true end

-- 0.6.9: the width of the coloured outline around each player's hero (coop/PlayerVisibilityHelper.lua);
-- 0 = no outline (draws faster)
function HadesOnlineOutlineWidth()
	return tonumber(Settings.Get("outlines")) or 2
end

function Settings.Label(key)
	local v = Settings.Get(key)
	if key == "enemyHealth" then return string.format("Enemy health: +%d%% per extra player", v) end
	if key == "enemyDamage" then return string.format("Enemy damage: +%d%% per extra player", v) end
	if key == "reviveHold" then return string.format("Revive: hold Interact %d s", v) end
	if key == "reviveHealth" then return string.format("Revived with %d health", v) end
	if key == "damageMeter" then return "Damage stats in the player list: " .. (v == 1 and "on" or "off") end
	if key == "outlines" then
		return "Player outlines: " .. (({ [1] = "thin", [2] = "normal", [3] = "thick" })[v] or "off (smoother)")
	end
	if key == "dpsWindow" then return string.format("DPS: last %d s (bosses chase the top DPS)", v) end
	if key == "growthOnly" then
		return v == 1 and "Room rewards: only run growth (no keys/gems)" or "Room rewards: all kinds"
	end
	if key == "reconnectWait" then
		return v > 0 and string.format("Dropped player: game holds up to %d s", v) or "Dropped player: no hold"
	end
	return key
end

-- Host: the shared rules to the guests.
function Settings.Broadcast(why, peer)
	local s = Online.Session
	if not s or s.role ~= "host" or not s:IsConnected() then return end
	local values = Local()
	local d = {}
	for k in pairs(SHARED) do d[k] = values[k] end
	s:Send("Settings", { v = d }, true, peer)
	if why ~= "periodic" then log("host: sent to the guests (%s): %s", tostring(why), Settings.Text(values)) end
end

function Settings.OnMessage(d, session)
	if session.role ~= "guest" or d.p ~= 1 or type(d.v) ~= "table" then return end
	local h = {}
	for k in pairs(SHARED) do
		local n = tonumber(d.v[k])
		if n and Valid(k, n) then h[k] = n end
	end
	local before = Settings.host and Settings.Text(Settings.host) or ""
	Settings.host = h
	local now = Settings.Text(h)
	if now ~= before then log("guest: the host's rules: %s", now) end
end

local lastSent, lastCount = 0, 0
function Settings.Tick()
	local s = Online.Session
	if not s or s.role ~= "host" or not s:IsConnected() then
		lastCount = 0
		return
	end
	local t = OnlineTimeMs()
	local n = #s:RemotePlayerIds()
	if n ~= lastCount then
		-- a player joined: the rules at once
		lastCount = n
		lastSent = t
		Settings.Broadcast("player joined")
	elseif t - lastSent >= 10000 then
		lastSent = t
		Settings.Broadcast("periodic")
	end
end

return Settings
