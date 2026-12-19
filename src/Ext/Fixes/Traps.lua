-- Path of Slop #60: how traps work in Path of Exile 2 1.0.
--
-- In 1.0 a trap gem grants a "Throw" skill, an attack with the trap weapon that deals no damage and spends one of
-- the gem's cooldown uses, and the skill the trap triggers, which deals the damage (Ext/Data1_0/Tune/Traps.lua
-- gives that skill the throw's cooldown and the trap flag). So, unlike PoE1's traps that PoB knows:
--   - a trap is thrown at the speed the trap weapon attacks (attack speed modifiers apply; there is no separate
--     trap throwing time), and no faster than the cooldown lets it: one use comes back at a time, so the
--     sustained rate is the lower of the attack rate and 1 / cooldown. Stored uses only allow a burst.
--   - armed traps trigger when an enemy is within 1.6 metres (poe2db.tw, "Traps").
--   - the trap limit is 5; "+1 to Trap Limit" raises it.
--   - traps are Hazards: rearm chance makes a trap trigger again.
-- Damage per trap is the triggered skill's hit (its "average damage"); damage per second is that times the rate.
--
-- Upstream files reach this through Fixes.lua (SpecialMods, SkipTrapThrowingTime, OffenceSpeedKnown), from lines
-- marked "-- Path of Slop #60" in Modules/CalcOffence.lua (three) and Modules/ModParser.lua (one).
-- Spec: spec/System/TestSlopData1_0_Traps_spec.lua.
--
-- Take this out when upstream calculates 1.0 traps itself: the lines marked #60 in Fixes.lua and in those two
-- upstream files (CalcOffence's trap line goes back to "if skillFlags.trap then"), then this file.

local s_format = string.format
local t_insert = table.insert

local Traps = { }

-- A 1.0 trap's triggered skill (it carries the trap flag the tune gives it), rather than a PoE1 trap
function Traps.isThrownByAttack(activeSkill, skillFlags)
	return activeSkill.skillTypes[SkillType.TriggeredByTrap] and skillFlags.trap and true or false
end

-- Modules/CalcOffence.lua, once the attack rate and the cooldown are known. calcAreaMod, calcRadius and
-- calcRadiusBreakpoints are CalcOffence's own helpers.
function Traps.throwing(activeSkill, output, breakdown, calcAreaMod, calcRadius, calcRadiusBreakpoints)
	local skillModList, skillCfg = activeSkill.skillModList, activeSkill.skillCfg
	local hand = output.MainHand or output.OffHand or output
	local attackRate = hand.CastRate or output.Speed or 0

	-- One throw takes one attack
	output.TrapThrowingTime = attackRate > 0 and 1 / attackRate or 0
	-- Traps thrown per second, held up: the attack rate, unless the cooldown is slower
	output.TrapThrowingSpeed = output.Speed or 0
	output.TrapThrowCount = 1
	if breakdown then
		breakdown.TrapThrowingTime = {
			s_format("1 / %.2f ^8(attack rate with the trap weapon)", attackRate),
			s_format("= %.2fs ^8(per throw)", output.TrapThrowingTime),
		}
		local speedBreakdown = breakdown.Speed or (breakdown.MainHand and breakdown.MainHand.Speed)
		if speedBreakdown then
			breakdown.TrapThrowingSpeed = { "Throws use the trap weapon's attack rate, held to the cooldown:" }
			for _, line in ipairs(speedBreakdown) do
				t_insert(breakdown.TrapThrowingSpeed, line)
			end
		end
	end

	-- Trigger radius: 1.6 metres, scaled by trap trigger area modifiers
	local incArea, moreArea = calcLib.mods(skillModList, skillCfg, "TrapTriggerAreaOfEffect")
	local areaMod = calcAreaMod(incArea, moreArea)
	output.TrapTriggerRadius = calcRadius(data.misc.TrapTriggerRadiusBase, areaMod)
	output.TrapTriggerRadiusMetre = output.TrapTriggerRadius / 10
	if breakdown then
		local incBreakpoint, moreBreakpoint, redBreakpoint, lessBreakpoint = calcRadiusBreakpoints(data.misc.TrapTriggerRadiusBase, incArea, moreArea)
		breakdown.TrapTriggerRadius = breakdown.area(data.misc.TrapTriggerRadiusBase, areaMod, output.TrapTriggerRadius, incBreakpoint, moreBreakpoint, redBreakpoint, lessBreakpoint)
	end
end

-- Modules/ModParser.lua: 1.0's trap modifier lines PoB doesn't read yet (the 1.0 tree and the trap weapons)
function Traps.modLines(mod, flag)
	return {
		-- "+1 to Trap Limit" (tree, Refined Trap, Masterwork Trap)
		["%+(%d+) to trap limit"] = function(num) return { mod("ActiveTrapLimit", "BASE", num) } end,
		-- "Skills which Throw Traps have +1 Cooldown Use(s)" (tree, Clockwork Trap, Mechanised Trap)
		["skills which throw traps have %+(%d+) cooldown uses?"] = function(num) return { mod("AdditionalCooldownUses", "BASE", num, nil, 0, KeywordFlag.Trap) } end,
		-- "Traps have 5% Surpassing Chance to Rearm" (tree, Lead Trap, Heavy Trap)
		["traps have (%d+)%% surpassing chance to rearm"] = function(num) return { mod("HazardRearmChance", "BASE", num, nil, 0, KeywordFlag.Trap) } end,
		-- "Hazards have 10% Surpassing Chance to Rearm" (tree)
		["hazards have (%d+)%% surpassing chance to rearm"] = function(num) return { mod("HazardRearmChance", "BASE", num, { type = "SkillType", skillType = SkillType.Hazard }) } end,
		-- "Trap Rearm time is 4 seconds" (Lead Trap, Heavy Trap): how long a trap takes to rearm; no effect on damage
		["trap rearm time is (%d+) seconds"] = function(num) return { mod("TrapRearmTime", "BASE", num) } end,
	}
end

return Traps
