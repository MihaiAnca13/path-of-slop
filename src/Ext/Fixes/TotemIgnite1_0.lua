-- Path of Slop: Torchoak Step's ignite.
--
-- "Your Totems Ignite Enemies within a radius of 2 metres as though dealing Base Fire Damage equal to (160-200)% of
-- their maximum Life". Upstream doesn't read the line. The boots grant the ignite as a skill of its own
-- (Skills1_0/TorchoakStep.lua), as Radiant Grief grants Radiance; its base Fire damage is set here from the life of
-- the build's totem with the most, since only the strongest Ignite on an enemy deals damage.
--
-- Assumption: "Base Fire Damage" scales with modifiers to damage and to Ignite as Radiance's does. The game's text
-- doesn't say it outright. Area and Totem damage modifiers aren't applied: nothing says that they do.
--
-- Take this out, with Skills1_0/TorchoakStep.lua and its lines in Fixes.lua, ModCacheLines.lua and Skills1_0.lua,
-- when upstream reads the line.
local TotemIgnite = { }

local SKILL_ID = "TorchoakStepIgnitePlayer"

function TotemIgnite.modLines(mod)
	return {
		["your totems ignite enemies within a radius of [%d%.]+ metres? as though dealing base fire damage equal to (%d+)%% of their maximum life"] = function(num)
			return {
				mod("ExtraSkill", "LIST", { skillId = SKILL_ID, level = 1, noSupports = true }),
				mod("TotemLifeAsIgniteBaseFire", "BASE", num),
			}
		end,
	}
end

-- The same sum as CalcOffence's TotemLife, which is only worked out for the skill being calculated
local function totemLife(totem)
	local base = math.floor(data.monsterAllyLifeTable[totem.skillData.totemLevel] * data.totemLifeMult[totem.skillTotemId])
	return round(base * calcLib.mod(totem.skillModList, totem.skillCfg, "TotemLife"))
end

-- Modules/CalcOffence.lua, before the skill's damage is worked out
function TotemIgnite.setBaseDamage(activeSkill)
	if activeSkill.activeEffect.grantedEffect.id ~= SKILL_ID then
		return
	end
	local life = 0
	for _, skill in ipairs(activeSkill.actor.activeSkillList) do
		if skill.skillTotemId and not skill.activeEffect.statSet.skillFlags.disable then
			life = math.max(life, totemLife(skill))
		end
	end
	local damage = life * activeSkill.skillModList:Sum("BASE", activeSkill.skillCfg, "TotemLifeAsIgniteBaseFire") / 100
	activeSkill.skillData.FireMin = damage
	activeSkill.skillData.FireMax = damage
end

return TotemIgnite
