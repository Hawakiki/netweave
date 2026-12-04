--!strict
--!optimize 2

--[=[
	@class CodecBuffer

	The byte layer. Everything netweave sends passes through one outgoing buffer and everything it
	receives through one incoming cursor.

	This is internal — schemas and channels are the public surface — but it is documented because
	its two rules explain shapes that look strange from the outside.

	**Nothing here throws on incoming data.** A read past the end of the packet returns a zero and
	records a rejection; the caller checks once at the packet boundary rather than after every
	field. A malicious client must not be able to abort a batch by sending a short packet
	(`docs/DESIGN-API.md` G4).

	**Outgoing state is global, with an explicit save/load swap.** That is not an accident of
	convenience: it is how per-player multiplexing works, and it is what Blink and Zap both do.
]=]

--[[
	Global rather than threaded through every call: a write is then one upvalue access instead of a
	parameter push plus a field index, and per-player buffers are a `save`/`load` swap rather than
	a parameter everything has to carry (`RESEARCH §3.7-I`).

	ByteNet's mistake was doing this asymmetrically — global on write, cursor-passing on read — so
	the two halves of its codec do not resemble each other. Both halves here are global.

	Consequence: the compiled closures live in a *different* module and reach these through
	function calls, so each primitive costs one call. ByteNet pays the same and M0 measured it
	competitive.

	**M1 phase 6 measured it and the call was not competitive on large payloads.** netweave encoded
	`ArrayHeavy` at 85 FPS against Blink's 144, and the cause was one level below this note: every
	primitive called `allocate` as well, so a 600-byte packet paid 1,200 calls rather than 600. The
	`put*` family below removes the second one. Moving closure synthesis into this module, so the
	buffer state becomes an upvalue and the first call goes too, remains available and remains a
	measurement away rather than a guess away.
]]

local Codec = {}

local INITIAL_SIZE = 64
local VARINT_MAX_BYTES = 5

--[[ Constant, because a peer chooses how often it is said. ]]
local PAST_INSTANCE_COUNT = "the payload reads more instances than its packet counted"

local outgoing = buffer.create(INITIAL_SIZE)
local outgoingSize = INITIAL_SIZE
local outgoingUsed = 0
local outgoingInstances: { Instance } = {}
local outgoingInstanceCount = 0

