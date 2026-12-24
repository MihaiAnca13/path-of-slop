-- Path of Slop #59: the Shadow's 1.0 dagger skills
--
-- What the 1.0 export (upstream pull request #2724) left out of these skills: stat maps for stats PoB doesn't know,
-- and parts of a skill that only apply in some situations. Every change says which line of the skill's text it
-- comes from; the text is the game's, as poe2db.tw shows it for 1.0.0. Configuration options for the situations the
-- player controls (Ambushing, Darkness, Engulfed in Darkness) are in Ext/Fixes/Daggers1_0.lua.
--
-- Take a change out when upstream's 1.0 export maps the same stat (Tune/README.md).

local DUAL_WIELDING = { type = "Condition", var = "DualWielding" }

return {
	skills = function(skills, mod, flag, skill)
		-- 1.0 game constants the export doesn't carry (its Misc.lua is still 0.x). The 1.0 data: "BasePoisonDuration" 4
		-- (upstream's 1.0 export, pull request #2725); poe2db.tw, Poison: "lasts 4 seconds by default".
		-- This belongs with the rest of the 1.0 data (#58): take it out when that loads 1.0's game constants.
		data.gameConstants["BasePoisonDuration"] = 4
		data.misc.PoisonDurationBase = 4

		local function statSet(id, index)
			local grantedEffect = skills[id]
			return grantedEffect and grantedEffect.statSets[index]
		end

		-- Add stat maps to the stat sets of a skill (index nil: all of them) that have the stat
		local function map(id, index, stat, build)
			local grantedEffect = skills[id]
			if not grantedEffect then
				return
			end
			for i, set in ipairs(grantedEffect.statSets) do
				if index == nil or index == i then
					set.statMap = set.statMap or { }
					set.statMap[stat] = build()
				end
			end
		end

		-- Mods a stat set always has, whatever its stats
		local function baseMods(id, index, mods)
			local set = statSet(id, index)
			if set then
				set.baseMods = set.baseMods or { }
				for _, m in ipairs(mods) do
					table.insert(set.baseMods, m)
				end
			end
		end

		-- Stats several of these skills share. Each goes on every stat set of the listed skills.
		local shared = {
			-- "Both weapons Hit separately while Dual Wielding"
			display_skill_hits_with_both_weapons_when_dual_wielding = function()
				return { skill("doubleHitsWhenDualWielding", true) }
			end,
			-- "Fires 35% more Projectiles while Dual Wielding, distributed between your weapons"
			["active_skill_projectile_count_+%_final_while_dual_wielding"] = function()
				return { mod("ProjectileCount", "MORE", nil, 0, 0, DUAL_WIELDING) }
			end,
		}
		local SHARED_SKILLS = {
			"ViperStrikePlayer", "BladeOfNightPlayer", "VipersBitePlayer", "EtherealKnivesPlayer", "WhirlingBladesPlayer",
			"ShadowAssaultShadeStabPlayer", "ShadowExtractionBackstabPlayer", "CobraLashPlayer",
		}
		for _, id in ipairs(SHARED_SKILLS) do
			for stat, build in pairs(shared) do
				map(id, nil, stat, build)
			end
		end

		-- Blade of Night, Ambushing: the part used from Stealth. "When Ambushing, dash to your target and Hit all
		-- enemies within a wide swathe"
		baseMods("BladeOfNightPlayer", 2, { flag("Condition:Ambushing") })

		-- Cobra Lash (1.0.1): "Chains +(4-6) times after Hitting a Poisoned target". 1.0 had this when Ambushing.
		-- "Each Projectile's first Hit against a target affected by non-Necrotic Poison removes that Poison" and
		-- replaces it with Necrotic Poison from Cobra Lash's own Hit; "Cannot otherwise inflict Poison".
		map("CobraLashPlayer", 1, "number_of_additional_chains_to_add_after_hitting_the_first_poisoned_target", function()
			return { mod("ChainCountMax", "BASE", nil, 0, 0, { type = "ActorCondition", actor = "enemy", var = "Poisoned" }) }
		end)

		-- Whirling Blades: "Fires 1 additional Projectiles per Darkness expended when Ambushing". The Configuration's
		-- "Darkness expended when Ambushing" sets how much.
		map("WhirlingBladesPlayer", 1, "num_additional_projectiles_per_darkness_consumed", function()
			return { mod("ProjectileCount", "BASE", nil, 0, 0, { type = "Multiplier", var = "DarknessExpended" }, { type = "Condition", var = "Ambushing" }) }
		end)

		-- Viper's Bite, Serpent: "Hits inflict Poison", "Poison inflicted is Necrotic"; the Strike: "If the target is
		-- Poisoned, all regular Poison on the target is transformed into Necrotic Poison"

		-- Whispers of the Damned: "Empowered Attacks Gain (34-49)% of damage as extra Chaos damage". The skill
		-- Empowers one Attack per 10 enemy Power: the Configuration's "Is the skill Empowered?" says whether the
		-- main skill is one of them.
		map("WhispersOfTheDamnedPlayer", 1, "dark_whispers_cry_gain_all_damage_%_as_chaos", function()
			return {
				mod("DamageGainAsChaos", "BASE", nil, ModFlag.Attack, 0, { type = "GlobalEffect", effectType = "Buff", effectName = "Whispers of the Damned" }, { type = "Condition", var = "Empowered" }),
			}
		end)
	end,
}
