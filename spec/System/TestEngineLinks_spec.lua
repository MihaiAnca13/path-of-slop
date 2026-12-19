-- Fork feature: Ext/Engine. A link pasted into the window's import box must download from the address PoB's own
-- Import tab downloads it from, for every site PoB's list knows, and links PoB doesn't know must not match.
describe("Engine links", function()
	local dkjson = require("dkjson")
	local Engine

	local function request(tbl)
		return dkjson.decode(Engine.Handle(dkjson.encode(tbl)))
	end

	local function match(links)
		local answer = request({ cmd = "links.match", links = links })
		assert.is_true(answer.ok, answer.error)
		return answer.matches
	end

	-- What PoB's Import tab downloads for a link: the site whose matchURL it matches, then DownloadBuild's address,
	-- caught before it goes on the network
	local function importTabDownload(link)
		for _, site in ipairs(buildSites.websiteList) do
			if link:match(site.matchURL) then
				local url
				local download = launch.DownloadPage
				launch.DownloadPage = function(_, address) url = address end
				buildSites.DownloadBuild(link, site, function() end)
				launch.DownloadPage = download
				return site.label, url
			end
		end
	end

	before_each(function()
		Engine = LoadModule("Ext/Engine/Engine")
	end)

	it("gives the address PoB's Import tab downloads, for each site it knows", function()
		local links = {
			"https://maxroll.gg/poe2/pob/6i8j0t0w",
			"https://pobb.in/nrfQiHsq7pPD",
			"https://pob.codes/b/abc_DEF-1",
			"https://poe.ninja/poe2/pob/1a2b",
			"https://poe2db.tw/pob/xyz",
			"https://pastebin.com/AbC123",
			"https://pastebinp.com/AbC123",
			"https://rentry.co/abc",
		}
		local matches = match(links)
		assert.are.equal(#links, #matches)
		for i, found in ipairs(matches) do
			assert.are.equal(i - 1, found.index)
			assert.are.equal(links[i], found.link)
			local site, url = importTabDownload(links[i])
			assert.are.equal(site, found.site)
			assert.are.equal(url, found.url)
		end
		-- What Links.lua reads of each site is there. A site upstream adds needs no change here
		for _, site in ipairs(buildSites.websiteList) do
			for _, field in ipairs({ "label", "matchURL", "regexURL", "downloadURL" }) do
				assert.are.equal("string", type(site[field]), tostring(site.label).." has no "..field)
			end
		end
		-- The two the window was checked with, spelled out
		assert.are.equal("https://maxroll.gg/poe2/api/pob/6i8j0t0w", matches[1].url)
		assert.are.equal("https://pobb.in/pob/nrfQiHsq7pPD", matches[2].url)
	end)

	it("reads a link as the Import tab does", function()
		local matches = match({
			"  https://pobb.in/abc? \n",
			"https://www.youtube.com/redirect?event=video_description&q=https%3A%2F%2Fpobb.in%2Fdef&v=xyz",
			-- Rentry's pattern takes a link without https too, and the address gets it
			"rentry.co/ghi",
		})
		assert.are.equal("https://pobb.in/abc", matches[1].link)
		assert.are.equal("https://pobb.in/pob/abc", matches[1].url)
		assert.are.equal("https://pobb.in/def", matches[2].link)
		assert.are.equal("https://pobb.in/pob/def", matches[2].url)
		assert.are.equal("https://rentry.co/paste/ghi/raw", matches[3].url)
	end)

	it("leaves out what isn't a link to a site PoB knows", function()
		local matches = match({
			"https://mobalytics.gg/poe-2/builds/shadow-daggers-league-starter",
			"https://maxroll.gg/poe2/planner/ir20u90w",
			"https://maxroll.gg/poe2/build-guides/arc-stormweaver-build-guide",
			"eNrtvWlz2zjTLvz59q9gpep5655KnBAE17wzzyl5iz3xNt6yfDgpioQsxpToISnLzlT",
			"https://pobb.in/zzz",
		})
		assert.are.equal(1, #matches)
		assert.are.equal(4, matches[1].index)
		-- Nothing matched is still a list
		assert.are.equal("[]", Engine.Handle(dkjson.encode({ cmd = "links.match", links = { "https://example.com/" } })):match('"matches":(%[%])'))
	end)

	it("refuses a request without links", function()
		local answer = request({ cmd = "links.match" })
		assert.is_false(answer.ok)
		assert.is_truthy(answer.error:find("links", 1, true))
	end)
end)