local incoming = buffer.create(0)
local incomingCursor = 0
--[[ The end of the *packet*, not of the batch. A corrupt inner length must not read into the
     next packet's bytes, let alone off the end of the buffer. ]]
local incomingLimit = 0
--[[ `{ unknown }`, not `{ Instance }`: this is the sidecar a peer sent, and what it holds is what
     the read phase exists to check. `FireServer(buffer, { {} })` puts a table in it, and an
     annotation asserting otherwise made `Serdes.isInstance` read as a contradiction of the signature
     rather than as the narrowing it is (M4 report finding 50). ]]
local incomingInstances: { unknown } = {}
local incomingInstanceCursor = 0
--[[ The last sidecar index the *packet* may read, the way `incomingLimit` is the last byte: a packet
     whose payload asks for more entries than its frame counted is refused there, instead of being
     handed the entries of the packet behind it. `math.huge` outside a batch, where one payload owns
     the whole sidecar. ]]
local incomingInstanceLimit = math.huge
local rejection: string? = nil

--[[
	What stands where an Instance this peer cannot see would have been, for the one reader that asks
	for it ([CodecBuffer.allowUnseen]).

	A table and not nil, because the reader that asks is the replicated one, and there nil already
	means two other things: an optional that is absent, and — to `Delta`'s merger — a required field
	with no baseline under it. One shared frozen table and not one per miss: nothing ever reads it,
	it is only ever compared against, and a miss is a thing a peer can cause at will.
]]
local UNSEEN: any = table.freeze({})
local unseenAllowed = false
local unseenCount = 0

--[=[
	@interface Save
	@within CodecBuffer
	.buffer buffer
	.size number
	.used number
	.instances { Instance }
	.instanceCount number

	A parked outgoing buffer. The server keeps one of these per player and swaps between them.
]=]
export type Save = {
	buffer: buffer,
	size: number,
	used: number,
	instances: { Instance },
	instanceCount: number,
}

-- ---------------------------------------------------------------------------------------------
-- Outgoing
-- ---------------------------------------------------------------------------------------------

--[=[
	@within CodecBuffer
	@function allocate
	@param length number
	@return number -- the offset the caller may write at

	Reserves `length` bytes and returns where they start.

	:::caution
	Allocate before you touch the buffer. `buffer.writeu16(outgoing, allocate(2), value)` evaluates
	`outgoing` before the call that may replace it with a larger one, and then writes into the old
	buffer — silently, until a growth happens to land mid-packet.
	:::

	Growth doubles. Blink grows by 1.5x (`_refsrc/blink/src/Templates/Base.luau:81`) and Zap by 2x
	(`_refsrc/zap/zap/src/output/luau/base.luau:45`); doubling costs at most one wasted copy per
	frame and keeps the amortised cost flat under the saturation loads the benchmark applies.
]=]
local function allocate(length: number): number
	local offset = outgoingUsed
	local needed = offset + length

	if needed > outgoingSize then
		--[[
			Doubling from the current size, but never from zero: `0 * 2` is `0`, so a buffer that
			somehow has no capacity would spin here forever rather than grow. A zero-size buffer is
			reachable — a parked record starts as one — and a growth loop that cannot terminate is a
			hung server rather than a wrong answer.
		]]
		local size = math.max(outgoingSize, INITIAL_SIZE)

		while size < needed do
			size *= 2
		end

		local grown = buffer.create(size)
		buffer.copy(grown, 0, outgoing, 0, offset)

		outgoing = grown
		outgoingSize = size
	end

	outgoingUsed = needed
	return offset
end

Codec.allocate = allocate

-- ---------------------------------------------------------------------------------------------
-- Blocks
-- ---------------------------------------------------------------------------------------------

--[[
	A block is a run of bytes whose total size is known before the first one is written, claimed in
	one `allocate` so that everything inside it can skip the bookkeeping.

	This is `PLAN-M1` D-2's first layout pass, and it was missing until M2. `Ir.lower` has always
	computed `fixedSize`; nothing read it, so a 100-entity `ArrayHeavy` packet made **600 separate
	allocations** — six hundred bounds checks, growth checks and cursor stores for six hundred
	bytes, and 120,000 of them a frame at the benchmark's load. Blink emits one allocation for a
	block and then writes at `offset + k` (`RESEARCH §3.7-D`); Zap does not — its `push_writeu8`
	calls `alloc(1)` per primitive (`§3.8-O`, `§3.9-V1`), which an earlier version of this comment
	had the wrong way round and cited a section about named-type inlining for.

	Inside a block the buffer cannot grow, because the space is already claimed. That is what makes
	the `put*` writers below safe without a bounds check.

	**A block does not survive an error, and it must not.** Encode raises on a value the schema
	forbids — that is the security posture, not an exception — and a raise between `openBlock` and
	`closeBlock` leaves the block open with no one to close it. Every later payload would then write
	through a stale cursor into space nobody claimed. So the state is self-healing: `openBlock`
	starts fresh rather than nesting, and `load` and `take` clear it, which covers the transport
	because both are how a payload boundary is crossed. Found by `tests/serdes_runtime.luau`, which
	has a refusal test immediately before a byte-count assertion.
]]
local blockCursor = 0
local blockDepth = 0

--[=[
	@within CodecBuffer
	@function openBlock
	@param length number -- exact bytes the block will contain
	@return number -- the offset the block starts at

	Claims `length` bytes and switches the `put*` writers on. Every write until the matching
	[CodecBuffer.closeBlock] lands inside the claim, in order, with no further allocation.

	Blocks do not nest. Opening one starts it fresh, which is what makes a block left open by a
	raising encode harmless rather than corrupting.

	:::caution
	A block must be filled **exactly**. `closeBlock` raises if it was not, because a short block
	leaves the cursor before the end of the claim and every subsequent byte lands one place too
	early — which a symmetric reader would read back without complaint.
	:::
]=]
function Codec.openBlock(length: number): number
	local base = allocate(length)
	blockCursor = base
	blockDepth = 1

	return base
end

--[=[
	@within CodecBuffer
	@function closeBlock
	@error "a fixed-size block was short by N bytes; this is a codec bug" -- the block was not filled exactly

	Ends the innermost block, and checks that it was filled exactly.

	:::caution
	Only after an [CodecBuffer.openBlock], with nothing but `put*`, [CodecBuffer.claim] and
	[CodecBuffer.reserve] in between. It raises when the block cursor is not at the end of the
	buffer: fewer bytes were put than `openBlock` was asked for (N positive), more were (N
	negative), or a `write*` ran inside the block. It does not ask whether a block is open, so a
	call with none compares a stale cursor and raises the same message unless the two happen to
	agree. Never wire data: the count is the layout's against the writers'. The block is closed
	before the comparison, so the raise leaves none open.
	:::
]=]
function Codec.closeBlock()
	blockDepth = 0

	--[[
		`allocate` already moved `outgoingUsed` to the end of the claim, so the two agreeing is the
		whole invariant. They disagree only if a writer wrote fewer bytes than the layout said it
		would, which is a codec bug that corrupts the wire silently — the reader is symmetric and
		would read the wrong bytes back from the same wrong place without failing (`PLAN-M2` R-4).
	]]
	if blockCursor ~= outgoingUsed then
		local shortfall = outgoingUsed - blockCursor
		blockCursor = outgoingUsed
		error(`[netweave] a fixed-size block was short by {shortfall} bytes; this is a codec bug`)
	end
end

--[=[
	@within CodecBuffer
	@function discardBlock

	Forgets any open block without checking that it was filled.

	[CodecBuffer.closeBlock] is the ordinary way out and it verifies the claim; this is for the
	other way out. An encode that raises on a value the schema forbids — the ordinary posture, not
	an exception — leaves a block open with nobody to close it, and the next thing to call
	[CodecBuffer.reserve] would then take its bytes from a stale cursor. A packet boundary is where
	that gets cleaned up.
]=]
function Codec.discardBlock()
	blockDepth = 0
end

--[=[
	@within CodecBuffer
	@function writeU8
	@param value number

	:::caution
	This and every other `write*` take their bytes from [CodecBuffer.allocate], at the end of the
	buffer, and so belong **outside** a block. Inside one they land after the end of the block's
	claim instead of in it, and [CodecBuffer.closeBlock] raises because the block cursor and the
	end of the buffer no longer agree. The value is not checked here: `buffer.writeu8` wraps a
	number outside the byte, which is why the range check is `Serdes`'s to make before the call.
	:::
]=]
local function writeU8(value: number)
	local offset = allocate(1)
	buffer.writeu8(outgoing, offset, value)
end

Codec.writeU8 = writeU8

--[=[
	@within CodecBuffer
	@function writeU16
	@param value number
]=]
function Codec.writeU16(value: number)
	local offset = allocate(2)
	buffer.writeu16(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function writeU32
	@param value number
]=]
function Codec.writeU32(value: number)
	local offset = allocate(4)
	buffer.writeu32(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function writeI8
	@param value number
]=]
function Codec.writeI8(value: number)
	local offset = allocate(1)
	buffer.writei8(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function writeI16
	@param value number
]=]
function Codec.writeI16(value: number)
	local offset = allocate(2)
	buffer.writei16(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function writeI32
	@param value number
]=]
function Codec.writeI32(value: number)
	local offset = allocate(4)
	buffer.writei32(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function writeF32
	@param value number
]=]
function Codec.writeF32(value: number)
	local offset = allocate(4)
	buffer.writef32(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function writeF64
	@param value number
]=]
function Codec.writeF64(value: number)
	local offset = allocate(8)
	buffer.writef64(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function writeString
	@param value string
	@param length number -- byte count, already known to the caller

	Writes the bytes only. The length prefix is the schema's business, because its width depends on
	the declared bound.

	:::caution
	`length` has to be the string's own byte count or less. It is handed to `buffer.writestring`
	unchecked, which raises on a length past the end of the string — after the bytes were already
	allocated, so the caller's rewind applies ([CodecBuffer.mark]).
	:::
]=]
function Codec.writeString(value: string, length: number)
	local offset = allocate(length)
	buffer.writestring(outgoing, offset, value, length)
