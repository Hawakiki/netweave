--!strict

--[[
	The unrolled struct writers and readers, held against the per-field closures they replace.

		lune run tests/fused_runtime

	`Serdes` has three routes for a struct: one closure per field, an unroll for a struct of numbers
	(`PLAN-M4` phase 7), and an unroll that also takes booleans, enums and optionals (issue #9). The
	last two exist only to be faster, so the whole of their contract is one sentence — **the same
	bytes out and the same values back as the first** — and a round trip cannot test it: an unroll
	that put a flag in the wrong bit would read it back from the same wrong bit, and both ends would
	be wrong together.

	So nothing here trusts a round trip alone. Every schema is built twice from one layout, once as
	a channel builds it and once with the unrolls switched off (`Serdes.build`'s second argument),
	and the two are compared: buffers on the way out, values and refusals on the way in.

	The second half is the receive path, which is where a second implementation of a check is a
	second place for it to be missing. Every refusal the per-field readers make — a number out of
	range, NaN, a count past a quantised top, an enum tag naming no variant, an optional whose bytes
	are not there — is fed to the unrolled reader in every one of its eight slots, because a check
	written out eight times is eight chances to compare the wrong variable.
]]

local Buffer = require("../src/codec/Buffer")
local Ir = require("../src/codec/Ir")
local Serdes = require("../src/codec/Serdes")
local harness = require("./harness")
local t = require("../src/types")

--[[ The same constructors for a schema assembled at run time. Their type functions compute a payload
     type from a literal, and a table filled in a loop — or a field whose schema was picked by a
     roll — has no literal to compute from. ]]
local dynamic = t :: any

--[[ What this file measures of itself, and not a target (`CLAUDE.md` §9). The refusals are most of
     its cases and about half of its assertions, because one assertion there covers all eight slots
     of the unroll where a route or a golden payload is an assertion each. ]]
local suite = harness.suite("fused_runtime", 0.45)
local check, equals, fail = suite.check, suite.equals, suite.fail

--[[ Seeded, and the seed is printed with any failure. A random case nobody can reproduce is an
     anecdote. ]]
local SEED = 20261204
math.randomseed(SEED)

Buffer.take()
Buffer.load(nil)

local FUSED_MAX = Serdes.FUSED_MAX

-- ---------------------------------------------------------------------------------------------
-- Both routes over one layout
-- ---------------------------------------------------------------------------------------------

type Pair = {
	layout: Ir.Layout,
	--[[ As a channel gets it. ]]
	fused: Serdes.Codec,
	--[[ One closure per field, for every struct. ]]
	loop: Serdes.Codec,
}

local function both(schema: any): Pair
	local layout = Ir.lower(schema)

	return {
		layout = layout,
		fused = Serdes.build(layout),
		loop = Serdes.build(layout, "none"),
	}
end

--[[ The bytes, or the reason there are none. A write that raises leaves a partial payload and
     possibly an open block behind; `load(nil)` is the rewind the caller owns. ]]
local function pack(codec: Serdes.Codec, value: any): (buffer?, string?)
	Buffer.load(nil)
	local ok, failure = pcall(codec.write, value)

	if not ok then
		Buffer.load(nil)
		return nil, tostring(failure)
	end

	local packed = (Buffer.take())
	return packed, nil
end

type Read = {
	--[[ Whether `read` returned at all. False is G4 broken: wire data reached `error`. ]]
	returned: boolean,
	value: any,
	failure: string?,
}

local function unpack(codec: Serdes.Codec, bytes: buffer): Read
	Buffer.beginRead(bytes)
	local ok, value, failure = pcall(codec.read)

	if not ok then
		return { returned = false, value = nil, failure = tostring(value) }
	end

	return { returned = true, value = value, failure = failure }
end

local function sameBytes(a: buffer, b: buffer): boolean
	return buffer.len(a) == buffer.len(b) and buffer.tostring(a) == buffer.tostring(b)
end

local function hex(bytes: buffer): string
	local parts: { string } = {}

	for offset = 0, buffer.len(bytes) - 1 do
		table.insert(parts, string.format("%02x", buffer.readu8(bytes, offset)))
	end

	return table.concat(parts, " ")
end

--[[ Structural, and exact: two readers over the same bytes owe each other the same doubles. NaN is
     equal to itself here, because a value both readers refused and replaced is still the same
     value. ]]
local function same(a: any, b: any): boolean
	if a == b or (a ~= a and b ~= b) then
		return true
	end

	if type(a) ~= "table" or type(b) ~= "table" then
		return false
	end

	for key, value in a do
		if not same(value, b[key]) then
			return false
		end
	end

	for key in b do
		if a[key] == nil then
			return false
		end
	end

	return true
end

--[[ Structural, and as near as the encoding carries: an `f32` field hands back the nearest float
     and a quantised one the nearest level, so what went in is compared to what came out with the
     room those two need. ]]
local function close(a: any, b: any): boolean
	if type(a) == "number" and type(b) == "number" then
		return math.abs(a - b) <= 1e-3 * math.max(1, math.abs(a))
	end

	if a == b then
		return true
	end

	if type(a) ~= "table" or type(b) ~= "table" then
		return false
	end

	for key, value in a do
		if not close(value, b[key]) then
			return false
		end
	end

	for key in b do
		if a[key] == nil then
			return false
		end
	end

	return true
end

local function describe(value: any): string
	if type(value) ~= "table" then
		return tostring(value)
	end

	local parts = {}

	for key, entry in value do
		table.insert(parts, `{tostring(key)}={describe(entry)}`)
	end

	table.sort(parts)
	return `\{{table.concat(parts, ", ")}\}`
end

--[[ Every struct node in a layout — one per position where an exact-length array unrolled. ]]
local function structsOf(node: Ir.Node, into: { Ir.Node })
	if node.kind == "struct" then
		table.insert(into, node)

		for _, field in node.fields :: { Ir.Field } do
			structsOf(field.node, into)
		end
	elseif node.kind == "union" then
		for _, branch in node.branches :: { Ir.Field } do
			structsOf(branch.node, into)
		end
	elseif node.kind == "map" then
		structsOf(node.key :: Ir.Node, into)
		structsOf(node.value :: Ir.Node, into)
	elseif node.elements then
		for _, element in node.elements :: { Ir.Node } do
			structsOf(element, into)
		end
	elseif node.element then
		structsOf(node.element :: Ir.Node, into)
	elseif node.inner then
		structsOf(node.inner :: Ir.Node, into)
	end
end

local function routes(schema: any): { [string]: number }
	local structs: { Ir.Node } = {}
	structsOf(Ir.lower(schema).root, structs)

	local counted: { [string]: number } = { numbers = 0, flagged = 0, loop = 0 }

	for _, node in structs do
		counted[Serdes.pathOf(node)] += 1
	end

	return counted
end

--[[ Field names that sort in the order they were given, so slot `k` of the unroll is field `k`. A
     struct is emitted in name order (`docs/WIRE-FORMAT.md` §3). ]]
local function named(index: number): string
	return string.format("f%02d", index)
end

local COLOUR = t.enum({ red = true, green = true, blue = true })
local COLOURS = { "blue", "green", "red" }

-- ---------------------------------------------------------------------------------------------
-- Which route a struct takes
-- ---------------------------------------------------------------------------------------------

--[[
	The bytes are the same on every route, so a schema that quietly stops being unrolled changes
	nothing a round trip can see. This is the only place it shows, short of a benchmark.
]]
do
	local function route(schema: any): string
		return Serdes.pathOf(Ir.lower(schema).root)
	end

	equals("a struct of numbers", route(t.struct({ x = t.f32, y = t.f32, seq = t.u16 })), "numbers")
	equals("with a boolean", route(t.struct({ x = t.f32, alive = t.boolean })), "flagged")
	equals("with an enum", route(t.struct({ x = t.f32, state = COLOUR })), "flagged")
	equals("with an optional number", route(t.struct({ x = t.f32, target = t.optional(t.u16) })), "flagged")
	equals(
		"with an optional that has a default",
		route(t.struct({ x = t.f32, speed = t.optional(t.u8, 16) })),
		"flagged"
	)
	equals(
		"with an optional boolean and an optional enum",
		route(t.struct({ a = t.optional(t.boolean), b = t.optional(COLOUR, "green") })),
		"flagged"
	)
	equals("nothing but flags", route(t.struct({ a = t.boolean, b = t.boolean, c = COLOUR })), "flagged")

	--[[ The arity boundary, with a flag in the struct so it is the flagged pair being asked. ]]
	for _, count in { FUSED_MAX - 1, FUSED_MAX, FUSED_MAX + 1 } do
		local fields: { [string]: any } = { [named(1)] = t.boolean }

		for index = 2, count do
			fields[named(index)] = t.u8
		end

		equals(
			`{count} fields with a boolean among them`,
			route(t.struct(fields)),
			if count <= FUSED_MAX then "flagged" else "loop"
		)
	end

	--[[ What the unroll leaves to the loop, each for a reason `Serdes.rowsOf` gives. ]]
	equals("a string field", route(t.struct({ a = t.u8, b = t.boolean, name = t.string(0, 8) })), "loop")
	equals("an optional string", route(t.struct({ a = t.u8, name = t.optional(t.string(0, 8)) })), "loop")
	equals(
		"an optional struct",
		route(t.struct({ a = t.u8, pos = t.optional(t.struct({ x = t.u8 })) })),
		"loop"
	)
	equals(
		"a whole number carried in an f64, whose wholeness the unroll does not ask",
		route(t.struct({ id = t.u53, alive = t.boolean })),
		"loop"
	)
	equals(
		"an enum of one variant, which has no tag",
		route(t.struct({ a = t.u8, only = t.enum({ only = true }) })),
		"loop"
	)

	--[[ A bitfield of three bytes is two integers, a `u16` and a `u8`, and the unroll gathers into
	     one. Eight enums of eight variants are twenty-four bits. ]]
	local wide: { [string]: any } = {}

	for index = 1, 8 do
		wide[named(index)] =
			t.enum({ a = true, b = true, c = true, d = true, e = true, f = true, g = true, h = true })
	end

	equals("flags across two chunks, at the root", route(t.struct(wide)), "loop")
	equals(
		"and as the element of a counted array",
		Serdes.pathOf(Ir.lower(t.array(t.struct(wide), 0, 4)).root.element :: Ir.Node),
		"loop"
	)

	--[[ An exact-length array folds every row's flags into one bitfield. Sixteen rows of three bits
	     are forty-eight: a `u32` and a `u16`, and the one row whose bits straddle them is the loop's. ]]
	local folded = routes(t.array(t.struct({ hp = t.u8, alive = t.boolean, state = COLOUR }), 16))

	equals("sixteen rows in one 48-bit field: unrolled", folded.flagged, 15)
	equals("and the one across the chunk boundary: not", folded.loop, 1)

	--[[ And nesting: the outer struct holds a struct, so it is the loop's, and the inner one is not. ]]
	local nested = routes(t.struct({ id = t.u8, inner = t.struct({ x = t.u8, alive = t.boolean }) }))

	equals("a struct inside a struct: the inner one is unrolled", nested.flagged, 1)
	equals("and the outer one is not", nested.loop, 1)
end

do
	--[[
		`Serdes.pathOf` says which route a struct was *given*. These two say which one *runs*, from
		the outside, by the two places where the unroll is documented to behave differently from the
		loop — so a build that asked the right question and then built the wrong thing is caught too.

		The writer claims the whole struct before it checks the first field
		(`Serdes.fusedStructWriter`), so a refusal in that field leaves the cursor past bytes that
		were never written; the loop has written nothing yet. And the reader bounds the whole struct
		before reading any of it, so a packet both cut short and out of range is `truncated` to the
		unroll and `number out of range` to the loop, which got as far as the first field.
	]]
	local row = t.struct({ a = t.u8(10, 20), b = t.u32, alive = t.boolean })
	local pair = both(row)

	--[[ In a counted array, because a payload of one size is claimed whole by its block before
	     either writer runs, and the two would look alike. ]]
	local rows = both(t.array(row, 0, 4))

	local function usedAfterRefusal(codec: Serdes.Codec): number
		Buffer.load(nil)
		pcall(codec.write, { { a = 99, b = 1, alive = true } })

		local used = Buffer.used()
		Buffer.load(nil)
		return used
	end

	--[[ The array's count, then six bytes of row: its bitfield, `a`, and the four of `b`. The loop
	     has written the count and reserved the bitfield, and nothing else. ]]
	equals("the unrolled writer has claimed the struct when it refuses", usedAfterRefusal(rows.fused), 7)
	equals("and the per-field one has not", usedAfterRefusal(rows.loop), 2)

	--[[ `alive` set, `a` at 250 where the most is 20, and `b` missing. ]]
	local short = buffer.create(2)
	buffer.writeu8(short, 0, 1)
	buffer.writeu8(short, 1, 250)

	equals(
		"the unrolled reader bounds the struct before it reads",
		unpack(pair.fused, short).failure,
		"truncated"
	)
	equals(
		"and the per-field one reads until it cannot",
		unpack(pair.loop, short).failure,
		"number out of range"
	)
end

-- ---------------------------------------------------------------------------------------------
-- The wire, written down
-- ---------------------------------------------------------------------------------------------

--[[
	Comparing two routes proves they agree and not that either is right: a change that moved both
	together would pass every comparison below. So a few payloads are spelled out by hand, from
	`docs/WIRE-FORMAT.md` — the bitfield first, then the values in name order — and both routes
	have to produce exactly these bytes.
]]
do
	local function golden(name: string, schema: any, value: any, expected: string)
		local pair = both(schema)
		local fused = pack(pair.fused, value)
		local loop = pack(pair.loop, value)

		equals(`{name}: unrolled`, if fused then hex(fused) else "raised", expected)
		equals(`{name}: per field`, if loop then hex(loop) else "raised", expected)
	end

	--[[ `alive` is bit 0 and `state` the two above it; "red" is the third variant in name order, so
	     its tag is 2. One flag byte, then the one number. ]]
	golden(
		"a number, a boolean and an enum",
		t.struct({ a = t.u8, alive = t.boolean, state = COLOUR }),
		{ a = 7, alive = true, state = "red" },
		"05 07"
	)

	--[[ An absent optional costs its bit and nothing else; a present one sets it and is written
	     where the fields before it left off. ]]
	golden(
		"an optional that is absent",
		t.struct({ a = t.u8, b = t.optional(t.u16), c = t.u8 }),
		{ a = 1, c = 3 },
		"00 01 03"
	)
	golden(
		"and present",
		t.struct({ a = t.u8, b = t.optional(t.u16), c = t.u8 }),
		{ a = 1, b = 0x0605, c = 3 },
		"01 01 05 06 03"
	)

	--[[ A default is never sent: the bit is clear for it exactly as for nil. ]]
	golden(
		"an optional at its default",
		t.struct({ a = t.u8, b = t.optional(t.u8, 100) }),
		{ a = 1, b = 100 },
		"00 01"
	)

	--[[ A counted array gives every element a bitfield of its own, in front of that element. ]]
	golden(
		"two rows of a counted array",
		t.array(t.struct({ hp = t.u8, alive = t.boolean }), 0, 4),
		{ { hp = 9, alive = true }, { hp = 8, alive = false } },
		"02 01 09 00 08"
	)

	--[[ An exact one folds them into a single field at the front: row one is bit 0, row two bit 1. ]]
	golden(
		"two rows of an exact array",
		t.array(t.struct({ hp = t.u8, alive = t.boolean }), 2),
		{ { hp = 9, alive = false }, { hp = 8, alive = true } },
		"02 09 08"
	)
end

do
	--[[
		A struct that opens its own bitfield writes it itself, as whichever integer holds it: one
		byte, two, or four. Three bytes is two integers and the loop's. The random schemas further
		down rarely reach thirty-two bits, so each width is built here on purpose — every field a
		sixteen-variant enum, four bits apiece — and written with its highest variant everywhere,
		which sets every bit the field has.
	]]
	local variants: { [string]: boolean } = {}
	local names: { string } = {}

	for index = 1, 16 do
		names[index] = string.format("v%02d", index)
		variants[names[index]] = true
	end

	local SIXTEEN = dynamic.enum(variants)

	for _, case in
		{
			{ fields = 2, bytes = 1, route = "flagged" },
			{ fields = 4, bytes = 2, route = "flagged" },
			{ fields = 6, bytes = 3, route = "loop" },
			{ fields = 8, bytes = 4, route = "flagged" },
		}
	do
		local fields: { [string]: any } = {}
		local highest: { [string]: any } = {}

		for index = 1, case.fields do
			fields[named(index)] = SIXTEEN
			highest[named(index)] = names[16]
		end

		local schema = t.struct(fields)
		local pair = both(schema)

		equals(
			`{case.fields} enums of sixteen, a bitfield of {case.bytes} byte(s)`,
			Serdes.pathOf(pair.layout.root),
			case.route
		)

		local fused = pack(pair.fused, highest)

		equals(
			"every bit of it set",
			if fused then hex(fused) else "raised",
			table.concat(table.create(case.bytes, "ff"), " ")
		)

		--[[ And as the element of a counted array, where the bitfield is the element's. ]]
		local rows = both(t.array(schema, 0, 3))
		local differing = 0

		for _ = 1, 50 do
			local list: { any } = {}

			for row = 1, math.random(0, 3) do
				local value: { [string]: any } = {}

				for index = 1, case.fields do
					value[named(index)] = names[math.random(1, 16)]
				end

				list[row] = value
			end

			local unrolled = pack(rows.fused, list)
			local perField = pack(rows.loop, list)

			if unrolled == nil or perField == nil or not sameBytes(unrolled, perField) then
				differing += 1
				continue
			end

			local back = unpack(rows.fused, unrolled)

			if back.failure ~= nil or not same(back.value, list) then
				differing += 1
			end
		end

		equals("and fifty random rows of it differ between the routes in", differing, 0)
	end
end

-- ---------------------------------------------------------------------------------------------
-- Random schemas, random values, both routes
-- ---------------------------------------------------------------------------------------------

type Kind = {
	label: string,
	schema: any,
	make: () -> any,
}

local function oneOf<T>(list: { T }): T
	return list[math.random(1, #list)]
end

local function maybe(make: () -> any): () -> any
	return function(): any
		return if math.random() < 0.5 then make() else nil
	end
end

local function u8(): number
	return math.random(0, 255)
end

local function colour(): string
	return oneOf(COLOURS)
end

local SWITCH = t.enum({ on = true, off = true })
local FIVE = t.enum({ a = true, b = true, c = true, d = true, e = true })

--[[ Everything the flagged unroll takes, at every storage its branch chain names. ]]
local FUSABLE: { Kind } = {
	{ label = "u8", schema = t.u8, make = u8 },
	{
		label = "u16(1000,1255)",
		schema = t.u16(1000, 1255),
		make = function(): any
			return math.random(1000, 1255)
		end,
	},
	{
		label = "i16(-100,100)",
		schema = t.i16(-100, 100),
		make = function(): any
			return math.random(-100, 100)
		end,
	},
	{
		label = "u16",
		schema = t.u16,
		make = function(): any
			return math.random(0, 65535)
		end,
	},
	{
		label = "u32",
		schema = t.u32,
		make = function(): any
			return math.random(0, 65535) * 65536 + math.random(0, 65535)
		end,
	},
	{
		label = "f32",
		schema = t.f32,
		make = function(): any
			return math.random(-4000, 4000) * 0.25
		end,
	},
	{
		label = "f32(-pi,pi)",
		schema = t.f32(-math.pi, math.pi),
		make = function(): any
			return oneOf({ math.pi, -math.pi, 0, 1.5 })
		end,
	},
	{
		label = "f64",
		schema = t.f64,
		make = function(): any
			return math.random()
		end,
	},
	{
		label = "quantized",
		schema = t.quantized(-1, 1, 2 / 254),
		make = function(): any
			return -1 + math.random(0, 254) * (2 / 254)
		end,
	},
	{
		label = "boolean",
		schema = t.boolean,
		make = function(): any
			return math.random() < 0.5
		end,
	},
	{
		label = "enum2",
		schema = SWITCH,
		make = function(): any
			return oneOf({ "on", "off" })
		end,
	},
	{ label = "enum3", schema = COLOUR, make = colour },
	{
		label = "enum5",
		schema = FIVE,
		make = function(): any
			return oneOf({ "a", "b", "c", "d", "e" })
		end,
	},
	{
		label = "optional(u16)",
		schema = t.optional(t.u16),
		make = maybe(function(): any
			return math.random(0, 65535)
		end),
	},
	{
		label = "optional(f32)",
		schema = t.optional(t.f32),
		make = maybe(function(): any
			return math.random(-4000, 4000) * 0.25
		end),
	},
	{
		--[[ Never nil here: nil comes back as the default, which is `optional`'s contract and is
		     checked by name below rather than excused in the comparison. ]]
		label = "optional(u8,100)",
		schema = t.optional(t.u8, 100),
		make = function(): any
			return if math.random() < 0.5 then 100 else u8()
		end,
	},
	{
		label = "optional(boolean)",
		schema = t.optional(t.boolean),
		make = maybe(function(): any
			return math.random() < 0.5
		end),
	},
	{
		label = "optional(boolean,true)",
		schema = t.optional(t.boolean, true),
		make = function(): any
			return math.random() < 0.5
		end,
	},
	{ label = "optional(enum3)", schema = t.optional(COLOUR), make = maybe(colour) },
	{ label = "optional(enum3,green)", schema = t.optional(COLOUR, "green"), make = colour },
}

--[[ And what it leaves to the loop, mixed in now and then so the two are seen side by side in one
     payload — a struct the loop wrote next to one the unroll wrote, sharing a bitfield. ]]
local UNFUSABLE: { Kind } = {
	{
		label = "string",
		schema = t.string(0, 4),
		make = function(): any
			return string.rep("x", math.random(0, 4))
		end,
	},
	{
		label = "u53",
		schema = t.u53,
		make = function(): any
			return math.random(0, 2 ^ 20) * 2 ^ 20 + math.random(0, 2 ^ 20)
		end,
	},
	{
		label = "enum1",
		schema = t.enum({ only = true }),
		make = function(): any
			return "only"
		end,
	},
	{
		label = "optional(string)",
		schema = t.optional(t.string(0, 4)),
		make = maybe(function(): any
			return string.rep("y", math.random(0, 4))
		end),
	},
}

type Generated = {
	label: string,
	schema: any,
	make: () -> any,
}

--[[ Every arity the unroll has a block for, the last one twice, and two past it. ]]
local COUNTS = { 1, 2, 3, 4, 5, 6, FUSED_MAX - 1, FUSED_MAX, FUSED_MAX, FUSED_MAX + 1, FUSED_MAX + 2 }

local function randomStruct(): Generated
	local count = oneOf(COUNTS)
	local impure = math.random() < 0.12

	local fields: { [string]: any } = {}
	local kinds: { Kind } = {}
	local labels: { string } = {}

	for index = 1, count do
		--[[ The first field always carries something, so the struct can be repeated: an array
		     whose element costs no bytes and no bits is refused where it is declared (`Ir.lowerArray`). ]]
		local kind = if impure and index > 1 and math.random() < 0.3 then oneOf(UNFUSABLE) else oneOf(FUSABLE)

		kinds[index] = kind
		labels[index] = kind.label
		fields[named(index)] = kind.schema
	end

	return {
		label = `struct({table.concat(labels, ", ")})`,
		schema = t.struct(fields),
		make = function(): any
			local value: { [string]: any } = {}

			for index, kind in kinds do
				value[named(index)] = kind.make()
			end

			return value
		end,
	}
end

--[[
	Where the struct sits decides where its flags go, and that is the half of the flagged unroll with
	no counterpart in the numbers one:

	  root      the struct opens the payload's bitfield and writes it itself
	  counted   every element opens its own, in front of itself
	  exact     every position's flags fold into one field at the front, which past sixteen bits is
	            several integers — so some rows are the unroll's and the row across a boundary is not
	  nested    the flags belong to the struct outside, which is the loop's
	  optional  the same, and the whole struct may be absent
	  union     the flags fork: the branch's bits overlay the other branch's
	  map       an entry's value opens its own bitfield, like a counted element
]]
local function randomSchema(): Generated
	local inner = randomStruct()
	local context = math.random(1, 7)

	if context == 1 then
		return { label = `root {inner.label}`, schema = inner.schema, make = inner.make }
	elseif context == 2 then
		return {
			label = `counted {inner.label}`,
			schema = t.array(inner.schema, 0, 6),
			make = function(): any
				local list = {}

				for index = 1, math.random(0, 6) do
					list[index] = inner.make()
				end

				return list
			end,
		}
	elseif context == 3 then
		local length = oneOf({ 2, 5, 12 })

		return {
			label = `exact[{length}] {inner.label}`,
			schema = t.array(inner.schema, length),
			make = function(): any
				local list = {}

				for index = 1, length do
					list[index] = inner.make()
				end

				return list
			end,
		}
	elseif context == 4 then
		return {
			label = `nested {inner.label}`,
			schema = dynamic.struct({ a = t.boolean, inner = inner.schema, z = t.u8 }),
			make = function(): any
				return { a = math.random() < 0.5, inner = inner.make(), z = u8() }
			end,
		}
	elseif context == 5 then
		return {
			label = `optional {inner.label}`,
			schema = dynamic.struct({ n = t.u8, perhaps = dynamic.optional(inner.schema) }),
			make = function(): any
				return { n = u8(), perhaps = if math.random() < 0.7 then inner.make() else nil }
			end,
		}
	elseif context == 6 then
		return {
			label = `union {inner.label}`,
			schema = dynamic.struct({
				act = dynamic.union({ full = inner.schema, bare = t.u16 }),
				flag = t.boolean,
			}),
			make = function(): any
				local act = if math.random() < 0.7
					then { tag = "full", value = inner.make() }
					else { tag = "bare", value = math.random(0, 65535) }

				return { act = act, flag = math.random() < 0.5 }
			end,
		}
	end

	return {
		label = `map {inner.label}`,
		schema = t.map(t.u8, inner.schema),
		make = function(): any
			local entries: { [number]: any } = {}

			for _ = 1, math.random(0, 4) do
				entries[u8()] = inner.make()
			end

			return entries
		end,
	}
end

local SCHEMAS = 400
local VALUES = 25

--[[ Kept for the hostile half below, which mutates honest packets of these same schemas. ]]
type Sample = { label: string, pair: Pair, packets: { buffer } }
local samples: { Sample } = {}

do
	local seen: { [string]: number } = { numbers = 0, flagged = 0, loop = 0 }
	local arities: { [number]: boolean } = {}
	local compared = 0

	local differing = 0
	local misread = 0
	local lost = 0
	local first: string? = nil

	local function note(message: string)
		first = first or message
	end

	for _ = 1, SCHEMAS do
		local generated = randomSchema()
		local pair = both(generated.schema)

		local structs: { Ir.Node } = {}
		structsOf(pair.layout.root, structs)

		for _, node in structs do
			local path = Serdes.pathOf(node)
			seen[path] += 1

			if path == "flagged" then
				arities[#(node.fields :: { Ir.Field })] = true
			end
		end

		local sample: Sample = { label = generated.label, pair = pair, packets = {} }

		for _ = 1, VALUES do
			local value = generated.make()
			local fused, fusedFailure = pack(pair.fused, value)
			local loop, loopFailure = pack(pair.loop, value)

			compared += 1

			if fused == nil or loop == nil then
				differing += 1
				note(
					`{generated.label}: an honest value was refused on the way out — `
						.. `{tostring(fusedFailure)} / {tostring(loopFailure)} — for {describe(value)}`
				)
				continue
			end

			if not sameBytes(fused, loop) then
				differing += 1
				note(
					`{generated.label}: {describe(value)} is [{hex(fused)}] unrolled and [{hex(loop)}] per field`
				)
				continue
			end

			local fromFused = unpack(pair.fused, fused)
			local fromLoop = unpack(pair.loop, fused)

			if
				not fromFused.returned
				or not fromLoop.returned
				or fromFused.failure ~= nil
				or fromLoop.failure ~= nil
				or not same(fromFused.value, fromLoop.value)
			then
				misread += 1
				note(
					`{generated.label}: [{hex(fused)}] read as {describe(fromFused.value)} `
						.. `({tostring(fromFused.failure)}) unrolled and {describe(fromLoop.value)} `
						.. `({tostring(fromLoop.failure)}) per field`
				)
				continue
			end

			if not close(value, fromFused.value) then
				lost += 1
				note(`{generated.label}: {describe(value)} came back as {describe(fromFused.value)}`)
			end

			if #sample.packets < 4 then
				table.insert(sample.packets, fused)
			end
		end

		table.insert(samples, sample)
	end

	if first then
		fail(`seed {SEED}: {first}`)
	end

	equals(`{compared} random values: the two routes wrote different bytes for`, differing, 0)
	equals("and read different values back from", misread, 0)
	equals("and the value that went in is not the one that came out for", lost, 0)

	--[[ The comparison is only worth what it covered. Hundreds of each, not a handful, and the
	     flagged unroll at every arity it has a block for. ]]
	check(`the flagged unroll was exercised (structs on it: {seen.flagged})`, seen.flagged >= 400)
	check(`and the numbers one (structs on it: {seen.numbers})`, seen.numbers >= 5)
	check(`and the loop beside them (structs on it: {seen.loop})`, seen.loop >= 100)

	for arity = 1, FUSED_MAX do
		check(`a flagged struct of {arity} field(s) was among them`, arities[arity] == true)
	end
end

do
	--[[ The one place a round trip is *meant* to change the value: nil on a defaulted optional
	     comes back as the default, on both routes, and costs no bytes on either. ]]
	local pair =
		both(t.struct({ a = t.u8, speed = t.optional(t.u8, 16), mode = t.optional(COLOUR, "green") }))
	local fused = pack(pair.fused, { a = 1 })
	local loop = pack(pair.loop, { a = 1 })

	check(
		"nil on a defaulted optional: the same bytes",
		fused ~= nil and loop ~= nil and sameBytes(fused, loop)
	)

	local back = unpack(pair.fused, fused :: buffer)

	check(
		`and it reads as the defaults: {describe(back.value)}`,
		back.failure == nil and back.value.speed == 16 and back.value.mode == "green"
	)
end

-- ---------------------------------------------------------------------------------------------
-- What the writer refuses, in every slot
-- ---------------------------------------------------------------------------------------------

suite.failing()

--[[
	A struct of `FUSED_MAX` fields with the field under test in slot `slot` and a `u8` in every
	other. Slot by slot, because the unroll writes each field's checks out separately.
]]
local function slotted(slot: number, schema: any): Pair
	local fields: { [string]: any } = {}

	for index = 1, FUSED_MAX do
		fields[named(index)] = if index == slot then schema else t.u8
	end

	return both(t.struct(fields))
end

local function slottedValue(slot: number, value: any): any
	local row: { [string]: any } = {}

	for index = 1, FUSED_MAX do
		row[named(index)] = index
	end

	row[named(slot)] = value
	return row
end

do
	--[[
		The value is refused, in the words the per-field writer uses for it. `Serdes.check` is the
		encoder run into a parked buffer, so it is the writer's own verdict with the script position
		taken off — and the message is the product here: a schema-driven encoder is worth having
		because it says which field and why, whichever route refused.
	]]
	local function refused(name: string, schema: any, value: any, needle: string)
		local problems: { string } = {}

		for slot = 1, FUSED_MAX do
			local pair = slotted(slot, schema)

			if Serdes.pathOf(pair.layout.root) ~= "flagged" then
				table.insert(problems, `slot {slot}: not on the flagged route`)
			end

			local row = slottedValue(slot, value)
			local fused = pair.fused.check(row)
			local loop = pair.loop.check(row)

			if fused == nil then
				table.insert(problems, `slot {slot}: the unrolled writer accepted it`)
			elseif fused ~= loop then
				table.insert(problems, `slot {slot}: "{fused}" unrolled, "{tostring(loop)}" per field`)
			elseif string.find(fused, needle, 1, true) == nil then
				table.insert(problems, `slot {slot}: "{fused}" does not say "{needle}"`)
			end
		end

		check(
			`{name}: {problems[1] or "refused in all eight slots, in the per-field writer's words"}`,
			#problems == 0
		)
	end

	--[[ A boolean is a boolean. `if value then` is truthiness, and it put `true` on the wire for
	     `0` and for `"false"` until `PLAN-M3` phase 9. ]]
	refused("a boolean given a number", t.boolean, 0, "a boolean field was given number")
	refused("a boolean given a string", t.boolean, "false", "a boolean field was given string")
	refused("a boolean left out", t.boolean, nil, "is missing")

	refused(
		"an enum given a name it does not have",
		COLOUR,
		"purple",
		'"purple" is not a variant of this enum'
	)
	refused("an enum given a number", COLOUR, 2, '"2" is not a variant of this enum')
	refused("an enum given a boolean", COLOUR, true, '"true" is not a variant of this enum')
	refused("an enum left out", COLOUR, nil, "is missing")

	--[[ A present optional is its inner type, and is held to it. ]]
	refused(
		"an optional number over its range",
		t.optional(t.u16),
		70000,
		"outside the declared range 0..65535"
	)
	refused("an optional number that is NaN", t.optional(t.u16), 0 / 0, "outside the declared range")
	refused("an optional integer with a fraction", t.optional(t.u16), 1.5, "not a whole number")
	refused(
		"an optional with a default, over its range",
		t.optional(t.u8, 100),
		300,
		"outside the declared range 0..255"
	)
	refused(
		"an optional boolean given a string",
		t.optional(t.boolean),
		"yes",
		"a boolean field was given string"
	)
	refused(
		"an optional enum given a name it does not have",
		t.optional(COLOUR),
		"purple",
		"is not a variant"
	)

	--[[ And a plain number in a struct the flagged pair took, because its checks are a second copy
	     of the numbers pair's. Every struct here has a boolean in slot 8 or slot 1 to put it there. ]]
	local function numberRefused(name: string, schema: any, value: any, needle: string)
		local problems: { string } = {}

		for slot = 1, FUSED_MAX do
			local fields: { [string]: any } = {}
			local row: { [string]: any } = {}
			local flag = if slot == FUSED_MAX then 1 else FUSED_MAX

			for index = 1, FUSED_MAX do
				fields[named(index)] = if index == slot
					then schema
					elseif index == flag then t.boolean
					else t.u8
				row[named(index)] = if index == slot then value elseif index == flag then true else index
			end

			local pair = both(t.struct(fields))

			if Serdes.pathOf(pair.layout.root) ~= "flagged" then
				table.insert(problems, `slot {slot}: not on the flagged route`)
			end

			local fused = pair.fused.check(row)
			local loop = pair.loop.check(row)

			if fused == nil then
				table.insert(problems, `slot {slot}: the unrolled writer accepted it`)
			elseif fused ~= loop then
				table.insert(problems, `slot {slot}: "{fused}" unrolled, "{tostring(loop)}" per field`)
			elseif string.find(fused, needle, 1, true) == nil then
				table.insert(problems, `slot {slot}: "{fused}" does not say "{needle}"`)
			end
		end

		check(
			`{name}: {problems[1] or "refused in all eight slots, in the per-field writer's words"}`,
			#problems == 0
		)
	end

	numberRefused("a number over its range", t.u8, 256, "outside the declared range 0..255")
	numberRefused("a number under its declared minimum", t.i16(-100, 100), -101, "outside the declared range")
	numberRefused("NaN in an integer field", t.u8, 0 / 0, "outside the declared range")
	numberRefused("NaN in a float field", t.f32(-1, 1), 0 / 0, "outside the declared range")
	numberRefused("an infinity in a float field", t.f32, math.huge, "outside the declared range")
	numberRefused("a fraction in an integer field", t.u16, 1.5, "not a whole number")
	numberRefused("a fraction in a narrowed integer field", t.i16(-100, 100), -0.4, "not a whole number")
	numberRefused(
		"a quantised value past its range",
		t.quantized(-1, 1, 2 / 254),
		1.5,
		"outside the declared range"
	)
	numberRefused("a number left out", t.u8, nil, "is missing")
end

do
	--[[ A refusal half way through a struct has already claimed its bytes, and for a struct that
	     owns its bitfield has not yet written it. The caller rewinds (`Serdes.build`), and what
	     must be true afterwards is that the next payload is not built on the wreck. ]]
	local pair = both(t.array(t.struct({ hp = t.u8, target = t.optional(t.u16), alive = t.boolean }), 0, 4))
	local honest = { { hp = 1, target = 7, alive = true }, { hp = 2, alive = false } }
	local expected = pack(pair.loop, honest)

	local _, failure = pack(pair.fused, { { hp = 1, alive = true }, { hp = 2, alive = "no" } })
	check(`a bad second row is refused: {tostring(failure)}`, failure ~= nil)

	local after = pack(pair.fused, honest)
	check(
		"and the payload after it is the bytes it always was",
		after ~= nil and expected ~= nil and sameBytes(after, expected)
	)
end

-- ---------------------------------------------------------------------------------------------
-- What the reader refuses, in every slot
-- ---------------------------------------------------------------------------------------------

--[[
	Bytes a peer chose. For each case: the unrolled reader returns rather than raises (G4), refuses
	what the per-field reader refuses for the reason it gives, hands nothing up, and — the control —
	accepts the honest packet the hostile one was made from. All eight slots, one assertion a case.
]]
local function hostile(
	name: string,
	schema: any,
	honestValue: any,
	spoil: (bytes: buffer, slot: number) -> buffer,
	reason: string
)
	local problems: { string } = {}

	for slot = 1, FUSED_MAX do
		local pair = slotted(slot, schema)

		if Serdes.pathOf(pair.layout.root) ~= "flagged" then
			table.insert(problems, `slot {slot}: not on the flagged route`)
		end

		local honest = pack(pair.loop, slottedValue(slot, honestValue))

		if honest == nil then
			table.insert(problems, `slot {slot}: the honest value was refused on the way out`)
			continue
		end

		local control = unpack(pair.fused, honest)

		if not control.returned or control.failure ~= nil then
			table.insert(problems, `slot {slot}: the honest packet was refused: {tostring(control.failure)}`)
		end

		local spoiled = spoil(honest, slot)
		local fused = unpack(pair.fused, spoiled)
		local loop = unpack(pair.loop, spoiled)

		if not fused.returned then
			table.insert(problems, `slot {slot}: the unrolled reader raised: {tostring(fused.failure)}`)
		elseif fused.failure == nil then
			table.insert(problems, `slot {slot}: the unrolled reader accepted [{hex(spoiled)}]`)
		elseif fused.failure ~= reason then
			table.insert(problems, `slot {slot}: refused as "{fused.failure}", expected "{reason}"`)
		elseif fused.value ~= nil then
			table.insert(problems, `slot {slot}: a refused read handed up a value`)
		elseif loop.failure == nil then
			table.insert(
				problems,
				`slot {slot}: the per-field reader accepts [{hex(spoiled)}], so this is not a refusal`
			)
		end
	end

	check(`{name}: {problems[1] or `refused as "{reason}" in all eight slots`}`, #problems == 0)
end

--[[ The slotted struct is one flag byte when the field under test has flags, then the bytes of the
     fields in order: seven `u8` and whatever the slot holds. So the slot's bytes start here. ]]
local function slotOffset(slot: number, flagBytes: number): number
	return flagBytes + (slot - 1)
end

local function with(bytes: buffer, edit: (copy: buffer) -> ()): buffer
	local copy = buffer.create(buffer.len(bytes))
	buffer.copy(copy, 0, bytes, 0, buffer.len(bytes))
	edit(copy)
	return copy
end

local function cut(bytes: buffer, length: number): buffer
	local copy = buffer.create(length)
	buffer.copy(copy, 0, bytes, 0, length)
	return copy
end

do
	--[[ The slot is an optional that is present, which is what puts the struct on the flagged route
	     and runs the same number arm a plain field would: one flag byte, then the fields. ]]

	--[[ A span of ten is carried in a byte that holds 255. ]]
	hostile(
		"a number past its declared maximum",
		t.optional(t.u8(10, 20)),
		15,
		function(bytes: buffer, slot: number): buffer
			return with(bytes, function(copy: buffer)
				buffer.writeu8(copy, slotOffset(slot, 1), 250)
			end)
		end,
		"number out of range"
	)

	--[[ NaN fails a range comparison in both directions, which is why the check is written as
	     `not (v >= lo and v <= hi)` and not as its De Morgan twin. ]]
	hostile(
		"NaN in a ranged float",
		t.optional(t.f32(-1, 1)),
		0.5,
		function(bytes: buffer, slot: number): buffer
			return with(bytes, function(copy: buffer)
				buffer.writef32(copy, slotOffset(slot, 1), 0 / 0)
			end)
		end,
		"number out of range"
	)

	hostile("NaN in a bare float", t.optional(t.f32), 0.5, function(bytes: buffer, slot: number): buffer
		return with(bytes, function(copy: buffer)
			buffer.writef32(copy, slotOffset(slot, 1), 0 / 0)
		end)
	end, "number out of range")

	hostile(
		"an infinity in a bare double",
		t.optional(t.f64),
		0.5,
		function(bytes: buffer, slot: number): buffer
			return with(bytes, function(copy: buffer)
				buffer.writef64(copy, slotOffset(slot, 1), math.huge)
			end)
		end,
		"number out of range"
	)

	hostile(
		"a float one step past its range",
		t.optional(t.f32(-1, 1)),
		0.5,
		function(bytes: buffer, slot: number): buffer
			return with(bytes, function(copy: buffer)
				buffer.writef32(copy, slotOffset(slot, 1), 1.0000001192092896)
			end)
		end,
		"number out of range"
	)

	--[[ 255 levels are 0..254, and the byte holds 255. ]]
	hostile(
		"a quantised count past its last level",
		t.optional(t.quantized(-1, 1, 2 / 254)),
		0,
		function(bytes: buffer, slot: number): buffer
			return with(bytes, function(copy: buffer)
				buffer.writeu8(copy, slotOffset(slot, 1), 255)
			end)
		end,
		"number out of range"
	)

	--[[ Three variants are two bits, and a peer can put 3 in them. The tag is the low two bits of
	     the flag byte: the enum is the struct's only flagged field. ]]
	hostile("an enum tag naming no variant", COLOUR, "green", function(bytes: buffer, _slot: number): buffer
		return with(bytes, function(copy: buffer)
			buffer.writeu8(copy, 0, 3)
		end)
	end, "unknown enum variant")

	--[[ Presence is bit 0 and the tag the two above it. ]]
	hostile(
		"the same inside an optional that is present",
		t.optional(COLOUR),
		"green",
		function(bytes: buffer, _slot: number): buffer
			return with(bytes, function(copy: buffer)
				buffer.writeu8(copy, 0, 1 + 3 * 2)
			end)
		end,
		"unknown enum variant"
	)

	--[[ The presence bit says two more bytes follow, and they do not. This is the read the second
	     span exists for: without it the offsets run past the buffer and `buffer.readu16` raises. ]]
	hostile(
		"an optional whose bit is set and whose bytes are not there",
		t.optional(t.u16),
		nil,
		function(bytes: buffer, _slot: number): buffer
			return with(bytes, function(copy: buffer)
				buffer.writeu8(copy, 0, 1)
			end)
		end,
		"truncated"
	)

	hostile(
		"an optional present and cut one byte short",
		t.optional(t.u16),
		500,
		function(bytes: buffer, _slot: number): buffer
			return cut(bytes, buffer.len(bytes) - 1)
		end,
		"truncated"
	)

	hostile("a struct cut to its flag byte", t.boolean, true, function(bytes: buffer, _slot: number): buffer
		return cut(bytes, 1)
	end, "truncated")

	hostile(
		"a struct cut to nothing, bitfield and all",
		t.boolean,
		true,
		function(_bytes: buffer, _slot: number): buffer
			return buffer.create(0)
		end,
		"truncated"
	)
end

do
	--[[ The same refusals where the bitfield is **not** the struct's own: an exact-length array
	     folds its rows' flags into one field, so the reader takes its bits from the scope outside
	     rather than from its own first byte. Row two's enum is bits 4 and 5 of that field. ]]
	local pair = both(t.array(t.struct({ hp = t.u8, alive = t.boolean, state = COLOUR }), 2))

	equals(
		"two rows on the flagged route",
		routes(t.array(t.struct({ hp = t.u8, alive = t.boolean, state = COLOUR }), 2)).flagged,
		2
	)

	local honest = pack(
		pair.loop,
		{ { hp = 1, alive = true, state = "red" }, { hp = 2, alive = false, state = "blue" } }
	)
	local spoiled = with(honest :: buffer, function(copy: buffer)
		buffer.writeu8(copy, 0, bit32.bor(buffer.readu8(copy, 0), 0x30))
	end)

	local fused = unpack(pair.fused, spoiled)
	local loop = unpack(pair.loop, spoiled)

	check(
		`a tag in a shared bitfield naming no variant: {tostring(fused.failure)}`,
		fused.returned and fused.failure == "unknown enum variant"
	)
	equals("and the per-field reader says the same", loop.failure, fused.failure)
	equals("with nothing handed up", fused.value, nil)

	--[[ G5: the payload behind a refused one still arrives. The rejection is per payload. ]]
	local after = unpack(pair.fused, honest :: buffer)
	check(
		"while the honest packet behind it still reads",
		after.failure == nil and after.value[2].state == "blue"
	)
end

do
	--[[
		The same refusal through a bitfield the struct owns as a `u16` and as a `u32`, where the tag
		under test sits in the high bytes for the later slots — a reader that took the field for a
		narrower integer would never see it. Nine variants are four bits, so seven of the sixteen
		tags name nothing, and every field is one: two fields a byte.
	]]
	local NINE = t.enum({
		a = true,
		b = true,
		c = true,
		d = true,
		e = true,
		f = true,
		g = true,
		h = true,
		i = true,
	})

	for _, count in { 4, 8 } do
		local fields: { [string]: any } = {}
		local first: { [string]: any } = {}

		for index = 1, count do
			fields[named(index)] = NINE
			first[named(index)] = "a"
		end

		local pair = both(t.struct(fields))
		local honest = pack(pair.loop, first) :: buffer
		local width = count // 2

		local problems: { string } = {}

		if Serdes.pathOf(pair.layout.root) ~= "flagged" or buffer.len(honest) ~= width then
			table.insert(problems, "not a flagged struct that is all bitfield")
		end

		for slot = 1, count do
			local spoiled = with(honest, function(copy: buffer)
				buffer.writeu8(copy, (slot - 1) // 2, bit32.lshift(15, ((slot - 1) % 2) * 4))
			end)

			local fused = unpack(pair.fused, spoiled)
			local loop = unpack(pair.loop, spoiled)

			if not fused.returned then
				table.insert(problems, `slot {slot}: raised {tostring(fused.failure)}`)
			elseif fused.failure ~= "unknown enum variant" or loop.failure ~= fused.failure then
				table.insert(
					problems,
					`slot {slot}: unrolled {tostring(fused.failure)}, per field {tostring(loop.failure)}`
				)
			elseif fused.value ~= nil then
				table.insert(problems, `slot {slot}: a refused read handed up a value`)
			end
		end

		check(
			`a tag naming no variant in a {width}-byte bitfield: {problems[1] or `refused in all {count} slots`}`,
			#problems == 0
		)

		--[[ And cut inside the bitfield itself, which is the first thing the reader touches. ]]
		local short: { string } = {}

		for length = 0, width - 1 do
			local fused = unpack(pair.fused, cut(honest, length))

			if not fused.returned or fused.failure ~= "truncated" or fused.value ~= nil then
				table.insert(short, `{length} of {width}: {tostring(fused.failure)}`)
			end
		end

		check(`a {width}-byte bitfield cut short: {short[1] or "refused at every length"}`, #short == 0)
	end
end

do
	--[[ A hostile packet that sets every presence bit and sends nothing else. Eight optional `u32`
	     claim thirty-two bytes; every length short of that is refused and none of them is read
	     past — a raise here is `buffer.readu32` out of bounds, on the receive path. ]]
	local fields: { [string]: any } = {}

	for index = 1, FUSED_MAX do
		fields[named(index)] = t.optional(t.u32)
	end

	local pair = both(t.struct(fields))
	equals("eight optional numbers are on the flagged route", Serdes.pathOf(pair.layout.root), "flagged")

	local problems: { string } = {}

	for length = 0, 32 do
		local packet = buffer.create(1 + length)
		buffer.writeu8(packet, 0, 0xFF)

		local fused = unpack(pair.fused, packet)
		local loop = unpack(pair.loop, packet)

		if not fused.returned then
			table.insert(problems, `{length} bytes: raised {tostring(fused.failure)}`)
		elseif (fused.failure == nil) ~= (length == 32) then
			table.insert(problems, `{length} bytes: {if fused.failure then "refused" else "accepted"}`)
		elseif (fused.failure == nil) ~= (loop.failure == nil) then
			table.insert(problems, `{length} bytes: the two readers disagree`)
		end
	end

	check(
		`every presence bit set over too few bytes: {problems[1] or "refused at all 32 short lengths"}`,
		#problems == 0
	)

	--[[ And the honest reading of the same idea: no bit set, no bytes, eight absent fields. ]]
	local empty = unpack(pair.fused, buffer.create(1))
	check("no bit set and no bytes is eight absent fields", empty.failure == nil and next(empty.value) == nil)
end

do
	--[[ A whole number carried in an `f64` is the one integer the *reader* has to check for
	     wholeness, and the unroll does not — so such a struct must not be on it. If `rowsOf` ever
	     took one, a peer's 1.5 would arrive on a field a game reads as an id. ]]
	local pair = both(t.struct({ id = t.u53, alive = t.boolean }))

	equals("a wide whole number keeps the struct off the unroll", Serdes.pathOf(pair.layout.root), "loop")

	local honest = pack(pair.loop, { id = 2 ^ 40, alive = true })
	local spoiled = with(honest :: buffer, function(copy: buffer)
		buffer.writef64(copy, 1, 1.5)
	end)

	local fused = unpack(pair.fused, spoiled)
	check(
		`so a fraction on the wire is still refused: {tostring(fused.failure)}`,
		fused.returned and fused.failure ~= nil
	)
end

do
	--[[
		Every prefix of an honest packet. A cut can land inside the bitfield, inside a number, or
		between an optional's bit and its bytes, and the claim is the same for all of them: refused,
		not raised, and by both readers.
	]]
	local problems: { string } = {}
	local prefixes = 0

	for _, sample in samples do
		local layout = sample.pair.layout

		--[[ A static payload has one length and the transport frames it by that; a prefix of one is
		     still a prefix a peer can send inside a batch that ends early. ]]
		for _, packet in sample.packets do
			for length = 0, buffer.len(packet) - 1 do
				local prefix = cut(packet, length)
				local fused = unpack(sample.pair.fused, prefix)
				local loop = unpack(sample.pair.loop, prefix)

				prefixes += 1

				if not fused.returned then
					table.insert(problems, `{sample.label} cut to {length}: raised {tostring(fused.failure)}`)
				elseif (fused.failure == nil) ~= (loop.failure == nil) then
					table.insert(
						problems,
						`{sample.label} cut to {length} of {buffer.len(packet)}: unrolled `
							.. `{tostring(fused.failure)}, per field {tostring(loop.failure)}`
					)
				elseif layout.fixedSize and fused.failure == nil then
					table.insert(problems, `{sample.label}: a static payload cut to {length} was accepted`)
				end
			end
		end
	end

	check(
		`seed {SEED}, {prefixes} prefixes of honest packets: {problems[1] or "the two readers agree on every one"}`,
		#problems == 0
	)
	check("and that was not a handful", prefixes > 5000)
end

do
	--[[
		The differential fuzz. Honest packets of the random schemas above with a few bits turned
		over, each read by both readers, and three things asked of every one:

		  * the unrolled reader returns (G4);
		  * the two agree on whether it is refused, and on the value when it is not;
		  * the reason is the same — or the unrolled one says `truncated`, which is the one
		    documented difference: it bounds a struct before reading any of it, so a packet both cut
		    short and carrying a bad value is reported as short.
	]]
	local raised: { string } = {}
	local verdicts: { string } = {}
	local values: { string } = {}
	local reasons: { string } = {}

	local mutated = 0
	local refusedCount = 0

	for _, sample in samples do
		for _, packet in sample.packets do
			local length = buffer.len(packet)

			if length == 0 then
				continue
			end

			for _ = 1, 6 do
				local spoiled = with(packet, function(copy: buffer)
					for _ = 1, math.random(1, 3) do
						local offset = math.random(0, length - 1)
						local roll = math.random()

						if roll < 0.6 then
							buffer.writeu8(
								copy,
								offset,
								bit32.bxor(buffer.readu8(copy, offset), bit32.lshift(1, math.random(0, 7)))
							)
						elseif roll < 0.8 then
							buffer.writeu8(copy, offset, 0xFF)
						else
							buffer.writeu8(copy, offset, math.random(0, 255))
						end
					end
				end)

				local fused = unpack(sample.pair.fused, spoiled)
				local loop = unpack(sample.pair.loop, spoiled)

				mutated += 1

				if not fused.returned then
					table.insert(raised, `{sample.label} [{hex(spoiled)}]: {tostring(fused.failure)}`)
				elseif (fused.failure == nil) ~= (loop.failure == nil) then
					table.insert(
						verdicts,
						`{sample.label} [{hex(spoiled)}]: unrolled {tostring(fused.failure)}, per field {tostring(
							loop.failure
						)}`
					)
				elseif fused.failure == nil then
					if not same(fused.value, loop.value) then
						table.insert(
							values,
							`{sample.label} [{hex(spoiled)}]: {describe(fused.value)} unrolled, {describe(
								loop.value
							)} per field`
						)
					end
				else
					refusedCount += 1

					if fused.failure ~= loop.failure and fused.failure ~= "truncated" then
						table.insert(
							reasons,
							`{sample.label} [{hex(spoiled)}]: "{fused.failure}" unrolled, "{tostring(
								loop.failure
							)}" per field`
						)
					end
				end
			end
		end
	end

	check(
		`seed {SEED}, {mutated} mutated packets: {raised[1] or "the unrolled reader never raised"}`,
		#raised == 0
	)
	check(`the two readers agree on which are refused: {verdicts[1] or "all of them"}`, #verdicts == 0)
	check(`and on the value of the ones that are not: {values[1] or "all of them"}`, #values == 0)
	check(`and on the reason, but for a cut reported first: {reasons[1] or "all of them"}`, #reasons == 0)

	--[[ A fuzz that refused nothing, or everything, tested one path. ]]
	check(
		`both outcomes were seen ({refusedCount} refused of {mutated})`,
		refusedCount > mutated * 0.05 and refusedCount < mutated * 0.95
	)
end

do
	--[[ Bits of an owned bitfield that no field was assigned. `scopedReader` does not look at them
	     and neither may the unroll, or two builds of one schema disagree about an honest packet from
	     a peer that happened to leave them set. Hostile in origin, accepted by design — and the
	     same on both routes, which is the part that is asserted. ]]
	local pair = both(t.struct({ hp = t.u8, alive = t.boolean }))
	local packet = buffer.create(2)

	buffer.writeu8(packet, 0, 0xFE)
	buffer.writeu8(packet, 1, 9)

	local fused = unpack(pair.fused, packet)
	local loop = unpack(pair.loop, packet)

	check(
		"unassigned bits in a struct's own bitfield are ignored by both readers alike",
		fused.returned and fused.failure == loop.failure and same(fused.value, loop.value)
	)
	check("and the assigned one is still read", fused.value ~= nil and fused.value.alive == false)
end

-- ---------------------------------------------------------------------------------------------
-- Buffer.release
-- ---------------------------------------------------------------------------------------------

do
	--[[ The primitive an optional number rests on: the tail of the last claim, given back. ]]
	Buffer.load(nil)

	local before = Buffer.used()
	Buffer.claim(5)
	Buffer.release(2)

	suite.passing()
	equals("a claim of five with two released is three bytes", Buffer.used() - before, 3)
	suite.failing()

	--[[ Inside a block a release leaves the block short, and `closeBlock` has to say so: a block is
	     a payload whose size never varies, so a writer releasing inside one disagrees with the
	     layout about what it writes, and a short block reads back wrong without failing. ]]
	Buffer.load(nil)
	Buffer.openBlock(4)
	Buffer.claim(4)
	Buffer.release(1)

	local closed, failure = pcall(Buffer.closeBlock)

	check(
		`a release inside a block is caught when the block closes: {tostring(failure)}`,
		not closed and string.find(tostring(failure), "short by 1", 1, true) ~= nil
	)

	Buffer.load(nil)
end

suite.finish()

return true
