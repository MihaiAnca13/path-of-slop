-- Path of Slop #82: the Assassin's Lethal Venom (1.0).
--
-- "Poisons you inflict deal Damage 30% faster" is PoB's existing PoisonFaster (ModParser).
-- "Cannot inflict non-Necrotic Poison on targets already inflicted with non-Necrotic Poison": at most one regular
-- Poison on a target.
-- "Non-Necrotic Poison you inflict has 50% chance to be re-inflicted as Necrotic Poison after expiring, with an
-- unscalable duration of 16 seconds": Necrotic Poison behaves like regular Poison but does not count toward the
-- target's Poison limit. For each regular Poison that expires, 50% of the time a Necrotic Poison is applied for its
-- fixed duration; the average active Necrotic stacks are therefore expiry rate x chance x duration.
local LethalVenom = { }

-- Upstream marks skills whose Poison is already Necrotic (or comes from a gas cloud)
local function isNativeNecrotic(skillFlags)
	return skillFlags and (skillFlags.necroticPoison or skillFlags.gasCloudPoison)
end

function LethalVenom.PoisonMaxStacks(skillModList, cfg, ailment, maxStacks, skillFlags)
	if ailment == "Poison" and skillModList:Flag(cfg, "LethalVenom") and not isNativeNecrotic(skillFlags) then
		return 1
	end
	return maxStacks
end

function LethalVenom.PoisonExtraDPS(skillModList, cfg, output, globalOutput, baseVal, effectMod, rateMod, effMult, activeAilments, skillFlags)
	if not skillModList:Flag(cfg, "LethalVenom") or isNativeNecrotic(skillFlags) then
		return 0
	end
	local chance = skillModList:Sum("BASE", cfg, "NonNecroticPoisonReapplyChance") / 100
	local necroticDuration = skillModList:Sum("BASE", cfg, "NecroticPoisonDuration")
	local poisonDuration = globalOutput.PoisonDuration or 0
	if chance <= 0 or necroticDuration <= 0 or poisonDuration <= 0 or activeAilments <= 0 then
		return 0
	end
	local perStackDPS = baseVal * effectMod * rateMod * effMult
	return perStackDPS * (activeAilments / poisonDuration) * chance * necroticDuration
end

return LethalVenom