end

--[=[
	@within CodecBuffer
	@function writeBuffer
	@param value buffer
	@param length number
]=]
function Codec.writeBuffer(value: buffer, length: number)
	local offset = allocate(length)
	buffer.copy(outgoing, offset, value, 0, length)
end

--[=[
	@within CodecBuffer
	@function writeVarint
	@param value number -- a non-negative integer below 2^32

	LEB128. One byte below 128, two below 16384.

	Used for channel ids and packet lengths, which is what removes the 256-channel ceiling both
	Blink and Zap have (`docs/WIRE-FORMAT.md` §3).
]=]
function Codec.writeVarint(value: number)
	while value >= 0x80 do
		writeU8(bit32.bor(bit32.band(value, 0x7F), 0x80))
		value = bit32.rshift(value, 7)
	end

	writeU8(value)
end

--[=[
	@within CodecBuffer
	@function writeInstance
	@param value Instance

	Appends to the sidecar array. Instances cannot live in a buffer, so they travel as the remote's
	second argument and their position is implied by write order (`RESEARCH §3.6-B3`).
]=]
function Codec.writeInstance(value: Instance)
	outgoingInstanceCount += 1
	outgoingInstances[outgoingInstanceCount] = value
end

-- ---------------------------------------------------------------------------------------------
-- Block writers
-- ---------------------------------------------------------------------------------------------

--[=[
	@within CodecBuffer
	@function putU8
	@param value number

	Writes at the block cursor. Valid only between [CodecBuffer.openBlock] and
	[CodecBuffer.closeBlock], where the space is already claimed.

	There is one of these for every `write*` that takes a fixed number of bytes. They exist to
	remove a call, not a branch: `writeU8` costs a call into `allocate` on top of its own, and that
	second call is charged six hundred times for one `ArrayHeavy` packet. `Serdes` picks between the
	two families once, at closure-build time, from the layout.

	:::caution
	No `put*` checks that a block is open, that the bytes fit the claim, or that the buffer is long
	enough: each writes at the block cursor and moves it, and that is all. Outside a block the cursor
	is wherever the last block left it, so the write lands on bytes that were already written —
	silently, unless it is past the end of the buffer, where `buffer.writeu8` raises.
	Past the end of the claim it is the same write into bytes nobody claimed, and
	[CodecBuffer.closeBlock] raises afterwards.
	:::
]=]
local function putU8(value: number)
	local offset = blockCursor
	blockCursor = offset + 1
	buffer.writeu8(outgoing, offset, value)
end

Codec.putU8 = putU8

--[=[
	@within CodecBuffer
	@function putU16
	@param value number
]=]
function Codec.putU16(value: number)
	local offset = blockCursor
	blockCursor = offset + 2
	buffer.writeu16(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function putU32
	@param value number
]=]
function Codec.putU32(value: number)
	local offset = blockCursor
	blockCursor = offset + 4
	buffer.writeu32(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function putI8
	@param value number
]=]
function Codec.putI8(value: number)
	local offset = blockCursor
	blockCursor = offset + 1
	buffer.writei8(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function putI16
	@param value number
]=]
function Codec.putI16(value: number)
	local offset = blockCursor
	blockCursor = offset + 2
	buffer.writei16(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function putI32
	@param value number
]=]
function Codec.putI32(value: number)
	local offset = blockCursor
	blockCursor = offset + 4
	buffer.writei32(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function putF32
	@param value number
]=]
local function putF32(value: number)
	local offset = blockCursor
	blockCursor = offset + 4
	buffer.writef32(outgoing, offset, value)
end

Codec.putF32 = putF32

--[=[
	@within CodecBuffer
	@function putF64
	@param value number
]=]
function Codec.putF64(value: number)
	local offset = blockCursor
	blockCursor = offset + 8
	buffer.writef64(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function putString
	@param value string
	@param length number
]=]
function Codec.putString(value: string, length: number)
	local offset = blockCursor
	blockCursor = offset + length
	buffer.writestring(outgoing, offset, value, length)
end

--[=[
	@within CodecBuffer
	@function putBuffer
	@param value buffer
	@param length number
]=]
function Codec.putBuffer(value: buffer, length: number)
	local offset = blockCursor
	blockCursor = offset + length
	buffer.copy(outgoing, offset, value, 0, length)
end

