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

--[[ The largest finite `f32`, which is `Types`' `MAX_F32`: a double past it stores as an infinity. ]]
local F32_MAX = 3.4028234663852886e38

--[[
	Whether a double can be stored as an `f32` and come back finite, which is the writer's half of
	the reader's `isFinite(readF32())`. NaN fails both comparisons.

	The two agree exactly on what a `Vector3` or `CFrame` can hold, because their components are
	`f32` already. A double strictly between the largest `f32` and the midpoint above it rounds
	down and would have arrived; it is refused here, as `t.f32`'s own range check refuses it, and
	only a stand-in under lune can hold one.
]]
local function fitsF32(value: number): boolean
	return value >= -F32_MAX and value <= F32_MAX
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
local release = Buffer.release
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
local takeUnseen = Buffer.takeUnseen
local UNSEEN = Buffer.UNSEEN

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

--[[ One sentence for every map and set, with no count in it: the refusal is the path a peer takes
     by repeating a key, at whatever rate it likes, and a reason that varied with the packet would
     be a string built per refusal (`CLAUDE.md` §9, "count it"). ]]
local MAP_UNDER_MINIMUM =
	"map holds fewer entries than its declared minimum: a key repeats, or an entry's value is absent"

--[[
	Three more of the same, which each named a number or a type the peer chose (M6 audit, DOC-4).

	"array claims 1999 elements, needing 1999 bytes, and 0 remain" is a different string for every
	count a peer cares to write, on the refusal a peer reaches by writing a count — 2,000 packets
	gave 2,000 reasons, 2,000 for a map keyed by `u16`, and one formatted per refusal for each type
	name in the sidecar. `Observer` promises a flood drives no allocation on the rejection path and
	its repeat suppression keys on the reason, so a reason that never repeats is never suppressed.
	The count is in the packet the report already carries the size of; the sentence says which
	bound it broke.
]]
local ARRAY_PAST_PACKET = "array claims more elements than the bytes left in its packet can hold"
local MAP_PAST_PACKET = "map claims more entries than the bytes left in its packet can hold"
local NOT_AN_INSTANCE = "the sidecar holds a value that is not an Instance where an instance was declared"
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

--[[
	Which of the unrolled struct pairs the subtree being built may use, and a build-time flag for the
	reason `blocked` is one.

	`"all"` is what every channel gets. The other two exist so that the claim the unrolls rest on —
	*the same bytes, by a shorter route* — can be checked against the route they shorten, on the
	same layout, rather than against a different schema that happens to miss them:

	  * `"none"` builds the per-field closures for every struct, which is the codec as it was before
	    either unroll existed. `tests/fused_runtime.luau` compares buffers against it and
	    `bench/fused.luau` times against it.
	  * `"flagged"` skips `fusedStructWriter` and its reader, so a struct of numbers goes through
	    the flagged pair. Only the benchmark asks for it, to price what folding the two pairs into
	    one would cost the structs that have no flags.
]]
export type Fusing = "all" | "flagged" | "none"

local fusing: Fusing = "all"

--[[
	Where the subtree being built sits in its payload: the dotted names of the struct fields above
	it, or nil at a payload's root. A build-time flag for the reason `blocked` is one, set by
	`structWriter` around each field it builds and read only while closures are being made.

	It exists for the writers whose refusal is about a *value* rather than a number — a vector that
	is not finite, a direction that is not one, a colour with a NaN channel — because
	"vector3 is not a unit vector" in a schema of forty fields names nothing, and the value was
	passed by game code that has a field name for it (`Delta.buildWhole` names its missing field
	the same way, D-14). An array, a map and a union do not add to it: the path is the field, not
	the element.

	~~Rather than a number~~ — a number's refusal names its field too, since the M6 audit's second
	phase: "300 is outside the declared range 0..255" has the same forty fields to choose from.
	`numberWriter` reads it directly and the unrolled struct writers through `rowsOf`, which adds
	the field's own name, so the two routes say the same sentence.
]]
local fieldPath: string? = nil

local Serdes = {}

--[=[
	@within Serdes
	@prop MISSING_INSTANCE string
	@private

	The reason a reader refuses a nil sidecar entry with — an Instance the other peer named and this
	one cannot see. `Inbound` compares a refused replicated subject's reason against it, so it is
	exported rather than matched by its opening words.
]=]
Serdes.MISSING_INSTANCE = MISSING_INSTANCE

local buildWriter: (node: Node) -> Writer
local buildReader: (node: Node) -> Reader
local flaggedStructWriter: (fields: { Field }, scope: Scope?) -> Writer?
local flaggedStructReader: (node: Node, scope: Scope?) -> Reader?

export type Route = "numbers" | "flagged" | "loop"

local routeOf: (node: Node, scope: Scope?) -> Route

-- -------------------------------------------------------------------------------------------------
-- Scopes
-- -------------------------------------------------------------------------------------------------

--[[
	Does: wraps `inner`, the writer of a node that opens a bitfield of its own, and returns the
	      writer for node and bitfield together. When called, that writer reserves the bitfield's
	      bytes at the front (`Buffer.reserve`), zeroes its accumulator, runs `inner` with the
	      accumulator as its `flags` — the flags argument it was called with is ignored — and then
	      patches each chunk of the bitfield with what `inner` gathered
	Effects: building allocates one accumulator table, which the returned writer keeps and reuses
	         on every call. Calling the writer moves the outgoing cursor (or the block cursor,
	         inside a block) by `scope.bytes` plus whatever `inner` writes
	On error: none of its own. When `inner` raises — a game value the schema forbids, never wire
	          data — the bitfield bytes stay reserved and unpatched, and the caller rewinds
	          (`Buffer.mark` and `Buffer.rollback`)
	Requires: `scope` is the bitfield `node`'s bits were assigned into (`Ir.assignBits`). The
	          returned writer must not be entered again while it is running, because the
	          accumulator is one table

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

--[[
	Does: `scopedWriter`'s mirror. Wraps `inner`, the reader of a node that opens a bitfield of
	      its own, and returns the reader for both. When called, that reader reads each chunk of
	      the bitfield off the incoming cursor into its accumulator, then returns what `inner`
	      returns when given the accumulator as its `flags`; the flags it was called with are
	      ignored
	Effects: building allocates one accumulator table, kept and reused by the returned reader, and
	         separate from the writer's. Calling the reader moves the read cursor by `scope.bytes`
	         plus whatever `inner` reads
	On error: never raises. A bitfield cut short by the end of the packet is rejected by `Buffer`
	          as `truncated`, the missing chunks read as zero, and `inner` still runs
	Requires: called inside a `Buffer.beginRead`, with the cursor at the bitfield. `scope` is the
	          bitfield the node's bits were assigned into
]]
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

--[[
	Does: builds the writer for `node` and for the bitfield `scope` when the node opens one. With
	      no `scope` it is `buildWriter(node)`. With one, a struct that `routeOf` sends down the
	      flagged route gets `flaggedStructWriter`, which writes the bitfield itself as the first
	      bytes of its claim; everything else gets `scopedWriter` around `buildWriter(node)`
	Effects: none of its own. It reads the module-level build flags `fusing` (through `routeOf`)
	         and `blocked` (through the builders it calls)
	On error: raises `[netweave] no writer for a "<kind>"` through `buildWriter` for a kind this
	          file does not know. Build time only, on a layout; never wire data
	Requires: called while a codec is being built, from `Serdes.build` or `Serdes.nodeCodec`,
	          which set `blocked` and `fusing` for the subtree; and every node under `node` has
	          its bit positions (`Ir.lower` or `Ir.patch` has run)

	A node together with the bitfield it opens, when it opens one: the root of a payload, a dynamic
	array's element, a map's key or value. Everything else inherits the enclosing scope and is built
	bare.

	A struct that can be unrolled writes and reads its own bitfield (`flaggedStructWriter`), so it
	is asked first and gets no wrapper. Anything it turns down is the wrapper around whatever
	`buildWriter` makes of it, exactly as before.
]]
local function writerIn(node: Node, scope: Scope?): Writer
	if scope == nil then
		return buildWriter(node)
	end

	local owned = if routeOf(node, scope) == "flagged"
		then flaggedStructWriter(node.fields :: { Field }, scope)
		else nil

	return owned or scopedWriter(scope, buildWriter(node))
end

--[[
	Does: `writerIn`'s mirror: builds the reader for `node` and for the bitfield `scope` when the
	      node opens one — `buildReader(node)` with no scope, `flaggedStructReader` for a struct
	      on the flagged route, `scopedReader` around `buildReader(node)` for everything else.
	      Both ask `routeOf`, so a node's writer and reader always take the same route
	Effects: none of its own. It reads the module-level build flags `fusing` and `blocked`, as
	         `writerIn` does
	On error: raises `[netweave] no reader for a "<kind>"` through `buildReader` for a kind this
	          file does not know. Build time only; never wire data
	Requires: the same as `writerIn`: called while a codec is being built, on a tree whose bit
	          positions are assigned
]]
local function readerIn(node: Node, scope: Scope?): Reader
	if scope == nil then
		return buildReader(node)
	end

	local owned = if routeOf(node, scope) == "flagged" then flaggedStructReader(node, scope) else nil

	return owned or scopedReader(scope, buildReader(node))
end

local function writerFor(node: Node): Writer
	return writerIn(node, node.scope)
end

local function readerFor(node: Node): Reader
	return readerIn(node, node.scope)
end

-- -------------------------------------------------------------------------------------------------
-- Lengths
-- -------------------------------------------------------------------------------------------------

--[[
	Does: builds the function a string, buffer, array or map writer calls with the length it is
	      about to write and a word for the message ("string", "array", …). For an exact length
	      that function writes nothing and only checks; otherwise it checks the length against
	      the declared `min..max` and writes `count - min` as the prefix
	Effects: building reads the module-level `blocked` flag, to pick the `put*` or the `write*`
	         primitive for the prefix. Calling the result appends the prefix to the outgoing buffer
	On error: the result raises `[netweave] <label> must hold exactly N, got M`, or `[netweave]
	          <label> holds M, outside the declared A..B`. The length is the game's own value's;
	          never wire data
	Requires: `node` went through `Ir.lowerLength`, so it has `min` and `max` and either `count`
	          or `lengthStorage` and `lengthOffset`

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

--[[
	Does: builds the function a reader calls to learn a length. For an exact length it returns
	      that number and reads nothing. Otherwise it reads the prefix off the incoming cursor,
	      adds `min` back, and returns the count — or -1 when the count is outside the declared
	      `min..max`
	Effects: calling the result moves the read cursor past the prefix, and can set the
	         `Buffer.reject` slot
	On error: never raises. A count outside `min..max` sets the reject slot to "length out of
	          range" and returns -1. A prefix cut off by the end of the packet is rejected by
	          `Buffer` as `truncated` and reads as zero, so the result is `min`, not -1: a caller
	          cannot tell a refused length from a real one by the sign alone
	Requires: the result is called inside a `Buffer.beginRead`. `node` went through
	          `Ir.lowerLength`

	Returns the count, or -1 when the stream did not justify one. -1 rather than nil so callers
	stay on a single numeric path.
]]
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
	Does: says where a value a writer is about to refuse sat, for the front of its message:
	      `field "<path>"` inside a struct, "this value" at a payload's root or under a caller
	      that gave `Serdes.nodeCodec` no path
	Effects: none; it reads the module-level build flag `fieldPath`
	On error: none
	Requires: called while a codec is being built, so that `fieldPath` describes this subtree —
	          the answer is captured by the writer being built, not asked again per value
]]
local function placeOf(): string
	return if fieldPath then `field "{fieldPath}"` else "this value"
end

--[[
	Does: raises the message for a vector or cframe its writer has just found the peer's reader
	      would refuse, or a color3 with a NaN channel, which no byte can carry. `what` is the
	      kind's name and `problem` the sentence the writer chose
	Effects: none
	On error: always raises `[netweave] <place> holds a <what> <problem>`. The value is the
	          game's; never wire data
	Requires: the caller's own test has already failed; nothing is tested here

	The cold half of the checks in `buildWriter`, kept out of the closures so the hot half is the
	comparisons and one branch that is almost never taken — `refuseField`'s trade.
]]
local function refuseDatatype(place: string, what: string, problem: string): ()
	error(`[netweave] {place} holds a {what} {problem}`)
end

local NOT_FINITE = "with a component that is not finite, which no receiver accepts. A NaN is usually "
	.. "a division by zero or the Unit of a zero vector, and an infinity a division by something "
	.. "near it: check the value where it is computed, before it is sent"

--[[
	Does: builds the sentence for a direction that is not one, with the length the receiver would
	      measure
	Effects: none
	On error: none
	Requires: none
]]
local function notUnit(magnitude: number): string
	return `of length {magnitude} where t.unitVector3 declares a direction, which no receiver `
		.. `accepts. Send value.Unit, and decide what a zero vector means before it gets here — `
		.. `its Unit is NaN`
end

local NAN_CHANNEL = "with a channel that is NaN, and no byte means that. A NaN is usually a division "
	.. "by zero: check the colour where it is computed, before it is sent. A channel outside 0..1 "
	.. "is not this — it is clamped to the scale and sent"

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

--[[
	Does: builds the writer for one number node. When called with a value, that writer checks it
	      against the declared `min..max` (NaN fails), checks that it is whole where the
	      declaration says integer, and writes it at the node's storage: `value - offset` for an
	      ordinary number, the rounded count of steps from `min` for a quantised one. Its `flags`
	      argument is unused
	Effects: building reads the module-level `blocked` flag, to pick the `put*` or the `write*`
	         primitive. Calling the writer appends the storage's bytes to the outgoing buffer
	On error: the writer raises `[netweave] <value> is outside the declared range A..B`, or
	          `[netweave] <value> is not a whole number, and this field is stored as <storage>` —
	          each as `[netweave] field "<path>": <value> is…` when the number sits under a
	          struct field or `Serdes.nodeCodec` was given a path. A value that is not a number
	          at all raises the VM's own comparison error instead ("attempt to compare number <=
	          string"). Always the game's value; never wire data
	Requires: `node` is a number node from `Ir.lowerNumber`. Called while a codec is being built,
	          so that `blocked` and `fieldPath` describe this subtree
]]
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

	--[[ The front of both refusals, made once per writer. With no path it is the bare tag and the
	     messages are what they were; with one, the sentence after it is unchanged, so whatever
	     looks for "300 is outside the declared range" still finds it. ]]
	local front = if fieldPath then `[netweave] field "{fieldPath}": ` else "[netweave] "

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
				error(`{front}{value} is outside the declared range {min}..{max}`)
			end

			write((value - offset) * inverse + 0.5)
		end
	end

	if offset == 0 then
		return function(value: any, _flags: Flags)
			if not (value >= min and value <= max) then
				error(`{front}{value} is outside the declared range {min}..{max}`)
			end

			if integral and value % 1 ~= 0 then
				error(`{front}{value} is not a whole number, and this field is stored as {storage}`)
			end

			write(value)
		end
	end

	return function(value: any, _flags: Flags)
		if not (value >= min and value <= max) then
			error(`{front}{value} is outside the declared range {min}..{max}`)
		end

		if integral and value % 1 ~= 0 then
			error(`{front}{value} is not a whole number, and this field is stored as {storage}`)
		end

		write(value - offset)
	end
end

--[[
	Does: builds the writer for one enum node. When called with a variant's name, that writer
	      sets the bits of the variant's index in the `flags` accumulator it is given. It writes
	      no bytes: an enum's whole value is bits in the enclosing bitfield. A one-variant enum
	      has no bits, so its writer only checks the name
	Effects: calling the writer changes entries of the `flags` table it is handed, and nothing
	         else
	On error: the writer raises `[netweave] "<value>" is not a variant of this enum`, for nil
	          too. The game's value; never wire data
	Requires: the writer is called with the accumulator of the bitfield this node's bits were
	          assigned into, already zeroed — `scopedWriter` does both for a payload, and `Delta`
	          keeps an accumulator of its own for a patch. The bits are OR-ed in, not stored
]]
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
	--[[ The front of a number's refusal, `[netweave] field "<path>": `, where the path is the
	     struct's own (`fieldPath` when the row was made) and then this field's name. ]]
	front: string,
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

	--[[ Everything below is read only by the flagged pair, `flaggedStructWriter` and
	     `flaggedStructReader`, and is at rest in a row the numbers-only pair was given. ]]

	--[[ Bytes this field occupies when it is there: its storage's size, and zero for a boolean or
	     an enum, whose whole value is bits in a bitfield. ]]
	width: number,
	--[[ `t.optional` around the field. `presence` is the optional's own bit; `default` is what an
	     absent one reads as and what the writer does not send, nil when none was declared. ]]
	optional: boolean,
	default: (string | boolean | number)?,
	presence: number,
	--[[ A boolean's bit, or an enum's tag mask *after* the tag has been shifted down, and how far
	     that shift is. ]]
	mask: number,
	shift: number,
	--[[ An enum's two directions, both built once: a variant's name to its tag already shifted into
	     place, so the writer is one lookup and one addition; and the tag back to the name. ]]
	encoded: { [string]: number },
	variants: { string },
}

local NO_VARIANTS: { string } = table.freeze({}) :: any
local NO_ENCODED: { [string]: number } = table.freeze({}) :: any

local BLANK: Row = {
	name = "",
	front = "[netweave] ",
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
	width = 0,
	optional = false,
	default = nil,
	presence = 0,
	mask = 0,
	shift = 0,
	encoded = NO_ENCODED,
	variants = NO_VARIANTS,
}

--[[ What a row is once any optional around it is set aside, continuing `STORAGE_CODE`: one to five
     are a number at that storage, six to eight the same quantised, and these two are the fields
     that are bits rather than bytes. The unrolled bodies below spell them as literals, like the
     storages, so each comparison is against a constant. ]]
local CODE_BOOLEAN = 9
local CODE_ENUM = 10

--[[
	Does: decides whether a struct's fields can be written and read by one of the two unrolled
	      pairs, and if so returns what those pairs need. Three results: the rows, one per field
	      in wire order (nil when the struct cannot be unrolled); the bytes its number fields take
	      when every optional is present, not counting a bitfield of the struct's own; and the
	      index of the bitfield chunk all its flag bits share, or zero when it has none. With
	      `flagged` false only a struct of one to `FUSED_MAX` fixed-size numbers qualifies; with
	      `flagged` true booleans, enums and optionals around any of the three do too
	Effects: none. It allocates a row per field on every call, and is called at build time only
	         — up to three times for each writer or reader of a struct, by `routeOf` and by the
	         builder the route names. It reads the module-level build flag `fieldPath` into each
	         row's `front`, which only a writer's refusal uses
	On error: none; a struct it cannot take is a nil first result
	Requires: with `flagged` true, the fields' bit positions are assigned (`Ir.assignBits`): it
	          reads `chunkIndex`, `mask`, `tagChunks` and `tagMasks` off the nodes

	Every field, or nothing. A struct with one string in it is not half fusable — the offsets after
	that field are not known until it is written — so the test is over the whole struct.

	`flagged` is which of the two unrolled pairs is asking. Without it a row is a fixed-size number
	and anything else is a refusal, which is the question `fusedStructWriter` has asked since
	`PLAN-M4` phase 7. With it three more things are rows (issue #9):

	  * `t.boolean`, which is one bit of a bitfield and no bytes;
	  * `t.enum`, which is a tag in the same bitfield. A single-variant enum has no tag and nothing
	    to say where one would go, and is left to the loop;
	  * `t.optional` around any of those three. Its presence bit is a boolean by another name, and
	    its bytes are there or not, so `at` is where the field starts *if every optional before it is
	    present* and the writer moves its base back by `width` for each one that is not.

	**And every one of those bits has to sit in the same chunk**, which is the third thing returned:
	the chunk's index, or zero for a struct that has no bits at all. A bitfield of more than sixteen
	bits can be several integers (`Ir.bitChunks`), and a struct whose flags are spread over two of
	them would need a table store per flag — which is what the loop already does. Inside one chunk
	the unroll gathers them in a register and stores once. `bench/fused.luau`'s exact-length shape
	is sixteen rows in a 48-bit field, and exactly one of them lands across the boundary.
]]
local function rowsOf(fields: { Field }, flagged: boolean): ({ Row }?, number, number)
	local count = #fields

	if count == 0 or count > FUSED_MAX then
		return nil, 0, 0
	end

	local rows: { Row } = sized(count)
	local at = 0
	local shared = 0

	local function joins(chunk: number): boolean
		if shared ~= 0 and shared ~= chunk then
			return false
		end

		shared = chunk
		return true
	end

	for index, field in fields do
		local outer = field.node
		local optional = outer.kind == "optional"
		local node = if optional then outer.inner :: Node else outer
		local kind = node.kind

		if (optional or kind ~= "number") and not flagged then
			return nil, 0, 0
		end

		local row = table.clone(BLANK)
		row.name = field.name
		row.front = if fieldPath
			then `[netweave] field "{fieldPath}.{field.name}": `
			else `[netweave] field "{field.name}": `
		row.at = at

		if optional then
			if not joins(outer.chunkIndex :: number) then
				return nil, 0, 0
			end

			row.optional = true
			row.default = outer.default
			row.presence = outer.mask :: number
		end

		if kind == "number" then
			local size = node.fixedSize
			local storage = node.storage
			local code = if storage then STORAGE_CODE[storage] else nil

			--[[ A storage with no code is one the branch chain below cannot name, and the fallback is
			     the general writer rather than a guess: `Ir.lowerNumber` produces five of the eight, and
			     a sixth arriving later must be added there deliberately or it keeps today's speed. ]]
			if size == nil or size == 0 or node.bits ~= 0 or code == nil then
				return nil, 0, 0
			end

			--[[ A `u53` or `i53` whose range did not narrow is carried in an `f64` and still has to be a
			     whole number, which is a check the unroll below does not make. Folding it in would be a
			     test per field on every struct in the library for a shape few have — the same trade the
			     quantised arms are the answer to, and here the honest answer is the loop writer, which
			     asks it already. ]]
			if node.whole and FRACTIONAL[storage :: string] then
				return nil, 0, 0
			end

			local min = node.min :: number
			local max = node.max :: number
			local step = node.step

			row.min = min
			row.max = max
			row.lo = if storage == "f32" then asF32(min) else min
			row.hi = if storage == "f32" then asF32(max) else max
			row.offset = node.offset :: number
			row.scale = if step then 1 / step else 1
			row.unit = step or 1
			row.integral = node.whole == true
			--[[ `code == nil` above rejects a node with no storage, so this is narrowed by that guard
			     rather than by the annotation; the solver does not carry the narrowing across the
			     assignment. ]]
			row.storage = storage :: Encoding
			--[[ Quantised codes are the plain ones plus five, so the chain keeps `u8` first and a field
			     that is not quantised never reaches the three arms that are. ]]
			row.code = if step then code + 5 else code
			row.width = size

			at += size
		elseif kind == "boolean" then
			if not joins(node.chunkIndex :: number) then
				return nil, 0, 0
			end

			row.code = CODE_BOOLEAN
			row.mask = node.mask :: number
		elseif kind == "enum" then
			local bits = node.bits
			local chunks = node.tagChunks
			local masks = node.tagMasks

			if bits == 0 or chunks == nil or masks == nil then
				return nil, 0, 0
			end

			for bit = 1, bits do
				if not joins(chunks[bit]) then
					return nil, 0, 0
				end
			end

			--[[ Bits are handed out in order (`Ir.assignBits`), so inside one chunk the tag is a run
			     and its lowest bit says where the run starts. ]]
			local shift = bit32.countrz(masks[1])
			local encoded: { [string]: number } = {}

			for name, position in node.lookup :: { [string]: number } do
				encoded[name] = bit32.lshift(position - 1, shift)
			end

			row.code = CODE_ENUM
			row.shift = shift
			row.mask = bit32.lshift(1, bits) - 1
			row.encoded = encoded
			row.variants = node.variants :: { string }
		else
			return nil, 0, 0
		end

		rows[index] = row
	end

	return rows, at, shared
end

--[[
	Does: names the route a node's writer and reader take. "numbers": a struct of fixed-size
	      numbers with no bitfield of its own, for `fusedStructWriter` and its reader. "flagged":
	      a struct `rowsOf` accepts with booleans, enums and optionals, whose own bitfield, if it
	      opens one (`scope`), is a single chunk. "loop": everything else, including every node
	      that is not a struct — one closure per field
	Effects: none. It reads the module-level `fusing` flag, so the answer for one node differs
	         between a `Serdes.build` given `"none"` or `"flagged"` and an ordinary one
	On error: none
	Requires: the node's bit positions are assigned, for `rowsOf`. Outside a build `fusing` is
	          `"all"`, which is what `Serdes.pathOf` relies on

	Which of the three a struct gets, asked in one place so that the four that build one — a writer
	and a reader, each with and without a bitfield of the struct's own — cannot come to different
	answers, and so that `Serdes.pathOf` reports the answer rather than a second derivation of it.

	`scope` is the bitfield the struct opens, when it opens one. A struct that does is never a
	struct of numbers, since a bitfield means it has flags.
]]
function routeOf(node: Node, scope: Scope?): Route
	local fields = node.fields

	if node.kind ~= "struct" or fields == nil or fusing == "none" then
		return "loop"
	end

	if fusing == "all" and scope == nil and rowsOf(fields, false) then
		return "numbers"
	end

	--[[ An owned bitfield has to be one integer, which is `flaggedStructWriter`'s own test and is
	     repeated here so the answer and the builder agree. ]]
	if rowsOf(fields, true) and (scope == nil or #scope.chunks == 1) then
		return "flagged"
	end

	return "loop"
end

--[[
	Does: raises the message for a field value one of the unrolled struct writers has just found
	      wrong. It works out which message from the row and the value, and never returns
	Effects: none
	On error: always raises, one of: `[netweave] field "<name>" is missing` (nil), `[netweave] a
	          boolean field was given <type>`, `[netweave] "<value>" is not a variant of this
	          enum`, `[netweave] field "<path>": <value> is outside the declared range A..B`,
	          and otherwise `[netweave] field "<path>": <value> is not a whole number, and this
	          field is stored as <storage>`. The value is the game's; never wire data
	Requires: the caller's own test has already failed for `value`. This does not test wholeness
	          itself: a number row's value that is in range gets the whole-number message
	          whatever it is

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

	--[[ The two rows that are not numbers, in `buildWriter`'s and `enumWriter`'s words. Before the
	     comparison below, because that comparison is not one a boolean or a string can be put to. ]]
	if row.code == CODE_BOOLEAN then
		error(`[netweave] a boolean field was given {typeof(value)}`)
	end

	if row.code == CODE_ENUM then
		error(`[netweave] "{tostring(value)}" is not a variant of this enum`)
	end

	if not (value >= row.min and value <= row.max) then
		error(`{row.front}{value} is outside the declared range {row.min}..{row.max}`)
	end

	error(`{row.front}{value} is not a whole number, and this field is stored as {row.storage}`)
end

--[[
	Does: builds the unrolled writer for a struct of one to `FUSED_MAX` fixed-size numbers, or
	      returns nil when `rowsOf` says the struct is not one. When called with a table, that
	      writer takes all of the struct's bytes in one `Buffer.claim`, then for each field in
	      wire order reads `value[name]`, checks it (present, inside `min..max`, whole where the
	      declaration says integer) and writes it at its fixed offset inside the claim with the
	      `buffer.write*` primitive named in the body. Its `flags` argument is unused: a struct of
	      numbers has no flags
	Effects: none at build time. Calling the writer moves the outgoing cursor by the struct's
	         whole size before the first field is checked — or the block cursor, inside a block
	On error: the writer raises through `refuseField`: `field "<name>" is missing`, `<value> is
	          outside the declared range A..B`, or `<value> is not a whole number…`. A field that
	          is not a number, or a value that is not a table, raises the VM's own error instead
	          ("attempt to compare…", "attempt to index…"). The claimed bytes stay claimed and
	          only partly written; the caller rewinds. Always the game's value; never wire data
	Requires: none at build time. The writer needs nothing but an outgoing buffer, and works
	          inside a block or outside one
]]
local function fusedStructWriter(fields: { Field }): Writer?
	local rows, size = rowsOf(fields, false)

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

-- -------------------------------------------------------------------------------------------------
-- A struct of numbers and flags, written in one claim
-- -------------------------------------------------------------------------------------------------

--[[
	Does: builds the unrolled writer for a struct of up to `FUSED_MAX` numbers, booleans, enums
	      and optionals around those, or returns nil when `rowsOf` says the struct is not one, or
	      when `scope` is a bitfield of more than one chunk. `scope` is the bitfield the struct
	      itself opens, nil when its flags belong to a bitfield further out. When called with a
	      table, the writer claims the struct's largest size in one `Buffer.claim` — its own
	      bitfield first, when it has one — and walks the fields in wire order: an optional that
	      is nil or equal to its default writes nothing and moves every later offset back by its
	      width; a number is checked and written; a boolean, an enum and a present optional add
	      their bits to one integer. At the end it gives back the bytes absent optionals did not
	      use (`Buffer.release`) and stores the integer once: into its own bitfield at the start
	      of the claim, or OR-ed into `flags[chunk]` of the accumulator it was handed
	Effects: none at build time. Calling the writer moves the outgoing cursor by the bytes
	         written (it moves forward by the largest size and back by the release), and with no
	         `scope` changes one entry of the `flags` table it is given
	On error: the writer raises through `refuseField`: a missing field, a number out of range or
	          not whole, a boolean field given something else, a name that is no variant. A value
	          of the wrong type on a number field, or a value that is not a table, raises the VM's
	          own error. Either way the claim is left as it was — nothing released, no bits
	          stored — and the caller rewinds. Always the game's value; never wire data
	Requires: the fields' bit positions are assigned. With no `scope`, the writer has to be
	          handed the accumulator of the bitfield those bits were assigned into. A struct with
	          an optional number must not be inside a block, because releasing there leaves the
	          block short; the layout guarantees it, since such a struct has no fixed size

	Issue #9. `fusedStructWriter` above takes a struct only when every field is a fixed-size number,
	so one `t.boolean`, one `t.enum` or one `t.optional` sent the whole struct to the loop — and a
	row of game state is a few numbers, an alive flag and a state enum more often than it is anything
	else. This is the same unroll for those structs: one claim, the primitive named at the call
	site, and three more things a slot can be.

	**The wire does not move.** A flag was never a byte of the struct: it is a bit in a bitfield
	that is reserved ahead of the values and patched after them (`scopedWriter`), and this puts the
	same bits in the same places. What changes is who gathers them and how often they are stored.
	`tests/fused_runtime.luau` builds every shape both ways from one layout and compares the buffers.

	**The bits are gathered in a register and stored once.** `rowsOf` only answers when every flag
	the struct owns is in one chunk, so they are one integer, and there are two places it can go:

	  * the struct opened the bitfield itself — it is the root of a payload, or an element of a
	    counted array or a map — and `scope` says so. Then the bitfield is the first bytes of the
	    claim and is written with everything else, which is the shape the issue asked for: *the flag
	    byte written once, at a known offset*. There is no `scopedWriter` around such a struct at
	    all, and that is three calls a row that are not made: the wrapper, its `reserve`, and the
	    patch it fetched from a table.
	  * the bitfield belongs to something further out — a struct inside a struct, or a position of
	    an exact-length array — and the integer is `bor`ed into that scope's accumulator, one table
	    store a struct where the per-field closures made one a flag.

	Gathered with `+`, not `bor`: every mask here is a distinct bit handed out once by
	`Ir.assignBits` and each slot adds its own at most once, so the sum *is* the union, and an
	addition is an instruction where `bor` is a call the VM has to recognise.

	**Why this is a second function rather than three more arms in the first.** A flag row cannot
	reach the range check a number row starts with — `true >= 0` raises — so the kind has to be
	asked before it, and an optional before that. That is three tests a slot, and
	`bench/fused.luau` prices them by sending `move`, a struct of five numbers, through this writer
	instead of the one above (`Serdes.build`'s second argument). The header of that file records
	what it printed; the rule it is held to is the one the quantised arms were held to in `Row` —
	a plain field pays nothing for a feature it does not use.

	Two things here have no counterpart above.

	An **optional number** makes the struct one of several sizes. The offsets are computed as if
	every optional were present and the claim is for that size; an absent one moves the base back
	by its width, so every offset after it lands where the loop would have put it, and what was not
	used is handed back in one `Buffer.release` at the end. Measuring first instead is a second
	walk over the fields of every packet to save a call on the ones with something absent. Such a
	struct is never inside a block — an optional number's `fixedSize` is nil and that reaches the
	root (`Ir.lower`) — so the claim is always the end of the buffer and releasing its tail is
	safe.

	The **early exits are `break`, not `return`**, out of a `repeat` that runs once, because the
	release and the store have to happen whichever arity the struct stops at, and the alternative is
	the same dozen lines written eight times.
]]
function flaggedStructWriter(fields: { Field }, scope: Scope?): Writer?
	local rows, size, chunk = rowsOf(fields, true)

	if rows == nil then
		return nil
	end

	local count = #rows

	--[[ Where the gathered bits go: nowhere (0), into the enclosing scope's accumulator (1), or
	     into this struct's own bitfield as a `u8`, `u16` or `u32` (2, 3, 4). A number for the reason
	     a storage is one — the store below has to be a branch to a named primitive. ]]
	local own = 0
	local mode = if chunk == 0 then 0 else 1

	if scope then
		--[[ A bitfield of three bytes, or of more than four, is more than one integer, and the
		     register this unroll gathers into is one. `scopedWriter` and the loop take those.

		     `rowsOf` has already said no to every such struct — all of an owned bitfield's bits
		     belong to its rows, so two chunks are two chunks of rows — and removing this test
		     changes no behaviour (measured, `tests/fused_runtime.luau`). It stays because the store
		     at the end is only right for one, two and four bytes, and that should not rest on an
		     argument made in another function. ]]
		if #scope.chunks ~= 1 then
			return nil
		end

		own = scope.bytes
		mode = if own == 1 then 2 elseif own == 2 then 3 else 4
	end

	size += own

	local r1, r2 = rows[1], rows[2] or BLANK
	local r3, r4 = rows[3] or BLANK, rows[4] or BLANK
	local r5, r6 = rows[5] or BLANK, rows[6] or BLANK
	local r7, r8 = rows[7] or BLANK, rows[8] or BLANK

	local n1, a1, i1, o1, s1, lo1, hi1 = r1.name, r1.at + own, r1.integral, r1.offset, r1.code, r1.min, r1.max
	local k1, w1, q1, d1, p1 = r1.scale, r1.width, r1.optional, r1.default, r1.presence
	local m1, e1 = r1.mask, r1.encoded
	local n2, a2, i2, o2, s2, lo2, hi2 = r2.name, r2.at + own, r2.integral, r2.offset, r2.code, r2.min, r2.max
	local k2, w2, q2, d2, p2 = r2.scale, r2.width, r2.optional, r2.default, r2.presence
	local m2, e2 = r2.mask, r2.encoded
	local n3, a3, i3, o3, s3, lo3, hi3 = r3.name, r3.at + own, r3.integral, r3.offset, r3.code, r3.min, r3.max
	local k3, w3, q3, d3, p3 = r3.scale, r3.width, r3.optional, r3.default, r3.presence
	local m3, e3 = r3.mask, r3.encoded
	local n4, a4, i4, o4, s4, lo4, hi4 = r4.name, r4.at + own, r4.integral, r4.offset, r4.code, r4.min, r4.max
	local k4, w4, q4, d4, p4 = r4.scale, r4.width, r4.optional, r4.default, r4.presence
	local m4, e4 = r4.mask, r4.encoded
	local n5, a5, i5, o5, s5, lo5, hi5 = r5.name, r5.at + own, r5.integral, r5.offset, r5.code, r5.min, r5.max
	local k5, w5, q5, d5, p5 = r5.scale, r5.width, r5.optional, r5.default, r5.presence
	local m5, e5 = r5.mask, r5.encoded
	local n6, a6, i6, o6, s6, lo6, hi6 = r6.name, r6.at + own, r6.integral, r6.offset, r6.code, r6.min, r6.max
	local k6, w6, q6, d6, p6 = r6.scale, r6.width, r6.optional, r6.default, r6.presence
	local m6, e6 = r6.mask, r6.encoded
	local n7, a7, i7, o7, s7, lo7, hi7 = r7.name, r7.at + own, r7.integral, r7.offset, r7.code, r7.min, r7.max
	local k7, w7, q7, d7, p7 = r7.scale, r7.width, r7.optional, r7.default, r7.presence
	local m7, e7 = r7.mask, r7.encoded
	local n8, a8, i8, o8, s8, lo8, hi8 = r8.name, r8.at + own, r8.integral, r8.offset, r8.code, r8.min, r8.max
	local k8, w8, q8, d8, p8 = r8.scale, r8.width, r8.optional, r8.default, r8.presence
	local m8, e8 = r8.mask, r8.encoded

	return function(value: any, flags: Flags)
		local out, base = claim(size)
		local at = base
		local bits = 0

		repeat
			local v1 = value[n1]

			if q1 and (v1 == nil or v1 == d1) then
				at -= w1
			else
				if s1 <= 8 then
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
				elseif s1 == 9 then
					if v1 == true then
						bits += m1
					elseif v1 ~= false then
						refuseField(r1, v1)
					end
				else
					local tag1 = e1[v1]

					if tag1 == nil then
						refuseField(r1, v1)
					end

					bits += tag1
				end

				if q1 then
					bits += p1
				end
			end

			if count < 2 then
				break
			end

			local v2 = value[n2]

			if q2 and (v2 == nil or v2 == d2) then
				at -= w2
			else
				if s2 <= 8 then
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
				elseif s2 == 9 then
					if v2 == true then
						bits += m2
					elseif v2 ~= false then
						refuseField(r2, v2)
					end
				else
					local tag2 = e2[v2]

					if tag2 == nil then
						refuseField(r2, v2)
					end

					bits += tag2
				end

				if q2 then
					bits += p2
				end
			end

			if count < 3 then
				break
			end

			local v3 = value[n3]

			if q3 and (v3 == nil or v3 == d3) then
				at -= w3
			else
				if s3 <= 8 then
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
				elseif s3 == 9 then
					if v3 == true then
						bits += m3
					elseif v3 ~= false then
						refuseField(r3, v3)
					end
				else
					local tag3 = e3[v3]

					if tag3 == nil then
						refuseField(r3, v3)
					end

					bits += tag3
				end

				if q3 then
					bits += p3
				end
			end

			if count < 4 then
				break
			end

			local v4 = value[n4]

			if q4 and (v4 == nil or v4 == d4) then
				at -= w4
			else
				if s4 <= 8 then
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
				elseif s4 == 9 then
					if v4 == true then
						bits += m4
					elseif v4 ~= false then
						refuseField(r4, v4)
					end
				else
					local tag4 = e4[v4]

					if tag4 == nil then
						refuseField(r4, v4)
					end

					bits += tag4
				end

				if q4 then
					bits += p4
				end
			end

			if count < 5 then
				break
			end

			local v5 = value[n5]

			if q5 and (v5 == nil or v5 == d5) then
				at -= w5
			else
				if s5 <= 8 then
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
				elseif s5 == 9 then
					if v5 == true then
						bits += m5
					elseif v5 ~= false then
						refuseField(r5, v5)
					end
				else
					local tag5 = e5[v5]

					if tag5 == nil then
						refuseField(r5, v5)
					end

					bits += tag5
				end

				if q5 then
					bits += p5
				end
			end

			if count < 6 then
				break
			end

			local v6 = value[n6]

			if q6 and (v6 == nil or v6 == d6) then
				at -= w6
			else
				if s6 <= 8 then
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
				elseif s6 == 9 then
					if v6 == true then
						bits += m6
					elseif v6 ~= false then
						refuseField(r6, v6)
					end
				else
					local tag6 = e6[v6]

					if tag6 == nil then
						refuseField(r6, v6)
					end

					bits += tag6
				end

				if q6 then
					bits += p6
				end
			end

			if count < 7 then
				break
			end

			local v7 = value[n7]

			if q7 and (v7 == nil or v7 == d7) then
				at -= w7
			else
				if s7 <= 8 then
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
				elseif s7 == 9 then
					if v7 == true then
						bits += m7
					elseif v7 ~= false then
						refuseField(r7, v7)
					end
				else
					local tag7 = e7[v7]

					if tag7 == nil then
						refuseField(r7, v7)
					end

					bits += tag7
				end

				if q7 then
					bits += p7
				end
			end

			if count < 8 then
				break
			end

			local v8 = value[n8]

			if q8 and (v8 == nil or v8 == d8) then
				at -= w8
			else
				if s8 <= 8 then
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
				elseif s8 == 9 then
					if v8 == true then
						bits += m8
					elseif v8 ~= false then
						refuseField(r8, v8)
					end
				else
					local tag8 = e8[v8]

					if tag8 == nil then
						refuseField(r8, v8)
					end

					bits += tag8
				end

				if q8 then
					bits += p8
				end
			end
		until true

		if at ~= base then
			release(base - at)
		end

		if mode == 1 then
			flags[chunk] = bor(flags[chunk], bits)
		elseif mode == 2 then
			buffer.writeu8(out, base, bits)
		elseif mode == 3 then
			buffer.writeu16(out, base, bits)
		elseif mode == 4 then
			buffer.writeu32(out, base, bits)
		end
	end
end

--[[
	Does: builds the writer for a union node, and one writer per branch inside it. When called
	      with `{ tag = name, value = payload }`, that writer sets the bits of the branch's index
	      in `flags` — none for a one-branch union — and then calls that branch's writer with
	      `value.value` and the same `flags`
	Effects: building builds every branch's writer, bare: a branch opens no bitfield of its own.
	         Calling the writer changes entries of the `flags` table it is handed, and writes
	         whatever the chosen branch writes
	On error: the writer raises `[netweave] a union field was given <type>, and it takes a tag
	          and a value…` for anything but a table, `[netweave] "<tag>" is not a branch of this
	          union` for an unknown or missing tag, and whatever the branch's writer raises. The
	          game's value; never wire data. Building raises what `buildWriter` raises
	Requires: called while a codec is being built. The writer is called with the accumulator of
	          the bitfield this node's bits were assigned into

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

--[[
	Does: builds the writer for a struct whose flags, if it has any, live in a bitfield further
	      out. It asks `routeOf` first and returns `fusedStructWriter`'s or `flaggedStructWriter`'s
	      closure when the struct can be unrolled. Otherwise it builds one writer per field and
	      returns the loop: when called with a table, it reads each field by name in wire order
	      (sorted names) and hands it to that field's writer with the same `flags`
	Effects: building reads the module-level `fusing` flag through `routeOf`, and for the loop
	         sets the module-level `fieldPath` to each field's dotted path while that field's
	         writer is built, then puts back what it held. Calling the loop writes whatever the
	         fields' writers write, and passes `flags` on to them
	On error: the loop raises `[netweave] field "<name>" is missing` for a nil field that is not
	          an optional, and whatever a field's writer raises; a value that is not a table
	          raises the VM's "attempt to index…". Fields before the bad one are already in the
	          buffer, and the caller rewinds. The game's value; never wire data
	Requires: called while a codec is being built, on a node whose bit positions are assigned. A
	          struct that opens its own bitfield comes through `writerIn`, which wraps this
]]
local function structWriter(node: Node): Writer
	local fields = node.fields :: { Field }
	local count = #fields

	local route = routeOf(node, nil)
	local fused = if route == "numbers"
		then fusedStructWriter(fields)
		elseif route == "flagged" then flaggedStructWriter(fields, nil)
		else nil

	if fused then
		return fused
	end

	local names: { string } = sized(count)
	local writers: { Writer } = sized(count)
	local required: { boolean } = sized(count)

	--[[ Each field's writer is built with the path down to it, and the path is put back for
	     whatever is built after this struct. The unrolled routes above build no writer of their
	     own for a field — their rows are numbers, booleans and enums — so only the loop names. ]]
	local outerPath = fieldPath

	for index, field in fields do
		names[index] = field.name
		fieldPath = if outerPath then `{outerPath}.{field.name}` else field.name
		writers[index] = buildWriter(field.node)
		required[index] = field.node.kind ~= "optional"
	end

	fieldPath = outerPath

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

--[[
	Does: builds the writer for an array node, in one of four shapes. An exact length of zero: a
	      writer that writes nothing and builds no writer for the element. Exact length with
	      flags in the element: one writer per position, each with bit slots of its own in the enclosing
	      bitfield. Exact length without: one element writer, called for positions 1 to the
	      count. Variable length: checks `#value` against the declared range, writes it as the
	      prefix, then writes `#value` elements — each with a bitfield of its own when the element
	      has flags. An exact-length array checks `#value` against the count unless its element is
	      an optional, where every position is written and `#` is never asked
	Effects: building builds the element's writer, or one per position. Calling the writer
	         appends the prefix and the elements to the outgoing buffer
	On error: the writer raises `[netweave] array must hold exactly N, got M` or `[netweave] array
	          holds M, outside the declared A..B` through `lengthWriter`, and whatever an
	          element's writer raises — for a hole in the list, that writer's message for nil. A
	          value that is not a table raises the VM's "attempt to get length of…", or, for a
	          zero-length array of optionals, `[netweave] an array field was given <type>`. The
	          game's value; never wire data
	Requires: called while a codec is being built, on a node whose bit positions are assigned
]]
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

	--[[
		An exact length of zero writes nothing, and **builds nothing from its element**. `Ir` gives
		that element no bit position, because the array has no position to give one to, so a writer
		built from it would be a closure over nil masks — which is what this was for an element
		with flags until the M6 audit (CODEC-4): `{}`, the only legal value, was refused as "a
		boolean field was given nil".

		The length is still asked, for the message a list with something in it deserves. An array
		of optionals is never measured (see above), so there the one thing left to refuse is a value
		that is not a table at all — which the loop below would have found by indexing it, and with
		no position to index would otherwise pass `check`, and so `nw.validate`, as an empty list.
	]]
	if exact == 0 then
		return function(value: any, _flags: Flags)
			if not sparse then
				writeLength(#value, "array")
			elseif type(value) ~= "table" then
				error(`[netweave] an array field was given {typeof(value)}`)
			end
		end
	end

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

--[[
	Does: builds the writer for a map node (and a set, which is a map whose value is a literal).
	      When called with a table, that writer counts the entries in one pass, checks the count
	      against the node's `min..max` and writes it as the prefix, then walks the table again
	      writing each key and then its value. Entries go out in the order the table iterates,
	      which is not a defined order; the reader rebuilds a table, so the order carries nothing
	Effects: building builds the key's and the value's writers, each with a bitfield of its own
	         when it has flags. Calling the writer appends the prefix and the entries to the
	         outgoing buffer
	On error: the writer raises `[netweave] map holds M, outside the declared A..B` (or `must hold
	          exactly N, got M`) through `lengthWriter` — where B is the smaller of the declared
	          maximum and the number of values the key can take — and whatever a key's or a
	          value's writer raises. A value that is not a table raises the VM's "attempt to
	          iterate over…". The game's value; never wire data
	Requires: called while a codec is being built, on a node whose bit positions are assigned
]]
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

--[[
	Does: builds the writer for one node, by kind, and returns it: a function of `(value, flags)`
	      that appends the value's bytes to the outgoing buffer and sets its bits in `flags`. The
	      node is built bare — if it opens a bitfield of its own, `writerIn` is the caller that
	      adds it. What each kind's writer does when called:
	        boolean   sets its bit for true, nothing for false; no bytes
	        number    `numberWriter`
	        string    checks the length, then UTF-8 and the anchored pattern when declared;
	                  writes the length prefix and the bytes
	        buffer    checks the length; writes the prefix and the bytes
	        vector2, vector3   bare: checks every component is a finite `f32`, then two or three
	                  `f32`. With a component schema: each axis through that number's writer,
	                  so its range is checked. A `unitVector3` also checks its length is 1
	                  within the tolerance the reader allows — of the value bare or with a float
	                  component, of the value as its steps will carry it with a quantised one
	        color3    checks no channel is NaN; then three bytes, each channel times 255,
	                  rounded and clamped to 0..255 — an infinity is the end of the scale
	        cframe    bare: checks position and axis-angle are six finite `f32`, then writes
	                  them. With a component schema: position through the component's writer,
	                  a check that the rotation is finite, then the rotation as a quaternion
	                  with its largest component dropped — two bits in `flags` saying which,
	                  and three `i16`
	        instance  checks it is an Instance, of the declared class, inside the declared
	                  container; appends it to the sidecar (`Buffer.writeInstance`), no bytes
	        enum      `enumWriter`
	        literal   checks the value is the declared constant; writes nothing
	        optional  nil, or a value equal to the declared default, writes nothing and leaves
	                  the presence bit clear; anything else sets the bit and goes to the inner
	                  writer
	        array, map, struct, union   `arrayWriter`, `mapWriter`, `structWriter`, `unionWriter`
	Effects: building reads the module-level `blocked` flag, to pick `put*` or `write*` for the
	         bytes of a string, buffer, vector, color3 and cframe, reads `fieldPath` into the
	         vector, color3 and cframe writers' messages, and builds the writers of every
	         node below. Calling a writer moves the outgoing cursor, may append to the outgoing
	         sidecar (which then holds the Instance until `Buffer.take` or `Buffer.rollback`), and
	         changes entries of the `flags` table it is handed
	On error: building raises `[netweave] no writer for a "<kind>"` for a kind not listed above —
	          a layout bug, never wire data. A writer raises a `[netweave] …` message for a value
	          its schema forbids: a boolean field given something else, a length outside its
	          range, a string that is not valid UTF-8 or does not match its pattern, a nil or
	          non-Instance or wrong-class or outside-the-container instance, a value that is not
	          the literal. A value of the wrong Luau type mostly raises the VM's own error
	          instead. ~~Three things are not refused here although the peer's reader refuses or
	          changes them: a bare vector or cframe with a non-finite component, a `unitVector3`
	          that is not unit length, and a color3 channel outside 0..1 (clamped; a NaN channel
	          is stored as 0, measured under lune).~~ Since the M6 audit (DOC-2) these raise, as
	          `[netweave] field "<path>" holds a <kind> …` — or `this value holds…` with no
	          struct above — through `refuseDatatype`: a vector or cframe with a component that
	          is not finite, a `unitVector3` whose length the reader would refuse, and a color3
	          with a NaN channel. A finite color3 channel outside 0..1 is still clamped and not
	          refused: that is a lossy encoding, as a quantised number is, and no reader refuses
	          a byte of it. Whatever was written before a raise stays in the buffer and the
	          caller rewinds. Always the game's value; never wire data
	Requires: called while a codec is being built (`blocked` and `fieldPath` set for this
	          subtree), on a node whose bit positions are assigned. A writer has to be handed
	          the accumulator of the bitfield its node's bits were assigned into; the kinds with
	          no bits ignore it. A `unitVector3` with a quantised component builds a `Vector3`
	          to measure, so that writer runs only where `Vector3` exists, as every vector
	          reader does
]]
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
		local place = placeOf()

		--[[
			**The writer refuses what the reader refuses** (M6 audit DOC-2 and REPL-2; M4 report
			finding 23, left open for the bare datatypes).

			Bare, this was two `f32` calls and nothing else, and the reader on the other side asks
			`isFinite` of both. So a NaN — the Unit of a zero vector, a division — passed `check`,
			passed `nw.validate`, was written, and was refused on arrival by every peer that got it;
			on a replicated channel the store still held it, so every answer to the resync was
			refused again. The value came from game code, which is where a bad value is supposed to
			raise (the header of this file), with the field it sat in.

			A named component needs none of this: it is a number writer, whose range check refuses
			NaN and both infinities already.
		]]
		return function(value: any, _flags: Flags)
			local x, y = value.X, value.Y

			if not (fitsF32(x) and fitsF32(y)) then
				refuseDatatype(place, "vector2", NOT_FINITE)
			end

			f32(x)
			f32(y)
		end
	elseif kind == "vector3" then
		local component = node.element
		local unit = node.unit
		local place = placeOf()

		if component then
			local axis = buildWriter(component)
			local step = component.step

			if unit then
				--[[
					The same slack the reader allows, asked of the same vector the reader will hold.

					A quantised component does not carry the value it was given: it carries the
					nearest step, and the reader measures the length of *that*. So the steps are
					taken here the way `numberWriter` takes them and turned back the way
					`numberReader` does, and the vector is built and measured the way the reader
					builds and measures it — a second derivation of "close enough to unit" would
					agree with the reader everywhere except at the edge, which is where a relayed
					direction sits: one that arrived a full slack off unit and is sent on unchanged.

					A component that is not quantised arrives as the `f32` a `Vector3` already
					holds, so the value's own length is the length the reader will measure.
				]]
				local slack = UNIT_TOLERANCE + if step then math.sqrt(3) * step / 2 else 0
				local offset = component.offset :: number
				local inverse = if step then 1 / step else 1
				local scale = step or 1

				return function(value: any, flags: Flags)
					local x, y, z = value.X, value.Y, value.Z
					local magnitude: number

					if step then
						magnitude = Vector3.new(
							math.floor((x - offset) * inverse + 0.5) * scale + offset,
							math.floor((y - offset) * inverse + 0.5) * scale + offset,
							math.floor((z - offset) * inverse + 0.5) * scale + offset
						).Magnitude
					else
						magnitude = value.Magnitude
					end

					--[[ Written so that a NaN length passes: it comes from a NaN component, and the
					     component's own writer below names that with its range. ]]
					if math.abs(magnitude - 1) > slack then
						refuseDatatype(place, "vector3", notUnit(magnitude))
					end

					axis(x, flags)
					axis(y, flags)
					axis(z, flags)
				end
			end

			return function(value: any, flags: Flags)
				axis(value.X, flags)
				axis(value.Y, flags)
				axis(value.Z, flags)
			end
		end

		local f32: (value: number) -> () = if blocked then putF32 else writeF32

		if unit then
			return function(value: any, _flags: Flags)
				local x, y, z = value.X, value.Y, value.Z

				if not (fitsF32(x) and fitsF32(y) and fitsF32(z)) then
					refuseDatatype(place, "vector3", NOT_FINITE)
				end

				--[[ The reader's own question, of the same three `f32`: it builds
				     `Vector3.new(x, y, z)` from what was written and asks its `Magnitude`. ]]
				local magnitude = value.Magnitude

				if math.abs(magnitude - 1) > UNIT_TOLERANCE then
					refuseDatatype(place, "vector3", notUnit(magnitude))
				end

				f32(x)
				f32(y)
				f32(z)
			end
		end

		return function(value: any, _flags: Flags)
			local x, y, z = value.X, value.Y, value.Z

			if not (fitsF32(x) and fitsF32(y) and fitsF32(z)) then
				refuseDatatype(place, "vector3", NOT_FINITE)
			end

			f32(x)
			f32(y)
			f32(z)
		end
	elseif kind == "color3" then
		local u8: (value: number) -> () = if blocked then putU8 else writeU8
		local place = placeOf()

		--[[
			Each channel times 255, rounded and clamped to 0..255. The clamp stays: a Roblox
			`Color3` channel above 1 is legal and used — an overbright light, neon — and three
			bytes carrying the nearest colour they can is a lossy encoding like a quantised
			number's, not a value a reader refuses. No reader refuses a byte of a color3, so
			"the writer refuses what the reader refuses" (DOC-2) asks nothing here, and a game
			sending `Color3.new(2, 0, 0)` gets pure red on the other side as it always did. An
			infinity clamps to the end of the scale the same way.

			NaN is the one channel refused, since the M6 audit: no byte means it, and the clamp
			did not notice — `math.clamp` of a NaN is a NaN, and the byte store made 0 of it,
			measured under lune. A colour that arrives as something its sender did not hold and
			could not have predicted is the silent corruption the header of this file gives as
			the reason writers raise.
		]]
		return function(value: any, _flags: Flags)
			local r, g, b = value.R, value.G, value.B

			if r ~= r or g ~= g or b ~= b then
				refuseDatatype(place, "color3", NAN_CHANNEL)
			end

			u8(math.clamp(math.round(r * 255), 0, 255))
			u8(math.clamp(math.round(g * 255), 0, 255))
			u8(math.clamp(math.round(b * 255), 0, 255))
		end
	elseif kind == "cframe" then
		local component = node.element

		if component then
			local axis = buildWriter(component)
			local chunks = node.tagChunks :: { number }
			local masks = node.tagMasks :: { number }
			local i16: (value: number) -> () = if blocked then putI16 else writeI16
			local place = placeOf()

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

				--[[ A rotation that is not a number has no largest component to drop: every
				     comparison below is false, and what the three `i16` then hold is whatever the
				     store makes of NaN — a rotation nobody sent, or one the reader refuses as not
				     a unit quaternion. The position is the component writer's to refuse. One sum,
				     because NaN and an infinity both survive an addition. ]]
				local sum = qx + qy + qz + qw

				if sum - sum ~= 0 then
					refuseDatatype(place, "cframe", NOT_FINITE)
				end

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
		local place = placeOf()

		return function(value: any, _flags: Flags)
			local position = value.Position
			local px, py, pz = position.X, position.Y, position.Z

			--[[ Axis times angle: one vector carries the whole rotation, and the identity falls
			     out as the zero vector rather than needing a special case on either side. ]]
			local axis, angle = value:ToAxisAngle()
			local rx, ry, rz = axis.X * angle, axis.Y * angle, axis.Z * angle

			--[[ All six before any is written, because the reader refuses the cframe for any one
			     of them and this is the same question asked at the sender. ]]
			if
				not (
					fitsF32(px)
					and fitsF32(py)
					and fitsF32(pz)
					and fitsF32(rx)
					and fitsF32(ry)
					and fitsF32(rz)
				)
			then
				refuseDatatype(place, "cframe", NOT_FINITE)
			end

			f32(px)
			f32(py)
			f32(pz)
			f32(rx)
			f32(ry)
			f32(rz)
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

--[[
	Does: builds the reader for one number node. When called, that reader reads the node's
	      storage off the incoming cursor, turns it back into the value (`+ offset`, or steps
	      times `step` plus `offset` for a quantised number), and returns it if it is inside the
	      declared range. A float is held to both bounds, which also refuses NaN; a `u53` or
	      `i53` carried in an `f64` must be whole as well; an unsigned storage can only be over
	      the top. For `f32` the bounds compared against are the declared ones rounded to `f32`
	Effects: for an `f32` node, building calls `asF32`, which writes this file's four-byte scratch
	         buffer. Calling the reader moves the read cursor by the storage's size and can set
	         the `Buffer.reject` slot. Its `flags` argument is unused
	On error: never raises. A value outside the range sets the reject slot to "number out of
	          range" and the reader returns the minimum instead. A read past the end of the
	          packet is rejected by `Buffer` as `truncated` and reads as zero, which for an
	          unsigned storage comes back as the minimum with only that rejection set
	Requires: the reader is called inside a `Buffer.beginRead`. `node` is a number node from
	          `Ir.lowerNumber`
]]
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

--[[
	Does: builds the reader for one enum node. When called, that reader collects the enum's tag
	      from its bits in the `flags` accumulator it is given and returns the variant name at
	      that index. It reads no bytes. A one-variant enum has no bits, and its reader returns
	      the one name without looking at anything
	Effects: none; the reader does not move the cursor. It can set the `Buffer.reject` slot
	On error: never raises. A tag past the last variant — three variants are two bits, and a peer
	          can put 3 in them — sets the reject slot to "unknown enum variant" and the reader
	          returns the first variant instead
	Requires: the reader is called with the accumulator of the bitfield this node's bits were
	          assigned into, already filled from the wire (`scopedReader` does that)
]]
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
	Does: builds the unrolled reader for a struct of one to `FUSED_MAX` fixed-size numbers, or
	      returns nil when `rowsOf` says the struct is not one. When called, that reader asks
	      `Buffer.span` once for all of the struct's bytes, clones the struct's template, and
	      fills each field from its fixed offset inside the span with the `buffer.read*` primitive
	      named in the body, checking each against its range. It returns the new table. Its
	      `flags` argument is unused
	Effects: building makes one `blank` table — every field at its declared minimum — that the
	         reader keeps. Calling the reader moves the read cursor by the struct's whole size,
	         or not at all when the bytes are not there; allocates the table it returns; and can
	         set the `Buffer.reject` slot
	On error: never raises. When the struct's bytes do not fit before the packet's limit,
	          `Buffer.span` rejects as `truncated` and the reader returns a clone of `blank`. A
	          field outside its range (NaN included) sets the reject slot to "number out of
	          range" and reads as its minimum; the fields after it are still read
	Requires: the reader is called inside a `Buffer.beginRead`, with the limit set to the end of
	          the packet. The table it returns after a rejection is a stand-in and must not reach
	          game code; `Serdes.build`'s `read` drops it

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
	local rows, size = rowsOf(node.fields :: { Field }, false)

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
	Does: builds the unrolled reader for a struct of up to `FUSED_MAX` numbers, booleans, enums
	      and optionals around those, or returns nil when `rowsOf` says the struct is not one, or
	      when `scope` is a bitfield of more than one chunk. `scope` is the bitfield the struct
	      itself opens, nil when its flags are in a bitfield further out. When called, the reader
	      asks `Buffer.span` for the bytes that are there whatever the flags say — its own
	      bitfield, and every number that is not optional — and takes the struct's bits from the
	      start of that span, or from `flags[chunk]` when it has no bitfield of its own. If any
	      optional number is present it asks for a second span of exactly their bytes. Then it
	      clones the template and fills each field in wire order: an absent optional reads as its
	      declared default (nil when none was declared, which drops the key), a number is read
	      from the span and checked, a boolean and an enum are read out of the bits
	Effects: building makes one `blank` table that the reader keeps: numbers at their minimum,
	         booleans false, enums at their first variant, optionals at their default. Calling
	         the reader moves the read cursor by the bytes present — by nothing when the first
	         span fails, by the first span only when the second fails — allocates the table it
	         returns, and can set the `Buffer.reject` slot
	On error: never raises. A span that does not fit is rejected by `Buffer` as `truncated` and
	          the reader returns a clone of `blank`. A number outside its range sets the reject
	          slot to "number out of range" and reads as its minimum; an enum tag naming no
	          variant sets it to "unknown enum variant" and reads as the first variant. The
	          fields after a refused one are still read
	Requires: the reader is called inside a `Buffer.beginRead`, with the limit set to the end of
	          the packet; and, with no `scope`, with the accumulator of the bitfield its bits
	          were assigned into, already filled from the wire. The table returned after a
	          rejection is a stand-in and must not reach game code

	`flaggedStructWriter`'s mirror (issue #9), and `fusedStructReader`'s with the same three kinds of
	slot added: a boolean, an enum, and an optional around either or around a number.

	This is the receive path, so every question the per-field readers ask is asked here too, and
	answered the way they answer it — a refusal through `Buffer.reject`, never a raise (G4):

	  * a number outside its range, or NaN, is refused with `numberReader`'s reason and reads as the
	    declared minimum;
	  * an enum tag naming no variant — three variants are two bits and a peer can put 3 in them — is
	    refused with `enumReader`'s reason and reads as the first variant;
	  * an optional's presence bit decides whether its bytes are there, and a clear one reads as the
	    declared default, exactly as the optional reader hands it back.

	**Two spans at most, and every read is inside one of them.** The first covers what is there
	whatever the flags say: the struct's own bitfield when it has one, and every field that is not
	an optional number. The flags are read out of it — or were read already, by the scope further
	out — and only then is it known which optional numbers follow, so a second span covers exactly
	those. A span sized as if everything were present would refuse an honest packet that ends with
	an absent field; one sized for nothing optional would read past the limit on a hostile packet
	that set every bit. A struct with no optional number never makes the second call.

	Bits of an owned bitfield that no field was assigned are not looked at, which is what
	`scopedReader` does with them too.

	One thing differs from the loop, and it already differed for a struct of numbers: a span is
	refused before any field is looked at, so a packet that is both cut short *and* carries a bad
	value is reported as `truncated`, where the loop would have named whichever came first. Both
	refuse it, and a refused payload is dropped whole either way.
]]
function flaggedStructReader(node: Node, scope: Scope?): Reader?
	local rows, size, chunk = rowsOf(node.fields :: { Field }, true)

	if rows == nil then
		return nil
	end

	local template = node.template :: { [string]: boolean }
	local count = #rows

	--[[ Where the gathered bits go: nowhere (0), into the enclosing scope's accumulator (1), or
	     into this struct's own bitfield as a `u8`, `u16` or `u32` (2, 3, 4). A number for the reason
	     a storage is one — the store below has to be a branch to a named primitive. ]]
	local own = 0
	local mode = if chunk == 0 then 0 else 1

	if scope then
		--[[ A bitfield of three bytes, or of more than four, is more than one integer, and the
		     register this unroll gathers into is one. `scopedWriter` and the loop take those.

		     `rowsOf` has already said no to every such struct — all of an owned bitfield's bits
		     belong to its rows, so two chunks are two chunks of rows — and removing this test
		     changes no behaviour (measured, `tests/fused_runtime.luau`). It stays because the store
		     at the end is only right for one, two and four bytes, and that should not rest on an
		     argument made in another function. ]]
		if #scope.chunks ~= 1 then
			return nil
		end

		own = scope.bytes
		mode = if own == 1 then 2 elseif own == 2 then 3 else 4
	end

	--[[ The bytes that are there whatever the flags say, and whether there can be any others. ]]
	local least = own + size
	local variable = false

	--[[ What a truncated run comes back as, for the reason `fusedStructReader` gives: a number at
	     its declared minimum, a boolean false, an enum at its first variant, an optional at its
	     default — each of them what the per-field reader hands back for a value it refused. ]]
	local blank: { [string]: any } = table.clone(template) :: any

	for _, row in rows do
		if row.optional then
			blank[row.name] = row.default
			least -= row.width
			variable = variable or row.width > 0
		elseif row.code == CODE_BOOLEAN then
			blank[row.name] = false
		elseif row.code == CODE_ENUM then
			blank[row.name] = row.variants[1]
		else
			blank[row.name] = row.lo
		end
	end

	local r1, r2 = rows[1], rows[2] or BLANK
	local r3, r4 = rows[3] or BLANK, rows[4] or BLANK
	local r5, r6 = rows[5] or BLANK, rows[6] or BLANK
	local r7, r8 = rows[7] or BLANK, rows[8] or BLANK

	local n1, a1, o1, s1, lo1, hi1, u1 = r1.name, r1.at + own, r1.offset, r1.code, r1.lo, r1.hi, r1.unit
	local w1, q1, d1, p1 = r1.width, r1.optional, r1.default, r1.presence
	local m1, sh1, names1 = r1.mask, r1.shift, r1.variants
	local first1 = names1[1]
	local n2, a2, o2, s2, lo2, hi2, u2 = r2.name, r2.at + own, r2.offset, r2.code, r2.lo, r2.hi, r2.unit
	local w2, q2, d2, p2 = r2.width, r2.optional, r2.default, r2.presence
	local m2, sh2, names2 = r2.mask, r2.shift, r2.variants
	local first2 = names2[1]
	local n3, a3, o3, s3, lo3, hi3, u3 = r3.name, r3.at + own, r3.offset, r3.code, r3.lo, r3.hi, r3.unit
	local w3, q3, d3, p3 = r3.width, r3.optional, r3.default, r3.presence
	local m3, sh3, names3 = r3.mask, r3.shift, r3.variants
	local first3 = names3[1]
	local n4, a4, o4, s4, lo4, hi4, u4 = r4.name, r4.at + own, r4.offset, r4.code, r4.lo, r4.hi, r4.unit
	local w4, q4, d4, p4 = r4.width, r4.optional, r4.default, r4.presence
	local m4, sh4, names4 = r4.mask, r4.shift, r4.variants
	local first4 = names4[1]
	local n5, a5, o5, s5, lo5, hi5, u5 = r5.name, r5.at + own, r5.offset, r5.code, r5.lo, r5.hi, r5.unit
	local w5, q5, d5, p5 = r5.width, r5.optional, r5.default, r5.presence
	local m5, sh5, names5 = r5.mask, r5.shift, r5.variants
	local first5 = names5[1]
	local n6, a6, o6, s6, lo6, hi6, u6 = r6.name, r6.at + own, r6.offset, r6.code, r6.lo, r6.hi, r6.unit
	local w6, q6, d6, p6 = r6.width, r6.optional, r6.default, r6.presence
	local m6, sh6, names6 = r6.mask, r6.shift, r6.variants
	local first6 = names6[1]
	local n7, a7, o7, s7, lo7, hi7, u7 = r7.name, r7.at + own, r7.offset, r7.code, r7.lo, r7.hi, r7.unit
	local w7, q7, d7, p7 = r7.width, r7.optional, r7.default, r7.presence
	local m7, sh7, names7 = r7.mask, r7.shift, r7.variants
	local first7 = names7[1]
	local n8, a8, o8, s8, lo8, hi8, u8 = r8.name, r8.at + own, r8.offset, r8.code, r8.lo, r8.hi, r8.unit
	local w8, q8, d8, p8 = r8.width, r8.optional, r8.default, r8.presence
	local m8, sh8, names8 = r8.mask, r8.shift, r8.variants
	local first8 = names8[1]

	return function(flags: Flags): any
		local src, at = span(least)

		if src == nil then
			return table.clone(blank)
		end

		local bits = 0

		if mode == 1 then
			bits = flags[chunk]
		elseif mode == 2 then
			bits = buffer.readu8(src, at)
		elseif mode == 3 then
			bits = buffer.readu16(src, at)
		elseif mode == 4 then
			bits = buffer.readu32(src, at)
		end

		if variable then
			local more = 0

			if q1 and band(bits, p1) ~= 0 then
				more += w1
			end

			if q2 and band(bits, p2) ~= 0 then
				more += w2
			end

			if q3 and band(bits, p3) ~= 0 then
				more += w3
			end

			if q4 and band(bits, p4) ~= 0 then
				more += w4
			end

			if q5 and band(bits, p5) ~= 0 then
				more += w5
			end

			if q6 and band(bits, p6) ~= 0 then
				more += w6
			end

			if q7 and band(bits, p7) ~= 0 then
				more += w7
			end

			if q8 and band(bits, p8) ~= 0 then
				more += w8
			end

			--[[ Directly behind the first span, so `src` and `at` still describe the whole run. ]]
			if more > 0 and span(more) == nil then
				return table.clone(blank)
			end
		end

		local result: any = table.clone(template)

		if q1 and band(bits, p1) == 0 then
			at -= w1
			result[n1] = d1
		elseif s1 <= 8 then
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
		elseif s1 == 9 then
			result[n1] = band(bits, m1) ~= 0
		else
			local name1 = names1[band(rshift(bits, sh1), m1) + 1]

			if name1 == nil then
				reject("unknown enum variant")
				name1 = first1
			end

			result[n1] = name1
		end

		if count < 2 then
			return result
		end

		if q2 and band(bits, p2) == 0 then
			at -= w2
			result[n2] = d2
		elseif s2 <= 8 then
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
		elseif s2 == 9 then
			result[n2] = band(bits, m2) ~= 0
		else
			local name2 = names2[band(rshift(bits, sh2), m2) + 1]

			if name2 == nil then
				reject("unknown enum variant")
				name2 = first2
			end

			result[n2] = name2
		end

		if count < 3 then
			return result
		end

		if q3 and band(bits, p3) == 0 then
			at -= w3
			result[n3] = d3
		elseif s3 <= 8 then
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
		elseif s3 == 9 then
			result[n3] = band(bits, m3) ~= 0
		else
			local name3 = names3[band(rshift(bits, sh3), m3) + 1]

			if name3 == nil then
				reject("unknown enum variant")
				name3 = first3
			end

			result[n3] = name3
		end

		if count < 4 then
			return result
		end

		if q4 and band(bits, p4) == 0 then
			at -= w4
			result[n4] = d4
		elseif s4 <= 8 then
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
		elseif s4 == 9 then
			result[n4] = band(bits, m4) ~= 0
		else
			local name4 = names4[band(rshift(bits, sh4), m4) + 1]

			if name4 == nil then
				reject("unknown enum variant")
				name4 = first4
			end

			result[n4] = name4
		end

		if count < 5 then
			return result
		end

		if q5 and band(bits, p5) == 0 then
			at -= w5
			result[n5] = d5
		elseif s5 <= 8 then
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
		elseif s5 == 9 then
			result[n5] = band(bits, m5) ~= 0
		else
			local name5 = names5[band(rshift(bits, sh5), m5) + 1]

			if name5 == nil then
				reject("unknown enum variant")
				name5 = first5
			end

			result[n5] = name5
		end

		if count < 6 then
			return result
		end

		if q6 and band(bits, p6) == 0 then
			at -= w6
			result[n6] = d6
		elseif s6 <= 8 then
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
		elseif s6 == 9 then
			result[n6] = band(bits, m6) ~= 0
		else
			local name6 = names6[band(rshift(bits, sh6), m6) + 1]

			if name6 == nil then
				reject("unknown enum variant")
				name6 = first6
			end

			result[n6] = name6
		end

		if count < 7 then
			return result
		end

		if q7 and band(bits, p7) == 0 then
			at -= w7
			result[n7] = d7
		elseif s7 <= 8 then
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
		elseif s7 == 9 then
			result[n7] = band(bits, m7) ~= 0
		else
			local name7 = names7[band(rshift(bits, sh7), m7) + 1]

			if name7 == nil then
				reject("unknown enum variant")
				name7 = first7
			end

			result[n7] = name7
		end

		if count < 8 then
			return result
		end

		if q8 and band(bits, p8) == 0 then
			at -= w8
			result[n8] = d8
		elseif s8 <= 8 then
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
		elseif s8 == 9 then
			result[n8] = band(bits, m8) ~= 0
		else
			local name8 = names8[band(rshift(bits, sh8), m8) + 1]

			if name8 == nil then
				reject("unknown enum variant")
				name8 = first8
			end

			result[n8] = name8
		end

		return result
	end
end

--[[
	Does: builds the reader for a union node, and one reader per branch inside it. When called,
	      that reader collects the branch index from its bits in `flags` and returns a new table
	      `{ tag = name, value = … }`, where the value is what that branch's reader returns when
	      given the same `flags`. A one-branch union has no tag bits and always reads its one
	      branch
	Effects: building builds every branch's reader and freezes one table, `{ tag = <first
	         branch> }` with no `value`, shared by every refusal. Calling the reader allocates
	         the table it returns, moves the read cursor by whatever the chosen branch reads, and
	         can set the `Buffer.reject` slot
	On error: never raises. A tag past the last branch sets the reject slot to "unknown union
	          branch", reads no bytes, and returns the shared frozen table. Rejections inside the
	          chosen branch are that branch's reader's
	Requires: the reader is called inside a `Buffer.beginRead`, with the accumulator of the
	          bitfield this node's bits were assigned into. The frozen table is a stand-in and
	          must not reach game code: it is the same object for every refusal and cannot be
	          written to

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

--[[
	Does: `structWriter`'s mirror. Asks `routeOf` first and returns `fusedStructReader`'s or
	      `flaggedStructReader`'s closure when the struct can be unrolled. Otherwise it builds
	      one reader per field and returns the loop: when called, it clones the struct's template
	      and assigns each field, in wire order, what that field's reader returns for the same
	      `flags`. An absent optional with no default assigns nil, so the key is not there
	Effects: building reads the module-level `fusing` flag through `routeOf`. Calling the loop
	         allocates the table it returns and moves the read cursor by whatever the fields read
	On error: never raises, and has no rejection of its own: every refusal is a field reader's.
	          It does not stop at one — the fields after a refused field are still read, each
	          yielding its reader's stand-in value
	Requires: the reader is called inside a `Buffer.beginRead`, with the accumulator its fields'
	          bits were assigned into. A struct that opens its own bitfield comes through
	          `readerIn`, which wraps this
]]
local function structReader(node: Node): Reader
	local fields = node.fields :: { Field }
	local count = #fields
	local template = node.template :: { [string]: boolean }

	local route = routeOf(node, nil)
	local fused = if route == "numbers"
		then fusedStructReader(node)
		elseif route == "flagged" then flaggedStructReader(node, nil)
		else nil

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

--[[
	Does: builds the reader for an array node. An exact length of zero: a reader that returns a
	      new empty list and reads nothing, with no reader built for the element. Exact length
	      with flags in the element: one reader per position, and the reader returns a list of
	      that many values without reading a length. Otherwise the reader asks `lengthReader`
	      for the count — the exact count, or the prefix off the wire — holds it against the
	      bytes left in the packet, allocates the list, and reads that many elements, each with
	      a bitfield of its own when the element has flags and the length varies
	Effects: building builds the element's reader, or one per position. Calling the reader moves
	         the read cursor, allocates the list it returns — sized by the count or by the bytes
	         remaining, whichever is smaller — and can set the `Buffer.reject` slot
	On error: never raises. A count outside the declared range returns `{}` with "length out of
	          range" set by `lengthReader`. A count whose elements cannot fit in the bytes that
	          remain (known only when the element has a fixed size above zero) sets the reject
	          slot to `ARRAY_PAST_PACKET`, a constant, and returns `{}` before anything is
	          allocated. Once any rejection is
	          set the loop stops and returns the list as far as it got; the per-position shape
	          has no such check and reads every position
	Requires: the reader is called inside a `Buffer.beginRead`, with the limit set to the end of
	          the packet — `Buffer.remaining` is what the count is held against. A list returned
	          after a rejection is partial and must not reach game code
]]
local function arrayReader(node: Node): Reader
	local readLength = lengthReader(node)
	local elements = node.elements

	--[[ The writer's rule, mirrored: an exact length of zero reads nothing and builds no reader from
	     an element that has no bit position. A new table each time, because the value is handed to
	     game code, which may keep it or write to it. ]]
	if node.count == 0 then
		return function(_flags: Flags): any
			return {}
		end
	end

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
			reject(ARRAY_PAST_PACKET)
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

--[[
	Does: builds the reader for a map node (and a set). When called, that reader asks
	      `lengthReader` for the entry count, holds it against the bytes left in the packet, and
	      then reads that many key and value pairs into a new table, each key and each value
	      with a bitfield of its own when it has flags. Two entries with the same key are both
	      read and the later one replaces the earlier; an entry whose value reads as nil (an
	      optional with its bit clear and no default) stores nothing. Neither is a rejection by
	      itself, so the table can hold fewer entries than the count that was read — and when
	      the node declares a minimum, the entries that were stored are counted and a table
	      under it is rejected
	Effects: building builds the key's and the value's readers. Calling the reader moves the
	         read cursor, allocates the table it returns, and can set the `Buffer.reject` slot
	On error: never raises. A count outside the node's `min..max` returns `{}` with "length out
	          of range" set by `lengthReader`. A count whose entries cannot fit in the bytes that
	          remain (known only when key and value both have a fixed size) sets the reject slot
	          to `MAP_PAST_PACKET`, a constant, and returns `{}`. A key that reads as nil sets "a
	          map key is missing". Once any rejection is set the loop stops, and the entry that
	          was being read is not stored. A table left holding fewer entries than the declared minimum sets
	          `MAP_UNDER_MINIMUM`, a constant
	Requires: the reader is called inside a `Buffer.beginRead`, with the limit set to the end of
	          the packet. A table returned after a rejection is partial and must not reach game
	          code
]]
local function mapReader(node: Node): Reader
	local readLength = lengthReader(node)
	local key = node.key :: Node
	local value = node.value :: Node
	local readKey = readerFor(key)
	local readValue = readerFor(value)

	--[[
		**The minimum is held against what was stored, not only against what was claimed.**

		`lengthReader` bounds the count the peer wrote, and D-9 bounded it a second time by how many
		values the key can take. Both are bounds on a number in the packet. The table is built by
		assignment, and two things make it smaller than that number without any byte being wrong: a
		key that repeats, and a value that reads as nil — `result[key] = nil` is no entry. An honest
		writer produces neither, because a Lua table has one of each key and no nil values, so the
		only sender of `01 05 01 06` on `t.map(t.u8, t.u8, 2)` is one that wants the handler to
		hold a map of one where the schema says two (M6 audit, TYPES-5 and CODEC-2: one mechanism,
		two ways in). `check` refuses that table and the writer raises on it; the reader handed it
		over as `Trusted<T>`.

		So this is the third bound, and the only one on the table itself. Counted as the entries go
		in rather than by a second walk, and only when a minimum was declared: with none there is no
		count a fold can get under, and those maps keep the loop they had. The maximum needs no
		such care — a table cannot hold more entries than were read.

		A repeated key is still not refused for being repeated. Two keys the game holds apart can
		meet on the wire — `0.1` and its `f32` rounding under `t.map(t.f32, …)`, two values inside
		one quantised step — and refusing every repeat would refuse an honest writer's packet for
		it. Whether that fold should be loud is a separate question; what is closed here is the
		count a handler can observe.
	]]
	local min = node.min :: number
	local bounded = min > 0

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
			reject(MAP_PAST_PACKET)
			return {}
		end

		local result: any = {}
		local stored = 0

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
			     entry the sender never sent. A nil value is skipped rather than assigned, so it can
			     neither add an entry nor take away one an earlier pair stored, and `stored` stays
			     the number of entries in the table. ]]
			if entryValue ~= nil and not rejected() then
				if bounded and result[entryKey] == nil then
					stored += 1
				end

				result[entryKey] = entryValue
			end
		end

		if bounded and stored < min and not rejected() then
			reject(MAP_UNDER_MINIMUM)
		end

		return result
	end
end

--[[
	Does: `buildWriter`'s mirror: builds the reader for one node, by kind, and returns it — a
	      function of `(flags)` that reads the node's bytes off the incoming cursor, takes its
	      bits from `flags`, and returns the value. The node is built bare; `readerIn` adds a
	      bitfield of the node's own. What each kind's reader does when called:
	        boolean   returns whether its bit is set; no bytes
	        number    `numberReader`
	        string    reads the length, then the bytes; with UTF-8 or a pattern declared,
	                  refuses a string that fails either
	        buffer    reads the length, then a copy of the bytes
	        vector2, vector3   two or three `f32`, or the component's reader that many times;
	                  refuses a non-finite component, and for `unitVector3` a length that is
	                  not 1 within the tolerance
	        color3    three bytes, as `Color3.fromRGB`
	        cframe    bare: six `f32`, refused when any is non-finite. Compact: the position
	                  through the component's reader, two bits from `flags` saying which
	                  quaternion component was dropped, three `i16`; refused when those three
	                  cannot belong to a unit quaternion
	        instance  takes the next sidecar entry (`Buffer.readInstance`) and refuses nil, a
	                  value that is not an Instance, the wrong class, and one outside the
	                  declared container. While `Buffer.allowUnseen` is on, nil is not refused:
	                  the reader returns `Buffer.UNSEEN` and `Buffer` counts the miss
	        enum      `enumReader`
	        literal   returns the declared constant; reads nothing
	        optional  presence bit clear: returns the declared default, or nil; set: the inner
	                  reader
	        array, map, struct, union   `arrayReader`, `mapReader`, `structReader`, `unionReader`
	Effects: building builds the readers of every node below, and for an instance with a
	         container reads the container's `Name` once, so a later rename is not reflected in
	         the refusal. Calling a reader moves the read cursor, and for an instance the sidecar
	         cursor — by one even when the entry is refused — allocates the value it returns, and
	         can set the `Buffer.reject` slot
	On error: building raises `[netweave] no reader for a "<kind>"` for a kind not listed above —
	          a layout bug, never wire data. A reader never raises on wire data (G4): it sets the
	          reject slot and returns a stand-in of the right type. The reasons set here are
	          "string is not valid UTF-8", "string does not match the declared pattern",
	          "non-finite vector2", "non-finite vector3", "vector3 is not a unit vector",
	          "non-finite cframe", "cframe rotation is not a unit quaternion", the missing-instance
	          sentence, "the sidecar holds a value that is not an Instance where an instance was
	          declared", "instance is not a <class>" and "instance is not inside <name>"; the
	          rest come from `lengthReader`, `numberReader` and `Buffer` (`truncated`). The
	          stand-ins: "", an empty buffer, `Vector2.zero`, `Vector3.zero`, `Vector3.zAxis`,
	          `CFrame.identity`, nil for an instance. A reader that refuses may return before it
	          has read all of its bytes, so the cursor is then not at the end of the value
	Requires: a reader is called inside a `Buffer.beginRead`, with the byte limit and the
	          instance limit set for the packet, and with the accumulator of the bitfield its
	          node's bits were assigned into, already filled. After any rejection the value is a
	          stand-in and the cursor is wherever the reader stopped: the caller drops the value
	          (`Serdes.build`'s `read` does) and places the cursor itself (`Batch.read` seeks to
	          the packet's end). The vector, color3 and cframe readers construct Roblox
	          datatypes, so they run only where `Vector3`, `Color3` and `CFrame` exist
]]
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
				--[[ The one reader that keeps the value back instead of delivering it asks for a
				     stand-in, so it can read the rest of the change (`Buffer.allowUnseen`). It
				     skips the class and container checks below because there is nothing to ask
				     them of, and nothing it stands in for is ever handed to game code. ]]
				if takeUnseen() then
					return UNSEEN
				end

				reject(MISSING_INSTANCE)
				return nil
			end

			if not isInstance(value) then
				reject(NOT_AN_INSTANCE)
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
	@param route Fusing? -- which struct writers may be used; leave it out
	@return Codec
	@error "no writer for a \"kind\"" -- the layout holds a node kind this module does not know; a layout bug, at build time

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

	:::note
	`route` is for the suite and the benchmark, which build one layout twice to hold the unrolled
	struct writers against the per-field ones they replace: `"none"` is the latter. It changes how
	fast a payload is written and read and never what is on the wire, so nothing that sends has a
	reason to pass it.
	:::

	:::caution
	What each of the three functions needs and leaves behind:

	- `write(value)` appends to whichever outgoing buffer is loaded, and for a fixed-size layout
	  opens a block for the payload, which forgets any block already open. It raises a
	  `[netweave] …` message, or the VM's own error for a value of the wrong Luau type, and then
	  leaves the block open and the bytes half written: `Buffer.rollback` clears both.
	- `read()` needs a `Buffer.beginRead` first, and for a packet in a batch the byte and instance
	  limits set to that packet. It clears any earlier rejection before it reads. On a failure it
	  returns `nil` and the reason, and the read cursor is wherever the reader stopped — the
	  caller moves it to the end of the packet. With `Buffer.allowUnseen` on, a value that came
	  back without a failure can hold `Buffer.UNSEEN` where an Instance was declared.
	- `check(value)` writes the value into the loaded outgoing buffer and rolls it back, so it
	  leaves the buffer as it found it but forgets any open block, and it must not run while
	  another payload is half written into a block. It catches every error the write raises and
	  returns the message, without the script position, as the reason.
	:::

	:::caution
	Building sets three module-level flags for the duration of the call — which primitive family
	the closures are built against, which struct routes they may take, and the field path the
	number and datatype writers name in a refusal — and puts back what they held, so it is safe to call from
	inside another build. It never yields. A build that raises does not put them back.
	:::
]=]
function Serdes.build(layout: Ir.Layout, route: Fusing?): Codec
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
	local outerFusing = fusing
	local outerPath = fieldPath
	blocked = fixedSize ~= nil
	fusing = route or "all"
	--[[ A payload's root has no field above it, whatever was being built when this was entered. ]]
	fieldPath = nil

	local write = writerIn(root, scope)
	local read = readerIn(root, scope)

	blocked = outer
	fusing = outerFusing
	fieldPath = outerPath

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
	@error "t.array was given an element that costs no bytes…" -- and the other three messages of [Ir.lower], which this calls

	`Serdes.build(Ir.lower(descriptor))`, for callers that have a schema rather than a layout.

	:::caution
	Lowers and builds on every call and keeps nothing: two calls with one schema are two codecs.
	The descriptor is not checked to be one `netweave.types` built — ask `Types.isType` first, as
	`Channel` and `Trust` do — and one that is not fails inside [Ir.lower] with the VM's own error.
	:::
]=]
function Serdes.fromSchema(descriptor: Types.Descriptor): Codec
	return Serdes.build(Ir.lower(descriptor))
end

--[=[
	@within Serdes
	@function nodeCodec
	@param node Node -- a node from a lowered layout, with its bits already assigned
	@param path string? -- the dotted field path down to the node, for the writer's messages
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

	:::note
	`path` is where the node sits in its payload — `"pose.at"` — and is only ever read into a
	message: a vector, cframe or color3 writer that refuses a value says `field "pose.at" holds…`
	with it and `this value holds…` without, and a number writer `field "pose.at": 300 is outside
	the declared range…` with it and the sentence alone without. A struct below the node adds its
	own field names.
	:::

	:::caution
	The pair is the bare [Serdes.build] machinery, without what `build` wraps around it. The
	writer raises on a value the schema forbids and does not rewind. The reader never raises, and
	it does not clear an earlier rejection, does not return the reason and does not drop a
	stand-in value: the caller asks `Buffer.rejected()` after it, and after a rejection must not
	use what came back. Both take the `flags` accumulator of the bitfield the node's bits were
	assigned into; when the node carries a bitfield of its own (`node.scope`), that one is
	written and read here and the argument is ignored.
	:::
]=]
function Serdes.nodeCodec(node: Ir.Node, path: string?): (Writer, Reader)
	local outer = blocked
	local outerPath = fieldPath
	blocked = false
	fieldPath = path

	local write = writerFor(node)
	local read = readerFor(node)

	blocked = outer
	fieldPath = outerPath
	return write, read
end

--[=[
	@within Serdes
	@function pathOf
	@param node Node -- a struct node from a lowered layout, with its bits already assigned
	@return Route -- "numbers", "flagged" or "loop"
	@private

	Which writer and reader a struct gets from [Serdes.build]: the unroll for a struct of numbers,
	the one that also takes booleans, enums and optionals, or one closure per field.

	Nothing on the send or receive path asks. It exists so that a schema *quietly* falling off the
	fast route is something a check can see: the bytes are the same either way, so no round trip
	notices, and the only other evidence is a benchmark. `bench/fused.luau` asserts it for the shapes
	it times, and `tests/fused_runtime.luau` for the shapes it compares.
]=]
function Serdes.pathOf(node: Ir.Node): Route
	--[[ Only an array element or a map entry carries its bitfield on the node; a payload root's is on
	     the layout. For a root this therefore answers as for a struct that owns none, which is the
	     same answer: every bit of an owned bitfield belongs to the struct's rows, so the rows share
	     a chunk exactly when the bitfield is one. ]]
	return routeOf(node, node.scope)
end

--[=[
	@within Serdes
	@prop FUSED_MAX number
	@private

	The most fields a struct can have and still be unrolled. One more goes to the loop.
]=]
Serdes.FUSED_MAX = FUSED_MAX

return Serdes
