-- Path of Slop: the Ignite that Torchoak Step's totems inflict. See Ext/Fixes/TotemIgnite1_0.lua, which sets its damage.
return {
	skills = function(skills, mod, flag)
		skills["TorchoakStepIgnitePlayer"] = {
			name = "Torchoak Step Ignite",
			hidden = true,
			fromItem = true,
			color = 4,
			description = "Your Totems Ignite Enemies near them, based on the Totems' maximum Life.",
			skillTypes = { [SkillType.Hit] = true, [SkillType.Fire] = true, [SkillType.DamageOverTime] = true, },
			castTime = 0,
			qualityStats = { },
			levels = { [1] = { levelRequirement = 0, }, },
			statSets = {
				[1] = {
					label = "Torchoak Step Ignite",
					incrementalEffectiveness = 0,
					statDescriptionScope = "gem_stat_descriptions",
					-- Ignites without hitting, as Radiance does
					baseFlags = { fakeHit = true, },
					baseMods = {
						mod("EnemyIgniteChance", "BASE", 100),
						flag("NeverCrit"),
					},
					constantStats = { },
					stats = { "base_skill_show_average_damage_instead_of_dps", },
					levels = { [1] = { actorLevel = 1, }, },
				},
			},
		}
	end,
}
