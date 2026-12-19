-- Path of Building (fork)
--
-- Module: Engine / Links
-- Which of the build sites PoB's Import tab knows a link belongs to, and the address its build code downloads from.
-- The sites are PoB's own list (buildSites.websiteList in Modules/BuildSiteTools.lua), matched with Lua's patterns
-- the way the Import tab matches them, so a site upstream adds or changes works in the window after the nightly
-- merge. The host does the downloading; nothing here goes on the network.
--
local Links = { }

-- The pasted text as the Import tab reads it: without blank space and question marks around it, and the address
-- inside a YouTube or Google redirect link
local function clean(text)
	text = text:gsub("^[%s?]+", ""):gsub("[%s?]+$", "")
	if text:match("youtube%.com/redirect%?") or text:match("google%.com/url%?") then
		local nested = text:gsub(".*[?&]q=([^&]+).*", "%1")
		-- UrlDecode comes with the Import tab's class, which loads with the first build
		if UrlDecode then
			text = UrlDecode(nested)
		else
			text = nested:gsub("%+", " "):gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
		end
	end
	return text
end

-- The site a link belongs to and where its code downloads from, or nil. `url` is what the Import tab downloads:
-- the link with the site's regexURL replaced by its downloadURL. A site's downloadURL has no scheme when the link
-- had none (Rentry's matchURL doesn't ask for one): it gets https.
function Links.Match(link)
	if type(link) ~= "string" then
		return nil
	end
	local text = clean(link)
	for _, site in ipairs(buildSites.websiteList) do
		if text:match(site.matchURL) then
			local url = text:gsub(site.regexURL, site.downloadURL)
			if not url:match("^%a[%w+.-]*://") then
				url = "https://"..url
			end
			return { link = text, site = site.label, url = url }
		end
	end
	return nil
end

-- Each link of `links` that PoB's list knows, with its place in `links` (counted from 0)
function Links.MatchAll(links)
	local matches = { }
	for index, link in ipairs(links) do
		local match = Links.Match(link)
		if match then
			match.index = index - 1
			table.insert(matches, match)
		end
	end
	return matches
end

return Links