--[=[
	@within CodecBuffer
	@function claim
	@param length number
	@return buffer -- where to write
	@return number -- the offset to write the first byte at

	Takes `length` bytes and hands back the buffer and where they start, so a caller that knows its
	own layout can write all of them itself.

	```lua
	local out, at = Buffer.claim(6)
	buffer.writeu8(out, at, entity.id)
	buffer.writeu8(out, at + 1, entity.x)
	```

	:::caution
	The buffer is only valid until the next call that can grow it, which is any `write*` or another
	`claim` outside a block. Write the bytes and drop the reference; never keep it across a field.
	:::

	:::caution
	Inside an open block the bytes come out of the block's claim rather than from the end of the
	buffer: the block cursor moves by `length`, nothing is allocated, and nothing checks that the
	block has that many left. They count toward the exact fill [CodecBuffer.closeBlock] checks, so
	a claim the layout did not count is a raise there.
	:::

	:::note
	This is the one primitive that pays a call **per struct** rather than per value, and that is the
	whole of its reason to exist: `PLAN-M4` phase 7 measured a 100-entity payload spending half its
	encode time in closure calls, and a struct of six numbers costs seven of them before a byte is
	written. `Serdes` uses it for a struct whose fields are all fixed-size numbers, and since issue
	#9 for one that also has booleans, enums or optionals — whose bitfield, when the struct opens
	its own, is the first bytes of the same claim.
	:::
]=]
function Codec.claim(length: number): (buffer, number)
	if blockDepth > 0 then
		local offset = blockCursor
		blockCursor = offset + length
		return outgoing, offset
	end

	--[[ `allocate` first and *then* read `outgoing`: growth replaces the buffer, so a reference
	     taken before the call would be the old one and the bytes would be written into a buffer
	     nothing is going to send. ]]
	local offset = allocate(length)
	return outgoing, offset
end

--[=[
	@within CodecBuffer
	@function release
	@param length number -- bytes at the end of the last claim that were not written

	Hands back the tail of the [CodecBuffer.claim] just made.

	```lua
	local out, at = Buffer.claim(3)
	buffer.writeu8(out, at, entity.hp)

	if entity.target == nil then
		Buffer.release(2)
	end
	```

	For a struct with an optional number in it, whose size is one of a few known ones and is not
	known until the fields have been looked at. Claiming the largest and returning what an absent
	field did not use is one call on the packets that have one, where measuring first is a second
	pass over every packet (issue #9).

	:::caution
	Only the claim that was made last, and only before anything else is written: this moves the end
	of the buffer back, so bytes written after the claim would be the ones given away.
	:::

	:::caution
	`length` is not checked against the claim. More than was claimed moves the end of the buffer
	back over bytes written before it, which the next write then overwrites, and nothing reports
	it. Inside an open block the block cursor moves back instead, the block ends short, and
	[CodecBuffer.closeBlock] raises — a writer that releases does not belong in a block.
	:::
]=]
function Codec.release(length: number)
	--[[ Inside a block this leaves the block short, and `closeBlock` says so. That is the right
	     answer rather than a case to handle: a block is a payload whose size never varies, so a
	     writer releasing inside one disagrees with the layout about what it writes. ]]
	if blockDepth > 0 then
		blockCursor -= length
		return
	end

	outgoingUsed -= length
end

--[=[
	@within CodecBuffer
	@function reserve
	@param length number
	@return number -- the offset to patch later

	Claims bytes now to fill in later. A bitfield's value is not known until every flag in its
	scope has been visited, so its slot is reserved on the way in and written on the way out
	(`docs/WIRE-FORMAT.md` §5).

	:::caution
	The offset is absolute, in whichever buffer is the outgoing one when `patch*` is called. Growth
	keeps it good, because growth copies. A [CodecBuffer.shift] at or before it, a
	[CodecBuffer.rollback] to before it, a [CodecBuffer.take] or a [CodecBuffer.load] make it stale,
	and `patchU8`, `patchU16` and `patchU32` check nothing: a stale offset is a write into another
	packet's bytes, or a raise from `buffer.writeu8` when it is past the end of the buffer.
	:::
]=]
function Codec.reserve(length: number): number
	if blockDepth > 0 then
		--[[ Inside a block the space is already claimed, so a reservation is a cursor step. One
		     branch per scope rather than per field: scopes open at a payload root and at dynamic
		     array elements, never at a value. ]]
		local offset = blockCursor
		blockCursor = offset + length
		return offset
	end

	return allocate(length)
end

--[=[
	@within CodecBuffer
	@function patchU8
	@param offset number
	@param value number
]=]
function Codec.patchU8(offset: number, value: number)
	buffer.writeu8(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function patchU16
	@param offset number
	@param value number
]=]
function Codec.patchU16(offset: number, value: number)
	buffer.writeu16(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function patchU32
	@param offset number
	@param value number
]=]
function Codec.patchU32(offset: number, value: number)
	buffer.writeu32(outgoing, offset, value)
end

--[=[
	@within CodecBuffer
	@function shift
	@param from number -- absolute offset of the first byte to move
	@param by number -- how many bytes to open up

	Opens `by` bytes at `from`, moving everything after it along.

	This exists for one case and should stay that way: a `counted` packet reserves one byte for its
	length before the payload is written, and a payload of 128 bytes or more needs two — three from
	16,384. Widening the reservation after the fact is cheaper than the alternatives — serialising into a scratch
	buffer and copying costs a move on **every** counted packet, while this costs one only on the
	large ones.

	:::caution
	Absolute offsets taken before the shift are stale afterwards if they sit at or past `from`.
	:::
]=]
function Codec.shift(from: number, by: number)
	local moving = outgoingUsed - from

	--[[ Grows first, so the destination exists before anything is moved into it. `buffer.copy`
	     handles an overlapping move on one buffer — verified under lune, not assumed. ]]
	allocate(by)

	if moving > 0 then
		buffer.copy(outgoing, from + by, outgoing, from, moving)
	end
end

--[=[
	@within CodecBuffer
	@function instancesWritten
	@return number

	How many instances the outgoing sidecar holds. A packet that wants to record its own instance
	count reads this before and after writing its payload.
]=]
function Codec.instancesWritten(): number
	return outgoingInstanceCount
end

