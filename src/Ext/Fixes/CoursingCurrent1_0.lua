-- Path of Slop: Coursing Current (1.0).
--
-- "Shocking or Electrocuting a target with Supported Skills Triggers Coursing Current, which sends Chaining
-- Lightning Projectiles to nearby Drenched targets." Modules/CalcTriggers.lua already builds the triggered spell
-- and attack active skills; these config entries give them a trigger rate from the supported skill's hit rate and
-- chance to Shock. Electrocute is not estimated; the Configuration option can override the rate.
local m_max, m_min, s_format = math.max, math.min, string.format

local function configuredRate(env)
	return m_max(tonumber(env.configInput.coursingCurrentTriggerRate) or 0, 0)
end

local function sourceRate(env, actor, sourceData)
	local rate = configuredRate(env)
	if rate > 0 then
		return rate, { s_format("%.2f ^8(configured triggers per second)", rate) }
	end
	local output = sourceData.Env.player.output
	local hitRate = (sourceData.HitSpeed or sourceData.Speed or 0) * (output.DpsMultiplier or 1)
	return hitRate, { s_format("%.2f ^8(hit rate)", hitRate) }
end

local function chanceFromSource(env, actor, sourceData)
	if configuredRate(env) > 0 then
		return 100
	end
	local output = sourceData.Env.player.output
	local hitChance = m_min(m_max(output.HitChance or 100, 0), 100)
	local shockChance = m_min(m_max(output.ShockChance or 0, 0), 100)
	local chance = hitChance * shockChance / 100
	local lines = { s_format("x %.0f%% ^8(chance to Shock)", shockChance) }
	if hitChance < 100 then
		table.insert(lines, s_format("x %.0f%% ^8(hit chance)", hitChance))
	end
	return chance, lines
end

local function isSpell(skill)
	return skill.skillTypes[SkillType.Spell]
end

local function isAttack(skill)
	return skill.skillTypes[SkillType.Attack]
end

return {
	configs = function()
		return {
			["TriggeredDeadlyCurrentPlayer"] = {
				fromSupport = true,
				sourceCond = isSpell,
				ignoreHitChance = true,
				sourceRate = sourceRate,
				chanceFromSource = chanceFromSource,
			},
			["TriggeredDeadlyCurrentAttackPlayer"] = {
				fromSupport = true,
				sourceCond = isAttack,
				ignoreHitChance = true,
				sourceRate = sourceRate,
				chanceFromSource = chanceFromSource,
			},
		}
	end,
}
