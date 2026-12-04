--!strict
--!optimize 2

--[=[
	@class Serdes

	Turns an [Ir.Layout] into a pair of closures that write and read one payload.

	**Closure synthesis, not code generation.** netweave has no build step and emits no source.
	Every decision a layout already made — which encoding a number narrowed to, which bit of which
	chunk a boolean owns, whether a length needs a prefix at all — is bound into a function once,
	at definition time, so nothing is re-decided per packet (`RESEARCH §3.6-B5`).

	Internal. Schemas and channels are the public surface.
]=]

--[[
	The asymmetry in this file is deliberate and is the whole security posture:

	  encode  errors loudly. The value came from the game's own code, so a number outside its
	          declared range is a bug, and the alternative is silent wraparound on the wire.
	  decode  never errors. The value came off the wire, and a malicious client must not be able
	          to abort a batch by sending a byte (`RESEARCH §3.8-R`, `DESIGN-API` G4). Every
	          failure is routed through `Buffer.reject` and surfaces as a value from `read`.

	`assert` appears nowhere below. CLAUDE.md §4 reserves it for programmer error, and on this
	path programmer error is already covered by `error` with a message naming the field.
]]

local Buffer = require("./Buffer")
local Ir = require("./Ir")
local Types = require("../types")

type Node = Ir.Node
type Field = Ir.Field
type Scope = Ir.Scope
type Encoding = Types.Encoding

--[[
	Flags are threaded as a parameter rather than held in module state so that a scope is entered
	and left by an ordinary call, and so nothing has to be unwound when a decode is abandoned.
]]
type Flags = { number }
type Writer = (value: any, flags: Flags) -> ()
type Reader = (flags: Flags) -> any

local bor = bit32.bor
local band = bit32.band
local rshift = bit32.rshift

--[[ A node with no flags still takes the parameter; it is cheaper than branching on nil. ]]
local NO_FLAGS: Flags = table.freeze({}) :: any

local UNIT_TOLERANCE = 1e-3

--[[
	A compact cframe's three kept quaternion components are at most 1/sqrt(2) in magnitude, so an
	`i16` is scaled to exactly that bound.

	And their squares sum to at most **3/4**, not to 1: the component that was dropped is the
	largest, so it is at least 1/2, and the other three carry what is left. A reader that allowed 1
	would accept a packing whose "largest" was not the largest — measured while writing
	`spike/additions/f_quaternion.luau`, whose worst honest sum over 200,000 random rotations is
	0.7417. The slack is what three half-steps of rounding can add to a sum that was exactly 3/4.
]]
local QUATERNION_SCALE = 32767 * math.sqrt(2)
local QUATERNION_MAX_REST = 0.75 + 3 * (1 / QUATERNION_SCALE)

--[[ `table.create` is `{unknown}`, and Luau arrays are invariant. Centralised so the cast is
     written once rather than at every call site. Same helper as `Ir.sized`. ]]
local function sized(count: number): any
	return table.create(count)
end

--[[ A double put through the rounding `buffer.writef32` will do to it. Four bytes of scratch rather
     than the outgoing buffer, because this runs while closures are being built and the outgoing
     buffer may be holding a batch. ]]
local rounding = buffer.create(4)

local function asF32(value: number): number
	buffer.writef32(rounding, 0, value)
	return buffer.readf32(rounding, 0)
end

local function isFinite(value: number): boolean
	--[[ `value == value` is the NaN test; a rejected NaN would otherwise pass a range check by
	     failing every comparison in the wrong direction. ]]
	return value == value and value ~= math.huge and value ~= -math.huge
end

local WRITE_NUMBER: { [Encoding]: (value: number) -> () } = {
	u8 = Buffer.writeU8,
	u16 = Buffer.writeU16,
	u32 = Buffer.writeU32,
	i8 = Buffer.writeI8,
	i16 = Buffer.writeI16,
	i32 = Buffer.writeI32,
	f32 = Buffer.writeF32,
	f64 = Buffer.writeF64,
}

--[[
	The same eight writers, for bytes an enclosing block has already claimed. `Serdes` chooses
	between the two families once per node at closure-build time, from the layout, so nothing
	branches per packet (`src/codec/Buffer.luau`, Blocks).
]]
local PUT_NUMBER: { [Encoding]: (value: number) -> () } = {
	u8 = Buffer.putU8,
	u16 = Buffer.putU16,
	u32 = Buffer.putU32,
	i8 = Buffer.putI8,
	i16 = Buffer.putI16,
	i32 = Buffer.putI32,
	f32 = Buffer.putF32,
	f64 = Buffer.putF64,
}

local READ_NUMBER: { [Encoding]: () -> number } = {
	u8 = Buffer.readU8,
	u16 = Buffer.readU16,
	u32 = Buffer.readU32,
	i8 = Buffer.readI8,
	i16 = Buffer.readI16,
	i32 = Buffer.readI32,
	f32 = Buffer.readF32,
	f64 = Buffer.readF64,
}

--[[ Bitfield chunks are patched after the fact, so they need the by-width dispatch too. ]]
local PATCH_CHUNK: { [number]: (offset: number, value: number) -> () } = {
	[1] = Buffer.patchU8,
	[2] = Buffer.patchU16,
	[4] = Buffer.patchU32,
}

local READ_CHUNK: { [number]: () -> number } = {
	[1] = Buffer.readU8,
	[2] = Buffer.readU16,
	[4] = Buffer.readU32,
}

local claim = Buffer.claim
local span = Buffer.span
local reserve = Buffer.reserve
local reject = Buffer.reject
local remaining = Buffer.remaining
local rejected = Buffer.rejected
local openBlock = Buffer.openBlock
local closeBlock = Buffer.closeBlock
local writeString = Buffer.writeString
local readString = Buffer.readString
local writeBuffer = Buffer.writeBuffer
local readBuffer = Buffer.readBuffer
local writeInstance = Buffer.writeInstance
local readInstance = Buffer.readInstance

--[[
	Is this sidecar entry an Instance, asked in a way that works in both places this code runs.

	Inside Roblox the question is exact: `typeof` separates an Instance from a table, and a table is
	precisely what a hostile `FireServer(buffer, { {} })` puts in the slot. Under lune there are no
	Instances at all and the suite stands them in with tables (`CLAUDE.md` §6 on why
	`roblox_runtime` exists), so the strict question would refuse every test that carries one.

	The lune half asks the only thing this reader ever asks of an Instance: **does it answer
	`:IsA`.** That is not an approximation chosen for convenience — it is the exact precondition the
	line below needs, so a stand-in that satisfies it is a stand-in the reader cannot tell from the
	real thing, and a hostile bare table fails it in both places rather than only in Studio.
	`tests/harness.luau` builds the stand-ins so the suite cannot drift from that contract.
]]
local ROBLOX = typeof(game) == "Instance"

local function isInstance(value: any): boolean
	if ROBLOX then
		return typeof(value) == "Instance"
	end

	return type(value) == "table" and type((value :: any).IsA) == "function"
end

