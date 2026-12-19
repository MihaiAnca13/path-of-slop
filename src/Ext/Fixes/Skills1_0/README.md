# Remaining 1.0 skill fixes

The exported overlay from parent PR #72 was retired when the working fork updated to PoB 0.26.0 and upstream dev.
Gems, skills, item bases and stat descriptions now come directly from upstream.

`../Skills1_0.lua` runs these patches after upstream data loads, in its `TUNES` order. Each file retains its parent
issue number (#58–65). `SupportsConfig.lua` is loaded separately from `Modules/ConfigOptions.lua`.

The old Added Attack Time patches, Flicker Strike repeat speed override and Bone Shrapnel fallback were removed
because upstream supplies them. Soul Extraction now uses upstream's Decay uptime calculation, and Shock and Awe
keeps upstream's corrected level tables. Maps for supports absent from the upstream catalogue were retired.
The Ice Fragments triggered by Escape Shot still inherit their parent's added time.
Remove further patches when upstream implements the same behavior; keep the regression specs.

## What a file looks like

A file returns a table with up to five functions (`statMap`, `skills`, `gems`, `bases`, `minions`). Each runs once,
while PoB starts, after upstream data of its kind is in place and before PoB works through that data. Leave out the
ones you don't need.

```lua
-- Path of Slop #59: the Shadow's dagger skills
return {
	-- statMap: the stat map every skill falls back on (Data/SkillStatMap.lua), by stat name. Runs before the skills.
	-- For a stat 1.0 renamed in many skills: map it here once rather than in each skill.
	statMap = function(statMap, mod, flag, skill)
		statMap["some_renamed_1_0_stat"] = {
			skill("duration", nil),
			div = 1000,
		}
	end,
	-- skills: data.skills, by granted effect id. mod, flag and skill are the helpers the skill files use.
	-- Change the raw tables, as a skill file would write them: PoB adds stat maps' sources and metatables later.
	skills = function(skills, mod, flag, skill)
		local viperStrike = skills["ViperStrikePlayer"]
		viperStrike.statSets[1].baseFlags.melee = true
		viperStrike.statSets[1].statMap["some_1_0_stat"] = {
			mod("Damage", "MORE", nil, ModFlag.Attack),
		}
		table.insert(viperStrike.statSets[1].constantStats, { "some_other_stat", 10 })
	end,
	-- gems: data.gems, by gem id (e.g. "Metadata/Items/Gems/SkillGemViperStrike")
	gems = function(gems)
	end,
	-- bases: data.itemBases, by base id (e.g. "Metadata/Items/Weapons/OneHandWeapons/Daggers/FourDagger1")
	bases = function(itemBases)
	end,
	-- minions: data.minions, by minion id (e.g. "ManifestWeapon")
	minions = function(minions, mod, flag, skill)
	end,
}
```

Global names such as `SkillType`, `ModFlag` and `KeywordFlag` work as they do in the skill files, including the
skill types 1.0 added.

## Rules

- Say where each change comes from: the game's tooltip, or the skill's stat text. Follow the calculation-fix
  requirements in [AGENTS.md](../../../../AGENTS.md#project-rules).
- Change entries by key; don't replace whole skills that the export has, so a fresh export still reaches them.
- When upstream exports 1.0 data with the same change, take it out here.
