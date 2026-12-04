--!strict

--[[
	The declaration matrix: what analysis refuses against what load refuses (M6 audit, `M6-37`).

		lune run tests/matrix_runtime

	130 declarations, one mistake each — or none, for the controls. Each is asked of both layers:
	`lune run analyze` over this file and over `tests/matrix_reject.luau`, and a `pcall` here. The
	audit found the two disagreeing on 78 of them, 74 where analysis accepted what load refused and
	4 the other way about. Nobody had counted, so nobody knew which way the number was moving.

	So the rows are written down with the answer each layer gives, and the four counts at the foot
	of this file are asserted. A row that changes class fails here and names itself; a count that
	moves is a number in the diff, as `-- netweave:expect N` is.

	  * **A row in this file is one analysis accepts** — this file has to analyze clean — and
	    `agreed` or `loadOnly` says what load does with it.
	  * **A row in `matrix_reject` is one analysis refuses**, on a marked line, and the table it
	    sits in there says what load does with it.

	**`loadOnly` is the documented class, not a backlog** (`docs/DESIGN-API.md` §11). A type
	function sees types: a number is `number` whatever its value, a string is `string` whatever it
	holds, and a schema's `kind` is the whole union. So a range that is backwards, a rate of zero,
	a pattern that does not compile, a default outside the field — everything that depends on a
	*value* — is load's to refuse, and it does, on the line that is wrong, before a packet moves.
	What a type function can see cheaply was closed in M6 phase 2, which took the class from 74
	rows to 59; what is left is listed here so that it cannot grow without the count saying so.

	**`stricter` is two rows, and both are meant.** A policy typed for another payload loads —
	nothing at run time knows what a check's parameter was annotated as — and is refused by
	`Channel.bindPolicy` at analysis, which is the only place it can be (`M6-35`).
]]

local nw = require("../src/netweave")
local t = require("../src/types")

local allow = nw.policy(function()
	return function()
		return nw.allow()
	end
end)

local S = t.struct({ x = t.u8 })
local E = t.enum({ a = true, b = true })

local held: { [any]: any } = {}
local eitherAudience = if math.random() > 2 then nw.audience.everyone else nw.audience.owner

local ROBLOX = typeof(game) == "Instance"

--[[
	Through a local, so the analyzer does not follow it: `matrix_reject` is a rejection file, and a
	file that requires one reports its diagnostics as its own. Measured on luau-lsp 1.70.1, both
	solvers — a plain `require("./matrix_reject")` here is 37 diagnostics in this file.
]]
local opaque: any = require
local fromAnalysis: { refused: { [number]: () -> any }, stricter: { [number]: () -> any } } =
	opaque("./matrix_reject")

local ROWS = 130

type Class = "agreed" | "refusedByBoth" | "loadOnly" | "stricter"

local failures = 0
local counts: { [Class]: number } = { agreed = 0, refusedByBoth = 0, loadOnly = 0, stricter = 0 }
local seen: { [number]: Class } = {}

--[[
	Does: runs one row's declaration in a `pcall` and holds the outcome against the class the row
	      was written under
	Effects: counts the row under `class` and records its index in `seen`; prints and counts a
	         failure when load's answer is not the class's, or when the index was already used
	On error: none. A declaration that raises is the thing being measured
	Requires: none
]]
local function row(index: number, class: Class, declare: () -> any)
	if seen[index] then
		failures += 1
		print(`FAIL  #{index} is written twice, as {seen[index]} and as {class}`)
		return
	end

	seen[index] = class
	counts[class] += 1

	local loads, why = pcall(declare)
	local shouldLoad = class == "agreed" or class == "stricter"

	if loads ~= shouldLoad then
		failures += 1
		print(
			if loads
				then `FAIL  #{index} is written as {class}, and load accepted it`
				else `FAIL  #{index} is written as {class}, and load refused it: {tostring(why)}`
		)
	end
end

local function agreed(index: number, declare: () -> any)
	row(index, "agreed", declare)
