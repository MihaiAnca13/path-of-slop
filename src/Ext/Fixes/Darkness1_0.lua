-- Path of Slop #81: the Shadow's 1.0 Darkness pool, the Darkness spent by Ambushing Attacks, and Shadowcloak.
--
-- Darkness: "Ambushing Attacks expend all of your Darkness to deal 2% more damage per Darkness expended. By default
-- you have 30 maximum Darkness." The passive tree adds maximum Darkness ("+X to Maximum Darkness") and Darkness
-- Effect ("Skills that consume Darkness count as consuming 8% increased amount of Darkness"); Dark Fortune
-- ("Regenerate 3 Darkness per second", "Darkness Remnants you create also grant 5 Shadowcloak") adds regeneration
-- and Shadowcloak. Shadowcloak: "Each stack ... causes you to take -1 Pre-mitigation Physical Damage from Hits."
-- The Configuration's Darkness expended field overrides the default (the build's maximum Darkness).
local Darkness = { }

local BASE_MAXIMUM_DARKNESS = 30
local BASE_MORE_DAMAGE_PER_DARKNESS = 2

function Darkness.InitModDB(env, modDB)
	if modDB ~= env.modDB then
		return
	end
	modDB:NewMod("Darkness", "BASE", BASE_MAXIMUM_DARKNESS, "Base")
end

function Darkness.PerformStart(env, modDB)
	if modDB ~= env.modDB then
		return
	end
	local input = env.configInput or { }
	local spent = input.multiplierDarknessExpended
	if spent == nil then
		spent = (modDB:Sum("BASE", nil, "Darkness")) * (1 + modDB:Sum("INC", nil, "Darkness") / 100)
	end
	local consumedInc = modDB:Sum("INC", nil, "DarknessConsumed") / 100
	if input.conditionAmbushing then
		consumedInc = consumedInc + modDB:Sum("INC", nil, "DarknessConsumedAmbushing") / 100
	end
	modDB:NewMod("Multiplier:DarknessExpended", "BASE", spent * (1 + consumedInc), "Darkness")
	-- The Damage line keeps the Ambushing condition out of the Configuration's used conditions unless the player
	-- set Darkness expended explicitly (then it shows the Ambushing box, as before) or a passive uses it.
	local source = input.multiplierDarknessExpended ~= nil and "Config" or "Base"
	modDB:NewMod("Damage", "MORE", BASE_MORE_DAMAGE_PER_DARKNESS, source, ModFlag.Attack, 0,
		{ type = "Multiplier", var = "DarknessExpended" },
		{ type = "Condition", var = "Ambushing" },
		{ type = "Condition", var = "Combat" })

	local shadowcloak = input.multiplierShadowcloakStacks
	if shadowcloak and shadowcloak > 0 then
		-- Shadowcloak is pre-mitigation flat Physical damage reduction per hit; the game's value is 1 per stack.
		-- PoB's flat taken damage applies after mitigation, so this is an approximation.
		modDB:NewMod("PhysicalDamageTaken", "BASE", -shadowcloak, "Shadowcloak")
	end
end

return Darkness
