--!strict
--!optimize 2

--[=[
	@class Batch

	The envelope from `docs/WIRE-FORMAT.md`, and the only place that knows it.

	```
	batch       := version:u8  packet*
	packet      := id:varint  [correlation if query]  frame  payload
	frame       := [length:varint if counted]  [instances:varint if variable]

	correlation := call:varint                -- a request, read by the side that answers
	             | call:varint  status:u8     -- a reply, read by the side that called
	```

	One version byte per batch rather than per packet: at 200 packets a batch it costs 0.005 bytes
	each, and it is what lets the format have a v2 (§1).

	Internal.
]=]

--[[
	This file is guarantee G5. Everything else in the transport can be rewritten around it; the
	length prefix is the thing that lets a refused packet be stepped over instead of taking the
	rest of the batch with it. Blink and Zap have no length field, so one bad packet costs
	everything behind it (`RESEARCH §3.8-R`).

	**Both framing modes resynchronise, not just `counted`.** A `static` channel's size is fixed at
	definition time and the id names the channel, so once the id resolves the reader already knows
	where the packet ends — no prefix needed to skip it. `bench/src/shared/Modes/netweave.luau`
	said otherwise and stopped the batch on a refused `static` packet; that was a limitation of the
	stand-in, not of the format.

	What genuinely cannot be recovered is an **unresolvable id**. Without a channel there is no
	framing, so there is no way to know where the packet ends, and the batch stops. That is the one
	honest limit and it is reported rather than hidden.
]]

local Buffer = require("../codec/Buffer")
--[[ For `Stage` alone. A leaf module with no requires of its own, and `Inbound` beside this one
     already takes it for the severities (finding 48). ]]
local Config = require("../api/Config")

local Batch = {}

--[=[
	@prop VERSION number
	@within Batch

	Wire format v1. A batch whose first byte is anything else is refused whole — a peer speaking a
	different version is a deploy problem, not a packet problem.
]=]
Batch.VERSION = 1

--[[
	One byte holds a varint up to 127. A `counted` payload longer than that needs the reservation
	widened after the fact, which is what `Buffer.shift` is for; it happens only on large payloads
	and never on the small ones that dominate.
]]
local ONE_BYTE_MAX = 127

--[[ Constant, because a peer chooses how often it is said. ]]
local UNCONSUMED = "the payload does not end where its declared length says it does"

--[=[
	@prop UNCONSUMED string
	@within Batch

	The reason a packet is refused for ending somewhere other than where its length said. Exported
	for the one reader outside this module that has to say it: a replicated change, which the sink
	reads (`Sink.change`).
]=]
Batch.UNCONSUMED = UNCONSUMED

--[[
	A remote call that brought no batch: a first argument that was not a buffer, which `Link` hands
	on as an empty one, or an empty buffer itself. netweave never sends either, so this is a peer
	that is not netweave or not this build. It was the one exit from the receive path that nothing
	heard of — no observer, no tally, no console line (M6 audit TRANSPORT-15, DOC-8). Constant: a
	peer chooses the rate.
]]
local NO_BATCH = "the remote call carried no batch: its first argument was not a buffer, or was an empty "
	.. "one, which netweave never sends"

