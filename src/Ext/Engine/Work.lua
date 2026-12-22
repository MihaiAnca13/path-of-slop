-- Path of Building (fork)
--
-- Module: Engine / Work
-- Cooperative cancellation for long single engine requests. The host may attach `_work` to a request
-- ({ cancelFile = "...", ... }); a cancellation or timeout writes the reason into that file. Long loops
-- poll Work.Poll() (or Work.Reason()) at low cost and stop early, returning partial results with explicit
-- metadata instead of raising an error. Build/settings restoration still runs after a stop.
--
local Work = { }

-- LoadModule executes each module file afresh, so Engine.lua and each handler module hold different Work
-- tables. The request state lives in one shared global table so all of them poll the same cancellation file.
local state = rawget(_G, "__pathOfSlopWork")
if type(state) ~= "table" then
	state = { file = nil, reason = nil, nextCheck = nil }
	rawset(_G, "__pathOfSlopWork", state)
end

-- Seconds between cancellation-file reads while a loop keeps running. The poll itself (a table lookup and
-- an os.clock call) is cheap; reading the file is throttled to once per interval.
local CHECK_INTERVAL = 0.02

local function resetState()
	state.file = nil
	state.reason = nil
	state.nextCheck = nil
end

-- Applies the `_work` metadata a host injected into an engine request.
function Work.Configure(meta)
	resetState()
	if type(meta) == "table" and type(meta.cancelFile) == "string" and meta.cancelFile ~= "" then
		state.file = meta.cancelFile
	end
end

function Work.Reset()
	resetState()
end

-- Returns "cancelled", "timeout" or nil. Once a reason is seen it stays for the rest of the request.
function Work.Poll()
	if state.reason then
		return state.reason
	end
	local file = state.file
	if not file then
		return nil
	end
	local now = os.clock()
	if state.nextCheck and now < state.nextCheck then
		return nil
	end
	state.nextCheck = now + CHECK_INTERVAL
	local handle = io.open(file, "r")
	if not handle then
		return nil
	end
	local text = (handle:read("*l") or ""):lower()
	handle:close()
	if text == "" then
		text = "cancelled"
	end
	-- The file only exists once the host has a reason to stop this request.
	if text:find("timeout", 1, true) then
		state.reason = "timeout"
	else
		state.reason = "cancelled"
	end
	return state.reason
end

function Work.Reason()
	return Work.Poll()
end

Work.Stopped = Work.Poll

-- Marks a partial result with explicit stop and coverage metadata. `coverage` fields describe how much of
-- the requested work was actually covered (counts or limits).
function Work.Mark(result, reason, coverage)
	if not reason then
		return result
	end
	result.partial = true
	result.stopReason = reason
	if reason == "cancelled" then
		result.cancelled = true
	elseif reason == "timeout" then
		result.timedOut = true
	end
	local cov = type(result.coverage) == "table" and result.coverage or { }
	cov.partial = true
	cov.stopReason = reason
	if type(coverage) == "table" then
		for key, value in pairs(coverage) do
			cov[key] = value
		end
	end
	result.coverage = cov
	return result
end

return Work
