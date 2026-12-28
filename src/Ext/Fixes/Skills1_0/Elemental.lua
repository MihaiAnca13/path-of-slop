-- Path of Slop #64: the Elemental skills (the Sorceress's spells). Only what 1.0 changed that the export's numbers
-- don't bring by themselves. The pull request for #64 lists the skills 1.0 changed and what was done for each.
local m_min, m_max, s_format = math.min, math.max, string.format
return {
	skills = function(skills, mod, flag, skill)
		-- Flameblast: 1.0 took away its 10 second cooldown. PoB's speed for it was the cooldown, so without one it
		-- counted a release every cast time (0.25 seconds at level 20), whatever the number of stages. A release
		-- comes after channelling every stage, so the time between hits is the cast time for each stage, and at
		-- least the 0.49 seconds of minimum channel time, as PoB already does for Detonating Arrow and Bonestorm.
		local flameblast = skills["FlameblastPlayer"]
		local setChannelTime = flameblast.preDamageFunc
		flameblast.preDamageFunc = function(activeSkill, output, breakdown)
			if setChannelTime then
				setChannelTime(activeSkill, output, breakdown)
			end
			activeSkill.skillData.hitTimeMultiplier = activeSkill.skillData.channelTimeMultiplier
		end

		-- Firestorm: "Fire Infusion grants 100% more Damage" (0.x: increased, which PoB didn't count either), to
		-- the fire bolts and to the Ice and Lightning bolts it rains with the other Infusions. PoB has no condition
		-- for a consumed Fire Infusion, so it's a skill part. The Fire-Infused storm also drops bolts twice as often
		-- over a larger area; PoB counts every bolt as hitting the one enemy, so that part is left out: the bolts
		-- that hit one enemy stay about as many.
		local firestorm = skills["FirestormPlayer"]
		firestorm.parts = {
			{ name = "Not Fire-Infused" },
			{ name = "Fire-Infused" },
		}
		for _, statSet in ipairs(firestorm.statSets) do
			statSet.statMap = statSet.statMap or { }
			statSet.statMap["firestorm_damage_+%_final_if_consumed_fire_infusion"] = {
				mod("Damage", "MORE", nil, 0, 0, { type = "SkillPart", skillPart = 2 }),
			}
		end

		-- Orb of Storms (1.0): the Orb's damage is per bolt, not per cast. A cast places an Orb that fires one
		-- bolt on placement, one every 4 seconds, and one whenever you cast a Spell near it. It expires after
		-- firing 6 bolts or after its 12 second duration. Limit is 1, raised by Overabundance ("base_limit_+")
		-- and passives such as Secrets of the Orb ("Orb Skills have +1 to Limit").
		-- The Configuration option "Spells cast per second near the Orb" is the rate of the other Spells cast
		-- beside it. Sustained rate includes the Orb's own cast time to replace an expired Orb.
		local orb = skills["OrbOfStormsPlayer"]
		local orbSet = orb.statSets[1]
		orbSet.statMap = orbSet.statMap or { }
		orbSet.statMap["orb_of_storms_base_bolt_frequency_ms"] = {
			skill("orbOfStormsBoltInterval", nil),
			div = 1000,
		}
		orbSet.statMap["orb_of_storms_maximum_number_of_hits"] = {
			skill("orbOfStormsMaxBolts", nil),
		}
		orbSet.statMap["orb_of_storms_base_maximum_number_of_orbs"] = {
			skill("orbOfStormsBaseLimit", nil),
		}
		orb.preDamageFunc = function(activeSkill, output, breakdown)
			local skillData, skillModList, skillCfg = activeSkill.skillData, activeSkill.skillModList, activeSkill.skillCfg
			local interval = skillData.orbOfStormsBoltInterval or 4
			local maxBolts = m_max(1, skillData.orbOfStormsMaxBolts or 6)
			local limit = m_max(1, (skillData.orbOfStormsBaseLimit or 1) + skillModList:Sum("BASE", skillCfg, "SkillLimit"))
			local castsPerSecond = m_max(0, skillModList:Sum("BASE", skillCfg, "Multiplier:OrbOfStormsCastsPerSecond") or 0)
			local duration = output.Duration or skillData.duration or 0
			if duration <= 0 then
				return
			end
			local boltRate = 1 / interval + castsPerSecond
			-- One bolt when cast, then the timer and nearby casts, until the bolt limit or duration ends.
			local boltsPerOrb = m_min(maxBolts, 1 + boltRate * duration)
			local lifetime = boltRate > 0 and m_min(duration, m_max(0, boltsPerOrb - 1) / boltRate) or duration
			local castSpeed = m_max(calcLib.mod(skillModList, skillCfg, "Speed"), 0.01)
			local castTime = activeSkill.activeEffect.grantedEffect.castTime / castSpeed
			local boltsPerSecond = limit * boltsPerOrb / (lifetime + castTime)
			skillData.hitTimeOverride = boltsPerSecond > 0 and 1 / boltsPerSecond or nil
			output.OrbOfStormsOrbs = limit
			output.OrbOfStormsBoltsPerOrb = boltsPerOrb
			output.OrbOfStormsBoltsPerSecond = boltsPerSecond
			if breakdown then
				breakdown.OrbOfStorms = {
					s_format("%d ^8(orb limit)", limit),
					s_format("%.2f ^8bolts per orb (%d max, over %.2fs)", boltsPerOrb, maxBolts, duration),
					s_format("/ %.2fs ^8(lifetime + %.2fs cast time)", lifetime, castTime),
					s_format("= %.2f ^8bolts per second", boltsPerSecond),
				}
			end
		end
	end,
}
