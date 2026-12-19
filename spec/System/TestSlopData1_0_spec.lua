-- Path of Slop #58: Path of Exile 2 1.0's skill gems, skills, stat descriptions and item bases, laid over PoB's own
-- from src/Ext/Data1_0. The 1.0 gems and bases must be in PoB's lists, and every 1.0 gem must show its tooltip, go
-- into a build and calculate without an error.
describe("1.0 data", function()
	local gemTooltip = LoadModule("Classes/GemTooltip")
	-- The gem list as the 1.0 export has it: its ids are the gems to check
	local exportedGems = LoadModule("Ext/Data1_0/Gems")

	local NEW_GEMS = {
		"Viper Strike",
		"Shrapnel Trap",
		"Charged Slash",
		"Ethereal Knives",
		"Shroud",
		"Blade of Night",
		"Pestilent Volley",
	}

	-- The 1.0 gems PoB has, in a fixed order
	local function gemIds(support)
		local ids = { }
		for gemId in pairs(exportedGems) do
			local gem = data.gems[gemId]
			if not gem.grantedEffect.support == not support then
				table.insert(ids, gemId)
			end
		end
		table.sort(ids)
		return ids
	end

	local function gemByName(name)
		for gemId, gem in pairs(data.gems) do
			if gem.name == name and not gem.uniqueTriggered then
				return gemId, gem
			end
		end
	end

	local function instance(gemId, level)
		local gem = data.gems[gemId]
		return {
			gemId = gemId,
			nameSpec = gem.name,
			level = level or gem.naturalMaxLevel,
			quality = 0,
			count = 1,
			enabled = true,
			enableGlobal1 = true,
			enableGlobal2 = true,
		}
	end

	-- Calculates the build as a frame of PoB's window does, and returns the error PoB caught, if any
	local function calculate()
		build.buildFlag = true
		runCallback("OnFrame")
		local err = launch.promptMsg
		launch.promptMsg = nil
		return err
	end

	-- Makes the group the build's only and main group
	local function useGroup(group)
		build.skillsTab.socketGroupList = { group }
		build.skillsTab:SetDisplayGroup(group)
		build.mainSocketGroup = 1
		group.mainActiveSkill = 1
		group.mainActiveSkillCalcs = 1
	end

	-- A weapon of each type attacks name, by the type: the lowest level base that has weapon stats
	local function weaponBases()
		local bases = { }
		for _, base in pairs(data.itemBases) do
			if base.weapon and not base.hidden then
				local best = bases[base.type]
				local level, bestLevel = base.req.level or 1, best and (best.req.level or 1)
				if not best or level < bestLevel or (level == bestLevel and base.id < best.id) then
					bases[base.type] = base
				end
			end
		end
		return bases
	end

	local function equip(baseName)
		build.itemsTab:CreateDisplayItemFromRaw("New Item\n" .. baseName)
		build.itemsTab:AddDisplayItem()
	end

	local function report(failures, total, what)
		local lines = { }
		for i = 1, math.min(#failures, 20) do
			table.insert(lines, failures[i])
		end
		assert.are.equals(0, #failures, #failures .. " of " .. total .. " " .. what .. ":\n" .. table.concat(lines, "\n"))
	end

	before_each(function()
		newBuild()
	end)

	it("has the 1.0 gems", function()
		for _, name in ipairs(NEW_GEMS) do
			local gemId, gem = gemByName(name)
			assert.is_not_nil(gemId, name .. " is not in data.gems")
			assert.is_not_nil(gem.grantedEffect, name .. " has no skill")
			assert.are.equals(gemId, data.gemForBaseName[name:lower()])
		end
		for gemId in pairs(exportedGems) do
			assert.is_not_nil(data.gems[gemId], gemId)
			assert.is_not_nil(data.gems[gemId].grantedEffect, gemId .. " has no skill")
		end
	end)

	it("has the 1.0 item bases", function()
		local dagger = data.itemBases["Metadata/Items/Weapons/OneHandWeapons/Daggers/FourDagger5"]
		assert.are.equals("Moon Dagger", dagger.name)
		assert.are.equals("Ambushing Strikes are Lunaris Boosted", dagger.implicit)
		assert.are.equals(1.8, dagger.weapon.AttackRateBase)
		-- A base 1.0 renamed: Messer is Kopis now
		assert.are.equals("Kopis", data.itemBases["Metadata/Items/Weapons/OneHandWeapons/OneHandSwords/FourOneHandSword11"].name)
		assert.is_not_nil(data.getItemBase("Kopis"))
		-- Every weapon and armour base has a quality, also those the export has none for
		for id, base in pairs(data.itemBases) do
			if base.weapon or base.armour then
				assert.is_not_nil(base.quality, id .. " has no quality")
			end
		end
	end)

	it("finds each gem by its name, also where 1.0 gives the name to more than one gem", function()
		local gemsDir = "Metadata/Items/Gems/"
		-- 1.0 also has unique items' and ascendancies' own versions of these gems, under the same name: the name gives
		-- the gem itself
		for name, gemId in pairs({
			["withering presence"] = "SkillGemWitheringPresence",
			["herald of ash"] = "SkillGemHeraldOfAsh",
			["herald of ice"] = "SkillGemHeraldOfIce",
			["herald of thunder"] = "SkillGemHeraldOfThunder",
			["leylines"] = "SkillGemLeylines",
			["conductive runes"] = "SkillGemConductiveRunes",
			["fragments of the past"] = "SkillGemFragmentsOfThePast",
			["remnants of kalguur"] = "SkillGemRemnantsOfKalguur",
			-- weapon variants and others of one kind: the first by id, on every start
			["parry"] = "SkillGemParry",
			["sword slash"] = "SkillGemPlayerDefault1HSword",
			["dagger stab"] = "SkillGemPlayerDefaultDagger",
			["storm caster"] = "SkillGemByrnabasTornadoCold",
		}) do
			assert.are.equals(gemsDir .. gemId, data.gemForBaseName[name], name)
		end
		local err, gemData = build.skillsTab:FindSkillGem("Withering Presence")
		assert.is_nil(err)
		assert.are.equals(gemsDir .. "SkillGemWitheringPresence", gemData.id)
		-- Apron of Emiran's own Withering Presence is still there for what grants it
		assert.are.equals(gemsDir .. "SkillGemUniqueWitheringPresence", data.gemForSkill[data.skills["UniqueWitheringPresencePlayer"]])
	end)

	it("knows the skill types 1.0 names", function()
		for _, name in ipairs({ "CanGainGlory", "ThrowsTrap", "GrantsStealth", "AppliesCoating" }) do
			assert.is_number(SkillType[name], name)
			assert.are.equals(name, SkillTypeName[SkillType[name]])
		end
		-- No two skill types share a number, but for the renamed ones
		local aliases = { Hit = true, Strike = true, TriggersOtherSkill = true }
		local seen = { }
		for name, id in pairs(SkillType) do
			if not aliases[name] then
				assert.is_nil(seen[id], name .. " has the number of " .. tostring(seen[id]))
				seen[id] = name
			end
		end
		-- 1.0 renamed these; PoB's calculations look for the old names
		assert.are.equals(SkillType.Damage, SkillType.Hit)
		assert.are.equals(SkillType.MeleeSingleTarget, SkillType.Strike)
		assert.are.equals(SkillType.Triggers, SkillType.TriggersOtherSkill)
	end)

	it("shows the tooltip of every 1.0 gem", function()
		local failures, total = { }, 0
		for _, support in ipairs({ false, true }) do
			for _, gemId in ipairs(gemIds(support)) do
				for _, level in ipairs({ 1, data.gems[gemId].naturalMaxLevel }) do
					total = total + 1
					local gem = instance(gemId, level)
					gem.gemData = data.gems[gemId]
					local ok, err = pcall(function()
						local tooltip = new("Tooltip")
						tooltip:Tooltip()
						gemTooltip.AddGemTooltip(tooltip, build, gem, { })
						assert(#tooltip.lines > 0, "the tooltip is empty")
					end)
					if not ok then
						table.insert(failures, gemId .. " level " .. level .. ": " .. tostring(err))
					end
				end
			end
		end
		report(failures, total, "tooltips failed")
	end)

	it("calculates every 1.0 skill gem, each of its skills and stat sets", function()
		-- Attacks get a weapon they can use, so their weapon code runs too
		local bases = weaponBases()
		local byWeapon = { }
		for _, gemId in ipairs(gemIds(false)) do
			local weaponTypes = data.gems[gemId].grantedEffect.weaponTypes
			local weapon = ""
			if weaponTypes then
				local types = { }
				for weaponType in pairs(weaponTypes) do
					if bases[weaponType] then
						table.insert(types, weaponType)
					end
				end
				table.sort(types)
				weapon = types[1] or ""
			end
			byWeapon[weapon] = byWeapon[weapon] or { }
			table.insert(byWeapon[weapon], gemId)
		end
		local weapons = { }
		for weapon in pairs(byWeapon) do
			table.insert(weapons, weapon)
		end
		table.sort(weapons)

		local failures, total, calculated = { }, 0, 0
		for _, weapon in ipairs(weapons) do
			newBuild()
			if weapon ~= "" then
				equip(bases[weapon].name)
			end
			for _, gemId in ipairs(byWeapon[weapon]) do
				local gem = instance(gemId)
				local group = { label = "", enabled = true, gemList = { gem } }
				useGroup(group)
				total = total + 1
				local err = calculate()
				if err then
					table.insert(failures, gemId .. ": " .. err)
				else
					calculated = calculated + 1
					-- The gem's other skills, and the other stat sets of each
					for index, activeSkill in ipairs(group.displaySkillList or { }) do
						local grantedEffect = activeSkill.activeEffect.grantedEffect
						for statSet = 1, #grantedEffect.statSets do
							if index > 1 or statSet > 1 then
								group.mainActiveSkill = index
								group.mainActiveSkillCalcs = index
								gem.statSet = { [grantedEffect.id] = statSet }
								gem.statSetCalcs = { [grantedEffect.id] = statSet }
								total = total + 1
								err = calculate()
								if err then
									table.insert(failures, gemId .. " skill " .. index .. " stat set " .. statSet .. ": " .. err)
								end
							end
						end
					end
					gem.statSet, gem.statSetCalcs = nil, nil
				end
			end
		end
		report(failures, total, "calculations failed")
		assert.are.equals(#gemIds(false), calculated)
	end)

	it("calculates every 1.0 support gem with a 1.0 skill it supports", function()
		-- The first 1.0 skill gem each support can support, going by skill types; attacks with a weapon they can use
		local bases = weaponBases()
		local function weaponFor(grantedEffect)
			if not grantedEffect.weaponTypes then
				return ""
			end
			local types = { }
			for weaponType in pairs(grantedEffect.weaponTypes) do
				if bases[weaponType] then
					table.insert(types, weaponType)
				end
			end
			table.sort(types)
			return types[1]
		end
		local actives = gemIds(false)
		local function host(support)
			for _, gemId in ipairs(actives) do
				local active = data.gems[gemId].grantedEffect
				if not active.cannotBeSupported and not active.hideFromSideBar and weaponFor(active)
					and not (support.excludeSkillTypes[1] and calcLib.doesTypeExpressionMatch(support.excludeSkillTypes, active.skillTypes))
					and (not support.requireSkillTypes[1] or calcLib.doesTypeExpressionMatch(support.requireSkillTypes, active.skillTypes, active.minionSkillTypes)) then
					return gemId, weaponFor(active)
				end
			end
		end

		local byWeapon, weapons = { }, { }
		for _, gemId in ipairs(gemIds(true)) do
			local hostId, weapon = host(data.gems[gemId].grantedEffect)
			weapon = weapon or ""
			if not byWeapon[weapon] then
				byWeapon[weapon] = { }
				table.insert(weapons, weapon)
			end
			table.insert(byWeapon[weapon], { gemId = gemId, hostId = hostId })
		end
		table.sort(weapons)

		local failures, total, alone, supported = { }, 0, 0, 0
		for _, weapon in ipairs(weapons) do
			newBuild()
			if weapon ~= "" then
				equip(bases[weapon].name)
			end
			for _, case in ipairs(byWeapon[weapon]) do
				local gemList = { instance(case.gemId) }
				if case.hostId then
					table.insert(gemList, 1, instance(case.hostId))
				else
					alone = alone + 1
				end
				local group = { label = "", enabled = true, gemList = gemList }
				useGroup(group)
				total = total + 1
				local err = calculate()
				if err then
					table.insert(failures, case.gemId .. " with " .. tostring(case.hostId) .. ": " .. err)
				elseif case.hostId then
					local skill = group.displaySkillList and group.displaySkillList[1]
					for _, effect in ipairs(skill and skill.effectList or { }) do
						if effect.grantedEffect == data.gems[case.gemId].grantedEffect then
							supported = supported + 1
						end
					end
				end
			end
		end
		report(failures, total, "calculations failed")
		print(supported .. " of " .. total .. " supports supported a 1.0 skill gem; " .. alone .. " found none and calculated alone")
		assert.is_true(alone < total / 10)
	end)

	-- Five skills 1.0 changed, at the numbers poe2db.tw shows for 1.0.0 (checked on 11 December 2026)
	it("has 1.0's numbers for five skills 1.0 changed", function()
		local function levelStats(skillId, statSet, level)
			return data.skills[skillId].statSets[statSet].levels[level]
		end
		local function constant(skillId, statSet, stat)
			for _, entry in ipairs(data.skills[skillId].statSets[statSet].constantStats) do
				if entry[1] == stat then
					return entry[2]
				end
			end
		end
		-- Fireball: 66 to 99 Fire damage at level 10, 266 to 399 at 20 (0.x: 224 to 336)
		assert.are.same({ 66, 99 }, { levelStats("FireballPlayer", 1, 10)[1], levelStats("FireballPlayer", 1, 10)[2] })
		assert.are.same({ 266, 399 }, { levelStats("FireballPlayer", 1, 20)[1], levelStats("FireballPlayer", 1, 20)[2] })
		assert.are.equals(104, data.skills.FireballPlayer.levels[20].cost.Mana)
		-- Arc: 8 to 146 Lightning damage and 7 chains at level 10, 31 to 585 and 9 at 20; 100% more damage when
		-- Lightning Infused (0.x: 20 to 386, and 200%)
		assert.are.same({ 8, 146, 7 }, { levelStats("ArcPlayer", 1, 10)[1], levelStats("ArcPlayer", 1, 10)[2], levelStats("ArcPlayer", 1, 10)[3] })
		assert.are.same({ 31, 585, 9 }, { levelStats("ArcPlayer", 1, 20)[1], levelStats("ArcPlayer", 1, 20)[2], levelStats("ArcPlayer", 1, 20)[3] })
		assert.are.equals(100, constant("ArcPlayer", 1, "arc_damage_+%_final_from_infusion_consumption"))
		-- Boneshatter: Attack Speed 100% of base (0.x: 60%); 312% and 724% Attack damage at level 20; Endurance Charges
		-- 1, 2 and 3 by the monster's rarity
		assert.is_nil(data.skills.BoneshatterPlayer.levels[20].attackSpeedMultiplier)
		assert.are.equals(3.12, data.skills.BoneshatterPlayer.levels[20].baseMultiplier)
		assert.are.equals(7.24, levelStats("BoneshatterPlayer", 2, 20).baseMultiplier)
		assert.are.equals(3, constant("BoneshatterPlayer", 1, "skill_grant_X_endurance_charges_against_unique_monsters"))
		-- Lightning Arrow: Attack Speed 100% of base (0.x: 90%); 250% Attack damage and 4 extra targets at level 20
		assert.is_nil(data.skills.LightningArrowPlayer.levels[20].attackSpeedMultiplier)
		assert.are.equals(2.5, data.skills.LightningArrowPlayer.levels[20].baseMultiplier)
		assert.are.equals(4, levelStats("LightningArrowPlayer", 1, 20)[1])
		-- Earthquake: Attack Speed 100% of base (0.x: 75%); 125% and 666% Attack damage at level 20; Detonation Time 4
		-- seconds. Not in the data: its 0.2 seconds of Added Attack Time, which PoB doesn't know.
		assert.is_nil(data.skills.EarthquakePlayer.levels[20].attackSpeedMultiplier)
		assert.are.equals(1.25, data.skills.EarthquakePlayer.levels[20].baseMultiplier)
		assert.are.equals(6.66, levelStats("EarthquakePlayer", 2, 20).baseMultiplier)
		assert.are.equals(4000, constant("EarthquakePlayer", 1, "base_skill_detonation_time"))

		-- And PoB calculates with them
		build.skillsTab:PasteSocketGroup("Fireball 20/0  1")
		build.mainSocketGroup = 1
		assert.is_nil(calculate())
		local fireball = build.calcsTab.mainEnv.player.mainSkill
		assert.are.equals(266, fireball.skillData.FireMin)
		assert.are.equals(399, fireball.skillData.FireMax)
		newBuild()
		local mace = weaponBases()["Two Hand Mace"]
		equip(mace.name)
		build.skillsTab:PasteSocketGroup("Boneshatter 20/0  1")
		build.mainSocketGroup = 1
		assert.is_nil(calculate())
		-- Path of Slop #62: plus Boneshatter's 0.45 seconds of Added Attack Time, from Tune/Maces.lua
		assert.are.near(1 / (1 / mace.weapon.AttackRateBase + 0.45), build.calcsTab.mainOutput.Speed, 0.0001)
	end)

	it("calculates Viper Strike with a dagger", function()
		equip("Glass Shank")
		build.skillsTab:PasteSocketGroup("Viper Strike 1/0  1")
		build.mainSocketGroup = 1
		assert.is_nil(calculate())
		assert.are.equals("ViperStrikePlayer", build.calcsTab.mainEnv.player.mainSkill.activeEffect.grantedEffect.id)
		assert.is_true(build.calcsTab.mainOutput.TotalDPS > 0)
		-- base_osm_duration, 12000 ms, 1.0's name for the buff duration: Tune/Export.lua maps it for every skill
		assert.are.equals(12, build.calcsTab.mainEnv.player.mainSkill.skillData.duration)
	end)

	it("offers Viper Strike in the window's gem picker, which puts it in a build that calculates", function()
		local dkjson = require("dkjson")
		local Engine = LoadModule("Ext/Engine/Engine")
		local function ok(tbl)
			local answer = dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
			assert.is_true(answer.ok, answer.error)
			return answer
		end
		ok({ cmd = "load", file = "../spec/System/fixtures/Engine/witch61.xml", name = "1.0 data" })
		local viperStrike
		for _, gem in ipairs(ok({ cmd = "gems.catalog" }).gems) do
			if gem.name == "Viper Strike" then
				viperStrike = gem
			end
		end
		assert.are.equals("Metadata/Items/Gems/SkillGemViperStrike", viperStrike.id)
		assert.are.equals("active", viperStrike.kind)
		ok({ cmd = "skills.setGem", group = "new", slot = 1, gemId = viperStrike.id })
		ok({ cmd = "skills.main", index = #build.skillsTab.socketGroupList })
		assert.are.equals("ViperStrikePlayer", build.calcsTab.mainEnv.player.mainSkill.activeEffect.grantedEffect.id)
		assert.is_not_nil(ok({ cmd = "gems.tooltip", gemId = viperStrike.id }).lines)
	end)
end)