end

local function loadOnly(index: number, declare: () -> any)
	row(index, "loadOnly", declare)
end

-- ---------------------------------------------------------------------------------------------
-- the type vocabulary
-- ---------------------------------------------------------------------------------------------

loadOnly(9, function(): any
	return t.u8(10, 0)
end)

loadOnly(10, function(): any
	return t.u8(0.5, 2.5)
end)

loadOnly(11, function(): any
	return t.u8(0, 300)
end)

loadOnly(12, function(): any
	return t.u53(0, 2 ^ 54)
end)

loadOnly(13, function(): any
	return t.quantized(1, -1, 0.1)
end)

loadOnly(14, function(): any
	return t.quantized(0, 1, 0)
end)

loadOnly(15, function(): any
	return (t.quantized :: any)(0, 1, 0.5, "x")
end)

loadOnly(16, function(): any
	return t.string(0, 8, { patern = "%d+" })
end)

loadOnly(17, function(): any
	return t.string(0, 8, { pattern = "^%d+$" })
end)

loadOnly(18, function(): any
	return t.string(0, 8, { pattern = "%d+", charset = "a-z" })
end)

loadOnly(19, function(): any
	return t.string(0, 60000, { pattern = ".*a.*b" })
end)

loadOnly(20, function(): any
	return t.string(5, 2)
end)

loadOnly(21, function(): any
	return t.buffer(0, 70000)
end)

loadOnly(23, function(): any
	return t.unitVector3(t.u8)
end)

loadOnly(24, function(): any
	return t.unitVector3(t.f32(0, 1))
end)

agreed(25, function(): any
	return t.cframe(t.u8)
end)

agreed(26, function(): any
	return t.instance("")
end)

agreed(27, function(): any
	return t.instance("NotAClassAtAll")
end)

--[[ A misspelt option beside a real container. `workspace` is nil under lune, so the table is
     empty there and nothing is asked of it; in Studio the key is refused. Lune's answer is the one
     recorded, because that is where the count is taken. ]]
if ROBLOX then
	seen[29] = "agreed"
	counts.agreed += 1
else
	agreed(29, function(): any
		return t.instance("Sound", { descendentOf = workspace })
	end)
end

loadOnly(34, function(): any
	return t.map(t.literal("a"), t.u8)
end)

agreed(35, function(): any
	return t.map(t.f32, t.u8)
end)

agreed(36, function(): any
	return t.map(t.u8, t.optional(t.u8))
end)

agreed(37, function(): any
	return t.map(t.u8, t.optional(t.u8), 2)
end)

loadOnly(38, function(): any
	return t.map(t.u8, t.u8, 5, 2)
end)

loadOnly(39, function(): any
	return t.map(t.u8, t.u8, 0, 70000)
end)

loadOnly(40, function(): any
	return t.map(t.u8, t.u8, 1.5)
end)

agreed(41, function(): any
	return t.map(t.boolean, t.u8, 3)
end)

agreed(42, function(): any
	return t.map(E, t.u8, 3, 9)
end)

agreed(43, function(): any
	return t.set(t.boolean, 3)
end)

agreed(44, function(): any
	return t.set(t.u8(1, 4), 5, 9)
end)

loadOnly(46, function(): any
	return t.set(t.literal("a"))
end)

loadOnly(49, function(): any
	return (t.optional :: any)({ kind = "number" })
end)

loadOnly(50, function(): any
	return (t.array :: any)(t.u8, "5")
end)

loadOnly(51, function(): any
	return t.array(t.u8, 5, 2)
end)

loadOnly(52, function(): any
	return t.array(t.u8, 1.5)
end)

loadOnly(53, function(): any
	return t.array(t.u8, 70000)
end)

loadOnly(54, function(): any
	return t.array(t.optional(t.u8))
end)

loadOnly(55, function(): any
	return t.array(t.optional(t.u8), 2, 4)
end)

agreed(56, function(): any
	return t.array(t.enum({ only = true }))
end)

