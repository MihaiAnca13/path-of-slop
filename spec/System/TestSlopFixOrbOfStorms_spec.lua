-- Path of Slop: Orb of Storms' bolt rate (Ext/Fixes/Skills1_0/Elemental.lua)
describe("Orb of Storms", function()
	before_each(function()
		newBuild()
	end)

	local function calculate(castsPerSecond)
		build.configTab.input.orbOfStormsCastsPerSecond = castsPerSecond
		build.configTab:BuildModList()
		build.buildFlag = true
		runCallback("OnFrame")
		return build.calcsTab.mainOutput
	end

	local function orb(supports)
		build.skillsTab:PasteSocketGroup("Orb of Storms 20/0  1" .. (supports and ("\n" .. supports) or ""))
		runCallback("OnFrame")
		return build.calcsTab.mainOutput
	end

	it("fires four bolts over its duration with no nearby casts", function()
		orb()
		local output = calculate(0)
		-- One bolt when cast, then one every 4 seconds for 12 seconds. Replacing it costs its 0.8s cast time.
		assert.is_near(12, output.Duration, 0.02)
		assert.is_near(4 / 12.8, output.HitSpeed, 0.005)
		assert.are.equal(1, output.OrbOfStormsOrbs)
		assert.is_near(4, output.OrbOfStormsBoltsPerOrb, 0.01)
	end)

	it("fires from every nearby spell cast, up to six bolts per orb", function()
		orb()
		local output = calculate(2)
		-- 5 more bolts at 2.25 bolts/s, then 0.8s to replace the orb.
		assert.is_near(6 / (5 / 2.25 + 0.8), output.HitSpeed, 0.01)
		assert.is_near(6, output.OrbOfStormsBoltsPerOrb, 1e-4)
		output = calculate(100)
		assert.is_near(6, output.OrbOfStormsBoltsPerOrb, 1e-4)
		assert.is_true(output.HitSpeed < 1 / 0.8 * 6)
	end)

	it("Overabundance gives a second orb and cuts the duration in half", function()
		orb("Overabundance I 1/0  1")
		local output = calculate(0)
		assert.is_near(6, output.Duration, 0.01)
		assert.are.equal(2, output.OrbOfStormsOrbs)
		-- One cast bolt + 1/4 bolt per second for 6 seconds = 2.5 bolts per orb.
		assert.is_near(2 * 2.5 / (6 + 0.8), output.HitSpeed, 0.01)
		assert.is_near(2.5, output.OrbOfStormsBoltsPerOrb, 0.01)
	end)
end)
