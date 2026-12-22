-- Fork feature: Ext/Engine/Knowledge. Raw mechanic support facts, patch comparisons and supplied version-result
-- comparisons with provenance identification.
describe("Engine knowledge tools", function()
	local dkjson = require("dkjson")
	local Engine
	local Knowledge
	local FIXTURE = "../spec/System/fixtures/Engine/witch61.xml"

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function ok(tbl)
		local answer = request(tbl)
		assert.is_true(answer.ok, answer.error)
		return answer
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
		Knowledge = LoadModule("Ext/Engine/Knowledge")
		ok({ cmd = "load", file = FIXTURE, name = "Engine fixture" })
	end)

	it("reports raw mechanic support facts, approximations and unknown mechanics", function()
		local traps = Knowledge.MechanicSupport(build, { mechanic = "traps" })
		assert.are.equal("traps", traps.mechanics[1].id)
		assert.are.equal("supported", traps.mechanics[1].status)
		assert.is_true(traps.mechanics[1].supported)
		assert.is_true(traps.mechanics[1].forkFix)
		assert.is_string(traps.mechanics[1].notes)
		assert.is_true(#traps.mechanics[1].sources > 0)
		assert.is_true(#traps.mechanics[1].evidence > 0)
		assert.is_nil(traps.mechanics[1].claims)
		assert.is_nil(traps.mechanics[1].upstreamReferences)
		assert.is_nil(traps.mechanics[1].uncertainty)
		assert.is_nil(traps.gameVersions)
		assert.is_nil(traps.evidenceConflicts)

		local uptime = Knowledge.MechanicSupport(build, { text = "averaged uptimes" })
		local foundUptime = false
		for _, row in ipairs(uptime.mechanics) do
			if row.id == "averaged_uptimes" then
				foundUptime = true
				assert.are.equal("approximated", row.status)
				assert.is_true(row.approximated)
				assert.is_false(row.supported)
			end
		end
		assert.is_true(foundUptime)
		assert.is_true(#uptime.warnings > 0)

		local unread = Knowledge.MechanicSupport(build, { mechanic = "unread item lines" })
		assert.are.equal("ignored", unread.mechanics[1].status)
		assert.is_true(unread.mechanics[1].ignored)

		local unknown = Knowledge.MechanicSupport(build, { mechanic = "a phrase not in the knowledge base xyzzy" })
		assert.are.equal("unknown", unknown.mechanics[1].status)
		assert.is_false(unknown.mechanics[1].supported)
		assert.is_true(#unknown.warnings > 0)
	end)

	it("compares baseline and changed results for patch impact", function()
		local baseline = {
			version = { engineVersion = "0.27.0" },
			stats = { Life = 1000, CombinedDPS = 500, Str = 20 },
			warnings = { "old warning" },
			dataChanges = { { kind = "data", detail = "old node" } },
		}
		local changes = {
			version = { engineVersion = "0.28.0" },
			stats = { Life = 1050, CombinedDPS = 500, Str = 20 },
			warnings = { "old warning", "new warning" },
			dataChanges = { { kind = "data", detail = "new node" } },
		}
		local result = Knowledge.PatchImpact(build, {
			baseline = baseline,
			changes = changes,
			metrics = { "Life", "CombinedDPS", "Str" },
		})
		assert.is_true(#result.changed >= 1)
		local life
		for _, row in ipairs(result.changed) do
			if row.metric == "Life" then life = row end
			assert.are_not.equal("CombinedDPS", row.metric)
		end
		assert.is_truthy(life)
		assert.are.equal(1000, life.baseline)
		assert.are.equal(1050, life.changed)
		assert.are.equal(50, life.delta)
		assert.is_true(result.results.baseline.stats.Life == 1000)
		assert.are.equal(1050, result.results.changes.stats.Life)
		local sawAdded, sawData = false, false
		for _, warning in ipairs(result.warnings) do
			if warning.kind == "added" and warning.warning == "new warning" then sawAdded = true end
		end
		for _, change in ipairs(result.dataChanges) do
			if change.kind == "data" and change.detail == "new node" then sawData = true end
		end
		assert.is_true(sawAdded)
		assert.is_true(sawData)
		assert.is_truthy(result.version.current.engineVersion)
		assert.are.equal("0.27.0", result.version.baseline.engineVersion)
		assert.are.equal("0.28.0", result.version.changes.engineVersion)
		assert.is_true(#result.method > 0)
		assert.is_true(#result.limitations > 0)

		-- Only the current engine: honest single-revision report
		local single = Knowledge.PatchImpact(build, {})
		assert.is_true(#single.limitations > 0)
		assert.are.equal(0, #single.changed)
		assert.is_truthy(single.results.baseline.stats.Life)

		-- stat filter limits changed results to the requested stat
		local focused = Knowledge.PatchImpact(build, { baseline = baseline, changes = changes, stat = "Life" })
		assert.are.equal(1, #focused.changed)
		assert.are.equal("Life", focused.changed[1].metric)

		-- Stored snapshot id is not silently ignored
		local snapshotId = Knowledge.PatchImpact(build, { snapshot = "snap-123" })
		assert.are.equal("id", snapshotId.snapshot.kind)
		assert.is_false(snapshotId.snapshot.resolved)
		local sawSnapshotWarning = false
		for _, warning in ipairs(snapshotId.warnings) do
			if type(warning) == "table" and tostring(warning.warning):find("snap-123", 1, true) then
				sawSnapshotWarning = true
			end
		end
		assert.is_true(sawSnapshotWarning)
		assert.is_true(#snapshotId.limitations > 0)
		assert.is_truthy(snapshotId.results.baseline.stats.Life)
	end)

	it("compares supplied saved engine results with provenance and compatibility failures", function()
		local unavailable = Knowledge.CompareVersions(build, { revisions = { "rev-a", "rev-b" } })
		assert.is_false(unavailable.available)
		assert.is_truthy(unavailable.current.engineVersion)
		assert.are.equal(2, #unavailable.revisions)
		assert.is_truthy(unavailable.reason)
		assert.is_truthy(unavailable.method)
		assert.are.equal(0, #unavailable.diffs)
		assert.is_nil(unavailable.executionRequests)
		assert.is_nil(unavailable.executionIdentities)
		assert.is_nil(unavailable.changedMeasurements)

		local paths = Knowledge.CompareVersions(build, { engines = { "/no/such/engine-a", "/no/such/engine-b" } })
		assert.is_false(paths.available)
		assert.matches("not found", paths.reason)

		local available = Knowledge.CompareVersions(build, {
			revisions = {
				{ id = "old", version = "0.27.0", stats = { CombinedDPS = 100, Life = 1000 } },
				{ id = "new", version = "0.28.0", stats = { CombinedDPS = 120, Life = 1000 } },
			},
		})
		assert.is_true(available.available)
		assert.is_nil(available.reason)
		local dps
		for _, diff in ipairs(available.diffs) do
			if diff.metric == "CombinedDPS" then dps = diff end
		end
		assert.is_truthy(dps)
		assert.are.equal("old", dps.from)
		assert.are.equal("new", dps.to)
		assert.are.equal(100, dps.fromValue)
		assert.are.equal(120, dps.toValue)
		assert.are.equal(20, dps.delta)
		local versions = { }
		for _, revision in ipairs(available.revisions) do
			if revision.suppliedResult then versions[revision.id] = revision.version.engineVersion end
		end
		assert.are.equal("0.27.0", versions.old)
		assert.are.equal("0.28.0", versions.new)

		-- stat filter
		local statOnly = Knowledge.CompareVersions(build, {
			revisions = {
				{ id = "old", version = "0.27.0", stats = { CombinedDPS = 100, Life = 1000 } },
				{ id = "new", version = "0.28.0", stats = { CombinedDPS = 120, Life = 1100 } },
			},
			stat = "Life",
		})
		assert.is_true(statOnly.available)
		assert.are.equal(1, #statOnly.diffs)
		assert.are.equal("Life", statOnly.diffs[1].metric)
		assert.are.equal(100, statOnly.diffs[1].delta)

		-- Missing engine path warnings are kept even when supplied records make the comparison available
		local withPath = Knowledge.CompareVersions(build, {
			revisions = {
				{ id = "old", version = "0.27.0", stats = { CombinedDPS = 100 } },
				{ id = "new", version = "0.28.0", stats = { CombinedDPS = 120 } },
				"/no/such/engine-c",
			},
		})
		assert.is_true(withPath.available)
		local sawMissingPath = false
		for _, warning in ipairs(withPath.warnings) do
			if warning:find("/no/such/engine-c", 1, true) then sawMissingPath = true end
		end
		assert.is_true(sawMissingPath)

		-- Snapshot id is reported as an unresolved limitation; snapshot record can act as baseline
		local withSnapshotId = Knowledge.CompareVersions(build, {
			revisions = {
				{ id = "old", version = "0.27.0", stats = { CombinedDPS = 100 } },
				{ id = "new", version = "0.28.0", stats = { CombinedDPS = 120 } },
			},
			snapshot = "snap-store-1",
		})
		assert.is_true(withSnapshotId.available)
		assert.are.equal("id", withSnapshotId.snapshot.kind)
		assert.is_false(withSnapshotId.snapshot.resolved)
		local sawSnapStore = false
		for _, warning in ipairs(withSnapshotId.warnings) do
			if warning:find("snap-store-1", 1, true) then sawSnapStore = true end
		end
		assert.is_true(sawSnapStore)

		local withSnapshotRecord = Knowledge.CompareVersions(build, {
			snapshot = { id = "baseline", version = "0.26.0", stats = { CombinedDPS = 90 } },
			revisions = { { id = "new", version = "0.28.0", stats = { CombinedDPS = 120 } } },
		})
		assert.is_true(withSnapshotRecord.available)
		assert.are.equal("baseline", withSnapshotRecord.diffs[1].from)
		assert.are.equal(30, withSnapshotRecord.diffs[1].delta)

		-- Provenance stays unknown rather than clean, dirty content without digest is warned, failures are preserved
		local provenance = Knowledge.CompareVersions(build, {
			revisions = {
				{
					id = "old", revision = "rev-old", version = "0.27.0",
					stats = { CombinedDPS = 100 },
				},
				{
					id = "new", revision = "rev-new", version = "0.28.0",
					identity = { luaRevision = "rev-new", luaDirty = false, contentDigest = "digest-new" },
					stats = { CombinedDPS = 120 },
					compatibilityFailures = { "unsupported operation x" },
				},
				{ id = "pending", revision = "rev-pending", path = "/no/such/engine-pending" },
			},
		})
		assert.is_true(provenance.available)
		assert.are.equal(20, provenance.diffs[1].delta)
		assert.are.equal(1, #provenance.compatibilityFailures)
		assert.are.equal("new", provenance.compatibilityFailures[1].revision)
		assert.is_true(provenance.compatibilityFailures[1].failure:find("unsupported operation x", 1, true) ~= nil)
		local oldRow, newRow, pendingRow
		for _, revision in ipairs(provenance.revisions) do
			if revision.id == "old" then oldRow = revision
			elseif revision.id == "new" then newRow = revision
			elseif revision.id == "pending" then pendingRow = revision end
		end
		assert.is_truthy(oldRow.provenance)
		assert.are.equal("unknown", oldRow.provenance.dirtyStatus)
		assert.is_false(oldRow.provenance.clean)
		assert.is_true(oldRow.provenance.unknown)
		assert.is_truthy(newRow.provenance)
		assert.are.equal("clean", newRow.provenance.dirtyStatus)
		assert.is_true(newRow.provenance.clean)
		assert.is_truthy(pendingRow)
		assert.are.equal("missing_path", pendingRow.status)
		assert.is_truthy(pendingRow.error)
		local sawPendingWarning = false
		for _, warning in ipairs(provenance.warnings) do
			if warning:find("engine-pending", 1, true) then sawPendingWarning = true end
		end
		assert.is_true(sawPendingWarning)
	end)

	it("preserves build XML, item sets and undo history across temporary evaluations", function()
		local Journal = LoadModule("Ext/Engine/Journal")
		ok({ cmd = "config.set", var = "buffOnslaught", value = true })
		ok({ cmd = "items.equip", raw = "Rarity: RARE\nTest Ring\nGold Ring\nImplicits: 0\n+25 to maximum Life", slot = "Ring 2" })
		local xmlBefore = ok({ cmd = "save" }).xml
		local statsBefore = ok({ cmd = "summary" }).summary.stats
		local entriesBefore, cursorBefore = Journal.Entries()
		local journalBefore = dkjson.encode(entriesBefore)
		local canUndoBefore = Journal.CanUndo(build)
		local undoBefore = { #build.spec.undo, #build.itemsTab.undo, #build.skillsTab.undo, #build.configTab.undo }
		local topBefore = { build.spec.undo[1], build.itemsTab.undo[1], build.skillsTab.undo[1], build.configTab.undo[1] }
		local setsBefore = #build.itemsTab.itemSetOrderList
		local itemsBefore = #build.itemsTab.itemOrderList
		local function assertRestored()
			assert.are.equal(xmlBefore, ok({ cmd = "save" }).xml)
			local statsAfter = ok({ cmd = "summary" }).summary.stats
			assert.is_true(math.abs((statsBefore.Life or 0) - (statsAfter.Life or 0)) < 1e-6)
			assert.is_true(math.abs((statsBefore.CombinedDPS or 0) - (statsAfter.CombinedDPS or 0)) < 1e-6)
			local undoAfter = { #build.spec.undo, #build.itemsTab.undo, #build.skillsTab.undo, #build.configTab.undo }
			assert.are.same(undoBefore, undoAfter)
			assert.are.equal(topBefore[1], build.spec.undo[1])
			assert.are.equal(topBefore[2], build.itemsTab.undo[1])
			assert.are.equal(topBefore[3], build.skillsTab.undo[1])
			assert.are.equal(topBefore[4], build.configTab.undo[1])
			local entriesAfter, cursorAfter = Journal.Entries()
			assert.are.equal(journalBefore, dkjson.encode(entriesAfter))
			assert.are.equal(cursorBefore, cursorAfter)
			assert.are.equal(canUndoBefore, Journal.CanUndo(build))
			assert.are.equal(setsBefore, #build.itemsTab.itemSetOrderList)
			assert.are.equal(itemsBefore, #build.itemsTab.itemOrderList)
		end

		local parts = ok({ cmd = "parts.export" }).parts
		local function modifiedParts()
			local modified = {
				tree = parts.tree,
				items = { },
				skills = parts.skills,
				mainIndex = parts.mainIndex,
				mainGem = parts.mainGem,
				config = parts.config,
				level = parts.level,
				uptimes = parts.uptimes,
				combat = parts.combat,
			}
			for _, entry in ipairs(parts.items) do
				if entry.slot == "Ring 1" then
					table.insert(modified.items, {
						slot = entry.slot,
						raw = "Rarity: RARE\nTest Band\nGold Ring\nImplicits: 0\n+80 to maximum Life\n+30% to Fire Resistance",
						active = entry.active,
						on = entry.on,
					})
				else
					table.insert(modified.items, entry)
				end
			end
			return modified
		end

		-- PatchImpact evaluating inline snapshots on the current build is restored the same way
		local impact = Knowledge.PatchImpact(build, { baseline = { parts = parts }, changes = { parts = modifiedParts() }, stat = "Life" })
		assert.is_true(#impact.changed >= 1)
		assert.is_true(#impact.dataChanges >= 1)
		assertRestored()

		local singleImpact = Knowledge.PatchImpact(build, { snapshot = modifiedParts(), stat = "Life" })
		assert.are.equal("parts", singleImpact.snapshot.kind)
		assert.is_true(singleImpact.snapshot.hasParts)
		assert.is_true(#singleImpact.changed >= 1)
		assertRestored()
	end)

	it("reports partial apply errors and restore failures instead of claiming recalculation", function()
		local xmlBefore = ok({ cmd = "save" }).xml
		local parts = ok({ cmd = "parts.export" }).parts
		local bad = {
			tree = parts.tree,
			items = { },
			skills = parts.skills,
			mainIndex = parts.mainIndex,
			mainGem = parts.mainGem,
			config = parts.config,
			level = parts.level,
			uptimes = parts.uptimes,
			combat = parts.combat,
		}
		for _, entry in ipairs(parts.items) do
			if entry.slot == "Ring 1" then
				table.insert(bad.items, {
					slot = entry.slot,
					raw = "Rarity: RARE\nBad Hat\nDesert Circlet\nImplicits: 0\n+10 to maximum Life",
					active = entry.active,
					on = entry.on,
				})
			else
				table.insert(bad.items, entry)
			end
		end

		local impact = Knowledge.PatchImpact(build, { snapshot = bad })
		assert.is_true(#impact.warnings >= 1)
		assert.are.equal(0, #impact.changed)
		assert.is_true(#impact.limitations > 0)
		assert.are.equal(xmlBefore, ok({ cmd = "save" }).xml)
	end)
end)
