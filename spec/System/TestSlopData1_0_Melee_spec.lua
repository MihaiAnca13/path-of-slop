-- Path of Slop #62: the 1.0 changes to Mace, Spear and Quarterstaff skills that need more than the exported numbers
-- (src/Ext/Fixes/Skills1_0/Maces.lua, Spears.lua and Quarterstaffs.lua). Each skill is at gem level 20, in a build with
-- nothing else, holding the plain lowest-level weapon of its type, against an enemy with no armour or evasion.
describe("1.0 Mace, Spear and Quarterstaff skills", function()
	local function setup(gem, weapon, config)
		newBuild()
		build.configTab.input.enemyIsBoss = "None"
		build.configTab.input.enemyArmour = 0
		build.configTab.input.enemyEvasion = 0
		build.configTab.input.enemyLevel = 1
		for var, value in pairs(config or { }) do
			build.configTab.input[var] = value
		end
		build.configTab:BuildModList()
		build.itemsTab:CreateDisplayItemFromRaw("New Item\n" .. weapon)
		build.itemsTab:AddDisplayItem()
		build.skillsTab:PasteSocketGroup(gem)
		build.mainSocketGroup = 1
		runCallback("OnFrame")
	end

	local function useStatSet(index)
		local activeEffect = build.calcsTab.mainEnv.player.mainSkill.activeEffect
		activeEffect.srcInstance.statSet = { [activeEffect.grantedEffect.id] = index }
		build.buildFlag = true
		runCallback("OnFrame")
	end

	local function output()
		return build.calcsTab.mainOutput
	end

	it("gives Boneshatter 100% attack speed and 0.45s Added Attack Time", function()
		-- 1.0.0 patch notes: "Now has an Attack Speed of 100% of Base (previously 60%), and now has 0.45 seconds Added
		-- Attack Time". Felled Greatclub: 11-15 Physical, 1.2 attacks per second. Boneshatter 20 deals 312% of it.
		setup("Boneshatter 20/0  1", "Felled Greatclub")
		assert.are.near(1 / (1 / 1.2 + 0.45), output().Speed, 0.0001)
		assert.are.equals(34, output().MainHand.PhysicalMin)
		assert.are.equals(47, output().MainHand.PhysicalMax)
	end)

	it("gives Rake 0.4s Added Attack Time and up to 140% more damage by distance at 20% quality", function()
		-- 1.0.0 patch notes: "Rake: Quality now grants Deals up to an additional 40% more damage, based on the distance
		-- travelled (previously 30%)", and Rake's 0.4s Total Attack Time became Added Attack Time. Hardwood Spear: 1.6
		-- attacks per second. All of the bonus at the dash's full 5 metres, none at 0.
		setup("Rake 20/20  1", "Hardwood Spear", { enemyDistance = 0 })
		assert.are.near(1 / (1 / 1.6 + 0.4), output().Speed, 0.0001)
		local close = output().MainHand.AverageHit
		setup("Rake 20/20  1", "Hardwood Spear", { enemyDistance = 50 })
		assert.are.near(2.4, output().MainHand.AverageHit / close, 0.05)
	end)

	it("gives Glacial Cascade's final burst 345% more damage against a Frozen enemy at level 20", function()
		-- 1.0.0 patch notes: "More damage from Final Burst consuming enemies' Freeze ... 250-345% at levels 1-20"
		setup("Glacial Cascade 20/0  1", "Wrapped Quarterstaff")
		useStatSet(2)
		local notFrozen = output().MainHand.AverageHit
		setup("Glacial Cascade 20/0  1", "Wrapped Quarterstaff", { conditionEnemyFrozen = true })
		useStatSet(2)
		assert.are.near(4.45, output().MainHand.AverageHit / notFrozen, 0.05)
	end)

	it("speeds up only Flicker Strike's additional strikes from Power Charges", function()
		setup("Flicker Strike 20/0  1", "Wrapped Quarterstaff")
		assert.are.near(1.4 * 0.5, output().Speed, 0.0001)
		setup("Flicker Strike 20/0  1", "Wrapped Quarterstaff", { usePowerCharges = true, overridePowerCharges = 1 })
		-- One initial strike at base speed, two repeats at 185% more speed.
		-- PoB rounds the sequence's speed modifier to 76% more.
		assert.are.near(1.4 * 0.5 * 1.76, output().Speed, 0.0001)
	end)
end)