--[=[
	@within CodecBuffer
	@function seekInstances
	@param position number

	Moves the incoming sidecar cursor, the way [CodecBuffer.seek] moves the byte cursor. A refused
	packet has to take its instances with it, or every instance after it is read against the wrong
	field.
]=]
function Codec.seekInstances(position: number)
	incomingInstanceCursor = position
end

--[=[
	@within CodecBuffer
	@function limitInstances
	@param position number -- the last sidecar index the packet being read may take

	Bounds every subsequent [CodecBuffer.readInstance] at `position`, the way [CodecBuffer.setLimit]
	bounds the bytes. A read past it rejects and yields nil.

	[CodecBuffer.beginRead] lifts the bound, so a payload read on its own owns the whole sidecar.
]=]
function Codec.limitInstances(position: number)
	incomingInstanceLimit = position
end

--[=[
	@within CodecBuffer
	@function used
	@return number -- bytes written so far
]=]
function Codec.used(): number
	return outgoingUsed
end

--[=[
	@within CodecBuffer
	@function save
	@return Save

	Parks the outgoing buffer so another can take its place. The server serialises a broadcast once
	and then swaps between per-player buffers to copy it (`RESEARCH §3.7-E`).

	:::caution
	The record holds the outgoing buffer and its sidecar table themselves, not copies, and saving
	does not switch away from them. Follow it with a [CodecBuffer.load] before the next write: a
	write made first lands in the buffer the record names without moving the record's `used`, and
	one that grows the buffer leaves the record naming the old one. An open block is not part of
	the record.
	:::
]=]
function Codec.save(): Save
	return {
		buffer = outgoing,
		size = outgoingSize,
		used = outgoingUsed,
		instances = outgoingInstances,
		instanceCount = outgoingInstanceCount,
	}
end

--[=[
	@within CodecBuffer
	@function emptySave
	@return Save

	A parked record with nothing in it, ready to be loaded.

	The transport keeps one per recipient and refills it with [CodecBuffer.saveInto], so this is
	called once per destination rather than per packet. It exists so that the record's shape is
	defined here rather than copied into every caller that needs one.
]=]
function Codec.emptySave(): Save
	return {
		buffer = buffer.create(INITIAL_SIZE),
		size = INITIAL_SIZE,
		used = 0,
		instances = {},
		instanceCount = 0,
	}
end

--[=[
	@within CodecBuffer
	@function saveInto
	@param record Save -- overwritten in place

	[CodecBuffer.save] without the allocation.

	`save` builds a table, and the transport parks one buffer per recipient and swaps between them
	on the send path — so a `save` per swap is a table per packet, which is exactly the cost M1's
	benchmark measured as a flat 609.3 B of encode allocation on every schema. A record owned by
	the caller and refilled costs nothing after the first frame.

	:::caution
	As with [CodecBuffer.save], the record is given the live buffer and sidecar table by reference,
	and whatever buffer the record named before is dropped from it. Save into the record again after
	every run of writes and before loading another: a record filled before a write that grew the
	buffer names the buffer that was replaced.
	:::
]=]
function Codec.saveInto(record: Save)
	record.buffer = outgoing
	record.size = outgoingSize
	record.used = outgoingUsed
	record.instances = outgoingInstances
	record.instanceCount = outgoingInstanceCount
end

--[=[
	@within CodecBuffer
	@function mark
	@return number -- bytes written
	@return number -- instances written

	Where the buffer is, as two numbers rather than a record.

	Paired with [CodecBuffer.rollback] this is an allocation-free rewind, which the send path needs
	on every packet: an encode that raises has to leave the batch as it found it, and the batch
	behind the half-written packet is a real player's real traffic.
]=]
function Codec.mark(): (number, number)
	return outgoingUsed, outgoingInstanceCount
end

--[=[
	@within CodecBuffer
	@function rollback
	@param used number
	@param instanceCount number

	Rewinds to a [CodecBuffer.mark].

	The buffer itself is not shrunk — it may have grown past the mark and that growth is worth
	keeping. What is undone is the *content*: the bytes past `used` are unreachable and the sidecar
	entries past `instanceCount` are cleared, so a retained Instance does not outlive the packet
	that was abandoned.

	:::caution
	It also forgets any open block, as [CodecBuffer.discardBlock] does — which is what an encode
	that raised inside one needs, and is a surprise anywhere else. The two numbers have to be a
	[CodecBuffer.mark] of the buffer that is loaded now, taken since its last
	[CodecBuffer.take]: neither is checked, and a `used` past the current end puts bytes nobody
	wrote into the batch.
	:::
]=]
function Codec.rollback(used: number, instanceCount: number)
	for index = instanceCount + 1, outgoingInstanceCount do
		outgoingInstances[index] = nil
	end

	outgoingUsed = used
	outgoingInstanceCount = instanceCount
	blockDepth = 0
end

--[=[
	@within CodecBuffer
	@function load
	@param saved Save? -- nil starts a fresh, empty buffer

	Makes a parked record the outgoing buffer — its buffer, its sidecar table and how much of each
	is used — or, given nil, a new 64-byte buffer and an empty sidecar.

	:::caution
	Whatever was the outgoing buffer is let go without a word: bytes not parked first with
	[CodecBuffer.save] or [CodecBuffer.saveInto], or handed over with [CodecBuffer.take], are lost.
	Any open block is forgotten. And the record is read, not kept in step: once something is
	written the record is behind, so it has to be saved into again before it is loaded a second
	time.
	:::
]=]
function Codec.load(saved: Save?)
	blockDepth = 0

	if saved then
		outgoing = saved.buffer
		outgoingSize = saved.size
		outgoingUsed = saved.used
		outgoingInstances = saved.instances
		outgoingInstanceCount = saved.instanceCount
		return
	end

	outgoing = buffer.create(INITIAL_SIZE)
	outgoingSize = INITIAL_SIZE
	outgoingUsed = 0
	outgoingInstances = {}
	outgoingInstanceCount = 0
