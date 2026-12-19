-- Fork feature: Ext/Engine/Uptime. With an uptime set on an option of the Configuration tab, the per-second numbers
-- are the average of PoB's own numbers in each state, weighted by how much of the time it holds: at 0% and 100% they
-- are PoB's own, at 50% the mean of the two. Everything else stays as the Configuration tab declares it.
describe("Engine uptime", function()
	local dkjson = require("dkjson")
	local Engine, Uptime
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"
	-- Onslaught is off in the fixture and changes both the cast rate and the DPS of its main skill
	local CHECK = "buffOnslaught"
	-- So does how many times the skill has pierced, a count
	local COUNT = "skillPierceCount"
	-- The per-second numbers of the summary, and two that aren't
	local PER_SECOND = { "CombinedDPS", "TotalDPS", "FullDPS" }
	local DECLARED = { "Life", "EnergyShield", "Mana", "TotalEHP", "Armour", "Evasion" }

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(tbl)
		local answer = request(tbl)
		assert.is_true(answer.ok, answer.error)
		return answer
	end

	local function refused(tbl)
		local answer = request(tbl)
		assert.is_false(answer.ok)
		return answer.error
	end

	-- PoB's own numbers with the option set to `value`, as its Configuration tab works them out: the summary as the
	-- window gets it, the output as PoB holds it, and the sidebar. The option is put back afterwards.
	local function own(var, value)
		local edited = ok({ cmd = "config.set", var = var, value = value })
		local raw = copyTable(build.calcsTab.mainOutput, true)
		local sheet = ok({ cmd = "sheet.state" })
		ok({ cmd = "undo" })
		return { stats = edited.summary.stats, raw = raw, sidebar = sheet.summary.sidebar, calcs = sheet.sheet.calcs }
	end

	-- The averaged numbers through the requests the engine pool sends: every state the build isn't in is worked out
	-- with uptime.run, as on another engine, and engine 0 averages them
	local function weighted(uptimes)
		ok({ cmd = "uptime.set", uptimes = uptimes })
		local plan = ok({ cmd = "uptime.plan" })
		local outputs, toRun, at = { }, { }, { }
		for index, state in ipairs(plan.states) do
			if state.declared then
				outputs[index] = false
			else
				table.insert(toRun, state.values)
				at[#toRun] = index
			end
		end
		if #toRun > 0 then
			for index, numbers in ipairs(ok({ cmd = "uptime.run", states = toRun }).outputs) do
				outputs[at[index]] = numbers
			end
		end
		return ok({ cmd = "uptime.combine", outputs = outputs }), plan
	end

	-- The same without JSON in between, for the numbers as PoB holds them
	local function weightedRaw()
		local states = Uptime.Plan(build)
		local outputs, toRun, at = { }, { }, { }
		for index, state in ipairs(states) do
			if state.declared then
				outputs[index] = false
			else
				table.insert(toRun, state.values)
				at[#toRun] = index
			end
		end
		if #toRun > 0 then
			for index, numbers in ipairs(Uptime.RunPacked(build, toRun)) do
				outputs[at[index]] = numbers
			end
		end
		return Uptime.Combine(build, outputs, PER_SECOND)
	end

	-- A sidebar's rows by label, the first of each
	local function rows(sidebar)
		local byLabel = { }
		for _, row in ipairs(sidebar) do
			if row and byLabel[row[1]] == nil then
				byLabel[row[1]] = row[2]
			end
		end
		return byLabel
	end

	local function close(a, b)
		return math.abs(a - b) <= 1e-9 * math.max(math.abs(a), math.abs(b), 1)
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		Uptime = LoadModule("Ext/Engine/Uptime")
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
	end)

	it("gives PoB's own numbers at 0% and 100%, and their average at 50%", function()
		local off = own(CHECK, false)
		local on = own(CHECK, true)
		local summary = ok({ cmd = "summary" }).summary
		local state = ok({ cmd = "tree.state" }).state
		for _, stat in ipairs({ "CombinedDPS", "TotalDPS" }) do
			assert.is_true(on.raw[stat] > off.raw[stat] * 1.05, stat.." changes with "..CHECK)
		end

		-- 0%: the state the build is in, worked out by nobody
		local none, plan = weighted({ { var = CHECK, percent = 0 } })
		assert.are.equal(1, #plan.states)
		assert.is_true(plan.states[1].declared)
		assert.are.equal(false, plan.states[1].values[CHECK])
		for _, stat in ipairs(PER_SECOND) do
			assert.are.equal(off.stats[stat], none.stats[stat], stat)
		end

		-- 100%: the other state, worked out as PoB works it out when the option is ticked
		local full
		full, plan = weighted({ { var = CHECK, percent = 100 } })
		assert.are.equal(1, #plan.states)
		assert.is_false(plan.states[1].declared)
		assert.are.equal(1, full.states)
		for _, stat in ipairs(PER_SECOND) do
			assert.are.equal(on.stats[stat], full.stats[stat], stat)
		end
		local raw = weightedRaw()
		for _, stat in ipairs(PER_SECOND) do
			assert.are.equal(on.raw[stat], raw.stats[stat], stat)
		end
		-- What isn't per second stays as declared
		for _, stat in ipairs(DECLARED) do
			assert.are.equal(off.stats[stat], full.stats[stat], stat)
		end
		-- The sidebar's DPS and rate rows are PoB's own with the option ticked, and marked as changed
		local ownRows = rows(on.sidebar)
		local marked = 0
		for index, row in ipairs(full.sidebar) do
			if row and row[1]:match("DPS") or row and row[1]:match("Rate") then
				assert.are.equal(ownRows[row[1]], row[2], row[1])
				if row[2] ~= rows(off.sidebar)[row[1]] then
					assert.is_true(full.changed[index], row[1])
					marked = marked + 1
				end
			end
		end
		assert.is_true(marked >= 2)
		assert.are.equal(#full.sidebar, #full.changed)
		-- The Calcs tab has them too, its rows that differ marked
		local weightedRows = 0
		for _, section in ipairs(full.calcs) do
			for _, row in ipairs(section.rows) do
				if row.weighted then
					weightedRows = weightedRows + 1
				end
			end
		end
		assert.is_true(weightedRows > 0)
		-- The Skill Hit Damage heading, text PoB writes from TotalDPS, is PoB's own with the option ticked
		local function heading(calcs)
			for _, section in ipairs(calcs) do
				if section.name == "Skill Hit Damage" then
					return section
				end
			end
		end
		assert.are.equal(heading(on.calcs).extra, heading(full.calcs).extra)
		assert.are_not.equal(heading(off.calcs).extra, heading(full.calcs).extra)
		assert.is_true(heading(full.calcs).weightedExtra)

		-- 50%: the mean of the two
		local half
		half, plan = weighted({ { var = CHECK, percent = 50 } })
		assert.are.equal(2, #plan.states)
		assert.are.equal(0.5, plan.states[1].weight)
		assert.are.equal(0.5, plan.states[2].weight)
		for _, stat in ipairs(PER_SECOND) do
			assert.is_true(close((on.stats[stat] + off.stats[stat]) / 2, half.stats[stat]), stat)
		end
		raw = weightedRaw()
		for _, stat in ipairs(PER_SECOND) do
			assert.are.equal(0.5 * on.raw[stat] + 0.5 * off.raw[stat], raw.stats[stat], stat)
		end
		for _, stat in ipairs(DECLARED) do
			assert.are.equal(off.stats[stat], half.stats[stat], stat)
		end

		-- 40%, with the option ticked in the Configuration tab: the ticked state is the build's own
		ok({ cmd = "config.set", var = CHECK, value = true })
		local some
		some, plan = weighted({ { var = CHECK, percent = 40 } })
		assert.is_true(plan.states[1].declared)
		assert.is_false(plan.states[2].declared)
		for _, stat in ipairs({ "CombinedDPS", "TotalDPS" }) do
			assert.is_true(close(0.4 * on.stats[stat] + 0.6 * off.stats[stat], some.stats[stat]), stat)
		end
		ok({ cmd = "undo" })

		-- The build is as it was: its numbers, its tree and its history
		assert.are.same(summary, ok({ cmd = "summary" }).summary)
		local after = ok({ cmd = "tree.state" }).state
		assert.are.same(state, after)
	end)

	it("averages a count over a spread of values", function()
		local values = { 0, 2, 5 }
		local owns = { }
		for index, value in ipairs(values) do
			owns[index] = own(COUNT, value)
		end
		assert.are_not.equal(owns[1].raw.CombinedDPS, owns[3].raw.CombinedDPS)

		local answer, plan = weighted({ { var = COUNT, spread = { { value = 0, percent = 30 }, { value = 2, percent = 20 }, { value = 5, percent = 50 } } } })
		assert.are.equal(3, #plan.states)
		local expected = 0.3 * owns[1].stats.CombinedDPS + 0.2 * owns[2].stats.CombinedDPS + 0.5 * owns[3].stats.CombinedDPS
		assert.is_true(close(expected, answer.stats.CombinedDPS))
		local raw = weightedRaw()
		assert.are.equal(0.3 * owns[1].raw.CombinedDPS + 0.2 * owns[2].raw.CombinedDPS + 0.5 * owns[3].raw.CombinedDPS, raw.stats.CombinedDPS)

		-- One value all of the time is that value's own numbers
		answer = weighted({ { var = COUNT, spread = { { value = 5, percent = 100 } } } })
		assert.are.equal(owns[3].stats.CombinedDPS, answer.stats.CombinedDPS)

		-- Two uptimes make every combination of their states, the shares of the time multiplied
		answer, plan = weighted({ { var = CHECK, percent = 25 }, { var = COUNT, spread = { { value = 0, percent = 40 }, { value = 5, percent = 60 } } } })
		assert.are.equal(4, #plan.states)
		local total = 0
		for _, state in ipairs(plan.states) do
			total = total + state.weight
		end
		assert.is_true(close(1, total))
		assert.are.equal(4, answer.states)
	end)

	it("saves the uptimes in a section of their own, which PoB's classic window skips", function()
		local plain = ok({ cmd = "save" }).xml
		assert.is_nil(plain:find("SlopUptime", 1, true))
		local summary = ok({ cmd = "summary" }).summary

		local uptimes = {
			{ var = CHECK, percent = 40 },
			{ var = COUNT, spread = { { value = 0, percent = 30 }, { value = 5, percent = 70 } } },
		}
		local set = ok({ cmd = "uptime.set", uptimes = uptimes }).uptimes
		assert.are.equal(2, #set)
		assert.is_string(set[1].label)
		-- Setting them isn't an edit: the build's numbers and its history stay as they are
		assert.are.same(summary, ok({ cmd = "summary" }).summary)
		assert.is_false(ok({ cmd = "tree.state" }).state.canUndo)
		local xml = ok({ cmd = "save" }).xml
		assert.is_truthy(xml:find("<SlopUptime>", 1, true))

		-- Loaded again, the build has them, in the sheet the window gets
		ok({ cmd = "load", xml = xml, name = "Saved" })
		local sheet = ok({ cmd = "sheet" }).sheet
		assert.are.equal(2, #sheet.uptimes)
		assert.are.equal(CHECK, sheet.uptimes[1].var)
		assert.are.equal(40, sheet.uptimes[1].percent)
		assert.are.same({ { value = 0, percent = 30 }, { value = 5, percent = 70 } }, sheet.uptimes[2].spread)
		-- PoB loads the build as it would without the section: the same numbers as the file without it
		assert.are.same(summary.stats, ok({ cmd = "summary" }).summary.stats)
		assert.are.same(summary.sidebar, ok({ cmd = "summary" }).summary.sidebar)

		-- Without uptimes the section goes
		ok({ cmd = "uptime.set", uptimes = { } })
		assert.is_nil(ok({ cmd = "save" }).xml:find("SlopUptime", 1, true))
		assert.are.equal(0, #ok({ cmd = "sheet" }).sheet.uptimes)
	end)

	it("refuses uptimes that aren't right, and keeps the ones it had", function()
		ok({ cmd = "uptime.set", uptimes = { { var = CHECK, percent = 40 } } })
		local function no(uptimes, wanted)
			local message = refused({ cmd = "uptime.set", uptimes = uptimes })
			assert.is_truthy(message:find(wanted, 1, true), message)
		end
		no({ { var = "noSuchOption", percent = 10 } }, "there is no configuration option")
		no({ { var = "resistancePenalty", percent = 10 } }, "picked from a list")
		no({ { var = CHECK, percent = 120 } }, "percent from 0 to 100")
		no({ { var = CHECK, spread = { { value = 1, percent = 100 } } } }, "ticked or not")
		no({ { var = COUNT, percent = 50 } }, "spread of values")
		no({ { var = COUNT, spread = { { value = 1, percent = 50 }, { value = 2, percent = 40 } } } }, "add up to 90")
		no({ { var = COUNT, spread = { { value = 1.5, percent = 100 } } } }, "isn't a number")
		no({ { var = COUNT, spread = { { value = 2, percent = 50 }, { value = 2, percent = 50 } } } }, "twice")
		no({ { var = CHECK, percent = 10 }, { var = CHECK, percent = 20 } }, "two uptimes")
		-- Seven ticked options at a share of the time make 128 states
		local many = { }
		for _, section in ipairs(ok({ cmd = "sheet" }).sheet.config) do
			for _, option in ipairs(section.options) do
				if option.kind == "check" and #many < 7 then
					table.insert(many, { var = option.var, percent = 50 })
				end
			end
		end
		assert.are.equal(7, #many)
		no(many, "make 128 states")
		local kept = ok({ cmd = "sheet" }).sheet.uptimes
		assert.are.equal(1, #kept)
		assert.are.equal(40, kept[1].percent)

		-- A state with a value its option can't take changes nothing either
		local summary = ok({ cmd = "summary" }).summary
		assert.is_truthy(refused({ cmd = "uptime.run", states = { { [COUNT] = -1 } } }):find("isn't a number", 1, true))
		assert.is_truthy(refused({ cmd = "uptime.combine", outputs = { } }):find("one for each", 1, true))
		assert.are.same(summary, ok({ cmd = "summary" }).summary)
	end)
end)