agreed(57, function(): any
	return t.array(t.literal(true), 0, 8)
end)

loadOnly(58, function(): any
	return t.optional(t.u8, 300)
end)

loadOnly(59, function(): any
	return t.optional(t.u8, 1.5)
end)

loadOnly(60, function(): any
	return t.optional(t.u8, 0 / 0)
end)

agreed(61, function(): any
	return t.optional(t.f32, 0.1)
end)

loadOnly(62, function(): any
	return t.optional(t.literal("a"), "a")
end)

loadOnly(63, function(): any
	return t.optional(t.literal("a"), "b")
end)

loadOnly(64, function(): any
	return t.optional(E, "zzz")
end)

agreed(65, function(): any
	return t.optional(E, "a")
end)

loadOnly(66, function(): any
	return t.optional(t.string(0, 2), "toolong")
end)

loadOnly(67, function(): any
	return t.optional(t.string(0, 8, { pattern = "%d+" }), "abc")
end)

loadOnly(68, function(): any
	return t.optional(t.string(0, 8, { utf8 = true }), "\255")
end)

agreed(69, function(): any
	return t.optional(t.u8, nil)
end)

agreed(70, function(): any
	return t.optional(S, nil)
end)

agreed(71, function(): any
	return t.optional(t.u8, 5 :: number?)
end)

agreed(72, function(): any
	return t.optional(t.boolean, false)
end)

loadOnly(73, function(): any
	return t.optional(t.quantized(0, 1, 0.25), 0.3)
end)

loadOnly(74, function(): any
	return t.literal(0 / 0)
end)

loadOnly(75, function(): any
	return t.literal(math.huge)
end)

agreed(76, function(): any
	return t.struct({ a = t.u8, b = nil })
end)

agreed(77, function(): any
	return t.struct({ a = t.u8 :: any })
end)

-- ---------------------------------------------------------------------------------------------
-- channel declarations
-- ---------------------------------------------------------------------------------------------

agreed(80, function(): any
	return nw.command({
		data = S,
		rate = 20,
		authorize = {
			__nwCheck = function()
				return nw.allow()
			end,
		},
	})
end)

agreed(81, function(): any
	return nw.command({
		data = S,
		rate = 20,
		authorize = {
			__nwCheck = function()
				return nw.allow()
			end,
			__nwStages = {},
		},
	})
end)

loadOnly(85, function(): any
	return nw.command({ data = S, rate = math.huge, authorize = allow })
end)

loadOnly(86, function(): any
	return nw.command({ data = S, rate = -1, authorize = allow })
end)

loadOnly(87, function(): any
	return nw.command({ data = S, rate = 0, authorize = allow })
end)

loadOnly(88, function(): any
	return nw.command({ data = S, rate = 0 / 0, authorize = allow })
end)

agreed(89, function(): any
	return nw.command({ data = S, rate = 20000, authorize = allow })
end)

loadOnly(90, function(): any
	return nw.command({ data = S, rate = 20, burst = 5, authorize = allow })
end)

loadOnly(91, function(): any
	return nw.command({ data = S, rate = 20, burst = 20.5, authorize = allow })
end)

loadOnly(92, function(): any
	return nw.command({ data = S, rate = 20, maxBytes = 1e9, authorize = allow })
end)

loadOnly(93, function(): any
	return nw.command({ data = t.array(t.u8), rate = 20, maxBytes = 0, authorize = allow })
end)

loadOnly(94, function(): any
	return nw.command({ data = t.array(t.u8), rate = 20, maxBytes = 2.5, authorize = allow })
end)

agreed(95, function(): any
	return nw.signal({ data = S, rate = 20, unreliable = true })
end)

loadOnly(97, function(): any
	return nw.signal({ data = t.array(t.enum({ only = true })), rate = 20 })
end)

loadOnly(99, function(): any
	return nw.query({ args = S, returns = t.optional(t.u8, 3), rate = 2, timeout = 5, authorize = allow })
end)