--[[
	The two ways a packet's instance count can disagree with its own payload, and why either one
	ends the batch rather than the packet.

	A packet's sidecar entries are the `instances` after the cursor, and the packet behind it starts
	where that count says. So a count that is wrong in either direction shifts every later packet
	onto entries written for a different one, and a shifted packet decodes cleanly: the handler is
	given a real Instance, of the declared class, that the sender wrote for something else. No writer
	here produces either shape, so there is no honest batch to protect past that point.

	Neither is what an Instance the receiver cannot see looks like. That one arrives as a nil *inside*
	the count, the payload stops there, and only that packet is refused (GitHub #5).
]]
local INSTANCES_PAST_COUNT =
	"the payload reads more instances than its packet counted, so the sidecar behind it cannot be attributed"
local INSTANCES_SHORT_OF_COUNT =
	"the payload reads fewer instances than its packet counted, so the sidecar behind it cannot be attributed"

--[[
	One reason per ceiling, built on the first refusal and kept. The claim is the peer's to choose,
	so a reason that quoted it was a distinct string per packet — past the observer's repeat
	suppression, which keys on the reason, and onto the heap at a rate the peer controls, on the
	one refusal that is supposed to cost the server nothing (SECURITY-REPORT-M4 74; `bench/residue`
	rung 74). Keyed by the number rather than the channel because a query has two ceilings, and
	channels with the same ceiling can share the sentence; the table is bounded by the number of
	distinct ceilings a declaration has, not by anything a peer sends.
]]
local overCeiling: { [number]: string } = {}

--[[
	Does: returns the sentence that refuses a packet for claiming a payload longer than `ceiling`
	      bytes, built the first time that ceiling is exceeded and kept.
	Effects: writes the module-level `overCeiling[ceiling]` on the first call for a ceiling. One
	         entry per distinct ceiling the declarations have, never one per packet.
	On error: none
	Requires: `ceiling` comes from the channel (`maxBytes` or `replyMaxBytes`), never from the
	          packet. Reached by a hostile peer's bytes — any packet whose length prefix lies — so
	          the claimed length is deliberately not in the string.
]]
local function overCeilingReason(ceiling: number): string
	local reason = overCeiling[ceiling]

	if not reason then
		reason = `payload claims a length over the {ceiling} bytes this channel can hold`
		overCeiling[ceiling] = reason
	end

	return reason
end

--[=[
	@interface Sink
	@within Batch
	.resolve (id: number) -> any -- the channel with that wire id, or nil
	.answers boolean -- true where a query packet is a request: the server
	.admit (channel: any, bytes: number) -> (string?, string?) -- nil to decode it, or a reason and its stage
	.deliver (channel: any, value: any, bytes: number, call: number?) -> ()
	.change (channel: any, subject: any, bytes: number, instanceEnd: number) -> boolean -- false to stop the batch: the change took fewer Instances than counted
	.reply (channel: any, call: number, status: number, value: any?, bytes: number) -> ()
	.hello (hash: number) -> () -- a peer's protocol hash, off a control packet
	.refuse (channel: any?, stage: Stage, reason: string, bytes: number, call: number?) -> ()

	What [Batch.read] calls as it walks a batch. Every member is resolved once by the caller and
	held, so nothing here allocates per packet.

	`admit` runs **before** the payload is decoded. That ordering is the point: a packet over its
	budget costs an id read and a seek rather than a full deserialisation, so refusing is cheaper
	than accepting and a flood cannot be amplified into work (`PLAN-M2` R-2).
]=]
--[[ The stage a refusal is reported at, from the module that names them as rules. ]]
export type Stage = Config.Stage

export type Sink = {
	resolve: (id: number) -> any,
	--[[ Whether a query packet arriving here is a **request**. True on the server, false on the
	     client, and a property of the endpoint rather than of the packet — which is what lets one
	     wire id carry both directions of a query without a byte to say which. ]]
	answers: boolean,
	--[[ nil to decode the packet, or a reason and the stage to report it at. The stage is the
	     sink's to choose because the same refusal point serves two of them: over the rate is
	     `budget`, and a peer on a protocol this one does not share is `protocol`. ]]
	admit: (channel: any, bytes: number) -> (string?, Stage?),
	deliver: (channel: any, value: any, bytes: number, call: number?) -> (),
	--[[ A replicated subject's change. The subject has been read; the change itself has not,
	     because folding it into a baseline needs one this module does not hold. The sink reads it
	     from the buffer, which is positioned at it and limited to the packet's end, with the
	     sidecar bounded at `instanceEnd`.

	     The sink is also the one that knows whether the change was read to its end, so it checks
	     both halves before it folds anything: a change that read whole and left bytes inside its
	     length is refused by the sink, as `Batch.UNCONSUMED`, like any other packet; one that read
	     whole and took fewer Instances than the packet counted is answered with **false**, having
	     folded and reported nothing, and this module stops the batch — the sidecar behind it cannot
	     be attributed (`PLAN-M6` D-8). True otherwise, including for a change the sink refused or
	     did not read at all. (M6 audit TRANSPORT-11, TRACK-2, CODEC-7, REPL-10.) ]]
	change: (channel: any, subject: any, bytes: number, instanceEnd: number) -> boolean,
	reply: (channel: any, call: number, status: number, value: any?, bytes: number) -> (),
	--[[ A peer's protocol hash, off a control packet. Once per session per peer, ~~in the first batch
	     it sends~~ in a batch of its own that is the first remote call it makes (`Outbound.hello`,
	     since the M6 audit's TRANSPORT-4) — and `bytes` is what the whole control packet cost, so a mismatch is reported with
	     the same accounting as any other refusal. ]]
	hello: (hash: number, bytes: number) -> (),
	--[[ A peer asking for a replicated channel in full, because it can no longer read the changes.
	     The id is unresolved: this module reads control packets before it resolves anything, and
	     the sink is where a channel that does not exist is refused rather than assumed. ]]
	resync: (id: number, bytes: number) -> (),
	--[[ A peer's per-namespace digest, positioned and limited to its body but **not decoded**: the
	     sink calls [Batch.readDigest] if it wants it, so a peer sending three hundred of them costs
	     a table read each after the first (`PLAN-M5` D-7). Optional: a sink without one sees the
	     kind reported as one this build does not read, like any other it lacks. ]]
	digest: ((bytes: number) -> ())?,
	refuse: (channel: any?, stage: Stage, reason: string, bytes: number, call: number?) -> (),
}

--[=[
	@interface NamespaceDigest
	@within Batch
	.name string
	.hash number -- FNV-1a over that namespace's channel signatures, in id order
]=]
export type NamespaceDigest = { name: string, hash: number }

--[=[
	@prop HELLO number
	@within Batch

	The control kinds carried on channel id 0, which is reserved (`WIRE-FORMAT.md` §3).

	`HELLO` is a peer announcing the hash of its own declarations, once, in a batch of its own that
	leaves before anything else it sends.
]=]
--[[
	A control packet carries its body length, and an unknown kind is skipped rather than fatal.

	Id 0 is reserved "for the handshake, and anything v2 needs", and a reserved slot that cannot be
	extended without breaking every v1 reader is not reserved for anything. The length is what makes
	a kind this build has never heard of steppable — three bytes of overhead, once per session,
	against having to bump the batch version to add a control message.
]]
local HELLO = 1

--[[
	`RESYNC` is a peer saying it has lost track of a replicated channel and needs all of it again.

	It is a control kind rather than a channel because it is *about* a channel and cannot be sent on
	one — the channel it names is server-to-client, so there is no direction for a client's packet
	on it, and G6 refuses exactly that before decode. Reserved id 0 with a length in front of the
	body is the extension point the format set aside for this (`WIRE-FORMAT.md` §3), so a v1 reader
	that has never heard of it steps over it and says so rather than dying.

	It is also the only packet in netweave a client sends that makes the server do work it did not
	choose. ~~The bound is that the resend it provokes happens once in the tick that follows however
	many arrive — so the worst a peer can extract is a whole state per tick.~~ That was the wrong bound,
	measured in M4 phase 8: one per tick is one full state per frame. The bound that holds is in
	`Inbound`, not here — one resend per `resyncTicks` window per (peer, channel), the asks inside a
	window remembered and honoured when it closes (`WIRE-FORMAT.md` §2).
]]
local RESYNC = 2

--[[
	`DIGEST` is a peer saying which namespaces it declares and what each one hashes to, so that a
	refusal at `protocol` can name the namespace the two builds disagree in rather than two hashes.

	Written beside every hello — a client's first packet, and the server's answer to a mismatch —
	so it costs once per session on the happy path and once per mismatched peer otherwise. Read only
	by a peer that has already refused the sender and not yet named the reason (`PLAN-M5` D-7).
]]
local DIGEST = 3

--[[ Bounds on what a digest body may claim, so decoding one is bounded by the declaration it
     describes rather than by the peer: nobody declares a thousand namespaces or a name past a
     line. Past either, the body is refused as malformed, which it is. ]]
local DIGEST_MAX_NAMESPACES = 1024
local DIGEST_MAX_NAME = 255

--[[ The repeat of the reason above it, without the kind. Constant, so a batch packed with control
     kinds this build does not read allocates one string rather than one per packet. ]]
local ANOTHER_CONTROL_KIND = "another control kind this build does not read, in the same batch"

--[[ A control body that fails to parse inside the length it declared. Constant, because a peer
     chooses how often it is said. ]]
local TRUNCATED_CONTROL_BODY = "a control packet's body ends before the value it carries does"

Batch.HELLO = HELLO
Batch.RESYNC = RESYNC
Batch.DIGEST = DIGEST

--[=[
	@prop OK number
	@within Batch

	The reply statuses. `OK` carries an answer behind it; every other code ends the packet at the
	status byte.

	| Code | Meaning | What the caller can do |
	|---|---|---|
	| `OK` | the answer follows | use it |
	| `REFUSED` | a policy said no, or the rate budget did | do not retry with the same input |
	| `FAILED` | the handler raised, or the answer did not encode | report a bug |
	| `UNHANDLED` | nothing is attached to answer this channel | wire up `:handle` |
	| `BUSY` | this player already holds every call slot the server will | back off and retry |
]=]
--[[
	Codes, not the server's reason string.

	A refusal's reason is written for the game that owns the server: it names the policy, the field,
	sometimes the player. Sending it to the client would publish the authorization model to the
	machine that model exists to distrust, one denied request at a time. The caller learns *that* it
	was refused and which class of thing went wrong, which is all it can act on; the reason itself
	goes to the observer on the server, where the game can read it (`PLAN-M3` D-12).
]]
local OK = 0

Batch.OK = OK
Batch.REFUSED = 1
Batch.FAILED = 2
Batch.UNHANDLED = 3
Batch.BUSY = 4

-- ---------------------------------------------------------------------------------------------
-- Writing
-- ---------------------------------------------------------------------------------------------

--[=[
	@within Batch
	@function begin

	Writes the version byte if this buffer has not been started yet. Called before every packet;
	the emptiness check is what makes it once per batch rather than once per packet.
]=]
function Batch.begin()
	if Buffer.used() == 0 then
		Buffer.writeU8(Batch.VERSION)
	end
end

--[[ How many bytes a varint takes. A length written ahead of its body needs it to size the body,
     and one patched in behind needs it to know how far to widen the byte it reserved. ]]
local function varintSize(value: number): number
	local size = 1

	while value >= 128 do
		value = value // 128
		size += 1
	end

	return size
end

--[[
	Does: writes `value` as a varint at offset `at` of the outgoing buffer, where one byte was
	      reserved for it. A value up to 127 overwrites that byte. A larger one first opens the
	      extra bytes it needs right after the reserved one, moving everything behind them along.
	Effects: overwrites bytes of the loaded outgoing buffer. In the wide case `Buffer.shift` grows
	         the buffer's used length by one to four bytes, and may replace the buffer with a larger
	         one; every offset past `at` taken before the call is stale after it.
	On error: none
	Requires: `at` came from `Buffer.reserve(1)` on the outgoing buffer that is still loaded, and no
	          block is open. `value` is a whole number from 0 up to 2^32 - 1. With two reservations
	          in one frame, the later one is patched first.

	A varint whose value is not known until the bytes it measures have been written.

	Reserve one byte, write, then patch — and widen if the value turned out not to fit. The widen
	moves everything after the reservation, so the two reservations in a frame are patched from the
	back: the instance count first, then the length, whose value counts payload bytes and is
	therefore unaffected by a shift that happens after it.

	**It widens as far as the value needs.** ~~Two bytes and no further: past 16,383 this raised,
	under a comment calling a schema that reaches it "a design problem, not a runtime one".~~ Nothing
	refused that schema at design time — `t.string`, `t.buffer` and `t.array` all declare up to 65,535
	— so the channel was accepted and the raise arrived at the first large `send`, or on the tick
	with no call site to raise at (issue #4; M4 report, finding 24). The cap was only ever the
	writer's: `Buffer.readVarint` takes five bytes and `WIRE-FORMAT.md` §2 says `length:varint`, so a
	three-byte length is one every reader already reads.

	`PLAN-M3` phase 9 kept the cap on the grounds that a wider frame "costs a byte on every counted
	packet forever". It does not: the reservation is still one byte, and the widen is a move paid
	only by a payload that needs it — a packet under 16,384 bytes is byte for byte what it was.

	No upper check, because none can fire: a buffer cannot reach the 2^32 a five-byte varint ends
	at, and what bounds a payload is the schema's own ceiling.
]]
local function patchVarint(at: number, value: number)
	if value <= ONE_BYTE_MAX then
		Buffer.patchU8(at, value)
		return
	end

	local extra = varintSize(value) - 1

	Buffer.shift(at + 1, extra)

	for offset = at, at + extra - 1 do
		Buffer.patchU8(offset, bit32.bor(bit32.band(value, 0x7F), 0x80))
		value = bit32.rshift(value, 7)
	end

	Buffer.patchU8(at + extra, value)
end

--[=[
	@within Batch
	@function writeBody
	@param channel Channel
	@param value any
	@error "[netweave] ..." -- `value` does not satisfy the channel's schema; the half-written packet stays in the outgoing buffer for the caller to rewind (`Buffer.mark`, `Buffer.rollback`)

	The packet without the version byte, for a caller that is building one packet on its own rather
	than appending to a batch.

	The fan-out path needs this: it serialises once into a buffer of its own and copies the bytes
	into each recipient, and a version byte in the scratch would have to be stripped on the way in —
	an offset to get wrong on every broadcast for no gain.

	:::caution
	Writes into whichever outgoing buffer is loaded, and writes no version byte. The caller must have
	loaded the destination's buffer, and called [Batch.begin] on any buffer these bytes end up in.
	:::
]=]
--[[
	Does: appends a packet's frame and payload to the outgoing buffer: one reserved byte for the
	      length when the codec is `counted`, one for the instance count when the codec cannot know
	      it ahead (`codec.instances == nil`), then the payload `codec.write(value)` produces, then
	      both reservations patched with what was written.
	Effects: grows the loaded outgoing buffer, and its instance sidecar by whatever the payload
	         carries. Nothing else.
	On error: raises whatever `codec.write` raises for a value the schema forbids — a "[netweave]"
	          message. That value is the game's, never wire data. The bytes written so far stay in
	          the buffer, with the reservations unpatched: the caller rewinds.
	Requires: the packet's channel id, and for a query its call id and status, are already written;
	          `Buffer.discardBlock` was called at the start of this packet, because `Buffer.reserve`
	          takes its byte from a block left open by an earlier raise; the caller holds a
	          `Buffer.mark` to roll back to.

	The frame and the payload, for whichever codec the direction calls for.

	A query writes its `args` codec one way and its `returns` codec the other, and everything from
	the frame down is identical between them — so it is written once here rather than twice, which
	is also what stops the two from drifting apart.
]]
local function writeFramed(codec: any, value: any)
	local counted = codec.framing == "counted"
	local variable = codec.instances == nil

	local lengthAt = if counted then Buffer.reserve(1) else -1
	local instancesAt = if variable then Buffer.reserve(1) else -1

	local payloadStart = Buffer.used()
	local instancesStart = Buffer.instancesWritten()

	codec.write(value)

	local length = Buffer.used() - payloadStart

	--[[ Back to front: widening the instance count moves the payload but not the length byte in
	     front of it, and `length` counts payload bytes only, so it stays correct either way. ]]
	if variable then
		patchVarint(instancesAt, Buffer.instancesWritten() - instancesStart)
	end

	if counted then
		patchVarint(lengthAt, length)
	end
end

--[=[
	@within Batch
	@function writeChange
	@param channel Channel -- a `replicate` channel
	@param subject any -- which value this is
	@param old any -- what the recipient already has, or nil
	@param new any -- what it should have, or nil to say the subject is gone
	@return boolean -- false when there was nothing to say, and nothing was written
	@error "[netweave] ..." -- `subject` or `new` does not satisfy its schema; unlike the false return this rolls nothing back, so the caller rewinds (`Buffer.mark`, `Buffer.rollback`)

	One replicated subject's change, for one recipient.

	The packet is `id`, a length, an instance count if the schema can carry Instances, the
	**subject**, and the change. The subject is inside the frame rather than beside it, because a
	packet whose length does not cover the subject could be stepped over into the middle of one —
	and stepping over a refused packet is guarantee G5.

	:::note
	A change is always `counted`, even where the patch layout is statically sized. The same channel
	emits a removal — flags and nothing else — and a change carrying values, so the reader cannot
	know where a refused one ends from the schema alone. That is the length prefix earning its byte
	rather than spending one.
	:::

	:::caution
	Returns **false and writes nothing** when the recipient is already up to date, and the caller
	must not have written anything else in between: everything from the channel id onward is rolled
	back. `Delta.write` is what decides, and it can only decide by trying.
	:::
]=]
function Batch.writeChange(channel: any, subject: any, old: any, new: any): boolean
	--[[ The whole packet, not just the payload. A change that turns out to be empty has to take its
	     own id and length prefix with it, because a bare id would decode as the next packet. ]]
	local used, instances = Buffer.mark()

	--[[ Before the mark is used for anything: `begin` writes the version byte only into an empty
	     batch, so a rollback that takes it with it leaves the batch empty and the next packet
	     writes it again. Leaving it out entirely is what the first end-to-end run did, and the
	     reader then took the length prefix for a channel id — the batch decoded as garbage without
	     ever failing a check, because a version byte of 1 is also a channel id of 1. ]]
	Batch.begin()
	Buffer.discardBlock()
	Buffer.writeVarint(channel.id)

	local variable = channel.changeInstances
	local lengthAt = Buffer.reserve(1)
	local instancesAt = if variable then Buffer.reserve(1) else -1

	local payloadStart = Buffer.used()
	local instancesStart = Buffer.instancesWritten()

	channel.subjectCodec.write(subject)

	if not channel.delta.write(old, new) then
		Buffer.rollback(used, instances)
		return false
	end

	local length = Buffer.used() - payloadStart

	if variable then
		patchVarint(instancesAt, Buffer.instancesWritten() - instancesStart)
	end

	patchVarint(lengthAt, length)
	return true
end

function Batch.writeBody(channel: any, value: any)
	--[[
		A packet boundary is where a block left open by a raising encode gets cleaned up. Without
		this, the length byte reserved below would be taken from that block's stale cursor — and
		`Buffer.reserve` is block-aware precisely so that a bitfield inside a block works, so the one
		that leaks is the one that matters.
	]]
	Buffer.discardBlock()
	Buffer.writeVarint(channel.id)
	writeFramed(channel.codec, value)
end

--[=[
	@within Batch
	@function writeRequest
	@param channel Channel
	@param call number -- the caller's id for this call, echoed back in the reply
	@param value any
	@error "[netweave] ..." -- `value` does not satisfy the `args` schema; the half-written packet stays in the outgoing buffer for the caller to rewind (`Buffer.mark`, `Buffer.rollback`)

	A query going out from the side that called. The same packet as any other but for the call id,
	which sits between the channel id and the frame.

	The id is framing rather than payload on purpose. A `counted` channel's length prefix counts the
	bytes the schema produced, so the derived byte ceiling stays a statement about the schema and
	does not have to be adjusted by however many bytes this particular call id took to write.
]=]
function Batch.writeRequest(channel: any, call: number, value: any)
	Batch.begin()
	Buffer.discardBlock()
	Buffer.writeVarint(channel.id)
	Buffer.writeVarint(call)
	writeFramed(channel.codec, value)
end

--[=[
	@within Batch
	@function writeReply
	@param channel Channel
	@param call number -- the id the caller sent
	@param status number -- `Batch.OK`, and the answer follows; anything else ends the packet
	@param value any? -- the answer, when the status is `Batch.OK`
	@error "[netweave] ..." -- the status is `Batch.OK` and `value` does not satisfy the `returns` schema; the half-written packet stays in the outgoing buffer for the caller to rewind (`Buffer.mark`, `Buffer.rollback`)

	The answer going back. A non-`OK` status ends the packet at the status byte: no frame, no
	payload.

	The alternative was a zero-length payload, which a `counted` schema can express and a `static`
	one cannot — a refused reply on a schema fixed at forty bytes would have had to carry forty
	bytes of nothing. Ending the packet is uniform across both framings and stays resynchronisable,
	because by then the reader has already read everything it needs to know where the packet ends.
]=]
function Batch.writeReply(channel: any, call: number, status: number, value: any?)
	Batch.begin()
	Buffer.discardBlock()
	Buffer.writeVarint(channel.id)
	Buffer.writeVarint(call)
	Buffer.writeU8(status)

	if status == Batch.OK then
		writeFramed(channel.responseCodec, value)
	end
end

--[=[
	@within Batch
	@function writePacket
	@param channel Channel
	@param value any
	@error "[netweave] ..." -- `value` does not satisfy the channel's schema; the half-written packet stays in the outgoing buffer for the caller to rewind (`Buffer.mark`, `Buffer.rollback`)

	Appends one packet to the current outgoing buffer, version byte included if it is the first.

	Raises if the value does not satisfy the schema — that is the encode-side posture, and the
	caller owns the rewind (`Serdes.Codec.write`).

	:::caution
	A raise leaves the partial packet in the buffer, and a batch sent with it is undecodable from
	that offset on. The two callers that send rewind: `Outbound`'s `guarded` rolls back to a mark,
	and its unreliable path takes and discards the whole one-packet batch. Everything else that calls
	this — the benchmarks, the suites — writes values the schema accepts. Checked for the M6 audit
	fixes, after phase 1 added raises to the writers (the vector checks, D-14's missing field).
	:::
]=]
function Batch.writePacket(channel: any, value: any)
	Batch.begin()
	Batch.writeBody(channel, value)
end

--[=[
	@within Batch
	@function writeHello
	@param hash number -- this peer's protocol hash

	The handshake packet, on reserved channel id 0.

	Written once per session, ~~as the first packet this peer sends~~ as a batch of its own that
	leaves before anything else this peer sends that peer (`Outbound.hello`, since the M6 audit's
	TRANSPORT-4), so the peer on the other end learns whether it is talking to a build it agrees with
	before it has read anything else ~~in the batch~~ (`WIRE-FORMAT.md` §4).
]=]
function Batch.writeHello(hash: number)
	Batch.begin()
	Buffer.discardBlock()
	Buffer.writeVarint(0)
	Buffer.writeU8(HELLO)
	Buffer.writeVarint(4)
	Buffer.writeU32(hash)
end

--[=[
	@within Batch
	@function writeDigest
	@param entries { NamespaceDigest } -- this peer's namespaces, in channel order; a reader must not rely on the order

	"These are the namespaces I declare, and what each hashes to." Written beside a hello, on the
	reserved control id, so the peer that refuses this one can say which namespace to look in.
]=]
function Batch.writeDigest(entries: { NamespaceDigest })
	Batch.begin()
	Buffer.discardBlock()
	Buffer.writeVarint(0)
	Buffer.writeU8(DIGEST)

	--[[ Sized and written ahead of the body rather than reserved and patched behind it, as the
	     resync below does: the size is a sum that is known before a byte is written. ]]
	local body = varintSize(#entries)

	for _, entry in entries do
		local length = #entry.name
		body += varintSize(length) + length + 4
	end

	Buffer.writeVarint(body)
	Buffer.writeVarint(#entries)

	for _, entry in entries do
		local length = #entry.name
		Buffer.writeVarint(length)
		Buffer.writeString(entry.name, length)
		Buffer.writeU32(entry.hash)
	end
end

--[=[
	@within Batch
	@function readDigest
	@return { NamespaceDigest }? -- nil when the body is malformed or claims more than a declaration can hold

	Decodes the digest the reader is positioned at. Called by a sink's `digest` handler, and only
	when it wants the answer; the reader itself never decodes one, because a peer can send them
	without limit and decoding allocates a table per namespace.

	:::caution
	Only inside a sink's `digest` handler, where [Batch.read] has put the cursor at the body and the
	limit at its end. It moves the read cursor, and a malformed body leaves the `Buffer` rejection
	set: [Batch.read] clears it and seeks past the body afterwards, and any other caller would have
	to. Nothing here raises — the body is a peer's bytes.
	:::
]=]
function Batch.readDigest(): { NamespaceDigest }?
	local count = Buffer.readVarint()

	if Buffer.rejected() or count > DIGEST_MAX_NAMESPACES then
		return nil
	end

	--[[ `table.create` yields `{unknown}` and Luau arrays are invariant, so the cast is the only way
	     to pre-size this rather than growing it entry by entry. ]]
	local entries: { NamespaceDigest } = (table.create(count) :: any) :: { NamespaceDigest }

	for index = 1, count do
		local length = Buffer.readVarint()

		if Buffer.rejected() or length > DIGEST_MAX_NAME then
			return nil
		end

		local name = Buffer.readString(length)
		local hash = Buffer.readU32()

		if Buffer.rejected() then
			return nil
		end

		entries[index] = { name = name, hash = hash }
	end

	return entries
end

--[=[
	@within Batch
	@function writeResync
	@param id number -- the replicated channel this peer has lost track of

	"I cannot read your changes any more; send me everything."

	A change is only meaningful against the value it was computed from, so a change that did not
	arrive makes every change after it unreadable — and the peer that refused the packet is the one
	that knows. This is that peer saying so, on the reserved control id.

	`PLAN-M4` D-2 expected a sequence number on the wire to find the gap. There is none, because the
	gap does not have to be found: the endpoint that dropped the packet reported it at the time.
]=]
function Batch.writeResync(id: number)
	Batch.begin()
	Buffer.discardBlock()
	Buffer.writeVarint(0)
	Buffer.writeU8(RESYNC)

	--[[ The body is one varint, and its length is written anyway. A control packet's length is what
	     makes an unknown kind steppable, so leaving it off a known one would make the format's
	     extension point depend on which kinds a reader happens to know. ]]
	local at = Buffer.reserve(1)
	local start = Buffer.used()

	Buffer.writeVarint(id)
	patchVarint(at, Buffer.used() - start)
end

-- ---------------------------------------------------------------------------------------------
-- Reading
-- ---------------------------------------------------------------------------------------------

--[=[
	@within Batch
	@function read
	@param packed buffer
	@param instances { Instance }?
	@param sink Sink
	@return boolean -- false when the batch stopped with packets behind the stop that were never read

	Walks a batch, delivering what decodes and reporting what does not.

	Nothing here raises. Every failure is a value handed to `sink.refuse`, because the bytes came
	off the wire and a malicious client must not be able to abort the loop (`DESIGN-API.md` G4).
	An empty batch is refused too: netweave never sends one, and it is what `Link` hands on for a
	remote call that carried no buffer.

	:::caution
	It takes the one global read cursor (`Buffer.beginRead`) and holds it until it returns, so a
	sink member must not yield and must not start another read: a second batch read in the gap
	would leave this loop walking that batch's bytes. ~~A sink member must not yield~~ Since
	`PLAN-M6` D-16 that holds by construction for the one piece of game code a sink reaches — the
	observers behind a refusal run on `Observer`'s own thread and cannot park this one — and what a
	sink must still not do is start another read. A raise from a sink member is not caught
	here: it leaves this function with the rest of the batch unread. `Inbound.receive` is the
	caller that wraps it in a `pcall`.
	:::

	:::note
	A false return means packets behind the stop were lost without being read, so nobody knows which
	channels they were on: a version this build does not read, an id it cannot frame, or a sidecar
	count that disagreed with its payload with bytes behind it. The sink has been told about the stop
	once, through `refuse`; the caller decides what else the loss costs — on a client, every
	replicated channel it holds (`Inbound.receive`). A stop because a varint, a length or a body runs
	off the end returns true: there is nothing behind it but the packet the refusal already names.
	:::
]=]
function Batch.read(packed: buffer, instances: { unknown }?, sink: Sink): boolean
	local size = buffer.len(packed)

	if size == 0 then
		sink.refuse(nil, "parse", NO_BATCH, 0)
		return true
	end

	Buffer.beginRead(packed, instances)

	local answers = sink.answers
	local version = Buffer.readU8()

	--[[ Whether a control kind this build cannot read has already been named in this batch. ]]
	local unknownKind = false

	if Buffer.rejected() or version ~= Batch.VERSION then
		sink.refuse(nil, "parse", `batch version {version} is not {Batch.VERSION}`, size)
		return false
	end

	while Buffer.cursor() < size do
		Buffer.setLimit(size)

		local packetStart = Buffer.cursor()
		local id = Buffer.readVarint()

		if Buffer.rejected() then
			sink.refuse(nil, "parse", "truncated channel id", size - packetStart)
			return true
		end

		--[[
			Id 0 is control traffic and has no channel behind it (`WIRE-FORMAT.md` §3).

			It is read before `resolve` because resolving 0 would fail, and the failure would be the
			unrecoverable one: the batch would stop on the very packet that exists to explain why the
			two peers disagree.
		]]
		if id == 0 then
			local kind = Buffer.readU8()
			local length = if Buffer.rejected() then 0 else Buffer.readVarint()

			if Buffer.rejected() then
				sink.refuse(nil, "parse", "truncated control packet", size - packetStart)
				return true
			end

			local bodyStart = Buffer.cursor()
			local bodyEnd = bodyStart + length

			if bodyEnd > size then
				sink.refuse(nil, "parse", "control body runs past the batch", size - packetStart)
				return true
			end

			--[[ What a refusal of this packet reports: id, kind, length and body, the same span every
			     other refusal counts. The four refusals below reported `length`, the body alone, so a
			     flood of unknown kinds with empty bodies tallied zero bytes for three a packet; the
			     three sink calls were handed `size - packetStart`, the rest of the batch, so a
			     mismatched hello was reported with every packet behind it — each of which is then
			     reported again on its own (issue #7). ]]
			local controlBytes = bodyEnd - packetStart

			--[[
				Only the kinds this build knows are read. Anything else is stepped over — that is what
				the length is for — and **said out loud**, which is a separate decision.

				The forward-compatibility argument says stay quiet: a v1 reader meeting a v2 control
				message should carry on, not complain. The argument that wins is this milestone's:
				nothing on the receive path is silent, because a peer sending bytes this build cannot
				act on is exactly the skew a future deploy will need to diagnose, and the repeat
				suppression already caps what it costs at three lines per stage. Found by
				`tests/fuzz_runtime.luau`, whose "nothing vanishes" invariant this was the only
				exception to.
			]]
			if kind == HELLO and length >= 4 then
				Buffer.setLimit(bodyEnd)

				local hash = Buffer.readU32()

				if not Buffer.rejected() then
					sink.hello(hash, controlBytes)
				else
					sink.refuse(nil, "parse", TRUNCATED_CONTROL_BODY, controlBytes)
				end
			elseif kind == RESYNC and length >= 1 then
				Buffer.setLimit(bodyEnd)

				local wanted = Buffer.readVarint()

				--[[ A body that fails to parse inside its own declared length — a resync id whose
				     varint asks for a byte the length did not provide — was stepped over without a
				     word. Found by the fuzzer the round its corpus learned to write a resync
				     (PLAN-M4-BUG phase 6): `01 00 02 01 89`, one flipped bit. ]]
				if not Buffer.rejected() then
					sink.resync(wanted, controlBytes)
				else
					sink.refuse(nil, "parse", TRUNCATED_CONTROL_BODY, controlBytes)
				end
			elseif kind == DIGEST and sink.digest then
				--[[ Positioned and limited, and handed over undecoded: whether the body is worth a
				     table per namespace is the sink's call, and for every digest after the one that
				     named a peer's mismatch the answer is no. The tail below seeks past it either
				     way. ]]
				Buffer.setLimit(bodyEnd)
				sink.digest(controlBytes)
			else
				--[[ Named once per batch, counted every time. Every unknown kind is still reported —
				     `tests/fuzz_runtime.luau`'s invariant is that nothing vanishes — but a batch
				     packed with them builds one string rather than one per packet (M3 phase 9). ]]
				if unknownKind then
					sink.refuse(nil, "parse", ANOTHER_CONTROL_KIND, controlBytes)
				else
					unknownKind = true
					sink.refuse(nil, "parse", `control kind {kind} is not one this build reads`, controlBytes)
				end
			end

			--[[ The same tail every other packet takes, written out rather than jumped over. A
			     control packet carries no instances, so the sidecar cursor stands still — which is
			     a claim, not an omission, and is why the seek is here at all. ]]
			Buffer.setLimit(size)
			Buffer.seek(bodyEnd)
			Buffer.seekInstances(Buffer.instanceCursor())
			Buffer.clearRejection()
			continue
		end

		local channel = sink.resolve(id)

		if not channel then
			--[[ The one unrecoverable case. Without a channel there is no framing, so the end of
			     this packet is unknowable and everything behind it is unreachable. ]]
			sink.refuse(nil, "parse", `unknown channel id {id}`, size - packetStart)
			return false
		end

		--[[
			Which half of a query this is comes from the endpoint, not from the packet. The server
			only ever receives requests on a query id and the client only ever receives replies, so
			one wire id carries both directions and neither peer has to be told which it is holding.

			A malicious client cannot exploit that by "sending a reply": the server reads what it is
			given as a request, and it decodes against the args schema or it is refused like anything
			else.
		]]
		local query = channel.class == "query"
		local change = channel.class == "replicate"

		--[[ A change is framed by neither the state codec nor the patch's — it is the subject and
		     the change together, and `changeFraming` is the pair's shape. Always `counted`: the same
		     channel emits a removal, which is flags and nothing else, and a change carrying values,
		     so where a refused one ends cannot be known from the schema (`Batch.writeChange`). ]]
		local codec = if change then channel.changeFraming else channel.codec
		local ceiling = channel.maxBytes
		local call: number? = nil
		local status = OK

		if query then
			call = Buffer.readVarint()

			if Buffer.rejected() then
				--[[ Unrecoverable for the same reason a truncated id is: the varint ran off the end
				     of the batch, so there is nothing behind it to resynchronise on. ]]
				sink.refuse(channel, "parse", "truncated call id", size - packetStart)
				return true
			end

			if not answers then
				--[[ The reply is framed by the `returns` schema, and it has a ceiling of its own —
				     using the request's would police an answer against the size of the question. ]]
				codec = channel.responseCodec
				ceiling = channel.replyMaxBytes
				status = Buffer.readU8()

				if Buffer.rejected() then
					sink.refuse(channel, "parse", "truncated reply status", size - packetStart)
					return true
				end
			end
		end

		local instanceCount = codec.instances
		local payloadLength

		if status ~= OK then
			--[[ A refused reply is the status byte and nothing behind it (`Batch.writeReply`), so
			     the packet ends at the cursor and the loop's tail steps over zero bytes. Both of
			     these are read by that tail, which is why they are set rather than skipped. ]]
			payloadLength = 0
			instanceCount = 0
		elseif codec.framing == "counted" then
			payloadLength = Buffer.readVarint()

			if Buffer.rejected() then
				sink.refuse(channel, "parse", "truncated packet length", size - packetStart)
				return true
			end
		else
			payloadLength = codec.fixedSize
		end

		if instanceCount == nil then
			instanceCount = Buffer.readVarint()

			if Buffer.rejected() then
				sink.refuse(channel, "parse", "truncated instance count", size - packetStart)
				return true
			end
		end

		local payloadStart = Buffer.cursor()
		local payloadEnd = payloadStart + payloadLength

		if payloadEnd > size then
			--[[ A length that runs off the end of the batch. Refusing the packet is not enough:
			     the boundary it claims does not exist, so there is nothing to resynchronise on. ]]
			sink.refuse(channel, "parse", "packet length runs past the batch", size - packetStart)
			return true
		end

		local instanceStart = Buffer.instanceCursor()
		local instanceEnd = instanceStart + instanceCount

		--[[
			~~A count running past `#instances` stops the batch, because the sidecar's length is
			known and the claim is provably a lie.~~ **Neither half was true, and the check is gone
			(GitHub #5).**

			Roblox delivers nil in place of an Instance the receiver cannot see — one in
			`ServerStorage`, one a client made locally and, by the same rule, one streamed out
			(`WIRE-FORMAT.md` §5 says which of those is documented, measured or inferred). So the
			sidecar an honest peer wrote arrives with a nil in it, and `#` of such a table is any
			border: one hidden Part alone in the sidecar measures 0. The check then read an honest
			packet as an overstated claim and stopped the batch, taking every packet behind it.

			What it was for is kept by bounding the read instead of measuring the table. The payload
			may take the entries from `instanceStart + 1` to `instanceEnd` and no others
			(`Buffer.limitInstances`), and a decode that used a different number is the lie the old
			check was after — caught for an understated count as well, which it never was, and for an
			overstated one that stays inside the sidecar, where it used to pass.

			Nothing here loops over the count or sizes anything by it, so a claim of four billion
			costs what a claim of four does.
		]]
		Buffer.limitInstances(instanceEnd)
		local bytes = payloadEnd - packetStart

		if status ~= OK then
			--[[
				A reply the answering side already refused. There is nothing here to decode and
				nothing to admit: the caller is sitting on a yielded thread and this *is* the answer,
				arriving now rather than after the timeout — which is the whole reason the status
				byte exists instead of a silence the caller has to wait out.

				It falls through to the same tail as every other packet. An earlier version skipped
				the tail with `continue` on the grounds that a status-only packet has nothing to step
				over; the same shortcut in this loop once skipped the sidecar cursor and reattributed
				instances, so there is exactly one exit from a packet here and this is not an
				exception to it.
			]]
			sink.reply(channel, call :: number, status, nil, bytes)
		else
			--[[ Everything from here is recoverable: the packet's end is known, so whatever happens
			     the loop can step over it and carry on. ]]
			local denial, stage = sink.admit(channel, bytes)

			--[[
				The declared length against the channel's ceiling, before a byte of the payload is
				decoded.

				The ceiling comes from the schema rather than from the game: every netweave type is
				bounded, so `t.struct({ origin = t.vector3, seq = t.u16 })` can never be more than
				fourteen bytes and a packet claiming more is provably a lie. `RESEARCH §3.7-F` records
				that no surveyed library checks a payload size at all, and the reason is that they
				would have to ask the author for the number — here the schema already knows it
				(`PLAN-M3` D-5).

				After `admit`, not before. An oversized packet still crossed the wire and still cost
				the server a read, so it spends the sender's budget like any other; checking first
				would let a flood of provably invalid packets run free of the limiter built to stop
				floods.
			]]
			if not denial and ceiling and payloadLength > ceiling then
				denial = overCeilingReason(ceiling)
			end

			if denial then
				sink.refuse(channel, stage or "budget", denial, bytes, call)
			else
				Buffer.setLimit(payloadEnd)

				if change then
					--[[
						The subject is read here and the change is not: folding a change into a
						baseline needs one, and this module holds none. The sink is positioned at
						the change with the limit still on the packet's end, so a body that lies
						about its own length runs out of bytes rather than into the next packet.

						Falls through to the same tail as everything else. An earlier draft of this
						branch stepped the cursor itself and used `continue`, which is the shortcut
						the comment below that tail was written about — it once skipped the sidecar
						cursor and reattributed another packet's instances.
					]]
					local subject, refused = channel.subjectCodec.read()
					local whole = true

					if refused then
						sink.refuse(channel, "parse", refused, bytes, call)
					else
						whole = sink.change(channel, subject, bytes, instanceEnd)
					end

					--[[
						~~Only the half a change can show. Whether the sink read the change to its end
						is the sink's knowledge — it refuses one with no baseline under it without
						reading a byte — so "fewer than counted" is not a lie this branch can prove.~~
						"More than counted" is, and the packet has been reported by the sink already,
						so what is refused here is everything behind it.

						"Fewer than counted" is the sink's to see, because only it knows whether it
						read the change to its end; it says so by returning false, before it folds
						anything, and the stop is here, the same as for every other class. Not
						checking it let a change counting two Instances and reading one hand the
						packet behind it the wrong Instance (M6 audit CODEC-7, REPL-10). The sink
						reported nothing for this one, so the refusal covers it and everything
						behind it.
					]]
					if not whole then
						sink.refuse(channel, "parse", INSTANCES_SHORT_OF_COUNT, size - packetStart, call)
						return payloadEnd >= size
					end

					if Buffer.instanceCursor() > instanceEnd then
						if payloadEnd < size then
							sink.refuse(channel, "parse", INSTANCES_PAST_COUNT, size - payloadEnd)
						end

						return payloadEnd >= size
					end
				else
					local value, failure = codec.read()
					local instancesRead = Buffer.instanceCursor()

					if instancesRead > instanceEnd then
						sink.refuse(channel, "parse", INSTANCES_PAST_COUNT, size - packetStart, call)
						return payloadEnd >= size
					end

					if not failure and instancesRead < instanceEnd then
						sink.refuse(channel, "parse", INSTANCES_SHORT_OF_COUNT, size - packetStart, call)
						return payloadEnd >= size
					end

					--[[ The payload has to end where its length said it would. A reader that stopped
					     short leaves bytes the sender declared and nobody read — padding a peer can
					     add for free, and a shape that hides a reader consuming less than it should.
					     G5 is per packet, and "consumed exactly what it claimed" is the packet-level
					     form of it (PLAN-M4-BUG phase 6). A constant reason: it is a per-packet path
					     a peer chooses the rate of. ]]
					if not failure and Buffer.cursor() ~= payloadEnd then
						failure = UNCONSUMED
					end

					if failure then
						sink.refuse(channel, "parse", failure, bytes, call)
					elseif query and not answers then
						sink.reply(channel, call :: number, OK, value, bytes)
					else
						sink.deliver(channel, value, bytes, call)
					end
				end
			end
		end

		--[[
			Step over the packet, whatever happened to it, and clear the rejection before the next
			id is read.

			The clear is not tidiness. A rejection is sticky, so without it the *next* packet's id
			read reports the previous packet's failure and the batch stops — the exact failure the
			length prefix is paid for, reintroduced by the code meant to honour it. It was found in
			`bench/envelope.luau` first and reintroduced here on the way out of the benchmark, which
			is why `tests/transport_runtime.luau` pins it.
		]]
		Buffer.setLimit(size)
		Buffer.seek(payloadEnd)
		Buffer.seekInstances(instanceEnd)
		Buffer.clearRejection()
	end

	return true
end

return Batch