--[[ Says what was found and what Roblox means by it, because the peer reading this report is the
     one that cannot see the Instance and the mistake, if it is one, is in the other peer's send. ]]
local MISSING_INSTANCE =
	"missing instance: the sidecar holds nil here, which is what Roblox delivers for an Instance this peer cannot see"
local putU8 = Buffer.putU8
local putF32 = Buffer.putF32
local putString = Buffer.putString
local putBuffer = Buffer.putBuffer
local writeF32 = Buffer.writeF32
local readF32 = Buffer.readF32
local writeU8 = Buffer.writeU8
local readU8 = Buffer.readU8
local putI16 = Buffer.putI16
local writeI16 = Buffer.writeI16
local readI16 = Buffer.readI16

--[[
	Whether the subtree currently being built sits inside a claimed block.

	A build-time flag rather than a parameter threaded through nine builders, and safe because
	synthesis is synchronous: `Serdes.build` runs to completion before anything else can call it. It
	selects `PUT_NUMBER` over `WRITE_NUMBER` and `putString` over `writeString`, and is read only
	while closures are being made — never while one runs.
]]
local blocked = false

local Serdes = {}

local buildWriter: (node: Node) -> Writer
local buildReader: (node: Node) -> Reader

-- -------------------------------------------------------------------------------------------------
-- Scopes
-- -------------------------------------------------------------------------------------------------

--[[
	Reserve, accumulate, backfill. The bitfield sits at the front of its scope but its bits are
	only known once every value in the scope has been visited, so the bytes are reserved first and
	patched last. Doing it the other way — a pre-pass to collect flags, then a write pass — walks
	the value twice.

	The accumulator is allocated once per scope-opening node and reused, which is safe because a
	schema is a tree: a scope is never entered while it is already open. Writers and readers get
	separate arrays anyway, so that reading a packet inside a send is not a hazard.
]]
local function scopedWriter(scope: Scope, inner: Writer): Writer
	local chunks = scope.chunks
	local count = #chunks
	local bytes = scope.bytes
	local accumulator: Flags = table.create(count, 0)

	local patches: { (offset: number, value: number) -> () } = sized(count)
	local offsets: { number } = sized(count)

	for index, chunk in chunks do
		patches[index] = PATCH_CHUNK[chunk.width]
		offsets[index] = chunk.offset
	end

	return function(value: any, _outer: Flags)
		local base = reserve(bytes)

		for index = 1, count do
			accumulator[index] = 0
		end

		inner(value, accumulator)

		for index = 1, count do
			patches[index](base + offsets[index], accumulator[index])
		end
	end
end

local function scopedReader(scope: Scope, inner: Reader): Reader
	local chunks = scope.chunks
	local count = #chunks
	local accumulator: Flags = table.create(count, 0)

	local reads: { () -> number } = sized(count)

	for index, chunk in chunks do
		reads[index] = READ_CHUNK[chunk.width]
	end

	return function(_outer: Flags): any
		--[[ Chunks are contiguous and emitted in offset order, so reading them in order leaves
		     the cursor exactly at the first value. ]]
		for index = 1, count do
			accumulator[index] = reads[index]()
		end

		return inner(accumulator)
	end
end

--[[ Wraps a child that opens a bitfield of its own: a dynamic array's element, a map's key or
     value. Everything else inherits the enclosing scope. ]]
local function writerFor(node: Node): Writer
	local writer = buildWriter(node)
	local scope = node.scope
	return if scope then scopedWriter(scope, writer) else writer
end

local function readerFor(node: Node): Reader
	local reader = buildReader(node)
	local scope = node.scope
	return if scope then scopedReader(scope, reader) else reader
end

-- -------------------------------------------------------------------------------------------------
-- Lengths
-- -------------------------------------------------------------------------------------------------

--[[
	A length that survives the round trip. The prefix is narrowed against the declared span, so a
	byte can carry a count the schema forbids; `checkLength` is where that is caught, and it is
	the single most load-bearing rejection in the codec — everything downstream of it allocates.
]]
local function lengthWriter(node: Node): (count: number, label: string) -> ()
	local exact = node.count

	if exact then
		return function(count: number, label: string)
			if count ~= exact then
				error(`[netweave] {label} must hold exactly {exact}, got {count}`)
			end
		end
	end

	local family: { [Encoding]: (value: number) -> () } = if blocked then PUT_NUMBER else WRITE_NUMBER
	local write = family[node.lengthStorage :: Encoding]
	local offset = node.lengthOffset :: number
	local min = node.min :: number
	local max = node.max :: number

	return function(count: number, label: string)
		if count < min or count > max then
			error(`[netweave] {label} holds {count}, outside the declared {min}..{max}`)
		end

		write(count - offset)
	end
end

--[[ Returns the count, or -1 when the stream did not justify one. -1 rather than nil so callers
     stay on a single numeric path. ]]
local function lengthReader(node: Node): () -> number
	local exact = node.count

	if exact then
		return function(): number
			return exact
		end
	end

	local read = READ_NUMBER[node.lengthStorage :: Encoding]
	local offset = node.lengthOffset :: number
	local min = node.min :: number
	local max = node.max :: number

	return function(): number
		local count = read() + offset

		if count < min or count > max then
			reject("length out of range")
			return -1
		end

		return count
	end
end

-- -------------------------------------------------------------------------------------------------
-- Writers
-- -------------------------------------------------------------------------------------------------

--[[
	Which encodings cannot hold a fraction.

	`buffer.writeu8(3.7)` truncates, and with an offset it is not even truncation: `-0.4` on
	`t.i16(-100, 100)` becomes `99.6`, stores as `99` and reads back as `-1`. The range check passed
	both, so a game that sent a float where it meant an integer got a different number on the far
	side and no report — under a module header that promises the alternative to raising is "silent
	wraparound", which is exactly what it was doing (`PLAN-M3` phase 9).

	The test is captured per node rather than branched per value: a `f32` field pays one upvalue
	read, an integer field pays a modulo, and neither pays a `type()` call.
]]
local FRACTIONAL: { [string]: boolean } = { f32 = true, f64 = true }
table.freeze(FRACTIONAL)

local function numberWriter(node: Node): Writer
	local family: { [Encoding]: (value: number) -> () } = if blocked then PUT_NUMBER else WRITE_NUMBER
	local storage = node.storage :: Encoding
	local write = family[storage]
	local offset = node.offset :: number
	local min = node.min :: number
	local max = node.max :: number
	--[[ Asked of the node rather than derived from the storage a second time. A `u53` lands on `f64`
	     storage and is still a whole number; a `t.f64` lands on the same storage and is not, and the
	     difference is a property of the declaration that only `Ir.lowerNumber` can see. ]]
	local integral = node.whole == true
	local step = node.step

	--[[
		Quantised: the wire carries the number of steps from the declared minimum, so the value is
		divided rather than only shifted, and no whole-number check applies — carrying a fraction is
		what it is for.

		The rounding is `+ 0.5` and the primitive's own truncation rather than `math.round`, which is
		a call this would pay per value. `value >= min` is checked one line above, so the quotient is
		never negative and round-half-up is round-to-nearest here.
	]]
	if step then
		local inverse = 1 / step

		return function(value: any, _flags: Flags)
			if not (value >= min and value <= max) then
				error(`[netweave] {value} is outside the declared range {min}..{max}`)
			end

			write((value - offset) * inverse + 0.5)
		end
	end

	if offset == 0 then
		return function(value: any, _flags: Flags)
			if not (value >= min and value <= max) then
				error(`[netweave] {value} is outside the declared range {min}..{max}`)
			end

			if integral and value % 1 ~= 0 then
				error(`[netweave] {value} is not a whole number, and this field is stored as {storage}`)
			end

			write(value)
		end
	end

	return function(value: any, _flags: Flags)
		if not (value >= min and value <= max) then
			error(`[netweave] {value} is outside the declared range {min}..{max}`)
		end

		if integral and value % 1 ~= 0 then
			error(`[netweave] {value} is not a whole number, and this field is stored as {storage}`)
		end

		write(value - offset)
	end
end

local function enumWriter(node: Node): Writer
	local lookup = node.lookup :: { [string]: number }
	local bits = node.bits

	if bits == 0 then
		--[[ One variant carries no information, so it costs no bits. The value is still checked,
		     because sending the wrong name is a bug worth naming. ]]
		return function(value: any, _flags: Flags)
			if lookup[value] == nil then
				error(`[netweave] "{tostring(value)}" is not a variant of this enum`)
			end
		end
	end

	local chunks = node.tagChunks :: { number }
	local masks = node.tagMasks :: { number }

	return function(value: any, flags: Flags)
		local index = lookup[value]

		if index == nil then
			error(`[netweave] "{tostring(value)}" is not a variant of this enum`)
		end

		local tag = index - 1

		for bit = 1, bits do
			if band(rshift(tag, bit - 1), 1) == 1 then
				local chunk = chunks[bit]
				flags[chunk] = bor(flags[chunk], masks[bit])
			end
		end
	end
end

-- -------------------------------------------------------------------------------------------------
-- A struct of numbers, written in one claim
-- -------------------------------------------------------------------------------------------------

--[[
	`PLAN-M4` phase 7, and the only optimisation in this file that came from a measurement rather
	than from reading the generated output of a competitor.

	`bench/profile.luau` takes one `ArrayHeavy` packet — 100 entities of six `u8` — apart rung by
	rung. The ceiling, what Blink and Zap emit, is 2.1 us. netweave was 24.0 us, and the attribution
	is not subtle: 10% is the range and whole-number checks the schema promises, 30% is one call per
	value, and **52% is the closure per value and the struct walk that finds the field to hand it**.
	A field of a six-field struct costs seven calls before a byte is written: the struct's, the
	writer's, and the primitive's under that.

	netweave cannot answer this the way they do. `loadstring` is off in Roblox and a build step is
	the thing this library exists not to need, so there is no generated source to fall back on. What
	is left is to **make the primitive wider rather than the loop shorter**: claim the struct's bytes
	once and write them all, with the offsets computed at declaration time.

	One other shape was priced first and lost outright, and it is written down so it is not tried
	again: claim once but **keep the loop**, reading each field's offset and bounds out of parallel
	arrays. 25.5 us — slower than doing nothing, because the array reads cost more than the calls
	they save. That is what makes the unroll below non-negotiable rather than a matter of taste.

	This lands at 12.7 us against 24.0 under lune, and 29.3 against 38.4 in Studio — **1.9x and
	1.31x**, both measured on the VM they are quoted for.

	~~It predicts the `ArrayHeavy` framerate gap closing from 1.55x to 1.28x.~~ **It did not.** The
	Studio matrix that followed measured 85 FPS against Blink's 133, exactly where it was before.

	The frame probe added afterwards says the frame *is* dominated by this path — 6.27 ms of an
	11.58 ms frame is the send loop, and the whole gap against Blink lives there — and that the
	saving here is 1.96 ms of it. Those two do not add up to 0.3 ms of frame, and the probe that
	settles it has not been run on the pre-phase-7 tree yet (`bench/RESULTS.md`, M4 phase 7).

	So: this comment is a claim about **this function**, measured twice, on two VMs. It is not a
	framerate claim, and the file that is allowed to make one is `bench/RESULTS.md`.

	The unroll is eight blocks in one closure with an early return at each boundary, rather than
	eight builders selected by arity. It is the same code either way; this way it is one thing to
	read and one thing to get right.
]]
--[[
	**A storage as a number, so the write below can be a literal.**

	This is the whole reason the unrolled body reads the way it does, and it took the probe three
	tries to find it. `buffer.writeu8(out, offset, value)` written out is compiled to a *fastcall*:
	the VM performs it inline, without building a call frame. The same function reached through a
	table — held in an upvalue, which is what a schema-driven builder reaches for first — is an
	ordinary call. `bench/profile.luau` keeps that version as its `dispatched` rung, identical in
	every other respect, and prices the difference at **1.6x on the whole packet**: more than every
	other layer of the encode put together, and the reason the first implementation of this returned
	10% against a probe promising 170%.

	So the call site has to name the function, and the schema has to be a branch. Five branches, in
	the order the encodings actually occur, and each of them a fastcall.

	That is also the honest answer to why a code generator wins here at all, and it is checkable
	rather than folklore: Blink's output writes `buffer.writeu8(...)` in as many words
	(`bench/vendor/blink/Client.luau:187`) and so does Zap's (`bench/vendor/zap/Client.luau:1140`).
	It is not that they avoid closures — netweave can too, and `fusedStructWriter` does. It is that a
	generator emits the *name* of the primitive, and until this file did the same, netweave could
	not (`RESEARCH §3.11-GG`).
]]
--[[ Keyed by `Encoding` for the reason `Ir.ENCODING_SIZE` gives: the `code == nil` guard below
     exists for an encoding missing from this table, and the analyser can see it now. ]]
local STORAGE_CODE: { [Encoding]: number } = {
	u8 = 1,
	u16 = 2,
	u32 = 3,
	f32 = 4,
	f64 = 5,
}

--[[ Beyond this the unroll below stops and the general loop takes over. Eight covers an entity, a
     transform, a stat block and an inventory row; a forty-field struct is a different shape of
     problem and pays one call per field as it always did. ]]
local FUSED_MAX = 8

type Row = {
	name: string,
	at: number,
	min: number,
	max: number,
	--[[ The same two bounds as the reader compares against, which for `f32` are not the same
	     numbers. The writer validates what the game passed, exactly as declared; the reader has to
	     accept what `buffer.writef32` rounded that to, or a schema refuses its own sender. See
	     `numberReader`, which carries the measurement. ]]
	lo: number,
	hi: number,
	offset: number,
	--[[ Quantisation. `scale` is `1/step` on the way out and `unit` is `step` on the way back; both
	     are 1 for an ordinary number, where neither is read. They are not folded into the arithmetic
	     above the branch chain — `bench/profile.luau` priced that at **6.7%** on every struct in the
	     library, control group flat — so the chain carries three more arms instead and a plain field
	     pays nothing for a feature it does not use. ]]
	scale: number,
	unit: number,
	integral: boolean,
	storage: Encoding,
	code: number,
}

local BLANK: Row = {
	name = "",
	at = 0,
	min = 0,
	max = 0,
	lo = 0,
	hi = 0,
	offset = 0,
	scale = 1,
	unit = 1,
	integral = false,
	storage = "u8",
	code = 1,
}

--[[ Every field, or nothing. A struct with one string in it is not half fusable — the offsets after
     that field are not known until it is written — so the test is over the whole struct. ]]
local function rowsOf(fields: { Field }): ({ Row }?, number)
	local count = #fields

	if count == 0 or count > FUSED_MAX then
		return nil, 0
	end

	local rows: { Row } = sized(count)
	local at = 0

	for index, field in fields do
		local node = field.node
		local size = node.fixedSize
		local storage = node.storage
		local code = if storage then STORAGE_CODE[storage] else nil

		--[[ `bits ~= 0` is the flag-carrying case — a boolean, an enum, an optional's presence bit —
		     and those are written into a scope rather than into bytes, so their position here is not
		     a byte offset at all.

		     A storage with no code is one the branch chain below cannot name, and the fallback is
		     the general writer rather than a guess: `Ir.lowerNumber` produces five of the eight, and
		     a sixth arriving later must be added there deliberately or it keeps today's speed. ]]
		if node.kind ~= "number" or size == nil or size == 0 or node.bits ~= 0 or code == nil then
			return nil, 0
		end

		--[[ A `u53` or `i53` whose range did not narrow is carried in an `f64` and still has to be a
		     whole number, which is a check the unroll below does not make. Folding it in would be a
		     test per field on every struct in the library for a shape few have — the same trade the
		     quantised arms are the answer to, and here the honest answer is the loop writer, which
		     asks it already. ]]
		if node.whole and FRACTIONAL[storage :: string] then
			return nil, 0
		end

		local min = node.min :: number
		local max = node.max :: number
		local step = node.step

		rows[index] = {
			name = field.name,
			at = at,
			min = min,
			max = max,
			lo = if storage == "f32" then asF32(min) else min,
			hi = if storage == "f32" then asF32(max) else max,
			offset = node.offset :: number,
			scale = if step then 1 / step else 1,
			unit = step or 1,
			integral = node.whole == true,
			--[[ `code == nil` above rejects a node with no storage, so this is narrowed by that guard
			     rather than by the annotation; the solver does not carry the narrowing across the
			     table literal. ]]
			storage = storage :: Encoding,
			--[[ Quantised codes are the plain ones plus five, so the chain keeps `u8` first and a field
			     that is not quantised never reaches the three arms that are. ]]
			code = if step then code + 5 else code,
		}

		at += size
	end

	return rows, at
end

--[[
	The cold half of every check below, so the hot half is one branch that is almost always false.

	It re-asks the question rather than being told which test failed, because getting here at all
	means an `error` is about to be raised and the answer is a string built from an interpolation.
	The messages are `numberWriter`'s, word for word: a schema that refuses a value has to say the
	same thing whichever writer refused it.
]]
local function refuseField(row: Row, value: any): ()
	if value == nil then
		error(`[netweave] field "{row.name}" is missing`)
	end

	if not (value >= row.min and value <= row.max) then
		error(`[netweave] {value} is outside the declared range {row.min}..{row.max}`)
	end

	error(`[netweave] {value} is not a whole number, and this field is stored as {row.storage}`)
end

local function fusedStructWriter(fields: { Field }): Writer?
	local rows, size = rowsOf(fields)

	if rows == nil then
		return nil
	end

	local count = #rows

	local r1, r2 = rows[1], rows[2] or BLANK
	local r3, r4 = rows[3] or BLANK, rows[4] or BLANK
	local r5, r6 = rows[5] or BLANK, rows[6] or BLANK
	local r7, r8 = rows[7] or BLANK, rows[8] or BLANK

	local n1, a1, i1, o1, s1, lo1, hi1 = r1.name, r1.at, r1.integral, r1.offset, r1.code, r1.min, r1.max
	local k1 = r1.scale
	local n2, a2, i2, o2, s2, lo2, hi2 = r2.name, r2.at, r2.integral, r2.offset, r2.code, r2.min, r2.max
	local k2 = r2.scale
	local n3, a3, i3, o3, s3, lo3, hi3 = r3.name, r3.at, r3.integral, r3.offset, r3.code, r3.min, r3.max
	local k3 = r3.scale
	local n4, a4, i4, o4, s4, lo4, hi4 = r4.name, r4.at, r4.integral, r4.offset, r4.code, r4.min, r4.max
	local k4 = r4.scale
	local n5, a5, i5, o5, s5, lo5, hi5 = r5.name, r5.at, r5.integral, r5.offset, r5.code, r5.min, r5.max
	local k5 = r5.scale
	local n6, a6, i6, o6, s6, lo6, hi6 = r6.name, r6.at, r6.integral, r6.offset, r6.code, r6.min, r6.max
	local k6 = r6.scale
	local n7, a7, i7, o7, s7, lo7, hi7 = r7.name, r7.at, r7.integral, r7.offset, r7.code, r7.min, r7.max
	local k7 = r7.scale
	local n8, a8, i8, o8, s8, lo8, hi8 = r8.name, r8.at, r8.integral, r8.offset, r8.code, r8.min, r8.max
	local k8 = r8.scale

	--[[
		The claim happens before the first check, so a struct that raises half way through has moved
		the cursor past bytes it never wrote. That is the same contract `Serdes.build` already
		documents — a write that raises leaves the buffer where it left it and the caller rewinds —
		and every caller on the send path does exactly that (`Batch.writeBody`, `Serdes.check`).
	]]
	return function(value: any, _flags: Flags)
		local out, at = claim(size)

		local v1 = value[n1]

		if v1 == nil or not (v1 >= lo1 and v1 <= hi1) or (i1 and v1 % 1 ~= 0) then
			refuseField(r1, v1)
		end

		local to1 = at + a1
		local raw1 = v1 - o1

		if s1 == 1 then
			buffer.writeu8(out, to1, raw1)
		elseif s1 == 2 then
			buffer.writeu16(out, to1, raw1)
		elseif s1 == 3 then
			buffer.writeu32(out, to1, raw1)
		elseif s1 == 4 then
			buffer.writef32(out, to1, raw1)
		elseif s1 == 5 then
			buffer.writef64(out, to1, raw1)
		elseif s1 == 6 then
			buffer.writeu8(out, to1, raw1 * k1 + 0.5)
		elseif s1 == 7 then
			buffer.writeu16(out, to1, raw1 * k1 + 0.5)
		else
			buffer.writeu32(out, to1, raw1 * k1 + 0.5)
		end

		if count < 2 then
			return
		end

		local v2 = value[n2]

		if v2 == nil or not (v2 >= lo2 and v2 <= hi2) or (i2 and v2 % 1 ~= 0) then
			refuseField(r2, v2)
		end

		local to2 = at + a2
		local raw2 = v2 - o2

		if s2 == 1 then
			buffer.writeu8(out, to2, raw2)
		elseif s2 == 2 then
			buffer.writeu16(out, to2, raw2)
		elseif s2 == 3 then
			buffer.writeu32(out, to2, raw2)
		elseif s2 == 4 then
			buffer.writef32(out, to2, raw2)
		elseif s2 == 5 then
			buffer.writef64(out, to2, raw2)
		elseif s2 == 6 then
			buffer.writeu8(out, to2, raw2 * k2 + 0.5)
		elseif s2 == 7 then
			buffer.writeu16(out, to2, raw2 * k2 + 0.5)
		else
			buffer.writeu32(out, to2, raw2 * k2 + 0.5)
		end

		if count < 3 then
			return
		end

		local v3 = value[n3]

		if v3 == nil or not (v3 >= lo3 and v3 <= hi3) or (i3 and v3 % 1 ~= 0) then
			refuseField(r3, v3)
		end

		local to3 = at + a3
		local raw3 = v3 - o3

		if s3 == 1 then
			buffer.writeu8(out, to3, raw3)
		elseif s3 == 2 then
			buffer.writeu16(out, to3, raw3)
		elseif s3 == 3 then
			buffer.writeu32(out, to3, raw3)
		elseif s3 == 4 then
			buffer.writef32(out, to3, raw3)
		elseif s3 == 5 then
			buffer.writef64(out, to3, raw3)
		elseif s3 == 6 then
			buffer.writeu8(out, to3, raw3 * k3 + 0.5)
		elseif s3 == 7 then
			buffer.writeu16(out, to3, raw3 * k3 + 0.5)
		else
			buffer.writeu32(out, to3, raw3 * k3 + 0.5)
		end

		if count < 4 then
			return
		end

		local v4 = value[n4]

		if v4 == nil or not (v4 >= lo4 and v4 <= hi4) or (i4 and v4 % 1 ~= 0) then
			refuseField(r4, v4)
		end

		local to4 = at + a4
		local raw4 = v4 - o4

		if s4 == 1 then
			buffer.writeu8(out, to4, raw4)
		elseif s4 == 2 then
			buffer.writeu16(out, to4, raw4)
		elseif s4 == 3 then
			buffer.writeu32(out, to4, raw4)
		elseif s4 == 4 then
			buffer.writef32(out, to4, raw4)
		elseif s4 == 5 then
			buffer.writef64(out, to4, raw4)
		elseif s4 == 6 then
			buffer.writeu8(out, to4, raw4 * k4 + 0.5)
		elseif s4 == 7 then
			buffer.writeu16(out, to4, raw4 * k4 + 0.5)
		else
			buffer.writeu32(out, to4, raw4 * k4 + 0.5)
		end

		if count < 5 then
			return
		end

		local v5 = value[n5]

		if v5 == nil or not (v5 >= lo5 and v5 <= hi5) or (i5 and v5 % 1 ~= 0) then
			refuseField(r5, v5)
		end

		local to5 = at + a5
		local raw5 = v5 - o5

		if s5 == 1 then
			buffer.writeu8(out, to5, raw5)
		elseif s5 == 2 then
			buffer.writeu16(out, to5, raw5)
		elseif s5 == 3 then
			buffer.writeu32(out, to5, raw5)
		elseif s5 == 4 then
			buffer.writef32(out, to5, raw5)
		elseif s5 == 5 then
			buffer.writef64(out, to5, raw5)
		elseif s5 == 6 then
			buffer.writeu8(out, to5, raw5 * k5 + 0.5)
		elseif s5 == 7 then
			buffer.writeu16(out, to5, raw5 * k5 + 0.5)
		else
			buffer.writeu32(out, to5, raw5 * k5 + 0.5)
		end

		if count < 6 then
			return
		end

		local v6 = value[n6]

		if v6 == nil or not (v6 >= lo6 and v6 <= hi6) or (i6 and v6 % 1 ~= 0) then
			refuseField(r6, v6)
		end

		local to6 = at + a6
		local raw6 = v6 - o6

		if s6 == 1 then
			buffer.writeu8(out, to6, raw6)
		elseif s6 == 2 then
			buffer.writeu16(out, to6, raw6)
		elseif s6 == 3 then
			buffer.writeu32(out, to6, raw6)
		elseif s6 == 4 then
			buffer.writef32(out, to6, raw6)
		elseif s6 == 5 then
			buffer.writef64(out, to6, raw6)
		elseif s6 == 6 then
			buffer.writeu8(out, to6, raw6 * k6 + 0.5)
		elseif s6 == 7 then
			buffer.writeu16(out, to6, raw6 * k6 + 0.5)
		else
			buffer.writeu32(out, to6, raw6 * k6 + 0.5)
		end

		if count < 7 then
			return
		end

		local v7 = value[n7]

		if v7 == nil or not (v7 >= lo7 and v7 <= hi7) or (i7 and v7 % 1 ~= 0) then
			refuseField(r7, v7)
		end

		local to7 = at + a7
		local raw7 = v7 - o7

		if s7 == 1 then
			buffer.writeu8(out, to7, raw7)
		elseif s7 == 2 then
			buffer.writeu16(out, to7, raw7)
		elseif s7 == 3 then
			buffer.writeu32(out, to7, raw7)
		elseif s7 == 4 then
			buffer.writef32(out, to7, raw7)
		elseif s7 == 5 then
			buffer.writef64(out, to7, raw7)
		elseif s7 == 6 then
			buffer.writeu8(out, to7, raw7 * k7 + 0.5)
		elseif s7 == 7 then
			buffer.writeu16(out, to7, raw7 * k7 + 0.5)
		else
			buffer.writeu32(out, to7, raw7 * k7 + 0.5)
		end

		if count < 8 then
			return
		end

		local v8 = value[n8]

		if v8 == nil or not (v8 >= lo8 and v8 <= hi8) or (i8 and v8 % 1 ~= 0) then
			refuseField(r8, v8)
		end

		local to8 = at + a8
		local raw8 = v8 - o8

		if s8 == 1 then
			buffer.writeu8(out, to8, raw8)
		elseif s8 == 2 then
			buffer.writeu16(out, to8, raw8)
		elseif s8 == 3 then
			buffer.writeu32(out, to8, raw8)
		elseif s8 == 4 then
			buffer.writef32(out, to8, raw8)
		elseif s8 == 5 then
			buffer.writef64(out, to8, raw8)
		elseif s8 == 6 then
			buffer.writeu8(out, to8, raw8 * k8 + 0.5)
		elseif s8 == 7 then
			buffer.writeu16(out, to8, raw8 * k8 + 0.5)
		else
			buffer.writeu32(out, to8, raw8 * k8 + 0.5)
		end
	end
end

--[[
	A tag, then whichever branch it names.

	The tag half is `enumWriter`'s, bit for bit, because that is what it is — the difference is only
	that a union's index also selects a writer. The bits go into the *enclosing* scope, and so do the
	chosen branch's, forked so that branch A's first flag and branch B's first flag are the same bit
	(`Ir.assignBits`). Nothing here has to know that: `flags` is the same accumulator either way.

	A single-branch union carries no tag at all — the index is known — which is why `tagChunks` may
	be absent rather than empty.
]]
local function unionWriter(node: Node): Writer
	local lookup = node.lookup :: { [string]: number }
	local branches = node.branches :: { Field }

	local writers: { Writer } = sized(#branches)

	for index, branch in branches do
		writers[index] = buildWriter(branch.node)
	end

	local chunks = node.tagChunks
	local masks = node.tagMasks
	local bits = if chunks then #chunks else 0

	return function(value: any, flags: Flags)
		if type(value) ~= "table" then
			error(
				`[netweave] a union field was given {typeof(value)}, and it takes a tag and a value: `
					.. `\{ tag = "move", value = ... \}`
			)
		end

		local index = lookup[value.tag]

		if index == nil then
			error(`[netweave] "{tostring(value.tag)}" is not a branch of this union`)
		end

		if bits > 0 then
			local tag = index - 1
			local positions = chunks :: { number }
			local bitmasks = masks :: { number }

			for bit = 1, bits do
				if band(rshift(tag, bit - 1), 1) == 1 then
					local chunk = positions[bit]
					flags[chunk] = bor(flags[chunk], bitmasks[bit])
				end
			end
		end

		writers[index](value.value, flags)
	end
end

local function structWriter(node: Node): Writer
	local fields = node.fields :: { Field }
	local count = #fields

	local fused = fusedStructWriter(fields)

	if fused then
		return fused
	end

	local names: { string } = sized(count)
	local writers: { Writer } = sized(count)
	local required: { boolean } = sized(count)

	for index, field in fields do
		names[index] = field.name
		writers[index] = buildWriter(field.node)
		required[index] = field.node.kind ~= "optional"
	end

	return function(value: any, flags: Flags)
		for index = 1, count do
			local field = value[names[index]]

			--[[ Without this the failure is a native error inside `buffer.write*` that names a
			     byte offset instead of a field, which is useless in a schema of forty fields. ]]
			if field == nil and required[index] then
				error(`[netweave] field "{names[index]}" is missing`)
			end

			writers[index](field, flags)
		end
	end
end

local function arrayWriter(node: Node): Writer
	local writeLength = lengthWriter(node)
	local exact = node.count
	local elements = node.elements

	--[[
		An exact array of optionals is never measured. `#` on a table with nils is a border the VM
		chooses, so `{1, 2, 3, nil}` on a length of four was refused as "got 3" while
		`{1, nil, nil, 4}` was accepted — the same shape, decided by how the table was built (M4-1).
		Every position is written, and a missing one is what the element's flag is for. A
		non-optional element keeps the count check, because there `#` is exact and the message
		names the length rather than a nil three fields in.
	]]
	local sparse = (node.element :: Node).kind == "optional"

	if elements then
		--[[ An exact length whose element carries flags was unrolled: one node per position, each
		     owning its own bit slots, so the writers are not interchangeable. ]]
		local count = #elements
		local writers: { Writer } = sized(count)

		for index, element in elements do
			writers[index] = buildWriter(element)
		end

		return function(value: any, flags: Flags)
			if not sparse then
				writeLength(#value, "array")
			end

			for index = 1, count do
				writers[index](value[index], flags)
			end
		end
	end

	local writeElement = writerFor(node.element :: Node)

	if exact then
		return function(value: any, flags: Flags)
			if not sparse then
				writeLength(#value, "array")
			end

			for index = 1, exact do
				writeElement(value[index], flags)
			end
		end
	end

	return function(value: any, flags: Flags)
		local count = #value
		writeLength(count, "array")

		for index = 1, count do
			writeElement(value[index], flags)
		end
	end
end

local function mapWriter(node: Node): Writer
	local writeLength = lengthWriter(node)
	local writeKey = writerFor(node.key :: Node)
	local writeValue = writerFor(node.value :: Node)

	return function(value: any, flags: Flags)
		--[[ A map has no `#`, so the count is a pass of its own. It is written before the entries
		     because the reader has to size its loop before it sees one. ]]
		local count = 0
		for _ in value do
			count += 1
		end

		writeLength(count, "map")

		for key, entry in value do
			writeKey(key, flags)
			writeValue(entry, flags)
		end
	end
end

function buildWriter(node: Node): Writer
	local kind = node.kind

	if kind == "boolean" then
		local chunk = node.chunkIndex :: number
		local mask = node.mask :: number

		--[[
			A boolean field takes a boolean, and this used to take anything.

			`if value then` is truthiness, so `t.boolean` accepted `0`, `""` and `"false"` and put
			`true` on the wire for two of them. That is a silent type coercion across a wire whose
			whole purpose is that the type on the far side is the type that was declared — and
			`nw.validate` decides "conforms" by running this writer, so a DataStore row reading
			`{ admin = "false" }` came back branded `Trusted<T>` and truthy (`PLAN-M3` phase 9).

			Written as two comparisons rather than a `type()` call: the common path is one, `false`
			is two, and nothing else reaches the wire.
		]]
		return function(value: any, flags: Flags)
			if value == true then
				flags[chunk] = bor(flags[chunk], mask)
			elseif value ~= false then
				error(`[netweave] a boolean field was given {typeof(value)}`)
			end
		end
	elseif kind == "number" then
		return numberWriter(node)
	elseif kind == "string" then
		local writeLength = lengthWriter(node)
		local bytes: (value: string, length: number) -> () = if blocked then putString else writeString

		--[[
			A string that says what it may contain gets a second closure. Built at declaration and
			only when something was declared, so a plain `t.string` is exactly what it was — the same
			trade `numberWriter` makes for an offset of zero.

			The pattern is anchored here rather than stored anchored, so the descriptor and the
			protocol signature carry what the author wrote.
		]]
		local anchored = if node.pattern then `^{node.pattern}$` else nil
		local unicode = node.utf8

		if anchored or unicode then
			return function(value: any, _flags: Flags)
				local length = #value

				if unicode and utf8.len(value) == nil then
					error(`[netweave] this string is not valid UTF-8, and the schema says it must be`)
				end

				if anchored and not string.find(value, anchored :: string) then
					error(
						`[netweave] "{value}" does not match the pattern {node.pattern} the schema declares`
					)
				end

				writeLength(length, "string")
				bytes(value, length)
			end
		end

		return function(value: any, _flags: Flags)
			local length = #value
			writeLength(length, "string")
			bytes(value, length)
		end
	elseif kind == "buffer" then
		local writeLength = lengthWriter(node)
		local bytes: (value: buffer, length: number) -> () = if blocked then putBuffer else writeBuffer

		return function(value: any, _flags: Flags)
			local length = buffer.len(value)
			writeLength(length, "buffer")
			bytes(value, length)
		end
	elseif kind == "vector2" then
		--[[ A named component is a number node like any other, so its writer already carries the
		     range check, the offset and the quantisation. Bare stays the two named `f32` calls it
		     was, because that is the common case and a component writer is a call per axis. ]]
		local component = node.element

		if component then
			local axis = buildWriter(component)

			return function(value: any, flags: Flags)
				axis(value.X, flags)
				axis(value.Y, flags)
			end
		end

		local f32: (value: number) -> () = if blocked then putF32 else writeF32

		return function(value: any, _flags: Flags)
			f32(value.X)
			f32(value.Y)
		end
	elseif kind == "vector3" then
		local component = node.element

		if component then
			local axis = buildWriter(component)

			return function(value: any, flags: Flags)
				axis(value.X, flags)
				axis(value.Y, flags)
				axis(value.Z, flags)
			end
		end

		local f32: (value: number) -> () = if blocked then putF32 else writeF32

		return function(value: any, _flags: Flags)
			f32(value.X)
			f32(value.Y)
			f32(value.Z)
		end
	elseif kind == "color3" then
		local u8: (value: number) -> () = if blocked then putU8 else writeU8

		return function(value: any, _flags: Flags)
			u8(math.clamp(math.round(value.R * 255), 0, 255))
			u8(math.clamp(math.round(value.G * 255), 0, 255))
			u8(math.clamp(math.round(value.B * 255), 0, 255))
		end
	elseif kind == "cframe" then
		local component = node.element

		if component then
			local axis = buildWriter(component)
			local chunks = node.tagChunks :: { number }
			local masks = node.tagMasks :: { number }
			local i16: (value: number) -> () = if blocked then putI16 else writeI16

			--[[
				Smallest three. A unit quaternion's largest component is at least 1/2 in magnitude
				and the other three are at most 1/sqrt(2), so with the largest dropped the rest fit
				an `i16` scaled to that bound, and the sign of the dropped one is fixed positive by
				negating the whole quaternion — the same rotation either way. The index of the one
				left out is two bits in the bitfield.
			]]
			return function(value: any, flags: Flags)
				local position = value.Position
				axis(position.X, flags)
				axis(position.Y, flags)
				axis(position.Z, flags)

				local direction, angle = value:ToAxisAngle()
				local half = angle / 2
				local s = math.sin(half)
				local qx, qy, qz, qw = direction.X * s, direction.Y * s, direction.Z * s, math.cos(half)

				local ax, ay, az, aw = math.abs(qx), math.abs(qy), math.abs(qz), math.abs(qw)
				local largest = 0
				local magnitude = ax

				if ay > magnitude then
					largest, magnitude = 1, ay
				end

				if az > magnitude then
					largest, magnitude = 2, az
				end

				if aw > magnitude then
					largest = 3
				end

				local sign = if (largest == 0 and qx < 0)
						or (largest == 1 and qy < 0)
						or (largest == 2 and qz < 0)
						or (largest == 3 and qw < 0)
					then -1
					else 1

				for bit = 1, 2 do
					if band(rshift(largest, bit - 1), 1) == 1 then
						local chunk = chunks[bit]
						flags[chunk] = bor(flags[chunk], masks[bit])
					end
				end

				if largest ~= 0 then
					i16(math.clamp(math.round(qx * sign * QUATERNION_SCALE), -32767, 32767))
				end

				if largest ~= 1 then
					i16(math.clamp(math.round(qy * sign * QUATERNION_SCALE), -32767, 32767))
				end

				if largest ~= 2 then
					i16(math.clamp(math.round(qz * sign * QUATERNION_SCALE), -32767, 32767))
				end

				if largest ~= 3 then
					i16(math.clamp(math.round(qw * sign * QUATERNION_SCALE), -32767, 32767))
				end
			end
		end

		local f32: (value: number) -> () = if blocked then putF32 else writeF32

		return function(value: any, _flags: Flags)
			local position = value.Position
			f32(position.X)
			f32(position.Y)
			f32(position.Z)

			--[[ Axis times angle: one vector carries the whole rotation, and the identity falls
			     out as the zero vector rather than needing a special case on either side. ]]
			local axis, angle = value:ToAxisAngle()
			f32(axis.X * angle)
			f32(axis.Y * angle)
			f32(axis.Z * angle)
		end
	elseif kind == "instance" then
		local class = node.class
		local root = node.descendantOf

		return function(value: any, _flags: Flags)
			if value == nil then
				error("[netweave] a non-optional instance field is nil")
			end

			--[[ Anything non-nil used to go into the sidecar, so `nw.validate` said a number
			     conformed to `t.instance("Player")` and branded it. The reader refuses the same
			     shape on the way in; this is the send side of that check. ]]
			if not isInstance(value) then
				error(`[netweave] an instance field was given {typeof(value)}`)
			end

			--[[ The class and the container, on the way out as well as in. The reader has always
			     asked both; the writer asked only "is it an Instance", so `nw.validate` branded a
			     `BasePart` as conforming to `t.instance("Sound")` and DESIGN-API's "exactly as strict
			     as the encoder" was true and useless (M4 report, finding 23; M4-1). ]]
			if class and not value:IsA(class) then
				error(`[netweave] an instance field declared {class} was given a {value.ClassName}`)
			end

			if root and not value:IsDescendantOf(root) then
				error(`[netweave] an instance field declared inside {root.Name} was given one outside it`)
			end

			writeInstance(value)
		end
	elseif kind == "enum" then
		return enumWriter(node)
	elseif kind == "literal" then
		local literal = node.literal

		--[[ Checked though nothing is written, for the same reason a one-variant enum checks its
		     name: sending the wrong constant is a bug worth naming where it happens. ]]
		return function(value: any, _flags: Flags)
			if value ~= literal then
				error(
					`[netweave] {tostring(value)} is not the literal {tostring(literal)} this field declares`
				)
			end
		end
	elseif kind == "optional" then
		local chunk = node.chunkIndex :: number
		local mask = node.mask :: number
		local writeInner = buildWriter(node.inner :: Node)
		local default = node.default

		if default ~= nil then
			--[[ The default is never sent: the reader hands it back for a clear bit, so writing it
			     would spend the field's bytes on the value the other side already has. ]]
			return function(value: any, flags: Flags)
				if value == nil or value == default then
					return
				end

				flags[chunk] = bor(flags[chunk], mask)
				writeInner(value, flags)
			end
		end

		return function(value: any, flags: Flags)
			if value == nil then
				return
			end

			flags[chunk] = bor(flags[chunk], mask)
			writeInner(value, flags)
		end
	elseif kind == "array" then
		return arrayWriter(node)
	elseif kind == "map" then
		return mapWriter(node)
	elseif kind == "struct" then
		return structWriter(node)
	elseif kind == "union" then
		return unionWriter(node)
	end

	error(`[netweave] no writer for a "{kind}"`)
end

-- -------------------------------------------------------------------------------------------------
-- Readers
-- -------------------------------------------------------------------------------------------------

local function numberReader(node: Node): Reader
	local read = READ_NUMBER[node.storage :: Encoding]
	local offset = node.offset :: number
	local min = node.min :: number
	local max = node.max :: number
	local storage = node.storage
	local step = node.step

	--[[ Quantised, so the count of steps comes back multiplied. `max` is the reconstructed top
	     (`Ir.lowerNumber`), which is exactly what the top level produces — so this refuses a count
	     past the last level the schema declared and nothing that is inside it. ]]
	if step then
		return function(_flags: Flags): any
			local value = read() * step + offset

			if value > max then
				reject("number out of range")
				return min
			end

			return value
		end
	end

	if storage == "f32" or storage == "f64" then
		--[[
			**The bound the reader compares against is the one the encoding can hold.**

			The writer validates the value the game passed, as a double, against the bounds the game
			declared — that is the author's contract and it stays exact. Then `buffer.writef32`
			rounds, and if the bound itself is not an f32 value the rounding can land *outside* it:
			f32(pi) is 3.14159274 against pi's 3.14159265, so `t.f32(-pi, pi)` refused pi at
			`parse`, against its own sender, on a value the writer had just accepted.

			It is not an edge: 2,054 of 4,000 random f32 ranges refused their own bounds when sent
			back, and the clamped value a game sends — `math.clamp(yaw, -math.pi, math.pi)` — is
			exactly the one that lands there. The worked example's `t.f32(-90, 90)` survived only
			because 90 happens to be dyadic.

			Rounding to nearest is monotone, so comparing against `f32(min)` and `f32(max)` accepts
			everything the writer accepted and nothing wider than one ulp beyond the declaration.
			`f64` is exact for a double and is left alone.
		]]
		if storage == "f32" then
			min = asF32(min)
			max = asF32(max)
		end

		--[[
			**A `u53` is checked for wholeness on the way in as well as on the way out**, which is the
			gap it was added to close: the widest integer was `u32`, so a `UserId` had to be declared
			`t.f64` — a float, whose fractional-ness only the *writer* refused. A peer sending 1.5 on
			a field a game reads as an id got 1.5 delivered, and `Instance` lookups, table keys and
			datastore writes all behave differently for it.

			Only on this branch, because a narrowed `u53` lands on an unsigned storage where the value
			is an integer by construction.
		]]
		if node.whole then
			return function(_flags: Flags): any
				local value = read()

				if not (value >= min and value <= max) or value % 1 ~= 0 then
					reject("number out of range")
					return min
				end

				return value
			end
		end

		return function(_flags: Flags): any
			local value = read()

			--[[ A float arrives unnarrowed, so the range is a claim about the sender rather than a
			     property of the encoding. NaN fails this comparison in both directions, which is
			     the intent — it is the value that makes every downstream check pass by accident. ]]
			if not (value >= min and value <= max) then
				reject("number out of range")
				return min
			end

			return value
		end
	end

	return function(_flags: Flags): any
		--[[ Storage is unsigned and offset is the declared minimum, so the lower bound cannot be
		     violated. The upper one can: a span of 200 is carried in a byte that holds 255. ]]
		local value = read() + offset

		if value > max then
			reject("number out of range")
			return min
		end

		return value
	end
end

local function enumReader(node: Node): Reader
	local variants = node.variants :: { string }
	local bits = node.bits
	local first = variants[1]

	if bits == 0 then
		return function(_flags: Flags): any
			return first
		end
	end

	local chunks = node.tagChunks :: { number }
	local masks = node.tagMasks :: { number }

	return function(flags: Flags): any
		local tag = 0

		for bit = 1, bits do
			if band(flags[chunks[bit]], masks[bit]) ~= 0 then
				tag = bor(tag, bit32.lshift(1, bit - 1))
			end
		end

		--[[ The tag has room the schema does not use whenever the variant count is not a power of
		     two: three variants are two bits, and a sender can put 3 in them. ]]
		local name = variants[tag + 1]

		if name == nil then
			reject("unknown enum variant")
			return first
		end

		return name
	end
end

--[[
	`fusedStructWriter`'s mirror, and the half of M2's block optimisation that never happened.

	`Buffer.span` bounds the whole struct once, against a size the layout pass already knew, and the
	fields are then read with `buffer.readu8` **named** — so the general reader's three costs per
	value all go at once: the closure call, the `READ_NUMBER` lookup behind it, and the per-primitive
	bounds check that asked the same question the span already answered.

	Measured by `bench/decode.luau` on the tree before this existed, 100 entities of six `u8` fields:
	the real reader 32,731 ns a packet against 8,100 for the same read written out with the range
	guard kept — **4.0x** — where the encode of the same payload was already fused. Decode is what a
	server pays per client per packet for a whole session, and it had never been taken apart.

	The branch chain is not a matter of taste here either. `dispatched` in that file is this shape
	with the primitive fetched from a table instead of named, and it costs **2.6x** — worse than the
	1.6x the same substitution costs on the write side (`RESEARCH §3.11-GG`).

	Two things differ from the writer, and both come from G4 — wire data never reaches `error()`:

	  * a run that does not fit returns a struct of declared minimums rather than nil, and the packet
	    is refused. **Not nil**, because a fused struct nested in a larger payload handing one up
	    would drop its key, and the next field access on it raises — which is precisely what G4
	    forbids. The contents are never seen either way: `Serdes.build`'s reader drops the value the
	    moment a rejection exists, and `Buffer.reject` keeps the first reason, so what a peer is told
	    is unchanged.
	  * the range check compares against `lo`/`hi` rather than `min`/`max`, which for `f32` are the
	    bounds the *encoding* can hold. `numberReader` carries the measurement that forced that.
]]
local function fusedStructReader(node: Node): Reader?
	local rows, size = rowsOf(node.fields :: { Field })

	if rows == nil then
		return nil
	end

	local template = node.template :: { [string]: boolean }
	local count = #rows

	--[[ What a truncated run comes back as, built once at declaration rather than per packet. Every
	     field at the minimum its schema declared, which is what the per-value reader returned for a
	     value it had to refuse. ]]
	local blank: { [string]: any } = table.clone(template) :: any

	for _, row in rows do
		blank[row.name] = row.lo
	end

	local r1, r2 = rows[1], rows[2] or BLANK
	local r3, r4 = rows[3] or BLANK, rows[4] or BLANK
	local r5, r6 = rows[5] or BLANK, rows[6] or BLANK
	local r7, r8 = rows[7] or BLANK, rows[8] or BLANK

	local n1, a1, o1, s1, lo1, hi1, u1 = r1.name, r1.at, r1.offset, r1.code, r1.lo, r1.hi, r1.unit
	local n2, a2, o2, s2, lo2, hi2, u2 = r2.name, r2.at, r2.offset, r2.code, r2.lo, r2.hi, r2.unit
	local n3, a3, o3, s3, lo3, hi3, u3 = r3.name, r3.at, r3.offset, r3.code, r3.lo, r3.hi, r3.unit
	local n4, a4, o4, s4, lo4, hi4, u4 = r4.name, r4.at, r4.offset, r4.code, r4.lo, r4.hi, r4.unit
	local n5, a5, o5, s5, lo5, hi5, u5 = r5.name, r5.at, r5.offset, r5.code, r5.lo, r5.hi, r5.unit
	local n6, a6, o6, s6, lo6, hi6, u6 = r6.name, r6.at, r6.offset, r6.code, r6.lo, r6.hi, r6.unit
	local n7, a7, o7, s7, lo7, hi7, u7 = r7.name, r7.at, r7.offset, r7.code, r7.lo, r7.hi, r7.unit
	local n8, a8, o8, s8, lo8, hi8, u8 = r8.name, r8.at, r8.offset, r8.code, r8.lo, r8.hi, r8.unit

	return function(_flags: Flags): any
		local src, at = span(size)

		if src == nil then
			return table.clone(blank)
		end

		local result: any = table.clone(template)

		local at1 = at + a1
		local v1: number

		if s1 == 1 then
			v1 = buffer.readu8(src, at1) + o1
		elseif s1 == 2 then
			v1 = buffer.readu16(src, at1) + o1
		elseif s1 == 3 then
			v1 = buffer.readu32(src, at1) + o1
		elseif s1 == 4 then
			v1 = buffer.readf32(src, at1) + o1
		elseif s1 == 5 then
			v1 = buffer.readf64(src, at1) + o1
		elseif s1 == 6 then
			v1 = buffer.readu8(src, at1) * u1 + o1
		elseif s1 == 7 then
			v1 = buffer.readu16(src, at1) * u1 + o1
		else
			v1 = buffer.readu32(src, at1) * u1 + o1
		end

		if not (v1 >= lo1 and v1 <= hi1) then
			reject("number out of range")
			v1 = lo1
		end

		result[n1] = v1

		if count < 2 then
			return result
		end

		local at2 = at + a2
		local v2: number

		if s2 == 1 then
			v2 = buffer.readu8(src, at2) + o2
		elseif s2 == 2 then
			v2 = buffer.readu16(src, at2) + o2
		elseif s2 == 3 then
			v2 = buffer.readu32(src, at2) + o2
		elseif s2 == 4 then
			v2 = buffer.readf32(src, at2) + o2
		elseif s2 == 5 then
			v2 = buffer.readf64(src, at2) + o2
		elseif s2 == 6 then
			v2 = buffer.readu8(src, at2) * u2 + o2
		elseif s2 == 7 then
			v2 = buffer.readu16(src, at2) * u2 + o2
		else
			v2 = buffer.readu32(src, at2) * u2 + o2
		end

		if not (v2 >= lo2 and v2 <= hi2) then
			reject("number out of range")
			v2 = lo2
		end

		result[n2] = v2

		if count < 3 then
			return result
		end

		local at3 = at + a3
		local v3: number

		if s3 == 1 then
			v3 = buffer.readu8(src, at3) + o3
		elseif s3 == 2 then
			v3 = buffer.readu16(src, at3) + o3
		elseif s3 == 3 then
			v3 = buffer.readu32(src, at3) + o3
		elseif s3 == 4 then
			v3 = buffer.readf32(src, at3) + o3
		elseif s3 == 5 then
			v3 = buffer.readf64(src, at3) + o3
		elseif s3 == 6 then
			v3 = buffer.readu8(src, at3) * u3 + o3
		elseif s3 == 7 then
			v3 = buffer.readu16(src, at3) * u3 + o3
		else
			v3 = buffer.readu32(src, at3) * u3 + o3
		end

		if not (v3 >= lo3 and v3 <= hi3) then
			reject("number out of range")
			v3 = lo3
		end

		result[n3] = v3

		if count < 4 then
			return result
		end

		local at4 = at + a4
		local v4: number

		if s4 == 1 then
			v4 = buffer.readu8(src, at4) + o4
		elseif s4 == 2 then
			v4 = buffer.readu16(src, at4) + o4
		elseif s4 == 3 then
			v4 = buffer.readu32(src, at4) + o4
		elseif s4 == 4 then
			v4 = buffer.readf32(src, at4) + o4
		elseif s4 == 5 then
			v4 = buffer.readf64(src, at4) + o4
		elseif s4 == 6 then
			v4 = buffer.readu8(src, at4) * u4 + o4
		elseif s4 == 7 then
			v4 = buffer.readu16(src, at4) * u4 + o4
		else
			v4 = buffer.readu32(src, at4) * u4 + o4
		end

		if not (v4 >= lo4 and v4 <= hi4) then
			reject("number out of range")
			v4 = lo4
		end

		result[n4] = v4

		if count < 5 then
			return result
		end

		local at5 = at + a5
		local v5: number

		if s5 == 1 then
			v5 = buffer.readu8(src, at5) + o5
		elseif s5 == 2 then
			v5 = buffer.readu16(src, at5) + o5
		elseif s5 == 3 then
			v5 = buffer.readu32(src, at5) + o5
		elseif s5 == 4 then
			v5 = buffer.readf32(src, at5) + o5
		elseif s5 == 5 then
			v5 = buffer.readf64(src, at5) + o5
		elseif s5 == 6 then
			v5 = buffer.readu8(src, at5) * u5 + o5
		elseif s5 == 7 then
			v5 = buffer.readu16(src, at5) * u5 + o5
		else
			v5 = buffer.readu32(src, at5) * u5 + o5
		end

		if not (v5 >= lo5 and v5 <= hi5) then
			reject("number out of range")
			v5 = lo5
		end

		result[n5] = v5

		if count < 6 then
			return result
		end

		local at6 = at + a6
		local v6: number

		if s6 == 1 then
			v6 = buffer.readu8(src, at6) + o6
		elseif s6 == 2 then
			v6 = buffer.readu16(src, at6) + o6
		elseif s6 == 3 then
			v6 = buffer.readu32(src, at6) + o6
		elseif s6 == 4 then
			v6 = buffer.readf32(src, at6) + o6
		elseif s6 == 5 then
			v6 = buffer.readf64(src, at6) + o6
		elseif s6 == 6 then
			v6 = buffer.readu8(src, at6) * u6 + o6
		elseif s6 == 7 then
			v6 = buffer.readu16(src, at6) * u6 + o6
		else
			v6 = buffer.readu32(src, at6) * u6 + o6
		end

		if not (v6 >= lo6 and v6 <= hi6) then
			reject("number out of range")
			v6 = lo6
		end

		result[n6] = v6

		if count < 7 then
			return result
		end

		local at7 = at + a7
		local v7: number

		if s7 == 1 then
			v7 = buffer.readu8(src, at7) + o7
		elseif s7 == 2 then
			v7 = buffer.readu16(src, at7) + o7
		elseif s7 == 3 then
			v7 = buffer.readu32(src, at7) + o7
		elseif s7 == 4 then
			v7 = buffer.readf32(src, at7) + o7
		elseif s7 == 5 then
			v7 = buffer.readf64(src, at7) + o7
		elseif s7 == 6 then
			v7 = buffer.readu8(src, at7) * u7 + o7
		elseif s7 == 7 then
			v7 = buffer.readu16(src, at7) * u7 + o7
		else
			v7 = buffer.readu32(src, at7) * u7 + o7
		end

		if not (v7 >= lo7 and v7 <= hi7) then
			reject("number out of range")
			v7 = lo7
		end

		result[n7] = v7

		if count < 8 then
			return result
		end

		local at8 = at + a8
		local v8: number

		if s8 == 1 then
			v8 = buffer.readu8(src, at8) + o8
		elseif s8 == 2 then
			v8 = buffer.readu16(src, at8) + o8
		elseif s8 == 3 then
			v8 = buffer.readu32(src, at8) + o8
		elseif s8 == 4 then
			v8 = buffer.readf32(src, at8) + o8
		elseif s8 == 5 then
			v8 = buffer.readf64(src, at8) + o8
		elseif s8 == 6 then
			v8 = buffer.readu8(src, at8) * u8 + o8
		elseif s8 == 7 then
			v8 = buffer.readu16(src, at8) * u8 + o8
		else
			v8 = buffer.readu32(src, at8) * u8 + o8
		end

		if not (v8 >= lo8 and v8 <= hi8) then
			reject("number out of range")
			v8 = lo8
		end

		result[n8] = v8

		return result
	end
end

--[[
	`unionWriter`'s mirror, with the one asymmetry every reader in this file has: the tag is a number
	a peer chose, and a tag naming no branch has to be refused rather than raised (G4).

	The tag has room the schema does not use whenever the branch count is not a power of two — three
	branches are two bits, and a peer can put 3 in them — which is `enumReader`'s case exactly.

	What comes back on that path is a shared frozen table rather than nil, for the reason
	`fusedStructReader` returns a struct of minimums: a union nested in a larger payload handing up
	nil would drop its key, and the next `.tag` read on it raises. It is never seen — the rejection
	makes `Serdes.build`'s reader drop the whole value — and it reads no bytes, because there is no
	branch to read them with.
]]
local function unionReader(node: Node): Reader
	local variants = node.variants :: { string }
	local branches = node.branches :: { Field }

	local readers: { Reader } = sized(#branches)

	for index, branch in branches do
		readers[index] = buildReader(branch.node)
	end

	local chunks = node.tagChunks
	local masks = node.tagMasks
	local bits = if chunks then #chunks else 0

	local refused = table.freeze({ tag = variants[1] })

	if bits == 0 then
		--[[ One branch carries no tag, so there is nothing a peer can say about which it is. ]]
		local only = readers[1]
		local name = variants[1]

		return function(flags: Flags): any
			return { tag = name, value = only(flags) }
		end
	end

	local positions = chunks :: { number }
	local bitmasks = masks :: { number }

	return function(flags: Flags): any
		local tag = 0

		for bit = 1, bits do
			if band(flags[positions[bit]], bitmasks[bit]) ~= 0 then
				tag = bor(tag, bit32.lshift(1, bit - 1))
			end
		end

		local index = tag + 1
		local name = variants[index]

		if name == nil then
			reject("unknown union branch")
			return refused
		end

		return { tag = name, value = readers[index](flags) }
	end
end

local function structReader(node: Node): Reader
	local fields = node.fields :: { Field }
	local count = #fields
	local template = node.template :: { [string]: boolean }

	local fused = fusedStructReader(node)

	if fused then
		return fused
	end

	local names: { string } = sized(count)
	local readers: { Reader } = sized(count)

	for index, field in fields do
		names[index] = field.name
		readers[index] = buildReader(field.node)
	end

	return function(flags: Flags): any
		--[[ Cloning a pre-sized template is why decode never rehashes. ByteNet does the same and
		     it is the one axis where it beat both code generators in M0 (`RESEARCH §3.8-S`; the 389 B figure is `RESEARCH-AND-PLAN.md:1237`). An
		     absent optional assigns nil, which drops the key without resizing. ]]
		local result = table.clone(template) :: any

		for index = 1, count do
			result[names[index]] = readers[index](flags)
		end

		return result
	end
end

local function arrayReader(node: Node): Reader
	local readLength = lengthReader(node)
	local elements = node.elements

	if elements then
		local count = #elements
		local readers: { Reader } = sized(count)

		for index, element in elements do
			readers[index] = buildReader(element)
		end

		return function(flags: Flags): any
			local result = sized(count)

			for index = 1, count do
				result[index] = readers[index](flags)
			end

			return result
		end
	end

	local element = node.element :: Node
	local readElement = readerFor(element)

	--[[
		The smallest number of bytes one element can occupy, when that is known at build time. A
		static element has an exact size; a dynamic one does not, and answers nil.
	]]
	local perElement = element.fixedSize

	return function(flags: Flags): any
		local count = readLength()

		if count < 0 then
			return {}
		end

		--[[
			A claim is not paid for until the bytes behind it exist.

			~~The length was already bounded, so this is a cost question, not a safety one.~~
			**Struck through in M3 phase 0.** A cost an attacker controls and does not pay for is an
			amplification: a two-byte packet claiming 65535 elements bought a 65535-slot table, at
			839x the cost of an honest packet, and *was then correctly rejected*. The rejection was
			free. The allocation was not (`PLAN-M3` D-4).

			Bounding the claim against the bytes that remain costs one comparison on the honest path
			and turns the hostile one into a refusal before anything is allocated. Zap has the same
			shape without the recovery — `_refsrc/zap/zap/src/irgen/des.rs:298` allocates from the
			claimed length too, and its generated `read` does no bounds checking at all, so the
			equivalent packet raises and takes the batch.
		]]
		local available = remaining()

		if perElement and perElement > 0 and count * perElement > available then
			reject(
				`array claims {count} elements, needing {count * perElement} bytes, and {available} remain`
			)
			return {}
		end

		--[[
			For a dynamic element there is no size to multiply by, so the *allocation* is capped at
			the bytes available instead. An element cannot be conjured from no bytes, so this never
			shortens an honest decode — and it bounds the hostile one to the packet's own length,
			which is what the amplification was.
		]]
		local result = sized(if count < available then count else available)

		for index = 1, count do
			--[[ Bail on the first rejection rather than reading `max` elements of garbage. ]]
			if rejected() then
				return result
			end

			result[index] = readElement(flags)
		end

		return result
	end
end

local function mapReader(node: Node): Reader
	local readLength = lengthReader(node)
	local key = node.key :: Node
	local value = node.value :: Node
	local readKey = readerFor(key)
	local readValue = readerFor(value)

	--[[ A map never had the allocation bug an array had — it starts from `{}` and grows — but the
	     same bound gives the same refusal, so a claim past the packet is reported the same way
	     whichever container it arrived in (`PLAN-M3` D-4). ]]
	local perEntry = if key.fixedSize and value.fixedSize then key.fixedSize + value.fixedSize else nil

	return function(flags: Flags): any
		local count = readLength()

		if count < 0 then
			return {}
		end

		local available = remaining()

		if perEntry and perEntry > 0 and count * perEntry > available then
			reject(`map claims {count} entries, needing {count * perEntry} bytes, and {available} remain`)
			return {}
		end

		local result: any = {}

		for _ = 1, count do
			if rejected() then
				return result
			end

			local entryKey = readKey(flags)
			local entryValue = readValue(flags)

			--[[
				**A nil key is a rejection, not an assignment.**

				`t.map(t.optional(K), V)` type-checks, lowers, and encodes honestly — a Lua table has
				no nil key, so the presence bit the optional adds is dead weight that only a hostile
				packet can clear. When it does, `readKey` answers nil with no rejection of its own and
				`result[nil] = value` **raises**: the one path in this codec where wire data reaches a
				Luau error rather than `Buffer.reject`, against everything the header of this file
				says (M4 report, finding 3).

				`t.map` refuses that key type now, so the honest route to here is closed. This stays
				because `isType` is a duck check — any table with a string `kind` passes it — and
				because G4 is structural: the reader is not allowed to depend on the constructor
				having been used.
			]]
			if entryKey == nil then
				reject("a map key is missing")
				return result
			end

			--[[ A rejected key is a default, and defaults collide: writing them would fabricate an
			     entry the sender never sent. ]]
			if not rejected() then
				result[entryKey] = entryValue
			end
		end

		return result
	end
end

function buildReader(node: Node): Reader
	local kind = node.kind

	if kind == "boolean" then
		local chunk = node.chunkIndex :: number
		local mask = node.mask :: number

		return function(flags: Flags): any
			return band(flags[chunk], mask) ~= 0
		end
	elseif kind == "number" then
		return numberReader(node)
	elseif kind == "string" then
		local readLength = lengthReader(node)

		--[[ The half the finding is actually about: a *peer's* string is the one that reaches
		     `SetAsync`, `Instance.Name` and chat, and invalid UTF-8 or a control character surfaces
		     there as an error in game code with no packet to point at. Refused rather than raised —
		     it is wire data (G4). ]]
		local anchored = if node.pattern then `^{node.pattern}$` else nil
		local unicode = node.utf8

		if anchored or unicode then
			return function(_flags: Flags): any
				local length = readLength()

				if length < 0 then
					return ""
				end

				local value = readString(length)

				if unicode and utf8.len(value) == nil then
					reject("string is not valid UTF-8")
					return ""
				end

				if anchored and not string.find(value, anchored :: string) then
					reject("string does not match the declared pattern")
					return ""
				end

				return value
			end
		end

		return function(_flags: Flags): any
			local length = readLength()

			if length < 0 then
				return ""
			end

			return readString(length)
		end
	elseif kind == "buffer" then
		local readLength = lengthReader(node)

		return function(_flags: Flags): any
			local length = readLength()

			if length < 0 then
				return buffer.create(0)
			end

			return readBuffer(length)
		end
	elseif kind == "vector2" then
		local component = node.element

		if component then
			local axis = buildReader(component)

			return function(flags: Flags): any
				local x, y = axis(flags), axis(flags)

				--[[ Still asked, because a component the schema narrowed cannot be non-finite but a
				     bare `f32` one named through `t.vector2(t.f32)` can. One branch either way. ]]
				if not (isFinite(x) and isFinite(y)) then
					reject("non-finite vector2")
					return Vector2.zero
				end

				return Vector2.new(x, y)
			end
		end

		return function(_flags: Flags): any
			local x, y = readF32(), readF32()

			if not (isFinite(x) and isFinite(y)) then
				reject("non-finite vector2")
				return Vector2.zero
			end

			return Vector2.new(x, y)
		end
	elseif kind == "vector3" then
		local unit = node.unit
		local component = node.element

		--[[
			**A quantised direction does not land on the unit sphere**, so the length check widens by
			what the step can move it: each axis is off by at most half a step, and three of those
			compose to `sqrt(3)` half-steps in the worst case.

			Derived rather than guessed, and zero for every encoding that is not quantised — so a
			bare `t.unitVector3` keeps exactly the tolerance it had. Without it, the compact spelling
			the docstring recommends would be refused by its own reader on most values.
		]]
		local slack = UNIT_TOLERANCE
			+ if component and component.step then math.sqrt(3) * (component.step :: number) / 2 else 0

		if component then
			local axis = buildReader(component)

			return function(flags: Flags): any
				local x, y, z = axis(flags), axis(flags), axis(flags)

				if not (isFinite(x) and isFinite(y) and isFinite(z)) then
					reject("non-finite vector3")
					return Vector3.zero
				end

				local value = Vector3.new(x, y, z)

				if unit and math.abs(value.Magnitude - 1) > slack then
					reject("vector3 is not a unit vector")
					return Vector3.zAxis
				end

				return value
			end
		end

		return function(_flags: Flags): any
			local x, y, z = readF32(), readF32(), readF32()

			if not (isFinite(x) and isFinite(y) and isFinite(z)) then
				reject("non-finite vector3")
				return Vector3.zero
			end

			local value = Vector3.new(x, y, z)

			--[[
				A direction that is not a direction is an exploit primitive: a caller that trusts
				`t.unitVector3` and multiplies by a range gets an arbitrary displacement out of a
				magnitude of 400. The schema said unit, so the decoder enforces unit.
			]]
			if unit and math.abs(value.Magnitude - 1) > UNIT_TOLERANCE then
				reject("vector3 is not a unit vector")
				return Vector3.zAxis
			end

			return value
		end
	elseif kind == "color3" then
		return function(_flags: Flags): any
			return Color3.fromRGB(readU8(), readU8(), readU8())
		end
	elseif kind == "cframe" then
		local component = node.element

		if component then
			local axis = buildReader(component)
			local chunks = node.tagChunks :: { number }
			local masks = node.tagMasks :: { number }

			return function(flags: Flags): any
				local px, py, pz = axis(flags), axis(flags), axis(flags)

				if not (isFinite(px) and isFinite(py) and isFinite(pz)) then
					reject("non-finite cframe")
					return CFrame.identity
				end

				local largest = 0

				for bit = 1, 2 do
					if band(flags[chunks[bit]], masks[bit]) ~= 0 then
						largest = bor(largest, bit32.lshift(1, bit - 1))
					end
				end

				local a = readI16() / QUATERNION_SCALE
				local b = readI16() / QUATERNION_SCALE
				local c = readI16() / QUATERNION_SCALE
				local rest = a * a + b * b + c * c

				--[[ Three components of a unit quaternion, none of them the largest, sum to at
				     most 3/4; past that, with the step's slack, the bytes were not a rotation. ]]
				if rest > QUATERNION_MAX_REST then
					reject("cframe rotation is not a unit quaternion")
					return CFrame.identity
				end

				local d = math.sqrt(math.max(0, 1 - rest))
				local qx, qy, qz, qw

				if largest == 0 then
					qx, qy, qz, qw = d, a, b, c
				elseif largest == 1 then
					qx, qy, qz, qw = a, d, b, c
				elseif largest == 2 then
					qx, qy, qz, qw = a, b, d, c
				else
					qx, qy, qz, qw = a, b, c, d
				end

				return CFrame.new(px, py, pz, qx, qy, qz, qw)
			end
		end

		return function(_flags: Flags): any
			local px, py, pz = readF32(), readF32(), readF32()
			local ax, ay, az = readF32(), readF32(), readF32()

			if
				not (
					isFinite(px)
					and isFinite(py)
					and isFinite(pz)
					and isFinite(ax)
					and isFinite(ay)
					and isFinite(az)
				)
			then
				reject("non-finite cframe")
				return CFrame.identity
			end

			local rotation = Vector3.new(ax, ay, az)
			local angle = rotation.Magnitude

			if angle < 1e-6 then
				return CFrame.new(px, py, pz)
			end

			return CFrame.new(px, py, pz) * CFrame.fromAxisAngle(rotation / angle, angle)
		end
	elseif kind == "instance" then
		local class = node.class
		local root = node.descendantOf

		--[[ Both sentences once, here, rather than concatenated on each refusal: they are constants
		     per schema, and the refusal is the path a peer takes by naming an instance of the
		     wrong class, which costs it nothing (SECURITY-REPORT-M4-1; `bench/residue`). The
		     root's name is read now, so a container renamed after the declaration is named here as
		     it was declared. ]]
		local notClass = if class then "instance is not a " .. class else nil
		local notInside = if root then "instance is not inside " .. root.Name else nil

		return function(_flags: Flags): any
			local value = readInstance()

			--[[
				Three failures, not one. ~~A nil means the sidecar ran out, which is a framing
				problem.~~ A nil is what Roblox puts in the slot of an Instance the receiver cannot
				see, so it is the ordinary outcome of an honest send and is refused as this packet's
				failure and nobody else's (GitHub #5). It is refused rather than handed over as nil
				even under `t.optional`: the sender wrote "this one", and a handler told "none" would
				act on something nobody said.

				A wrong class means the sender picked an instance the schema does not admit, which
				is the whole reason `t.instance("Sound")` exists — a client can reference anything
				it can see, so the class is checked here or it is not checked at all.

				And the entry has to **be** an Instance before either of those questions can be
				asked. `FireServer(buffer, { {} })` puts a table in the slot, and `value:IsA(class)`
				on a table raises — on the receive path, out of the read phase, which is guarantee
				G4 broken by the one piece of wire data that does not travel in the buffer. The
				sidecar is a client argument like any other and had no check at all until M3 phase 9.

				A bare `t.instance` was worse: with no class to test, whatever the client sent was
				handed to the handler as an Instance. `12345` reached game code with no report.
			]]
			if value == nil then
				reject(MISSING_INSTANCE)
				return nil
			end

			if not isInstance(value) then
				reject(`the sidecar holds a {typeof(value)} where an instance was declared`)
				return nil
			end

			--[[ The cast says what `isInstance` has just established: the sidecar arrives as
			     `{ unknown }` since M4 report finding 50, and a `boolean`-returning check does not
			     narrow it. Same shape as `Recipients.positionOf` one module over. ]]
			local instance = value :: Instance

			if notClass and not instance:IsA(class :: string) then
				reject(notClass)
				return nil
			end

			--[[
				And where it is. A class says *what* a client handed over; it says nothing about
				where the client got it, and the sidecar admits anything the sender can reference —
				a `BasePart` out of its own `PlayerGui`, a `Model` in `ReplicatedStorage` a script
				parented there a frame ago (M4 report).

				Not in the protocol hash, and that is deliberate: this is enforcement one endpoint
				does over its own tree, like a rate limit. Two peers naming their own `workspace`
				mean the same thing and hold different objects, and a hash that moved for it would
				force a client redeploy for a server-side edit.
			]]
			if notInside and not instance:IsDescendantOf(root :: Instance) then
				reject(notInside)
				return nil
			end

			return instance
		end
	elseif kind == "enum" then
		return enumReader(node)
	elseif kind == "literal" then
		local literal = node.literal

		return function(_flags: Flags): any
			return literal
		end
	elseif kind == "optional" then
		local chunk = node.chunkIndex :: number
		local mask = node.mask :: number
		local readInner = buildReader(node.inner :: Node)
		local default = node.default

		return function(flags: Flags): any
			if band(flags[chunk], mask) == 0 then
				return default
			end

			return readInner(flags)
		end
	elseif kind == "array" then
		return arrayReader(node)
	elseif kind == "map" then
		return mapReader(node)
	elseif kind == "struct" then
		return structReader(node)
	elseif kind == "union" then
		return unionReader(node)
	end

	error(`[netweave] no reader for a "{kind}"`)
end

-- -------------------------------------------------------------------------------------------------

--[=[
	@interface Codec
	@within Serdes
	.framing "static" | "counted" -- whether the transport has to length-prefix this payload
	.fixedSize number? -- payload bytes, when they never vary
	.instances number? -- sidecar entries always consumed, when that never varies
	.write (value: any) -> ()
	.read () -> (any, string?)
	.check (value: any) -> string? -- nil when the value satisfies the schema
]=]
export type Codec = {
	framing: "static" | "counted",
	fixedSize: number?,
	maxSize: number,
	instances: number?,
	--[[ Kept rather than discarded, because the protocol hash is taken over the lowered tree
	     (`src/api/Protocol.luau`) and lowering a second time at seal would be the same work done
	     twice to save one field. ]]
	layout: Ir.Layout,
	write: (value: any) -> (),
	read: () -> (any, string?),
	check: (value: any) -> string?,
}

--[=[
	@within Serdes
	@function build
	@param layout Layout -- from `Ir.lower`
	@return Codec

	Binds a layout into a write/read pair. Call this once per channel, at definition time.

	```lua
	local codec = Serdes.build(Ir.lower(t.struct({ x = t.u8, y = t.u8 })))

	codec.write({ x = 1, y = 2 })
	local bytes, instances = Buffer.take()

	Buffer.beginRead(bytes, instances)
	local value, failure = codec.read()
	```

	`write` appends to the outgoing buffer and leaves framing to the transport, which is what
	`framing` and `fixedSize` are for.

	:::caution
	`write` raises on a value the schema forbids — that is game code passing a bad number, and
	silent wraparound would be worse. `read` never raises: it returns `nil` and a reason.
	:::

	:::caution
	A `write` that raises leaves behind whatever bytes it emitted before the bad field. The caller
	owns the rewind: park the buffer with `Buffer.save` first, or `take` and discard. `check` below
	does the former, and a transport must do one of them — a partial payload left in the batch is a
	packet nobody can decode.
	:::
]=]
function Serdes.build(layout: Ir.Layout): Codec
	local root = layout.root
	local scope = layout.scope
	local fixedSize = layout.fixedSize

	--[[
		A payload whose size is known claims all of it in one `allocate` and fills it with the
		`put*` writers, which skip the bounds and growth checks the space has already paid for.

		`blocked` is set for the whole of synthesis and cleared after, so every closure below this
		point is built against the right family. It is restored rather than assigned `false`
		because `Serdes.build` can be re-entered — `Trust.validate` builds a codec lazily, and a
		schema can be lowered while another is being built.
	]]
	local outer = blocked
	blocked = fixedSize ~= nil

	local write = buildWriter(root)
	local read = buildReader(root)

	if scope then
		write = scopedWriter(scope, write)
		read = scopedReader(scope, read)
	end

	blocked = outer

	if fixedSize then
		local inner = write
		local size = fixedSize

		--[[ Annotated `Writer` rather than left to inference: an anonymous function whose return
		     type is exactly `()` makes `pcall(write, ...)` in `check` below resolve to one value. ]]
		local blockWrite: Writer = function(value: any, flags: Flags)
			openBlock(size)
			inner(value, flags)
			closeBlock()
		end

		write = blockWrite
	end

	--[[
		`pcall` of a function whose return pack is empty is typed as returning `boolean` alone, so
		destructuring the error out of it does not check. The alias widens the pack without changing
		what runs, and is hoisted here so `check` does not build one per call.
	]]
	local attempt: (...any) -> ...any = write

	return {
		framing = layout.framing,
		fixedSize = layout.fixedSize,
		maxSize = layout.maxSize,
		instances = layout.instances,
		layout = layout,

		write = function(value: any)
			write(value, NO_FLAGS)
		end,

		read = function(): (any, string?)
			--[[ Cleared per payload, not per batch: G5 says one malformed packet must not stop the
			     rest, and a rejection carried forward would do exactly that. ]]
			Buffer.clearRejection()

			local value = read(NO_FLAGS)
			local failure = rejected()

			if failure then
				return nil, failure
			end

			return value, nil
		end,

		--[[
			The encoder is the only statement of what a value must satisfy, so `check` runs it rather
			than restating its rules. A second implementation drifts, and the two disagree exactly
			where it matters: on the boundary cases nobody re-tests.

			The cost is a real serialisation into a parked buffer, which is why this is not on the hot
			path. The receive path never needs it — a payload that decoded is valid by construction.
		]]
		check = function(value: any): string?
			--[[ `mark`/`rollback` rather than `save`/`load`, because only one of the two clears the
			     sidecar. `load` restores `instanceCount` and leaves the entries the trial write
			     appended past it, so validating a payload carrying an Instance kept a reference to
			     it until the next write happened to overwrite that slot — found by an external
			     review (M3 phase 9). It also stops allocating a record per call. ]]
			local used, instances = Buffer.mark()
			local ok, failure = pcall(attempt, value, NO_FLAGS)
			Buffer.rollback(used, instances)

			if ok then
				return nil
			end

			--[[ `error()` prefixes a script position; the caller wants the reason, not the line. ]]
			local reason = tostring(failure)
			return (string.gsub(reason, "^.-:%d+: ", "", 1))
		end,
	}
end

--[=[
	@within Serdes
	@function fromSchema
	@param descriptor Descriptor -- a type from `netweave.types`
	@return Codec

	`Serdes.build(Ir.lower(descriptor))`, for callers that have a schema rather than a layout.
]=]
function Serdes.fromSchema(descriptor: Types.Descriptor): Codec
	return Serdes.build(Ir.lower(descriptor))
end

--[=[
	@within Serdes
	@function nodeCodec
	@param node Node -- a node from a lowered layout, with its bits already assigned
	@return (value: any, flags: { number }) -> ()
	@return (flags: { number }) -> any
	@private

	The writer and reader for **one node**, for a caller that is assembling a payload this module
	does not know the shape of.

	`src/replication/Delta.luau` is the only such caller: a patch interleaves its own decisions —
	did this field change, is it there now — with ordinary values, so it walks the tree itself and
	asks for a codec at each leaf rather than reimplementing fourteen kinds.

	:::caution
	The block optimisation is **off** for these. `Serdes.build` turns it on when a layout is
	statically sized, because then one `allocate` covers the whole payload and every writer below it
	can skip its own bounds check. A patch is never statically sized — that is what a patch is — so
	a node built here uses the growth-checked writers, and mixing one built here into a blocked
	layout would write past the block.
	:::
]=]
function Serdes.nodeCodec(node: Ir.Node): (Writer, Reader)
	local outer = blocked
	blocked = false

	local write = writerFor(node)
	local read = readerFor(node)

	blocked = outer
	return write, read
end

return Serdes