end

--[=[
	@within CodecBuffer
	@function take
	@return buffer -- an exact-size copy
	@return { Instance }

	Hands over what has been written and empties the buffer. The copy is unavoidable: the growable
	buffer is larger than its contents, and a remote must not carry the slack.

	:::note
	The buffer itself stays, at the size it grew to, so a record saved after a `take` starts the
	next frame with the capacity the last one needed. A destination that once sent a large batch
	keeps a buffer that size until [Outbound.forget] drops the record.
	:::
]=]
function Codec.take(): (buffer, { Instance })
	blockDepth = 0

	local packed = buffer.create(outgoingUsed)
	buffer.copy(packed, 0, outgoing, 0, outgoingUsed)

	--[[ `table.create` yields `{unknown}`, and Luau arrays are invariant, so the cast is the only
	     way to pre-size the destination rather than growing it element by element. ]]
	local instances = (table.create(outgoingInstanceCount) :: any) :: { Instance }
	table.move(outgoingInstances, 1, outgoingInstanceCount, 1, instances)

	--[[
		Emptied, not replaced. This used to be `load(nil)`, which put a fresh 64-byte buffer here,
		so the record `Outbound.flush` saved afterwards regrew through every doubling each frame to
		reach the size it had the frame before — five `buffer.create` and copies per destination per
		frame at 1.5 KB, while the comment at the call site said the record kept what it had
		(SECURITY-REPORT-M4 76; `bench/residue` rung 76). The sidecar is cleared for the same reason
		and one more: an `Instance` held past its frame is a reference the game cannot see.
	]]
	table.clear(outgoingInstances)
	outgoingUsed = 0
	outgoingInstanceCount = 0

	return packed, instances
end

-- ---------------------------------------------------------------------------------------------
-- Incoming
-- ---------------------------------------------------------------------------------------------

--[=[
	@interface Read
	@within CodecBuffer
	.buffer buffer
	.cursor number
	.limit number
	.instances { Instance }
	.instanceCursor number
	.instanceLimit number
	.rejection string?

	Where the *read* side is, as a record — the incoming counterpart of [CodecBuffer.Save].
]=]
export type Read = {
	buffer: buffer,
	cursor: number,
	limit: number,
	--[[ Wire data, so `{ unknown }`; see `incomingInstances`. ]]
	instances: { unknown },
	instanceCursor: number,
	instanceLimit: number,
	rejection: string?,
}

--[=[
	@within CodecBuffer
	@function saveRead
	@return Read

	Parks the read side so something else may read, and [CodecBuffer.loadRead] puts it back.

	One caller: `nw.validate` round-trips a value through the codec to hand back a schema-shaped
	copy, and a handler may call it *while a batch is being read*. Without this, that read would
	move the batch's cursor and the packets behind it would decode from the wrong offset.

	:::caution
	It allocates a record. That is affordable exactly once, on the escape hatch it exists for; the
	receive path never needs it, because a payload that decoded is valid by construction.
	:::

	:::caution
	The record does not carry the [CodecBuffer.allowUnseen] mode or its count, and the
	[CodecBuffer.beginRead] a parked read is parked for turns the mode off and zeroes the count.
	[CodecBuffer.loadRead] puts neither back, so a read that had the mode on must not be parked
	half way.
	:::
]=]
function Codec.saveRead(): Read
	return {
		buffer = incoming,
		cursor = incomingCursor,
		limit = incomingLimit,
		instances = incomingInstances,
		instanceCursor = incomingInstanceCursor,
		instanceLimit = incomingInstanceLimit,
		rejection = rejection,
	}
end

--[=[
	@within CodecBuffer
	@function loadRead
	@param saved Read
]=]
function Codec.loadRead(saved: Read)
	incoming = saved.buffer
	incomingCursor = saved.cursor
	incomingLimit = saved.limit
	incomingInstances = saved.instances
	incomingInstanceCursor = saved.instanceCursor
	incomingInstanceLimit = saved.instanceLimit
	rejection = saved.rejection
end

