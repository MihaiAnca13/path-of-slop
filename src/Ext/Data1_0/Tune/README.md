# Hand-made changes to the 1.0 data

The data files one folder up are the exporter's output and are never edited by hand, so a fresh export can replace
them. Anything a person adds or corrects goes here instead: one file per 1.0 skill issue.

`../Overlay.lua` loads these files, if they exist, in this order, after the exported 1.0 data:

| File | Issue |
|---|---|
| `Export.lua` | #58: only what the export needs to calculate without an error, and stats 1.0 renamed in many skills |
| `Daggers.lua` | #59 |
| `Traps.lua` | #60 |
| `Swords.lua` | #61 |
| `Maces.lua`, `Spears.lua`, `Quarterstaffs.lua` | #62 |
| `Bows.lua`, `Crossbows.lua` | #63 |
| `Occult.lua`, `Elemental.lua`, `Primal.lua` | #64 |
| `Supports.lua` | #65 |

A later file sees what the earlier ones changed. A file that isn't in the list isn't loaded: add it to `TUNES` in
`../Overlay.lua`.

`SupportsConfig.lua` (#65) isn't one of these: it adds Configuration tab options that `Supports.lua`'s conditions
need, and `src/Modules/ConfigOptions.lua` loads it.

## What a file looks like

A file returns a table with up to four functions. Each runs once, while PoB starts, after the 1.0 data of its kind
is in place and before PoB works through that data. Leave out the ones you don't need.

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
}
```

Global names such as `SkillType`, `ModFlag` and `KeywordFlag` work as they do in the skill files, including the
skill types 1.0 added.

## Rules

- Say where each change comes from: the game's tooltip, or the skill's stat text. AGENTS.md rule 2 applies to
  numbers.
- Change entries by key; don't replace whole skills that the export has, so a fresh export still reaches them.
- When upstream exports 1.0 data with the same change, take it out here.
