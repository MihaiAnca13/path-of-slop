-- Fork features: Ext/Engine/Work cooperative cancellation metadata and handler partial results.
describe("Engine work cancellation", function()
	local dkjson = require("dkjson")
	local Engine, Work
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"
	local RING_A = "Rarity: RARE\nWork Ring A\nGold Ring\nImplicits: 0\n+80 to maximum Life"
	local RING_B = "Rarity: RARE\nWork Ring B\nGold Ring\nImplicits: 0\n+150 to maximum Life\n+30% to Fire Resistance"

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(tbl)
		local answer = request(tbl)
		assert.is_true(answer.ok, tostring(tbl.cmd) .. ": " .. tostring(answer.error))
		return answer
	end

	local function cancelFile(reason)
		local path = os.tmpname()
		local handle = io.open(path, "w")
		assert.is_truthy(handle)
		handle:write(reason .. "\n")
		handle:close()
		return path
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		Work = LoadModule("Ext/Engine/Work")
		ok({ cmd = "load", file = FIXTURE, name = "Work fixture" })
	end)

	it("tolerates _work metadata on any request and resets between requests", function()
		local answer = ok({ cmd = "summary", _work = { cancelFile = "/nonexistent/work-cancel-file" } })
		assert.is_table(answer.summary)
		assert.is_nil(answer.stopReason)
		-- Direct Work usage without Configure has no cancellation file and never stops.
		Work.Reset()
		assert.is_nil(Work.Poll())
		assert.is_nil(Work.Reason())
	end)

	it("stops a long analysis search with partial/cancelled metadata and restores the build", function()
		local before = ok({ cmd = "summary" }).summary.stats
		local journalBefore = ok({ cmd = "journal.state" }).state
		local path = cancelFile("cancelled")
		local answer = ok({
			cmd = "analysis.search",
			_work = { cancelFile = path },
			candidates = {
				items = {
					{ raw = RING_A, slot = "Ring 1", cost = 1 },
					{ raw = RING_B, slot = "Ring 1", cost = 2 },
				},
			},
			objectives = { "Life", "CombinedDPS" },
			maxEvaluations = 50,
			maxOperations = 2,
		})
		os.remove(path)
		assert.is_true(answer.cancelled)
		assert.is_true(answer.partial)
		assert.are.equal("cancelled", answer.stopReason)
		assert.is_table(answer.coverage)
		assert.is_false(answer.coverage.complete)
		assert.is_true(answer.coverage.evaluated < 50)
		assert.is_true(answer.truncated)
		assert.is_true(#answer.packages >= 1)
		local after = ok({ cmd = "summary" }).summary.stats
		local journalAfter = ok({ cmd = "journal.state" }).state
		assert.are.equal(journalBefore.cursor, journalAfter.cursor)
		assert.are.equal(journalBefore.sequence, journalAfter.sequence)
		for key, value in pairs(before) do
			if type(value) == "number" then
				assert.is_true(math.abs(value - (after[key] or 0)) < 1e-6, "cancel changed " .. key)
			end
		end

		-- The successor request is unaffected by the previous cancellation metadata.
		local nextAnswer = ok({
			cmd = "analysis.search",
			candidates = {
				items = { { raw = RING_A, slot = "Ring 1", cost = 1 } },
			},
			objectives = { "Life" },
			maxEvaluations = 2,
		})
		assert.is_nil(nextAnswer.cancelled)
		assert.is_nil(nextAnswer.stopReason)
		assert.is_true(#nextAnswer.packages >= 1)
	end)

	it("reports a timeout stop reason from the cancellation file", function()
		local path = cancelFile("timeout")
		local answer = ok({
			cmd = "rank.candidates",
			_work = { cancelFile = path },
			kind = "item",
			metric = "Life",
			slot = "Ring 1",
			candidates = { { raw = RING_A }, { raw = RING_B } },
		})
		os.remove(path)
		assert.is_true(answer.timedOut)
		assert.is_true(answer.partial)
		assert.are.equal("timeout", answer.stopReason)
		assert.is_table(answer.coverage)
		-- Ranking returned valid rows for what was examined instead of an error.
		assert.is_boolean(answer.ok)
	end)

	it("marks partial planner upgrades with coverage counts", function()
		local path = cancelFile("cancelled")
		local answer = ok({
			cmd = "planner.upgrades",
			_work = { cancelFile = path },
			stat = "Life",
			candidates = {
				{ kind = "node", id = 1 },
			},
			candidatesOnly = true,
			includeNodes = false,
			includeItems = false,
		})
		os.remove(path)
		assert.is_true(answer.cancelled)
		assert.is_true(answer.partial)
		assert.are.equal("cancelled", answer.stopReason)
		assert.is_table(answer.coverage)
		assert.is_false(answer.coverage.complete)
	end)
end)