--[=[
	@within CodecBuffer
	@function beginRead
	@param source buffer
	@param instances { Instance }?

	Points the reader at a freshly arrived batch and clears any previous rejection.

	:::caution
	It replaces the whole read side, and there is one: the cursor goes to zero, the byte limit to
	the end of `source`, the sidecar cursor to zero with its bound lifted
	([CodecBuffer.limitInstances]), and [CodecBuffer.allowUnseen] is turned off. A read already in
	progress is lost unless it was parked with [CodecBuffer.saveRead] first — which is the case for
	anything a handler can call while a batch is being read. `instances` is kept by reference and
	read in place, never copied.
	:::

	:::caution
	Every `read*`, [CodecBuffer.span] and [CodecBuffer.readInstance] reads what this last pointed
	at. Before the first call that is an empty buffer and an empty sidecar, so a read of any bytes
	rejects as `truncated` and answers its zero, and `readInstance` answers nil.
	:::
]=]
function Codec.beginRead(source: buffer, instances: { unknown }?)
	incoming = source
	incomingCursor = 0
	incomingLimit = buffer.len(source)
	incomingInstances = instances or {}
	incomingInstanceCursor = 0
	incomingInstanceLimit = math.huge
	rejection = nil

	--[[ Off for every batch, so a read phase that raised between the two halves of a reader's
	     `allowUnseen` cannot leave the next batch standing placeholders into a signal's payload. ]]
	unseenAllowed = false
	unseenCount = 0
end

--[=[
	@within CodecBuffer
	@function setLimit
	@param position number

	Bounds every subsequent read at `position`, which is where the current packet ends.

	Without this a corrupt inner length reads into the next packet — or past the buffer, where
	`buffer.readu8` throws and takes the whole batch with it.
]=]
function Codec.setLimit(position: number)
	incomingLimit = math.min(position, buffer.len(incoming))
end

--[=[
	@within CodecBuffer
	@function limit
	@return number
]=]
function Codec.limit(): number
	return incomingLimit
end

--[=[
	@within CodecBuffer
	@function cursor
	@return number
]=]
function Codec.cursor(): number
	return incomingCursor
end

--[=[
	@within CodecBuffer
	@function seek
	@param position number

	Moves the cursor, clamped to the buffer. Used to skip a packet that failed to decode.
]=]
function Codec.seek(position: number)
	incomingCursor = math.clamp(position, 0, buffer.len(incoming))
end

--[=[
	@within CodecBuffer
	@function remaining
	@return number -- readable bytes before the limit
]=]
function Codec.remaining(): number
	return incomingLimit - incomingCursor
end

--[=[
	@within CodecBuffer
	@function reject
	@param reason string

	Records that the packet being read is not decodable. The first reason wins, because it is the
	one that describes what actually went wrong; everything after it is a consequence.
]=]
function Codec.reject(reason: string)
	if not rejection then
		rejection = reason
	end
end

--[=[
	@within CodecBuffer
	@function rejected
	@return string? -- the reason, or nil if the packet is still good
]=]
function Codec.rejected(): string?
	return rejection
end

--[=[
	@within CodecBuffer
	@function clearRejection
]=]
function Codec.clearRejection()
	rejection = nil
end

--[=[
	@within CodecBuffer
	@function span
	@param length number
	@return buffer? -- the incoming buffer, or nil when the run does not fit
	@return number -- where the run starts

	[CodecBuffer.claim]'s mirror on the read side: the bytes and where they begin, one call for a run
	whose size the layout already knows, in place of a bounds check per value.

	```lua
	local src, at = Buffer.span(size)

	if src == nil then
		return fallback
	end

	value.hp = buffer.readu8(src, at)
	```

	:::caution
	Every read after this must stay inside `length`. The bound was checked once, here, which is the
	whole point — so an offset computed from anything but the layout is a read this function has
	already promised was safe.
	:::

	:::note
	~~`ensure(length)` answered the same question as a boolean.~~ It did, and **nothing ever called
	it**: it was written in M2 for exactly this optimisation, the optimisation landed on the encode
	side only, and it sat unused until M4 phase 8 (`docs/SECURITY-REPORT-M4.md`). Returning the
	buffer and the offset is what a caller actually needs, because reading with a named
	`buffer.readu8` is the whole point and that needs both.
	:::
]=]
function Codec.span(length: number): (buffer?, number)
	local offset = incomingCursor

	if offset + length > incomingLimit then
		Codec.reject("truncated")
		return nil, 0
	end

	incomingCursor = offset + length
	return incoming, offset
end

--[=[
	@within CodecBuffer
	@function readU8
	@return number -- 0 if the read would run past the limit
]=]
function Codec.readU8(): number
	if incomingCursor + 1 > incomingLimit then
		Codec.reject("truncated")
		return 0
	end

	local value = buffer.readu8(incoming, incomingCursor)
	incomingCursor += 1
	return value
end

--[=[
	@within CodecBuffer
	@function readU16
	@return number
]=]
function Codec.readU16(): number
	if incomingCursor + 2 > incomingLimit then
		Codec.reject("truncated")
		return 0
	end

	local value = buffer.readu16(incoming, incomingCursor)
	incomingCursor += 2
	return value
end

--[=[
	@within CodecBuffer
	@function readU32
	@return number
]=]
function Codec.readU32(): number
	if incomingCursor + 4 > incomingLimit then
		Codec.reject("truncated")
		return 0
	end

	local value = buffer.readu32(incoming, incomingCursor)
	incomingCursor += 4
	return value
end

--[=[
	@within CodecBuffer
	@function readI8
	@return number
]=]
function Codec.readI8(): number
	if incomingCursor + 1 > incomingLimit then
		Codec.reject("truncated")
		return 0
	end

	local value = buffer.readi8(incoming, incomingCursor)
	incomingCursor += 1
	return value
end

--[=[
	@within CodecBuffer
	@function readI16
	@return number
]=]
function Codec.readI16(): number
	if incomingCursor + 2 > incomingLimit then
		Codec.reject("truncated")
		return 0
	end

	local value = buffer.readi16(incoming, incomingCursor)
	incomingCursor += 2
	return value
end

--[=[
	@within CodecBuffer
	@function readI32
	@return number
]=]
function Codec.readI32(): number
	if incomingCursor + 4 > incomingLimit then
		Codec.reject("truncated")
		return 0
	end

	local value = buffer.readi32(incoming, incomingCursor)
	incomingCursor += 4
	return value
end

--[=[
	@within CodecBuffer
	@function readF32
	@return number
]=]
function Codec.readF32(): number
	if incomingCursor + 4 > incomingLimit then
		Codec.reject("truncated")
		return 0
	end

	local value = buffer.readf32(incoming, incomingCursor)
	incomingCursor += 4
	return value
end

--[=[
	@within CodecBuffer
	@function readF64
	@return number
]=]
function Codec.readF64(): number
	if incomingCursor + 8 > incomingLimit then
		Codec.reject("truncated")
		return 0
	end

	local value = buffer.readf64(incoming, incomingCursor)
	incomingCursor += 8
	return value
end

--[=[
	@within CodecBuffer
	@function readString
	@param length number
	@return string -- empty if the read would run past the limit

	:::caution
	`length` has to be a whole number that is not negative, and on this path it is a number a peer
	chose. Only the far end is checked here: a negative length passes the limit test and raises
	inside `buffer.readstring`, which is wire data reaching an error (G4). `Serdes` holds a length
	to its declared range first and `Batch` reads it as a varint, which is never negative.
	:::
]=]
function Codec.readString(length: number): string
	if incomingCursor + length > incomingLimit then
		Codec.reject("truncated")
		return ""
	end

	local value = buffer.readstring(incoming, incomingCursor, length)
	incomingCursor += length
	return value
end

--[=[
	@within CodecBuffer
	@function readBuffer
	@param length number
	@return buffer -- a copy `length` bytes long, or an empty buffer if the read would run past the limit

	:::caution
	The same precondition as [CodecBuffer.readString], for the same reason: a negative `length`
	passes the limit test and raises inside `buffer.create`.
	:::
]=]
function Codec.readBuffer(length: number): buffer
	if incomingCursor + length > incomingLimit then
		Codec.reject("truncated")
		return buffer.create(0)
	end

	local value = buffer.create(length)
	buffer.copy(value, 0, incoming, incomingCursor, length)
	incomingCursor += length
	return value
end

--[=[
	@within CodecBuffer
	@function readVarint
	@return number

	Five bytes is all a 32-bit value can need, and the fifth carries four bits. A fifth byte with
	anything else set — the high bits, or the continuation bit that would ask for a sixth — is
	rejected rather than wrapped: `bit32.lshift` by 28 drops the high bits silently, so
	`ff ff ff ff 1f` used to read as 2^32 − 1 and a length or an id past the format's range came
	out as one inside it (M4 report, finding 8). A run of continuation bytes is the same case and
	does not loop.
]=]
function Codec.readVarint(): number
	local result = 0
	local shift = 0

	for _ = 1, VARINT_MAX_BYTES - 1 do
		local byte = Codec.readU8()
		result = bit32.bor(result, bit32.lshift(bit32.band(byte, 0x7F), shift))

		if bit32.band(byte, 0x80) == 0 then
			return result
		end

		shift += 7
	end

	local last = Codec.readU8()

	if last > 0x0F then
		Codec.reject("varint past 32 bits")
		return 0
	end

	return bit32.bor(result, bit32.lshift(last, shift))
end

--[=[
	@within CodecBuffer
	@function readInstance
	@return unknown -- nil for an entry that is not there, and whatever the peer put there otherwise

	Consumes the next entry in write order. A packet that is skipped must skip its instances too, or
	every later packet reads the wrong ones.

	Nil has two causes and only one of them is a rejection here. An entry inside the packet's bound
	([CodecBuffer.limitInstances]) that holds nothing is returned as nil, for the caller to refuse:
	Roblox delivers nil in place of an Instance the receiver cannot see, so that is an honest
	sender's packet. A read *past* the bound is rejected on the spot, because the entry it would take
	is the next packet's.

	:::caution
	**`unknown`, not `Instance?`.** A sidecar entry is a client argument like any other:
	`FireServer(buffer, { {} })` puts a table there, and `value:IsA(class)` on a table raises on the
	receive path, which is guarantee G4 broken by the one piece of wire data that does not travel in
	the buffer. `Serdes` checks it with `isInstance` before asking anything else, and this type is
	what makes that check the narrowing rather than a contradiction (M4 report finding 50).
	:::
]=]
function Codec.readInstance(): unknown
	local at = incomingInstanceCursor + 1

	--[[ Moved even when the read is refused: the cursor past the bound is how `Batch.read` tells a
	     payload that outran its count from one that failed for any other reason. ]]
	incomingInstanceCursor = at

	if at > incomingInstanceLimit then
		if not rejection then
			rejection = PAST_INSTANCE_COUNT
		end

		return nil
	end

	return incomingInstances[at]
end

--[=[
	@prop UNSEEN any
	@within CodecBuffer

	The value a reader is handed in place of an Instance this peer cannot see, while
	[CodecBuffer.allowUnseen] is on. Compare against it; it has no fields.
]=]
Codec.UNSEEN = UNSEEN

--[=[
	@within CodecBuffer
	@function allowUnseen
	@param allowed boolean

	Whether an Instance entry that arrived as nil is stood in for ([CodecBuffer.UNSEEN]) rather than
	refused, from here until it is turned off again. Turning it either way zeroes
	[CodecBuffer.unseen].

	:::caution
	Off unless a reader turns it on, and [CodecBuffer.beginRead] turns it off. The stand-in is not an
	Instance and must never reach game code, so the one reader that asks — a replicated change, which
	keeps the value back and tells nobody — turns it off again before it returns.
	:::
]=]
--[[
	A mode rather than a second kind of rejection, because a rejection is sticky and the first one
	wins: a reader told "missing instance" cannot tell whether the bytes behind it decoded. The
	replicated reader needs exactly that — everything else in the change read and checked, and only
	the Instance absent — so the miss is counted beside the rejection instead of spending it
	(`PLAN-M6`, the standing resync loop).
]]
function Codec.allowUnseen(allowed: boolean)
	unseenAllowed = allowed
	unseenCount = 0
end

--[=[
	@within CodecBuffer
	@function takeUnseen
	@return boolean -- true when the caller should hand back [CodecBuffer.UNSEEN] instead of refusing

	Asked by the Instance reader when the entry it read is nil. Counts the miss when it answers true.
]=]
function Codec.takeUnseen(): boolean
	if not unseenAllowed then
		return false
	end

	unseenCount += 1
	return true
end

--[=[
	@within CodecBuffer
	@function unseen
	@return number -- how many stand-ins were handed out since [CodecBuffer.allowUnseen] was last called
]=]
function Codec.unseen(): number
	return unseenCount
end

--[=[
	@within CodecBuffer
	@function skipInstances
	@param count number
]=]
function Codec.skipInstances(count: number)
	incomingInstanceCursor += count
end

--[=[
	@within CodecBuffer
	@function instanceCursor
	@return number
]=]
function Codec.instanceCursor(): number
	return incomingInstanceCursor
end

return Codec
