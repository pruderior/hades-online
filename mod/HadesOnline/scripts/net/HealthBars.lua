--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Remote players' health above their heads (DESIGN.md 6.1 decision 14).
--
-- Online, the coop fork's second-player HUD is not shown (coop/CoopPlayers.lua
-- LocalOnlyUi). Every remote hero (puppet) gets a thin bar with the player's
-- name above it, attached to its unit so it follows it, built from the same
-- obstacles as the game's enemy health bars (CombatPresentation.lua
-- CreateHealthBar: EnemyHealthBar backing + EnemyHealthBarFill, frame target =
-- 1 - fraction), but green, narrower and higher. Health and max health come
-- from the player's HeroSnap (their own PC is authoritative, DESIGN.md section
-- 2); a dead or downed player is shown greyed. The local HUD is unchanged.
-- Obstacles are destroyed with the map; Reset() forgets them on a map load.
--

local HealthBars = {}

local OFFSET_Y = -185      -- above the hero's head (enemy bars: -155)
local NAME_OFFSET_Y = -22  -- name above the bar
local SCALE_X = 0.75
local COLOR_ALIVE = { 70, 200, 90, 255 }
local COLOR_LOW = { 230, 170, 40, 255 }
local COLOR_DEAD = { 120, 120, 120, 255 }
local COLOR_BACK_DEAD = { 70, 70, 70, 255 }
local COLOR_NAME = { 255, 255, 255, 255 }
local COLOR_NAME_DEAD = { 150, 150, 150, 255 }

local bars = {} -- [playerId] = { unit, back, fill, label, name, hp, mhp, dead }
HealthBars.bars = bars

local function log(fmt, ...)
	OnlineLog(string.format("[bars] " .. fmt, ...))
end

function HealthBars.Get(playerId)
	return bars[playerId]
end

function HealthBars.Destroy(playerId, why)
	local b = bars[playerId]
	if not b then return end
	bars[playerId] = nil
	pcall(Destroy, { Ids = { b.back, b.fill, b.label } })
	log("player %d: health bar removed (%s)", playerId, tostring(why))
end

-- Map load: the obstacles went with the old map.
function HealthBars.Reset()
	for id in pairs(bars) do bars[id] = nil end
end

local function Apply(b)
	local mhp = (b.mhp and b.mhp > 0) and b.mhp or 50
	local hp = math.max(0, math.min(b.hp or mhp, mhp))
	local fraction = b.dead and 1 or hp / mhp
	SetAnimationFrameTarget({ Name = "EnemyHealthBarFill", Fraction = 1 - fraction, DestinationId = b.fill, Instant = true })
	if b.dead then
		SetColor({ Id = b.fill, Color = COLOR_DEAD })
		SetColor({ Id = b.back, Color = COLOR_BACK_DEAD })
		ModifyTextBox({ Id = b.label, Color = COLOR_NAME_DEAD, Text = b.name .. " (down)", AutoSetDataProperties = false })
	else
		SetColor({ Id = b.fill, Color = fraction <= 0.3 and COLOR_LOW or COLOR_ALIVE })
		SetColor({ Id = b.back, Color = { 255, 255, 255, 255 } })
		ModifyTextBox({ Id = b.label, Color = COLOR_NAME, Text = b.paused and (b.name .. " (paused)") or b.name,
			AutoSetDataProperties = false })
	end
end

-- The bar of `playerId` on `unit` (created once per unit).
function HealthBars.Ensure(playerId, unit, name)
	local b = bars[playerId]
	if b and b.unit == unit then
		if b.name ~= name then
			b.name = name
			pcall(Apply, b)
		end
		return b
	end
	if b then HealthBars.Destroy(playerId, "new unit") end
	log("player %d: creating the health bar on unit %s", playerId, tostring(unit))
	local ok, err = pcall(function()
		local back = SpawnObstacle({ Name = "EnemyHealthBar", Group = "Combat_UI_World_Backing", DestinationId = unit,
			Attach = true, OffsetY = OFFSET_Y, TriggerOnSpawn = false })
		local fill = SpawnObstacle({ Name = "EnemyHealthBarFill", Group = "Combat_UI_World", DestinationId = unit,
			Attach = true, OffsetY = OFFSET_Y, TriggerOnSpawn = false })
		local label = SpawnObstacle({ Name = "BlankObstacle", Group = "Combat_UI_World", DestinationId = unit,
			Attach = true, OffsetY = OFFSET_Y + NAME_OFFSET_Y, TriggerOnSpawn = false })
		SetScaleX({ Ids = { back, fill }, Fraction = SCALE_X })
		CreateTextBox({ Id = label, Text = name, FontSize = 18, Font = "AlegreyaSansSCBold", Color = COLOR_NAME,
			ShadowColor = { 0, 0, 0, 240 }, ShadowOffset = { 0, 2 }, ShadowBlur = 0, OutlineThickness = 2,
			OutlineColor = { 0, 0, 0, 1 }, Justification = "Center", OffsetY = 0 })
		b = { unit = unit, back = back, fill = fill, label = label, name = name, hp = nil, mhp = nil, dead = false }
		bars[playerId] = b
		Apply(b)
	end)
	if not ok then
		log("player %d: cannot create the health bar on unit %s: %s", playerId, tostring(unit), tostring(err))
		return nil
	end
	log("player %d: health bar '%s' on unit %s (obstacles %s/%s/%s)", playerId, name, tostring(unit), tostring(b.back),
		tostring(b.fill), tostring(b.label))
	return b
end

-- From the player's HeroSnap. Logs every change of dead/alive/paused and every
-- change of health by at least 1. paused (0.4.1, decision 19): that player has
-- the pause menu open ("Name (paused)").
function HealthBars.Update(playerId, hp, mhp, dead, paused)
	local b = bars[playerId]
	if not b then return end
	hp, mhp, dead, paused = tonumber(hp), tonumber(mhp), dead and true or false, paused and true or false
	if b.hp == hp and b.mhp == mhp and b.dead == dead and b.paused == paused then return end
	local changedDead = b.dead ~= dead
	local changedPaused = b.paused ~= paused
	local before = b.hp
	b.hp, b.mhp, b.dead, b.paused = hp, mhp, dead, paused
	local ok, err = pcall(Apply, b)
	if not ok then
		log("player %d: update failed: %s", playerId, tostring(err))
		return
	end
	if changedDead or changedPaused or before == nil or math.abs((before or 0) - (hp or 0)) >= 1 then
		log("player %d: health %s/%s%s%s", playerId, tostring(hp), tostring(mhp), dead and " DEAD (bar greyed)" or "",
			paused and " PAUSED (pause menu open on that PC)" or "")
	end
end

return HealthBars
