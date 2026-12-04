--!strict
--!optimize 2

--[[
	What a struct costs to write and read on each of the two routes `Serdes` has for one, without
	Studio.

		lune run bench/fused

	Issue #9: `Serdes.fusedStructWriter` took a struct only when every field was a fixed-size number,
	so one `t.boolean`, `t.enum` or `t.optional` sent the whole struct down the per-field closure
	path — and an entity row with a few numbers, an alive flag and a state enum is the most ordinary
	shape of game state there is. This file prices the two shapes the issue names, `move` and
	`snapshot`, two more that the extension has to answer for, and a control it must not move.

	Every shape is built twice from one layout: once the way a channel builds it, and once with the
	fusing switched off (`Serdes.build`'s second argument), which is the per-field closure path
	exactly as it was before the extension existed — so for a shape that was not fused before, the
	second column **is** its BEFORE, measured in the same pass on the same VM.

	`move` was fused before, by a writer this change did not edit, so it gets a third build: the
	same struct sent through the *flagged* pair instead. That is the price of folding the two
	unrolls into one, and the reason there are two.

	Three things here are asserted, and they are the reason `scripts/check.ps1` runs this file: which
	route each shape takes, that the two routes produce the same bytes and read the same values back,
	and that an encode on either allocates nothing. None of them is a timing. The nanoseconds are
	printed and never asserted, because a clock on this machine moves more between two runs than some
	of the differences below (`CLAUDE.md` §9).

	Reading the timings:

	  * the two columns of a row are timed **in the same pass**, alternating, so a busy window lands on
	    both — the method and the reason are `bench/residue.luau`'s `race`;
	  * the statistic is the **fastest** pass, because the work is deterministic and noise only adds;
	    the median and the slowest are printed beside it so that can be checked rather than taken;
	  * `control` is a shape whose code this change did not touch on either route. What it does
	    between two runs of this file is how far a number can move with nothing changed.

	:::caution
	This runs under lune, so the nanoseconds are not Studio's. What transfers is the ratio between
	two columns of one row. `bench/RESULTS.md` records the original fused writer at 1.9x under lune
	and 1.31x in Studio for the same code, and nothing below has been measured in Studio.
	:::
]]

local Buffer = require("../src/codec/Buffer")
local Ir = require("../src/codec/Ir")
local Serdes = require("../src/codec/Serdes")
local t = require("../src/types")

--[[
	What this file printed on `9351c61`, the tree before the extension — the same script, copied into
	that tree's `bench/`, which is what makes these numbers rather than memories (`CLAUDE.md` §5). That
	tree has no switch and no `Serdes.pathOf`, so both columns there are the one route it had and the
	file says so instead of asserting; the fastest pass of the first column is what is kept here,
	in nanoseconds a packet.

	To reproduce: `git worktree add ../before 9351c61`, copy this file into that tree's `bench/`, run
	it there.

	And what it printed on the tree with the extension, minutes later on the same machine — fastest
	pass, then the median and the slowest, 200 passes each:

	  | shape | encode, unrolled | per field | | decode, unrolled | per field | |
	  |---|---|---|---|---|---|---|
	  | `move` | 170 [174–349] | 261 | 1.53x | 295 [321–535] | 375 | 1.27x |
	  | `snapshot` | 3,373 [3,482–6,880] | 6,743 | 2.00x | 4,453 [6,647–9,611] | 7,227 | 1.62x |
	  | `snapshot, exact` | 3,700 [3,788–7,296] | 5,256 | 1.42x | 4,302 [5,931–169,358] | 6,286 | 1.46x |
	  | `sparse` | 2,475 [2,591–6,008] | 4,981 | 2.01x | 3,803 [4,488–7,848] | 5,298 | 1.39x |
	  | `control` | 7,530 [7,652–11,810] | 7,533 | 1.00x | 7,645 [8,147–9,870] | 7,679 | 1.00x |

	Three things to read off it before quoting any of it:

	  * **`control` moved +1.3% and -0.2%** between the two trees (7,434 → 7,530 and 7,657 → 7,645)
	    with no code of its own changed, and in five runs of each tree it stayed inside 5%. A
	    difference smaller than that is not a finding.
	  * **`move` did not move**: 169 → 170 to encode and 292 → 295 to decode. It was already unrolled
	    and its writer was not edited, so this is the second control, and the one that says the
	    extension cost the structs that were already fast nothing.
	  * **a decode's median sits well above its fastest pass** — 6,647 against 4,453 on `snapshot` —
	    because a decode allocates the tables it hands back and the collector's share lands on some
	    passes and not others. The ratio by median is 1.41x where the ratio by fastest is 1.62x;
	    both are printed, and the honest summary of the decode is "about one and a half".

	`snapshot` is the shape the issue measured at 7.1 to 7.4 us and estimated at "roughly 3x". It is
	**2.0x**. The estimate came from what a hand-specialised writer reached, and a closure cannot
	reach that: every field here still reads its name, its bounds and its storage out of upvalues,
	where generated source has them as constants (`RESEARCH §3.11-GG`).

	And the price of having one unroll instead of two, which is why there are two: `move` sent
	through the flagged pair costs **1.18x** to encode (199 against 169) and **1.07x** to decode
	(314 against 294). Across five runs the encode figure was 1.15x to 1.18x.
]]
local BEFORE: { [string]: { encode: number, decode: number } } = {
	["move"] = { encode = 169, decode = 292 },
	["snapshot"] = { encode = 6657, decode = 7274 },
	["snapshot, exact"] = { encode = 5145, decode = 6751 },
	["sparse"] = { encode = 5029, decode = 5372 },
	["control"] = { encode = 7434, decode = 7657 },
}

local REPEATS = 200
local WARMUP = 3

-- ---------------------------------------------------------------------------------------------
-- The shapes
-- ---------------------------------------------------------------------------------------------

type Shape = {
	name: string,
	what: string,
	schema: any,
	value: any,
	--[[ How many packets one timed pass writes or reads, chosen so a pass is a few milliseconds
	     whatever the shape costs. ]]
	packets: number,
	--[[ The route every struct in the payload must take, as `Serdes.pathOf` names it. ]]
	expect: { [string]: number },
}

local ROWS = 16

local function rows(make: (index: number) -> any): { any }
	local list: { any } = table.create(ROWS)

	for index = 1, ROWS do
		list[index] = make(index)
	end

	return list
end

local STATES = { "fall", "idle", "jump", "run" }

local function entity(index: number): any
	return {
		id = index * 911,
		x = index * 1.5,
		y = index * -0.25,
		z = index * 3.75,
		hp = (index * 37) % 256,
		alive = index % 3 ~= 0,
		state = STATES[index % 4 + 1],
	}
end

local Entity = {
	id = t.u16,
	x = t.f32,
	y = t.f32,
	z = t.f32,
	hp = t.u8,
	alive = t.boolean,
	state = t.enum({ idle = true, run = true, jump = true, fall = true }),
}

local shapes: { Shape } = {
	{
		name = "move",
		what = "4 x f32 + u16, one struct",
		schema = t.struct({ x = t.f32, y = t.f32, z = t.f32, yaw = t.f32, seq = t.u16 }),
		value = { x = 12.5, y = 4.25, z = -310.75, yaw = 1.5, seq = 40000 },
		packets = 2000,
		expect = { numbers = 1 },
	},
	{
		name = "snapshot",
		what = `{ROWS} x \{ u16, f32, f32, f32, u8, boolean, enum \}, a counted array`,
		schema = t.array(t.struct(Entity), 0, 64),
		value = rows(entity),
		packets = 100,
		expect = { flagged = 1 },
	},
	{
		--[[ The same rows at an exact length, which is the statically sized spelling: every row's
		     flags fold into one 48-bit field at the front, as a `u32` and a `u16`. One row's enum tag
		     lands across the two, and that row is the one the extension leaves to the loop. ]]
		name = "snapshot, exact",
		what = `the same {ROWS} rows as t.array(row, {ROWS}), one bitfield for all of them`,
		schema = t.array(t.struct(Entity), ROWS),
		value = rows(entity),
		packets = 100,
		expect = { flagged = ROWS - 1, loop = 1 },
	},
	{
		name = "sparse",
		what = `{ROWS} x \{ u16, u8, optional u16, optional u8 = 100, boolean \}, half the optionals absent`,
		schema = t.array(
			t.struct({
				id = t.u16,
				hp = t.u8,
				target = t.optional(t.u16),
				armour = t.optional(t.u8, 100),
				alive = t.boolean,
			}),
			0,
			64
		),
		value = rows(function(index: number): any
			return {
				id = index * 911,
				hp = (index * 37) % 256,
				target = if index % 2 == 0 then index * 13 else nil,
				armour = if index % 4 < 2 then 100 else index,
				alive = index % 3 ~= 0,
			}
		end),
		packets = 100,
		expect = { flagged = 1 },
	},
	{
		--[[ Nine fields is past `Serdes.FUSED_MAX`, so both columns are the loop and neither is code
		     this change touched. ]]
		name = "control",
		what = `{ROWS} x nine u8 fields, past the unroll on both routes`,
		schema = t.array(
			t.struct({
				a = t.u8,
				b = t.u8,
				c = t.u8,
				d = t.u8,
				e = t.u8,
				f = t.u8,
				g = t.u8,
				h = t.u8,
				i = t.u8,
			}),
			0,
			64
		),
		value = rows(function(index: number): any
			return {
				a = index,
				b = index + 1,
				c = index + 2,
				d = index + 3,
				e = index + 4,
				f = index + 5,
				g = index + 6,
				h = index + 7,
				i = index + 8,
			}
		end),
		packets = 100,
		expect = { loop = 1 },
	},
}

-- ---------------------------------------------------------------------------------------------
-- The two routes
-- ---------------------------------------------------------------------------------------------

--[[ Reached through `any` so that this file runs on the tree before the switch existed, where the
     second argument is ignored and `pathOf` is absent. That is the BEFORE run, and it has to be this
     script rather than a copy edited to fit. ]]
local build: (layout: Ir.Layout, route: string?) -> Serdes.Codec = Serdes.build :: any
local pathOf: ((node: Ir.Node) -> string)? = (Serdes :: any).pathOf

local failures: { string } = {}

local function expect(condition: boolean, message: string)
	if not condition then
		table.insert(failures, message)
	end
end

--[[ Every struct node a payload's layout holds, which for an exact array of flagged rows is one per
     position rather than one shared. ]]
local function structsOf(node: Ir.Node, into: { Ir.Node })
	if node.kind == "struct" then
		table.insert(into, node)

		for _, field in node.fields :: { Ir.Field } do
			structsOf(field.node, into)
		end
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

local function sameBytes(a: buffer, b: buffer): boolean
	return buffer.len(a) == buffer.len(b) and buffer.tostring(a) == buffer.tostring(b)
end

local function same(a: any, b: any): boolean
	if a == b then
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

-- ---------------------------------------------------------------------------------------------
-- Weighing and timing
-- ---------------------------------------------------------------------------------------------

--[[ `bench/residue.luau`'s instrument, and its reasoning: `gcinfo` is whole kilobytes, so a window
     is 1,024 calls and a kilobyte is one byte a call; a window the collector stepped inside is
     thrown away. With nothing allocated the collector never steps, so "allocates nothing" is every
     window surviving and every one reading zero — a count, not a weight. ]]
local WINDOW = 1024
local WINDOWS = 32

local function weigh(step: () -> ()): (number, number)
	local survived = 0
	local highest = 0

	for _ = 1, WINDOWS do
		local before = gcinfo()

		for _ = 1, WINDOW do
			step()
		end

		local delta = (gcinfo() - before) * 1024 / WINDOW

		if delta >= 0 then
			survived += 1
			highest = math.max(highest, delta)
		end
	end

	return survived, highest
end

type Timed = { fastest: number, median: number, slowest: number }

local function summarise(samples: { number }): Timed
	table.sort(samples)

	return {
		fastest = samples[1],
		median = samples[math.ceil(#samples / 2)],
		slowest = samples[#samples],
	}
end

--[[
	Two bodies, alternating inside one pass, each doing `packets` operations.

	Which goes first swaps every pass. It has to: on the tree before the extension both columns are
	the same code, and with a fixed order the second one decoded `move` 7 to 10% slower in three
	runs out of three — a decode allocates, and whoever runs second inherits the collector's debt.
	Swapping gives each body both positions, and the fastest pass is then taken from its better one.
]]
local function race(packets: number, first: () -> (), second: () -> ()): (Timed, Timed)
	local firstSamples: { number } = {}
	local secondSamples: { number } = {}

	local function time(samples: { number }, body: () -> ())
		local started = os.clock()
		body()
		table.insert(samples, (os.clock() - started) * 1e9 / packets)
	end

	for _ = 1, WARMUP do
		first()
		second()
	end

	for pass = 1, REPEATS do
		if pass % 2 == 1 then
			time(firstSamples, first)
			time(secondSamples, second)
		else
			time(secondSamples, second)
			time(firstSamples, first)
		end
	end

	return summarise(firstSamples), summarise(secondSamples)
end

local function line(label: string, fused: Timed, general: Timed, packets: number, before: number?)
	local moved = if before
		then string.format("  before %7.0f (%.2fx)", before, before / fused.fastest)
		else ""

	print(
		string.format(
			"          %-7s fused %7.0f ns [%7.0f–%7.0f]  general %7.0f ns [%7.0f–%7.0f]  %5.2fx  n = %d x %d%s",
			label,
			fused.fastest,
			fused.median,
			fused.slowest,
			general.fastest,
			general.median,
			general.slowest,
			general.fastest / fused.fastest,
			REPEATS,
			packets,
			moved
		)
	)
end

-- ---------------------------------------------------------------------------------------------
-- One shape
-- ---------------------------------------------------------------------------------------------

local function run(shape: Shape)
	local layout = Ir.lower(shape.schema)
	local fused = build(layout)
	local general = build(layout, "none")
	local packets = shape.packets
	local value = shape.value

	print(`        {shape.name} — {shape.what}`)

	--[[ Which route, counted over every struct in the layout. ]]
	if pathOf then
		local structs: { Ir.Node } = {}
		structsOf(layout.root, structs)

		local counted: { [string]: number } = {}

		for _, node in structs do
			local path = pathOf(node)
			counted[path] = (counted[path] or 0) + 1
		end

		local said: { string } = {}

		for _, path in { "numbers", "flagged", "loop" } do
			local count = counted[path] or 0

			if count > 0 then
				table.insert(said, `{count} {path}`)
			end

			expect(
				count == (shape.expect[path] or 0),
				`{shape.name}: expected {shape.expect[path] or 0} struct(s) on the {path} route, got {count}`
			)
		end

		print(`          route   {table.concat(said, ", ")}`)
	end

	--[[ The same bytes from both, and the same value back from each reader over them. ]]
	Buffer.take()
	Buffer.load(nil)
	fused.write(value)
	local one = (Buffer.take())

	Buffer.load(nil)
	general.write(value)
	local two = (Buffer.take())

	expect(sameBytes(one, two), `{shape.name}: the two routes wrote different bytes`)

	Buffer.beginRead(one)
	local fromFused, fusedFailure = fused.read()
	Buffer.beginRead(one)
	local fromGeneral, generalFailure = general.read()

	expect(fusedFailure == nil and generalFailure == nil, `{shape.name}: an honest payload was refused`)
	expect(same(fromFused, fromGeneral), `{shape.name}: the two routes read different values`)
	expect(same(fromFused, value), `{shape.name}: the payload did not survive the round trip`)

	local size = buffer.len(one)
	print(`          bytes   {size} a packet`)

	--[[ One record grown to hold a whole pass, so a doubling never lands inside a timed region or a
	     weighed window; each pass starts from it empty. ]]
	Buffer.load(nil)

	for _ = 1, packets do
		fused.write(value)
	end

	Buffer.rollback(0, 0)
	local record = Buffer.save()

	local function encoding(codec: Serdes.Codec): () -> ()
		local write = codec.write

		return function()
			Buffer.load(record)

			for _ = 1, packets do
				write(value)
			end
		end
	end

	--[[ A batch of identical packets read forward, which is what the receive path does. ]]
	local stream = buffer.create(packets * size)

	for index = 0, packets - 1 do
		buffer.copy(stream, index * size, one, 0, size)
	end

	local function decoding(codec: Serdes.Codec): () -> ()
		local read = codec.read

		return function()
			Buffer.beginRead(stream)

			for _ = 1, packets do
				read()
			end
		end
	end

	local heap: { string } = {}

	for _, pair in { { "fused", fused }, { "general", general } } do
		local label = pair[1] :: string
		local write = (pair[2] :: Serdes.Codec).write

		local survived, highest = weigh(function()
			Buffer.load(record)
			write(value)
		end)

		expect(
			survived == WINDOWS and highest == 0,
			`{shape.name}: the {label} encode allocated (up to {highest} B a call, {survived} of {WINDOWS} windows clean)`
		)

		table.insert(heap, `{label} {highest} B [{survived} of {WINDOWS} windows]`)
	end

	print(`          heap    an encode: {table.concat(heap, ", ")}`)

	local before = BEFORE[shape.name]

	local encodeFused, encodeGeneral = race(packets, encoding(fused), encoding(general))
	line("encode", encodeFused, encodeGeneral, packets, if before then before.encode else nil)

	local decodeFused, decodeGeneral = race(packets, decoding(fused), decoding(general))
	line("decode", decodeFused, decodeGeneral, packets, if before then before.decode else nil)

	--[[ The struct of numbers through the pair written for flags, against the pair written for it. ]]
	if pathOf and shape.expect.numbers then
		local flagged = build(layout, "flagged")

		Buffer.load(nil)
		flagged.write(value)
		expect(sameBytes(one, (Buffer.take())), `{shape.name}: the flagged writer wrote different bytes`)

		local encodeNumbers, encodeFlagged = race(packets, encoding(fused), encoding(flagged))
		local decodeNumbers, decodeFlagged = race(packets, decoding(fused), decoding(flagged))

		for _, row in
			{
				{ "encode", encodeNumbers, encodeFlagged },
				{ "decode", decodeNumbers, decodeFlagged },
			} :: { { any } }
		do
			local numbers = row[2] :: Timed
			local through = row[3] :: Timed

			print(
				string.format(
					"          %-7s as it is %5.0f ns [%7.0f–%7.0f]  through the flagged pair %5.0f ns [%7.0f–%7.0f]  %5.2fx",
					row[1],
					numbers.fastest,
					numbers.median,
					numbers.slowest,
					through.fastest,
					through.median,
					through.slowest,
					through.fastest / numbers.fastest
				)
			)
		end
	end

	print("")
end

print("")

if pathOf == nil then
	print("        this tree has no fusing switch: both columns are the one route it has, and nothing")
	print("        about routes is asserted. This is the BEFORE run.")
	print("")
end

for _, shape in shapes do
	run(shape)
end

Buffer.load(nil)

if #failures > 0 then
	for _, message in failures do
		print(`FAIL  {message}`)
	end

	error(`{#failures} fused assertion(s) failed`)
end

print("OK      fused")

--[[ A module inside Roblox has to return exactly one value; under lune this is ignored. ]]
return true
