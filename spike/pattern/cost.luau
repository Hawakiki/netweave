--!strict

--[[
	What a declared `t.string` pattern costs on a hostile string.

		lune run spike/pattern/cost

	The reader runs `string.find(value, "^" .. pattern .. "$")` on whatever a peer sent, and Lua's
	matcher backtracks over every repetition of an unbounded item (`.*`, `.-`, `%s+`). With one such
	item the anchored match is linear in the input; with k of them it is about `n^k`, and `n` is
	bounded only by the declared `max`, which defaults to 65,535. SECURITY-REPORT-M4-1 measured
	`(.*)@(.*)%.(.*)` at 34 seconds per packet at that size; this probe stops at 16,384 bytes so it
	finishes in seconds, and the shape of the curve is the finding: 4x the input, ~16x the time.

	The second half is the rule `t.string` applies since PLAN-M4-BUG phase 2 — `max^k` for k
	unbounded items must stay under 2^16 steps — measured at the boundary it allows, so the number
	in the docstring is a number someone can re-run.
]]

local nw = require("../../src/netweave")
local t = nw.types

local function ms(runs: number, body: () -> ()): string
	local best = math.huge
	local worst = 0

	for _ = 1, runs do
		local started = os.clock()
		body()
		local took = (os.clock() - started) * 1000
		best = math.min(best, took)
		worst = math.max(worst, took)
	end

	return string.format("%.3f–%.3f", best, worst)
end

local function anchored(pattern: string, value: string)
	return string.find(value, `^{pattern}$`)
end

print("== the cost today, ms per match (n = 3)")

for _, size in { 1024, 4096, 16384 } do
	local twice = string.rep("x", size)
	local thrice = string.rep("@", size)
	local control = string.rep("a", size)

	print(
		string.format(
			"%6d B   (.*)x(.*)y %14s   (.*)@(.*)%%.(.*) %14s   [%%w_]+ %14s",
			size,
			ms(3, function()
				anchored("(.*)x(.*)y", twice)
			end),
			ms(3, function()
				anchored("(.*)@(.*)%.(.*)", thrice)
			end),
			ms(3, function()
				anchored("[%w_]+", control)
			end)
		)
	)
end

print("== does t.string accept it at the default max?")

local accepted = pcall(function()
	return t.string(0, 65535, { pattern = "(.*)@(.*)%.(.*)" })
end)

print(if accepted then "accepted — every packet on this field can cost 34 s" else "refused")

print("== the boundary the rule allows, ms per match (n = 5)")

--[[ Two unbounded items at max 256 and three at max 40 are the largest the 2^16 budget admits. ]]
print(string.format(
	"   256 B   (.*)x(.*)y %14s      40 B   (.*)@(.*)%%.(.*) %14s",
	ms(5, function()
		anchored("(.*)x(.*)y", string.rep("x", 256))
	end),
	ms(5, function()
		anchored("(.*)@(.*)%.(.*)", string.rep("@", 40))
	end)
))

--[[
	The M6 audit's half (CODEC-3), added 2026-12-04. The rule above counted `*`, `+` and `-` and
	called `?` bounded; an optional item is tried with its byte and without, so n of them are 2^n
	attempts on a value that fails at its last byte. And `%b`, which the rule called linear, scans
	to the end of the value every time the matcher reaches it. The first table is the curve; the
	second is the boundary the corrected rule allows — `max^k * 2^q <= 2^16`, with a `%b` counted
	as one more factor of `max` at the place it stands.
]]
print("== optional items: ms per match on n-1 letters and a '!' (n = 3)")

for _, items in { 12, 16, 20, 24 } do
	print(string.format(
		"%6d x %%w?  %14s",
		items,
		ms(3, function()
			anchored(string.rep("%w?", items), string.rep("a", items - 1) .. "!")
		end)
	))
end

print("== %b behind one unbounded item: ms per match on n open brackets (n = 3)")

for _, size in { 256, 4096, 16384 } do
	print(string.format(
		"%6d B   .-%%b() %14s",
		size,
		ms(3, function()
			anchored(".-%b()", string.rep("(", size))
		end)
	))
end

print("== does t.string accept them?")

for _, case in
	{
		{ max = 40, pattern = string.rep("%w?", 24), label = "24 x %w? at 40" },
		{ max = 65535, pattern = ".-%b()", label = ".-%b() at 65535" },
	}
do
	local admitted = pcall(function()
		return t.string(0, case.max, { pattern = case.pattern })
	end)

	print(string.format("%-18s %s", case.label, if admitted then "accepted" else "refused"))
end

print("== the boundary the corrected rule allows, ms per match (n = 5)")

for _, case in
	{
		{ label = "16 x %w? at 40", pattern = string.rep("%w?", 16), value = string.rep("a", 39) .. "!" },
		{
			label = "%w* and 8 x %w? at 256",
			pattern = "%w*" .. string.rep("%w?", 8),
			value = string.rep("a", 255) .. "!",
		},
		{ label = "%a+%a? at 32768", pattern = "%a+%a?", value = string.rep("a", 32767) .. "!" },
		{ label = ".-%b() at 256", pattern = ".-%b()", value = string.rep("(", 256) },
		{ label = "[%w_]+ at 65535", pattern = "[%w_]+", value = string.rep("a", 65534) .. "!" },
	}
do
	print(string.format(
		"%-24s %14s",
		case.label,
		ms(5, function()
			anchored(case.pattern, case.value)
		end)
	))
end