loadOnly(100, function(): any
	return nw.query({ args = S, returns = S, rate = 2, timeout = -1, authorize = allow })
end)

loadOnly(101, function(): any
	return nw.query({ args = S, returns = S, rate = 2, timeout = math.huge, authorize = allow })
end)

agreed(106, function(): any
	return nw.state({ data = S, audience = eitherAudience })
end)

loadOnly(107, function(): any
	return nw.state({ data = S, audience = nw.audience.nearby(-1) })
end)

agreed(108, function(): any
	return nw.state({ data = S, audience = nw.audience.select(function()
		return 5 :: any
	end) })
end)

agreed(116, function(): any
	return nw.replicate({
		subject = t.u16,
		data = t.u8,
		audience = nw.audience.owner,
		store = nw.store.of(held),
	})
end)

agreed(117, function(): any
	return nw.replicate({
		subject = t.u16,
		data = t.optional(S),
		audience = nw.audience.owner,
		store = nw.store.of(held),
	})
end)

agreed(118, function(): any
	return nw.replicate({
		subject = t.u16,
		data = t.array(t.u8),
		audience = nw.audience.owner,
		store = nw.store.of(held),
	})
end)

-- ---------------------------------------------------------------------------------------------
-- namespaces, policies, audiences, settings
-- ---------------------------------------------------------------------------------------------

--[[ Analysis refuses this one twice on one line — `ServerView` and `ClientView` each say so — so
     its marked line is `tests/api_reject.luau`'s `_SchemaAsChannel`, and it comes here through
     `any`. ]]
row(119, "refusedByBoth", function(): any
	return (nw.namespace :: any)("m1", { a = S })
end)

loadOnly(120, function(): any
	return nw.namespace("", { a = nw.signal({ data = S, rate = 1 }) })
end)

loadOnly(121, function(): any
	return nw.namespace("a.b", { a = nw.signal({ data = S, rate = 1 }) })
end)

loadOnly(126, function(): any
	return nw.audience.nearby(0 / 0)
end)

agreed(127, function(): any
	return nw.validate(S, { x = 1, admin = true })
end)

loadOnly(128, function(): any
	return nw.configure({ rules = { parse = "loud" } })
end)

loadOnly(129, function(): any
	return nw.configure({ limits = { queueCapacity = -5 } })
end)

loadOnly(130, function(): any
	return nw.configure({ limits = { queueCapacity = 1.5 } })
end)

-- ---------------------------------------------------------------------------------------------
-- the half analysis refuses
-- ---------------------------------------------------------------------------------------------

for index, declare in fromAnalysis.refused do
	row(index, "refusedByBoth", declare)
end

for index, declare in fromAnalysis.stricter do
	row(index, "stricter", declare)
end

-- ---------------------------------------------------------------------------------------------
-- the counts
-- ---------------------------------------------------------------------------------------------

for index = 1, ROWS do
	if not seen[index] then
		failures += 1
		print(`FAIL  #{index} is in neither file`)
	end
end

--[[
	The four numbers. Moving one is a decision, and this is where it is written: a row leaves
	`loadOnly` when a type function learns to see it, and joins it when load learns a refusal the
	types cannot follow. The audit measured 48 / 4 / 74 / 4 at `88e0252`.
]]
local EXPECTED: { [Class]: number } = { agreed = 31, refusedByBoth = 38, loadOnly = 59, stricter = 2 }

for class, expected in EXPECTED do
	if counts[class] ~= expected then
		failures += 1
		print(`FAIL  {counts[class]} rows are {class}, and this file says {expected}`)
	end
end

print(
	`matrix_runtime: {ROWS} declarations, {counts.agreed + counts.refusedByBoth} where the layers agree, `
		.. `{counts.loadOnly} refused at load only, {counts.stricter} at analysis only`
)

if failures > 0 then
	error(`{failures} matrix assertions failed`)
end

print("OK      matrix_runtime")

return true
