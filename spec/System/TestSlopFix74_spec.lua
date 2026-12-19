-- Path of Slop #74: missing lines upstream's ModCache does not have yet are kept in the fork's extra cache.
describe("ModCache extra entries", function()
	it("fills missing lines when the cache loads", function()
		local extra = LoadModule("Ext/Fixes/ModCacheExtra")
		local count = 0
		for line, parsed in pairs(extra) do
			count = count + 1
			assert.is_string(line)
			assert.is_table(parsed)
		end
		assert.is_true(count > 1000, "the 1.0 unique and tree lines are in the extra cache")
		local cache = { }
		LoadModule("Ext/Fixes/Fixes").ModCacheExtra(cache)
		LoadModule("Ext/Fixes/Fixes").ModCacheLoaded(cache)
		local present = 0
		for line in pairs(extra) do
			if cache[line] ~= nil then present = present + 1 end
		end
		-- Some lines are taken out again when a fork pattern reads them better.
		assert.is_true(present > count * 0.9)
	end)
end)
