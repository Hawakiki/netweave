--!strict

--[[
	The receive path, driven by bytes nobody would send.

		lune run tests/hostile_runtime

	Every other suite reaches the transport through its own API, which means every batch it tests
	was written by the same code that reads it. That is the wrong shape for a security layer: an
	encoder cannot produce the packet an attacker sends, so a suite built out of encoder calls tests
	the paths a friendly peer takes and calls it coverage.

	Everything here is written byte by byte into the buffer. `Batch.writePacket` appears only where
	a case needs a *valid* packet to sit behind the hostile one.

	Two invariants hold across the whole file.

	  1. **Nothing raises.** The bytes came off a wire, so `DESIGN-API.md` G4 says every failure is a
	     value. Every case runs under `pcall` and asserts it came back true.
	  2. **Nothing is lost silently.** For a recoverable refusal, every packet written is either
	     delivered or reported — `delivered + reported == written`. For the three failures that stop
	     a batch, the single report's byte count covers everything from the bad packet to the end,
	     so the loss is measured rather than merely admitted.
]]

local Baseline = require("../src/replication/Baseline")
local Batch = require("../src/transport/Batch")
local Budget = require("../src/transport/Budget")
local Buffer = require("../src/codec/Buffer")
local Config = require("../src/api/Config")
local Inbound = require("../src/transport/Inbound")
local Namespace = require("../src/api/Namespace")
local Observer = require("../src/api/Observer")
local Protocol = require("../src/api/Protocol")
local Policy = require("../src/api/Policy")
local Query = require("../src/transport/Query")
local harness = require("./harness")
local nw = require("../src/netweave")
local t = require("../src/types")

--[[ What this endpoint just wrote, handed back the way a *peer's* sidecar arrives: `{ unknown }`,
     because that is what the receive path is typed to check since M4 report finding 50. The cast is
     the loopback itself — these entries really are instances, and the point is that the reader does
     not get to assume it. ]]
local function takeAsWire(): (buffer, { unknown })
	local packed, instances = Buffer.take()

	return packed, instances :: any
end
local suite = harness.suite("hostile_runtime", 0.9)
local check, equals, fail = suite.check, suite.equals, suite.fail

-- ---------------------------------------------------------------------------------------------
-- The peer under attack
-- ---------------------------------------------------------------------------------------------

local mallory = { name = "mallory" }

local allows = nw.policy(function()
	return function()
		return nw.allow()
	end
end)

--[[ Every verdict shape a policy can return, including the four that are not verdicts. `PLAN-M3`
     D-2: a shrug must not mean yes. ]]
local verdicts: { [string]: any } = {}

local function policyReturning(key: string): any
	return nw.policy(function()
		return function(): any
			return verdicts[key]
		end
	end)
end

Namespace.reset()

local declared = Namespace.declare("h", {
	--[[ Names are chosen for what they do, and ids are read back after sealing rather than assumed:
	     an id depends on every other channel in the program (`WIRE-FORMAT.md` §3). ]]
	fixed = nw.signal({ data = t.struct({ a = t.u8, b = t.u16 }), rate = 1000 }),
	counted = nw.signal({ data = t.struct({ s = t.string(0, 64) }), rate = 1000 }),
	bounded = nw.signal({ data = t.struct({ n = t.u8(10, 20) }), rate = 1000 }),
	--[[ Three variants, not two. Two need one bit and every value of that bit names a variant, so
	     there is no unrepresentable tag to write — the extra bits a hostile peer sets are masked off
	     and the value that comes out is legal. Three need two bits, and index 3 is the tag with no
	     name behind it. ]]
	choice = nw.signal({
		data = t.struct({ e = t.enum({ red = true, green = true, blue = true }) }),
		rate = 1000,
	}),
	listed = nw.signal({ data = t.array(t.u8), rate = 1000, maxBytes = 32 }),
	--[[ Four containers whose entry count is bounded, two by what the key can name and two by what
	     the declaration says (issue #3). The values of the first and third are strings so that a
	     packet claiming one entry too many can still sit under the byte ceiling and reach the
	     reader; the other two are tight, so the same claim is over the ceiling and never does. ]]
	sided = nw.signal({ data = t.map(t.boolean, t.string(0, 8)), rate = 1000 }),
	flagged = nw.signal({ data = t.map(t.boolean, t.u8), rate = 1000 }),
	rostered = nw.signal({ data = t.map(t.u8, t.string(0, 8), 0, 2), rate = 1000 }),
	slotted = nw.signal({
		data = t.set(t.enum({ head = true, body = true, feet = true })),
		rate = 1000,
	}),
	carried = nw.signal({ data = t.struct({ who = t.instance("Part"), n = t.u8 }), rate = 1000 }),
	--[[ The same field with no class declared, which is the worse half of the sidecar defect: with
	     nothing to test against there was nothing to fail on. ]]
	bare = nw.signal({ data = t.struct({ who = t.instance, n = t.u8 }), rate = 1000 }),
	--[[ An optional instance, so the packet counts its instances in the frame — the one number about
	     the sidecar a peer writes, and so the one it can lie with. ]]
	maybe = nw.signal({ data = t.struct({ who = t.optional(t.instance), n = t.u8 }), rate = 1000 }),
	trickle = nw.signal({ data = t.struct({ n = t.u8 }), rate = 2, burst = 2 }),
	guarded = nw.command({
		data = t.struct({ n = t.u8 }),
		rate = 1000,
		authorize = policyReturning("verdict"),
	}),
	asked = nw.query({
		args = t.struct({ n = t.u8 }),
		returns = t.struct({ v = t.u8 }),
		rate = 1000,
		timeout = 5,
		authorize = allows,
	}),
	silent = nw.signal({ data = t.struct({ n = t.u8 }), rate = 1000 }),
	--[[ Server to client, so nothing may arrive on it here — and it declares no rate, which is why
	     nothing could refuse it before M3 phase 9. ]]
	broadcast = nw.event({ data = t.struct({ n = t.u8 }), audience = nw.audience.everyone }),
	--[[ A second listener-less channel, because a queue keeps the depth it was built with and the
	     one above has already been filled by the case that tests overflow. ]]
	hushed = nw.signal({ data = t.struct({ n = t.u8 }), rate = 1000 }),
	--[[ Server to client and driven by a store, so a client's packet on it is doubly illegitimate:
	     wrong direction, and a class whose only way in is a store this peer cannot reach. ]]
	mirrored = nw.replicate({
		subject = t.u16,
		data = t.struct({ n = t.u8 }),
		audience = nw.audience.everyone,
		store = nw.store.of({}),
	}),
	--[[ Two replicated channels for the client's side of a change's frame: one whose patch is
	     shorter than its whole value, so a padded patch still fits under the ceiling, and one that
	     carries an Instance, so a change counts its instances in the frame. ]]
	ledger = nw.replicate({
		subject = t.u16,
		data = t.struct({ n = t.u8, m = t.u8, tag = t.optional(t.u8) }),
		audience = nw.audience.everyone,
		store = nw.store.of({}),
	}),
	pinned = nw.replicate({
		subject = t.u16,
		data = t.struct({ who = t.optional(t.instance), n = t.u8 }),
		audience = nw.audience.everyone,
		store = nw.store.of({}),
	}),
})

local protocol = Namespace.seal()

local Fixed = declared.channels.fixed
local Counted = declared.channels.counted
local Bounded = declared.channels.bounded
local Choice = declared.channels.choice
local Listed = declared.channels.listed
local Sided = declared.channels.sided
local Flagged = declared.channels.flagged
local Rostered = declared.channels.rostered
local Slotted = declared.channels.slotted
local Carried = declared.channels.carried
local Maybe = declared.channels.maybe
local Trickle = declared.channels.trickle
local Guarded = declared.channels.guarded
local Asked = declared.channels.asked
local Silent = declared.channels.silent
local Broadcast = declared.channels.broadcast
local Hushed = declared.channels.hushed
local Replicated = declared.channels.mirrored :: any
local Ledger = declared.channels.ledger :: any
local Pinned = declared.channels.pinned :: any

--[[ An id past the last one assigned. Nothing resolves it, which is the one failure the format
     cannot isolate. ]]
local UNKNOWN_ID = protocol.count + 1

-- ---------------------------------------------------------------------------------------------
-- The rig
-- ---------------------------------------------------------------------------------------------

local delivered = 0
type Report = { stage: string, reason: string, bytes: number, channel: string? }

local reports: { Report } = {}
local replies: { { call: number, status: number } } = {}

--[[
	The first report, or a stand-in that fails every assertion about one. Indexing `reports[1]`
	directly raised `attempt to index nil with 'reason'` the moment a stage was disabled, which
	aborted the file and hid every section after it — a §9 "break the guard, watch the test fail"
	run read as one failure instead of the true count (M4-1, tests). A refusal that never happened
	has to fail the assertions written for it, not the file.
]]
local NO_REPORT: Report = { stage = "(no report)", reason = "(no report)", bytes = -1 }

local function first(): Report
	return reports[1] or NO_REPORT
end

local at = 0

local function clock(): number
	return at
end

local budget = Budget.new(clock)

local queries = Query.new({
	request = function() end,

	reply = function(_channel: any, _who: any, call: number, status: number)
		table.insert(replies, { call = call, status = status })
	end,

	spawn = function(target: any, ...: any)
		local thread = if type(target) == "thread" then target else coroutine.create(target)
		local ok, err = coroutine.resume(thread, ...)

		if not ok then
			fail(`a spawned thread raised: {tostring(err)}`)
		end
	end,

	clock = clock,
})

local announced = 0

local agreement = Protocol.new({
	hash = function(): number
		return protocol.hash
	end,

	--[[ Counted rather than ignored: what a hello flood costs is measured in answers, and an
	     announce is one packet written into the sender's parked outbound buffer. ]]
	announce = function()
		announced += 1
	end,

	isServer = true,
})

local inbound = Inbound.new({
	resolve = Namespace.channelById,
	admit = budget.admit,
	isServer = true,
	queries = queries,
	agreement = agreement,
})

Observer.reset()
Observer.observe(function(rejection)
	table.insert(reports, {
		stage = rejection.stage,
		reason = rejection.reason,
		bytes = rejection.bytes,
		channel = rejection.channel,
	})
end)

local function handler()
	delivered += 1
end

for _, channel in declared.channels do
	if channel.class ~= "query" and channel.key ~= "silent" and channel.key ~= "hushed" then
		channel.handler = handler
	end
end

Asked.handler = function()
	delivered += 1
	return { v = 1 }
end

local function reset()
	delivered = 0
	table.clear(reports)
	table.clear(replies)
	Buffer.take()
	Buffer.load(nil)
end

--[[ Feed the current buffer in as one batch, and answer the two questions every case asks: did it
     raise, and did anything vanish. ]]
local function feed(instances: { any }?): (boolean, buffer)
	local packed, carried = takeAsWire()
	local survived = pcall(inbound.receive, packed, instances or carried, mallory)

	return survived, packed
end

local function reportedAt(stage: string): number
	local count = 0

	for _, entry in reports do
		if entry.stage == stage then
			count += 1
		end
	end

	return count
end

--[[ Everything written is either delivered or reported. This is the half of G5 that is easy to
     lose: a packet quietly dropped looks identical to one that was never sent. ]]
local function accounts(label: string, written: number)
	equals(`{label}: every packet is delivered or reported`, delivered + #reports, written)
end

suite.failing()

-- ---------------------------------------------------------------------------------------------
-- The envelope
-- ---------------------------------------------------------------------------------------------

do
	reset()

	local survived = feed()
	check("an empty batch does not raise", survived)
	--[[ ~~and says nothing~~ Reported: netweave never sends one, and it is what `Link` hands on for a
	     remote call whose first argument was not a buffer — the one silent exit the M6 audit found
	     on this path (TRANSPORT-15, DOC-8). ]]
	equals("and is reported once", #reports, 1)
	equals("at parse", reportedAt("parse"), 1)
	equals("charged nothing, because nothing arrived", if reports[1] then reports[1].bytes else -1, 0)
end

do
	reset()
	Buffer.writeU8(0)

	local survived = feed()
	check("a batch on the wrong version does not raise", survived)
	equals("it is refused whole", #reports, 1)
	equals("at parse", first().stage, "parse")
	check("naming the version", string.find(first().reason, "version 0", 1, true) ~= nil)
end

do
	reset()
	Buffer.writeU8(Batch.VERSION)
	Buffer.writeU8(0x80)

	local survived = feed()
	check("a channel id that runs off the end does not raise", survived)
	equals("it stops the batch", #reports, 1)
	check("reported as truncated", string.find(first().reason, "truncated channel id", 1, true) ~= nil)
end

do
	reset()
	Buffer.writeU8(Batch.VERSION)

	--[[ Six continuation bytes. A 32-bit value needs five, so a sixth is a stream claiming to be
	     something it is not — and a reader without this bound loops on it. ]]
	for _ = 1, 6 do
		Buffer.writeU8(0xFF)
	end

	local survived = feed()
	check("an overlong varint does not raise", survived)
	equals("it is refused", #reports, 1)
end

do
	reset()

	--[[
		A payload that does not end where its length says. The reader for `t.struct({ s = ... })`
		consumes the string and stops; three bytes the sender declared and nobody read used to be
		stepped over in silence — padding a peer can add for free, and the shape that would hide a
		reader consuming less than it should. G5 is per packet, and "consumed exactly what it
		claimed" is its packet-level form (PLAN-M4-BUG phase 6). Refused, and the honest packet
		behind it still arrives.
	]]
	Buffer.writeU8(Batch.VERSION)
	Buffer.writeVarint(Counted.id)
	Buffer.writeVarint(6)
	Buffer.writeU8(2)
	Buffer.writeU8(0x68)
	Buffer.writeU8(0x69)
	Buffer.writeU8(0)
	Buffer.writeU8(0)
	Buffer.writeU8(0)
	Batch.writePacket(Fixed, { a = 1, b = 2 })

	local stood = feed()
	check("a padded payload does not raise", stood)
	equals("the padded packet is refused", #reports, 1)
	equals("at parse", first().stage, "parse")
	check("naming the length", string.find(first().reason, "declared length", 1, true) ~= nil)
	equals("and the packet behind it arrives", delivered, 1)
end

do
	reset()
	Batch.writePacket(Fixed, { a = 1, b = 2 })

	local afterGood = Buffer.used()

	Buffer.writeVarint(UNKNOWN_ID)
	Buffer.writeU8(7)
	Buffer.writeU8(7)

	local size = Buffer.used()
	local survived, _packed = feed()

	check("an unknown id does not raise", survived)
	equals("the packet in front of it arrived", delivered, 1)
	equals("and one refusal covers the rest", #reports, 1)

	--[[
		The one case the format cannot isolate, and the reason it is reported in bytes.

		Without a channel there is no framing, so the end of the packet is unknowable and everything
		behind it is unreachable. What must not happen is the loss going unmeasured: the report's
		byte count is exactly the distance from the unresolvable id to the end of the batch.
	]]
	equals("and the report measures exactly what was discarded", first().bytes, size - afterGood)
end

-- ---------------------------------------------------------------------------------------------
-- The framing
-- ---------------------------------------------------------------------------------------------

do
	reset()
	Buffer.writeU8(Batch.VERSION)
	Buffer.writeVarint(Counted.id)
	Buffer.writeU8(0x80)

	local survived = feed()
	check("a truncated length does not raise", survived)
	equals("it stops the batch", #reports, 1)
	check(
		"reported as a truncated length",
		string.find(first().reason, "truncated packet length", 1, true) ~= nil
	)
end

do
	reset()
	Batch.writePacket(Fixed, { a = 1, b = 2 })

	local afterGood = Buffer.used()

	Buffer.writeVarint(Counted.id)
	Buffer.writeVarint(120)
	Buffer.writeU8(1)

	local size = Buffer.used()
	local survived = feed()

	check("a length past the end of the batch does not raise", survived)
	equals("the packet in front of it arrived", delivered, 1)
	equals("and the rest is one refusal", #reports, 1)
	check("naming the overrun", string.find(first().reason, "past the batch", 1, true) ~= nil)
	equals("measuring what was discarded", first().bytes, size - afterGood)
end

do
	reset()

	--[[
		An Instance the receiver cannot see (GitHub #5), which is not hostile at all and was treated
		as if it were.

		Roblox delivers nil in its slot. ~~A packet claiming more instances than the sidecar holds is
		provably a lie because the sidecar's length is known~~ — the length is not known, because `#`
		of a table with a hole in it is any border, and this block used to assert the batch *stopped*
		here: one packet in front, one refusal, nothing behind to lose. With a packet behind, that
		refusal took it too, on an honest peer. The packet whose Instance is missing is refused and
		the rest arrive.
	]]
	Batch.writePacket(Fixed, { a = 1, b = 2 })
	Batch.writePacket(Carried, { who = harness.instance("seen", "Part"), n = 1 })
	Batch.writePacket(Carried, { who = harness.instance("unseen", "Part"), n = 2 })
	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local packed, instances = takeAsWire()

	--[[ The second entry never arrives, and it was the last: `#` now says 1. ]]
	instances[2] = nil

	local survived = pcall(inbound.receive, packed, instances, mallory)

	check("a missing sidecar entry does not raise", survived)
	equals("the packets around it arrived", delivered, 3)
	equals("and it alone was refused", #reports, 1)
	equals("at parse", first().stage, "parse")
	equals("on its own channel", first().channel, Carried.qualified)
	check("as a missing instance", string.find(first().reason, "missing instance", 1, true) ~= nil)
	check("saying what that means on a remote", string.find(first().reason, "cannot see", 1, true) ~= nil)
	accounts("an instance the receiver cannot see", 4)
end

do
	--[[
		The count a peer does write, overstated and understated.

		A packet's entries are the `count` after the sidecar cursor, so a wrong count moves every
		packet behind it onto entries written for another one — and those decode cleanly, each
		holding a real Instance the sender wrote for something else. A wrong association rather than
		a failure, and invisible from both ends. Either direction is a payload reading a different
		number of instances than its own frame counted, which no writer here produces, so the batch
		stops at it: nothing behind can be attributed.

		`delivered == 0` is the assertion that matters. With the count believed, the packets behind
		the lie were delivered — the second holding the third's Instance in one direction and the
		first's in the other.
	]]
	local function lie(count: number): (boolean, number)
		reset()
		at += 1000
		budget.forget(mallory)

		Batch.writePacket(Maybe, { who = harness.instance("mine"), n = 1 })
		Batch.writePacket(Maybe, { who = harness.instance("yours"), n = 2 })
		Batch.writePacket(Maybe, { who = harness.instance("theirs"), n = 3 })

		local packed, instances = takeAsWire()

		--[[ version, id, then the count: an optional instance costs no bytes, so the frame has no
		     length in front of it. ]]
		buffer.writeu8(packed, 2, count)

		return pcall(inbound.receive, packed, instances, mallory), buffer.len(packed)
	end

	local survived, size = lie(2)

	check("an overstated instance count does not raise", survived)
	equals("nothing behind it is delivered on a sidecar that cannot be attributed", delivered, 0)
	equals("and the batch stops there", #reports, 1)
	equals("at parse", first().stage, "parse")
	check("naming the sidecar", string.find(first().reason, "sidecar", 1, true) ~= nil)
	check("and which way the count is wrong", string.find(first().reason, "fewer", 1, true) ~= nil)
	equals("measuring what was discarded", first().bytes, size - 1)

	survived, size = lie(0)

	check("an understated instance count does not raise", survived)
	equals("nothing behind that one is delivered either", delivered, 0)
	equals("and the batch stops there too", #reports, 1)
	check("naming the sidecar again", string.find(first().reason, "sidecar", 1, true) ~= nil)
	check("and the other direction", string.find(first().reason, "more", 1, true) ~= nil)
	equals("measuring what that discarded", first().bytes, size - 1)

	--[[ A count nothing could back. Nothing is sized or looped by it, so it costs what 2 did. ]]
	survived = lie(127)

	check("a count of 127 does not raise", survived)
	equals("and delivers nothing", delivered, 0)
	equals("in one report", #reports, 1)

	--[[ And the honest count, through the same helper, so the three above are refusals of the lie
	     and not of the batch. ]]
	survived = lie(1)

	check("the honest count does not raise", survived)
	equals("and delivers all three", delivered, 3)
	equals("with nothing to report", #reports, 0)
end

do
	reset()
	at += 1000
	budget.forget(mallory)

	--[[
		The sidecar's **contents**, which nothing checked until M3 phase 9.

		Every mutation this file and `tests/fuzz_runtime.luau` perform on the sidecar changes its
		*length* — overstated, understated, padded. Its entries were always real. A client sends
		`FireServer(buffer, { 12345 })` and the reader called `value:IsA(class)` on the number, which
		raises: on the receive path, out of the read phase, with `depth`, `filling` and `sender`
		unwound and the pooled list at that depth leaked with every value decoded so far still in it.

		That is guarantee G4 broken by the one piece of wire data that does not travel in the buffer,
		and it was found by an external review rather than by ten thousand fuzzed batches — because
		the fuzzer mutated the count and never the contents.
	]]
	Batch.writePacket(Fixed, { a = 1, b = 2 })
	Batch.writePacket(Carried, { who = harness.instance("real", "Part"), n = 1 })
	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local packed, instances = takeAsWire()

	--[[ The bytes are honest and the count is honest. Only the entry is not. ]]
	instances[1] = 12345 :: any

	local survived = pcall(inbound.receive, packed, instances, mallory)

	check("a number in the sidecar does not raise", survived)
	equals("the packets around it arrived", delivered, 2)
	equals("and it alone was refused", #reports, 1)
	equals("at parse", first().stage, "parse")
	check("naming what was there instead", string.find(first().reason, "sidecar holds", 1, true) ~= nil)
	accounts("a non-instance in the sidecar", 3)
end

do
	reset()
	at += 1000
	budget.forget(mallory)

	--[[ The same on a channel that declares no class. With nothing to test against, whatever the
	     client sent used to be handed to the handler *as an Instance* — `12345` reached game code
	     with no report at all, which is worse than the raise above because nothing announces it. ]]
	local bare = declared.channels.bare

	Batch.writePacket(bare, { who = harness.instance("real"), n = 1 })

	local packed, instances = takeAsWire()
	instances[1] = "not an instance" :: any

	local survived = pcall(inbound.receive, packed, instances, mallory)

	check("a string on a class-less instance field does not raise", survived)
	equals("nothing was delivered", delivered, 0)
	equals("and it was refused", #reports, 1)
	check("saying what it is not", string.find(first().reason, "not an Instance", 1, true) ~= nil)
end

-- ---------------------------------------------------------------------------------------------
-- What the readers refuse
-- ---------------------------------------------------------------------------------------------

do
	reset()

	--[[ `t.u8(10, 20)` is stored as the offset from 10 in one byte, so 250 decodes to 260 and is
	     out of range. The packet is refused; the ones around it are not. ]]
	Batch.writePacket(Fixed, { a = 1, b = 2 })
	Buffer.writeVarint(Bounded.id)
	Buffer.writeU8(250)
	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local survived = feed()

	check("a number out of its declared range does not raise", survived)
	equals("the packets around it arrived", delivered, 2)
	equals("and it alone was refused", #reports, 1)
	equals("at parse", first().stage, "parse")
	accounts("out of range", 3)
end

do
	reset()

	--[[ Three variants take two bits, so index 3 is the tag with no name behind it — the shape a
	     stale client produces after a variant is removed from the schema. ]]
	Batch.writePacket(Fixed, { a = 1, b = 2 })
	Buffer.writeVarint(Choice.id)
	Buffer.writeU8(3)
	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local survived = feed()

	check("an unknown enum tag does not raise", survived)
	equals("the packets around it arrived", delivered, 2)
	equals("and it alone was refused", #reports, 1)
	accounts("unknown enum tag", 3)
end

do
	reset()

	--[[
		A two-byte packet claiming 65,535 elements.

		`PLAN-M3` D-4: the reader used to allocate `table.create(count)` from the claim before
		reading an element, so this cost 690x an honest packet and was then correctly rejected. The
		rejection was free; the allocation was not. A claim is not paid for until the bytes behind it
		exist.
	]]
	Batch.writePacket(Fixed, { a = 1, b = 2 })
	Buffer.writeVarint(Listed.id)
	Buffer.writeVarint(3)
	Buffer.writeU8(0xFF)
	Buffer.writeU8(0xFF)
	Buffer.writeU8(0x03)
	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local survived = feed()

	check("an array claiming more than the bytes behind it does not raise", survived)
	equals("the packets around it arrived", delivered, 2)
	equals("and it alone was refused", #reports, 1)
	check("naming the claim", string.find(first().reason, "claims", 1, true) ~= nil)
	accounts("array claim", 3)
end

do
	reset()

	--[[ The declared ceiling, checked before a byte of the payload is decoded. `listed` caps at 32
	     and the schema itself allows 65,537, so this is the case a declaration exists for. ]]
	Batch.writePacket(Fixed, { a = 1, b = 2 })
	Buffer.writeVarint(Listed.id)
	Buffer.writeVarint(200)

	for _ = 1, 200 do
		Buffer.writeU8(0)
	end

	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local survived = feed()

	check("a payload over the declared ceiling does not raise", survived)
	equals("the packets around it arrived", delivered, 2)
	equals("and it alone was refused", #reports, 1)
	equals("at budget, before decode", first().stage, "budget")
	check("naming the ceiling", string.find(first().reason, "over the 32", 1, true) ~= nil)
	accounts("over the declared ceiling", 3)
end

do
	--[[
		A map keyed by a boolean can hold two entries, and until issue #3 nothing said so: the count
		was held only to the 65,535 its two bytes express, so a third entry — a duplicate key, the
		only kind there can be — was decoded and handed to the handler folded into the first two.
		Three entries of a flag byte and an empty string are eight bytes, under the ceiling, so this
		one reaches the reader and is refused there.
	]]
	reset()

	Batch.writePacket(Sided, { [true] = "left", [false] = "right" })
	Buffer.writeVarint(Sided.id)
	Buffer.writeVarint(8)
	Buffer.writeU8(3)
	Buffer.writeU8(0)

	for index = 1, 3 do
		Buffer.writeU8(index % 2)
		Buffer.writeU8(0)
	end

	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local survived = feed()

	check("a map claiming more entries than its key has values does not raise", survived)
	equals("the full map ahead of it and the packet behind it arrived", delivered, 2)
	equals("and it alone was refused", #reports, 1)
	equals("at parse", first().stage, "parse")
	check("as a count out of range", string.find(first().reason, "length out of range", 1, true) ~= nil)
	accounts("a map over its key's values", 3)
end

do
	--[[ The same claim where the value is a byte: three entries are eight bytes and the ceiling for
	     two is six, so it is refused on its declared length, before the reader is asked. ]]
	reset()

	Batch.writePacket(Flagged, { [true] = 1, [false] = 2 })
	Buffer.writeVarint(Flagged.id)
	Buffer.writeVarint(8)
	Buffer.writeU8(3)
	Buffer.writeU8(0)

	for index = 1, 3 do
		Buffer.writeU8(index % 2)
		Buffer.writeU8(index)
	end

	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local survived = feed()

	check("a map past the ceiling its key gives it does not raise", survived)
	equals("the full map ahead of it and the packet behind it arrived", delivered, 2)
	equals("and it alone was refused", #reports, 1)
	equals("at budget, on its claimed length", first().stage, "budget")
	equals("the ceiling is two entries and the count", Flagged.maxBytes, 6)
	accounts("a map over its ceiling", 3)
end

do
	--[[ A declared range, which `t.map` did not take: at most two entries, counted in one byte. A
	     byte holds 255, so the claim of three is the narrowing hole on a count — the bound that
	     survived lowering is the only thing that refuses it. ]]
	reset()

	Batch.writePacket(Rostered, { [1] = "ann", [2] = "bo" })
	Buffer.writeVarint(Rostered.id)
	Buffer.writeVarint(7)
	Buffer.writeU8(3)

	for index = 1, 3 do
		Buffer.writeU8(index)
		Buffer.writeU8(0)
	end

	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local survived = feed()

	check("a map claiming more entries than it declares does not raise", survived)
	equals("the full map ahead of it and the packet behind it arrived", delivered, 2)
	equals("and it alone was refused", #reports, 1)
	equals("at parse", first().stage, "parse")
	check("as a count out of range", string.find(first().reason, "length out of range", 1, true) ~= nil)
	accounts("a map over its declared count", 3)
end

do
	--[[ And a set, which is a map underneath and was unbounded the same way: three variants, so a
	     fourth entry is a repeat. Six bytes against a ceiling of five. ]]
	reset()

	Batch.writePacket(Slotted, { head = true, body = true, feet = true })
	Buffer.writeVarint(Slotted.id)
	Buffer.writeVarint(6)
	Buffer.writeU8(4)
	Buffer.writeU8(0)
	Buffer.writeU8(0)
	Buffer.writeU8(1)
	Buffer.writeU8(2)
	Buffer.writeU8(0)
	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local survived = feed()

	check("a set claiming more entries than its element has values does not raise", survived)
	equals("the full set ahead of it and the packet behind it arrived", delivered, 2)
	equals("and it alone was refused", #reports, 1)
	equals("the ceiling is three entries and the count", Slotted.maxBytes, 5)
	accounts("a set over its element's values", 3)
end

-- ---------------------------------------------------------------------------------------------
-- What the policy refuses
-- ---------------------------------------------------------------------------------------------

do
	--[[
		Every shape a policy can return, including four that are not verdicts.

		`PLAN-M3` D-2: `ok == true`, not truthy, and only off a table. A policy that returns nothing
		is one someone forgot to finish, and the safe reading of an unfinished policy is no. The
		pre-fix check admitted `ok = "yes"` and raised outright on `nil`.
	]]
	local shapes: { { name: string, value: any, admits: boolean } } = {
		{ name = "nil", value = nil, admits = false },
		{ name = "false", value = false, admits = false },
		{ name = "an empty table", value = {}, admits = false },
		{ name = "a table with ok = 'yes'", value = { ok = "yes" }, admits = false },
		{ name = "a table with ok = 1", value = { ok = 1 }, admits = false },
		{ name = "a number", value = 7, admits = false },
		{ name = "a string", value = "sure", admits = false },
		{ name = "ok = true", value = { ok = true }, admits = true },
	}

	for _, shape in shapes do
		reset()
		verdicts.verdict = shape.value

		Batch.writePacket(Guarded, { n = 1 })

		local survived = feed()

		check(`a policy returning {shape.name} does not raise`, survived)
		equals(
			`and {shape.name} {if shape.admits then "admits" else "refuses"}`,
			delivered,
			if shape.admits then 1 else 0
		)
		accounts(`policy returning {shape.name}`, 1)
	end
end

do
	reset()

	--[[ A policy that throws is a refusal, not a batch killer. `PLAN-M3` D-1: one input that trips a
	     game's policy must not take every packet behind it. ]]
	verdicts.verdict = nil

	local raising = nw.policy(function()
		return function(): any
			error("the policy is broken")
		end
	end)

	local previous = Guarded.authorize
	Guarded.authorize = Policy.checkOf(raising)

	Batch.writePacket(Fixed, { a = 1, b = 2 })
	Batch.writePacket(Guarded, { n = 1 })
	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local survived = feed()

	check("a policy that raises does not take the batch", survived)
	equals("the packets around it arrived", delivered, 2)
	equals("and it alone was refused", #reports, 1)
	equals("at authorize", first().stage, "authorize")
	check("naming the raise", string.find(first().reason, "the policy raised", 1, true) ~= nil)
	accounts("a raising policy", 3)

	Guarded.authorize = previous
end

do
	reset()
	verdicts.verdict = { ok = true }

	--[[ A handler that throws is the game's own bug, and it is caught for the same reason: the batch
	     behind it is other traffic. ]]
	local previous = Guarded.handler

	Guarded.handler = function()
		error("the handler is broken")
	end

	Batch.writePacket(Fixed, { a = 1, b = 2 })
	Batch.writePacket(Guarded, { n = 1 })
	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local survived = feed()

	check("a handler that raises does not take the batch", survived)
	equals("the packets around it arrived", delivered, 2)
	equals("and it alone was refused", #reports, 1)
	equals("at handler", first().stage, "handler")
	accounts("a raising handler", 3)

	Guarded.handler = previous
end

-- ---------------------------------------------------------------------------------------------
-- What the budget refuses
-- ---------------------------------------------------------------------------------------------

do
	reset()
	at = 1000
	budget.forget(mallory)

	--[[ `trickle` is `rate = 2, burst = 2`. Ten packets in one batch: two admitted, eight refused,
	     and none of the eight costs a decode. ]]
	for index = 1, 10 do
		Batch.writePacket(Trickle, { n = index })
	end

	local survived = feed()

	check("a flood does not raise", survived)
	equals("the bucket admits its depth", delivered, 2)
	equals("and refuses the rest", #reports, 8)
	equals("at budget", reportedAt("budget"), 8)
	accounts("a flood", 10)
end

do
	reset()

	--[[ The window that is not a window. A fixed window admits `2n` across a boundary; the bucket
	     refills continuously, so half a second buys one token and not two. ]]
	at += 0.5

	for _ = 1, 4 do
		Batch.writePacket(Trickle, { n = 1 })
	end

	local survived = feed()

	check("a refill does not raise", survived)
	equals("half a second buys exactly one packet", delivered, 1)
	equals("and the rest are refused", #reports, 3)
	accounts("a refill", 4)
end

-- ---------------------------------------------------------------------------------------------
-- The ceilings
-- ---------------------------------------------------------------------------------------------

do
	reset()
	at += 1000
	budget.forget(mallory)
	Config.configure({ limits = { pendingPerBatch = 3 } })

	for _ = 1, 8 do
		Batch.writePacket(Fixed, { a = 1, b = 2 })
	end

	local survived = feed()

	check("a batch past the pending ceiling does not raise", survived)
	equals("the ceiling is what is delivered", delivered, 3)
	equals("and the rest are refused", #reports, 5)
	check("naming the ceiling", string.find(first().reason, "more than 3 packets", 1, true) ~= nil)
	accounts("past the pending ceiling", 8)

	Config.reset()
end

do
	reset()
	at += 1000
	budget.forget(mallory)
	Config.configure({ limits = { queueCapacity = 2 } })

	--[[ `silent` has no handler. The queue keeps what arrives before one attaches, drops the oldest
	     when it is full, and says so — rather than growing forever, which is what a forgotten
	     `:listen` costs in Blink (`RESEARCH §3.7-H`). ]]
	for index = 1, 5 do
		Batch.writePacket(Silent, { n = index })
	end

	local survived = feed()

	check("an unlistened channel does not raise", survived)
	equals("nothing was delivered", delivered, 0)
	equals("and the overflow was reported", #reports, 3)
	equals("at queue", reportedAt("queue"), 3)

	Config.reset()
end

do
	reset()
	at += 1000
	budget.forget(mallory)

	--[[
		A client sending on a channel only the server sends on.

		`Namespace.channelById` resolves every id, and `nw.state` and `nw.event` declare no `rate` —
		so `Budget.admit` had nothing to charge and returned nil, and the packet was decoded and
		queued. Six hundred of them measured `budget=0, queue=344` before M3 phase 9: decode work and
		retained memory bounded by the client's send rate and nothing the game declared.

		Which also means the reason those classes may not declare a `rate` — "the server is the
		sender on this class, so there is nobody to budget" — was resting on a check that did not
		exist. G6 was enforced on the views, at analysis, on the game's own code, and a peer writes
		its own packets.
	]]
	Batch.writePacket(Fixed, { a = 1, b = 2 })

	for index = 1, 40 do
		Batch.writePacket(Broadcast, { n = index })
	end

	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local survived = feed()

	check("a packet on a server-to-client id does not raise", survived)
	equals("the packets around them arrived", delivered, 2)
	equals("and every one of the forty was refused", #reports, 40)
	equals("at direction", reportedAt("direction"), 40)
	check("naming the class", string.find(first().reason, "event is sent by the server", 1, true) ~= nil)
	accounts("a client sending on an outbound class", 42)

	--[[ And none of them was decoded: the refusal is before `codec.read`, at the same point and for
	     the same reason as the byte ceiling. ]]
	equals("nothing reached the queue", reportedAt("queue"), 0)
end

do
	reset()
	at += 1000
	budget.forget(mallory)

	--[[ The other way round, on the client: a peer claiming to be the server on a `command` id.
	     Nothing legitimate sends that way, and the client used to decode it and run the handler. ]]
	local client = Inbound.new({
		resolve = Namespace.channelById,
		admit = function(): string?
			return nil
		end,
		isServer = false,
	})

	Batch.writePacket(Guarded, { n = 1 })

	local packed, carried = takeAsWire()
	local survived = pcall(client.receive, packed, carried, nil)

	check("a command arriving at a client does not raise", survived)
	equals("nothing was delivered", delivered, 0)
	equals("and it was refused at direction", reportedAt("direction"), 1)
end

do
	reset()
	at += 1000
	budget.forget(mallory)
	Config.configure({ limits = { pendingPerBatch = 4, queueCapacity = 4 } })

	--[[
		A handler-less channel is bounded by its **queue**, not by the batch ceiling, and that is the
		examined answer rather than an oversight.

		The two limits answer different questions. `queueCapacity` bounds what is held and drops the
		*oldest*, which is right for a `:listen` that attached a frame late — the traffic worth
		keeping is the recent traffic. The batch ceiling drops the newest, so applying it here would
		lose exactly what the queue exists to keep. What is left is decode work, and on an inbound
		class that is what `rate` licenses.
	]]
	for index = 1, 12 do
		Batch.writePacket(Hushed, { n = index })
	end

	local survived = feed()

	check("a flood at an unlistened channel does not raise", survived)
	equals("the queue reports every drop past its depth", reportedAt("queue"), 8)
	equals("and the batch ceiling does not fire on it", reportedAt("budget"), 0)

	Config.reset()
end

-- ---------------------------------------------------------------------------------------------
-- Queries
-- ---------------------------------------------------------------------------------------------

do
	reset()
	at += 1000
	budget.forget(mallory)
	queries.forget(mallory)

	Buffer.writeU8(Batch.VERSION)
	Buffer.writeVarint(Asked.id)
	Buffer.writeU8(0x80)

	local survived = feed()

	check("a truncated call id does not raise", survived)
	equals("it stops the batch", #reports, 1)
	check("reported as truncated", string.find(first().reason, "truncated call id", 1, true) ~= nil)
end

do
	reset()
	queries.forget(mallory)

	--[[
		The same call id twice from one peer.

		The handler has to park for this to bite, and that is the shape the defect has: a handler
		that returns immediately gives its slot back before the second request is dispatched, so the
		set is empty again and there is nothing to collide with. A yielding handler is the whole
		point of the class, and it is where the slot count and the slot set can disagree — sixteen of
		these retire a player's call budget for the session, in a line.
	]]
	local parked: { thread } = {}
	local previous = Asked.handler

	Asked.handler = function()
		delivered += 1
		table.insert(parked, coroutine.running())
		coroutine.yield()
		return { v = 1 }
	end

	Batch.writeRequest(Asked, 5, { n = 1 })
	Batch.writeRequest(Asked, 5, { n = 2 })

	local survived = feed()

	check("a repeated call id does not raise", survived)
	equals("only the first was served", delivered, 1)
	equals("and the repeat was refused", #reports, 1)
	check("naming the repeat", string.find(first().reason, "already in flight", 1, true) ~= nil)
	equals("the repeat was answered rather than dropped", #replies, 1)
	equals("with a refusal", replies[1].status, Batch.REFUSED)
	equals("and the first still holds its slot", queries.inflight(mallory), 1)

	for _, thread in parked do
		coroutine.resume(thread)
	end

	equals("which comes back when it returns", queries.inflight(mallory), 0)

	Asked.handler = previous
end

do
	reset()
	queries.forget(mallory)

	--[[ A request the budget refuses still answers. Silence would cost the caller its whole timeout
	     for something the server knew instantly. ]]
	at += 1000
	budget.forget(mallory)

	local previous = Asked.rate
	Asked.rate = 0.0001

	Batch.writeRequest(Asked, 6, { n = 1 })
	Batch.writeRequest(Asked, 7, { n = 1 })

	local survived = feed()

	check("a budgeted-out request does not raise", survived)
	equals("both calls were answered", #replies, 2)

	--[[ The refusal comes back **first**, and that ordering is worth pinning: it is written while the
	     batch is still being read, so a caller learns it was refused before the request in front of
	     it has even been dispatched. ]]
	equals("the refusal is answered first, from inside the read", replies[1].status, Batch.REFUSED)
	equals("and it is the one the budget stopped", replies[1].call, 7)
	equals("the admitted one answers at dispatch", replies[2].status, Batch.OK)

	Asked.rate = previous
end

do
	reset()
	queries.forget(mallory)

	--[[
		A query nobody handles, asked two thousand times.

		The missing `:handle` is the game's defect and the rate it is reported at is the peer's: a
		client can send this request as often as `rate` lets it, for as long as the handler stays
		missing. Until issue #6 the server said nothing at all here, which is the one thing §9 rules
		out; now that it reports, the report has to cost what every other refusal costs — a constant
		reason, so nothing is built per packet.

		Counted rather than weighed (`CLAUDE.md` §9): a reason built per packet differs per packet,
		so the set of strings two thousand refusals produced is the allocation, exactly.
	]]
	local previous = Asked.handler
	Asked.handler = nil

	local FLOODS = 20
	local PER_BATCH = 100

	local distinct: { [string]: boolean } = {}
	local kinds = 0
	local unhandled = 0
	local survivedAll = true

	--[[ The console is what the suppression protects, and it is the part a peer would otherwise
	     write. Counted from the first refusal, so the figure is the whole flood's. ]]
	local lines = 0

	Observer.setSink(function()
		lines += 1
	end)

	for flood = 1, FLOODS do
		reset()
		at += 1000
		budget.forget(mallory)

		for index = 1, PER_BATCH do
			Batch.writeRequest(Asked, (flood - 1) * PER_BATCH + index, { n = index % 256 })
		end

		local survived = feed()

		survivedAll = survivedAll and survived

		for _, entry in reports do
			if entry.stage == "queue" and entry.channel == Asked.qualified then
				unhandled += 1
			end

			if not distinct[entry.reason] then
				distinct[entry.reason] = true
				kinds += 1
			end
		end

		if #replies ~= PER_BATCH or #reports ~= PER_BATCH then
			fail(`flood {flood}: {#replies} replies and {#reports} reports for {PER_BATCH} requests`)
		end

		for _, reply in replies do
			if reply.status ~= Batch.UNHANDLED then
				fail(`flood {flood}: call {reply.call} was answered {reply.status}, not UNHANDLED`)
				break
			end
		end
	end

	check("a flood at an unhandled query does not raise", survivedAll)
	equals("every request was reported on the server, at queue", unhandled, FLOODS * PER_BATCH)
	equals("with one reason between them", kinds, 1)
	equals("nothing was handled", delivered, 0)
	equals("and no call slot was taken for any of it", queries.inflight(mallory), 0)

	--[[ `queue` defaults to `warn`, so two thousand of these are `repeatsPerDiagnostic` lines and
	     then nothing: the report goes through the suppression every other refusal goes through. ]]
	equals("and the console said it three times, then went quiet", lines, 3)

	Observer.setSink(nil)
	Asked.handler = previous
end

do
	reset()
	queries.forget(mallory)
	Config.configure({ limits = { callsInFlight = 64 } })

	--[[
		The two refusals the call accounting makes itself, each asked for two thousand times.

		Both are reached by a peer writing bytes: repeat a call id that is still in flight, or keep
		asking while every slot is held. `Query.enter` built both reasons per packet — the repeat's
		carried the call id, the limit's carried the count — so the refusal that exists to make a
		flood cheap bought the peer a string each time. M3 phase 9 made every reason in `Inbound`
		constant and did not reach the one module beside it.

		Counted rather than weighed (`CLAUDE.md` §9). The repeat's reason differed per id, so fifty
		parked calls are fifty strings. The limit's reason differed per *count*, which a flood alone
		does not move — so the calls are let go ten at a time between floods, and what is counted is
		whether the reason follows them.
	]]
	local PARKED = 50
	local PER_BATCH = 100

	local parked: { thread } = {}
	local previous = Asked.handler

	Asked.handler = function()
		table.insert(parked, coroutine.running())
		coroutine.yield()
		return { v = 1 }
	end

	at += 1000
	budget.forget(mallory)

	for id = 1, PARKED do
		Batch.writeRequest(Asked, id, { n = 1 })
	end

	local survivedAll = feed()

	equals("fifty calls are parked in handlers", queries.inflight(mallory), PARKED)
	equals("and nothing was refused on the way in", #reports, 0)

	local function flood(
		rounds: number,
		firstId: number,
		cycle: number,
		status: number
	): (number, { [string]: boolean }, number)
		local distinct: { [string]: boolean } = {}
		local kinds = 0
		local refused = 0

		for round = 1, rounds do
			reset()
			at += 1000
			budget.forget(mallory)

			for index = 1, PER_BATCH do
				local sequence = (round - 1) * PER_BATCH + index - 1

				Batch.writeRequest(Asked, firstId + sequence % cycle, { n = 1 })
			end

			local survived = feed()

			survivedAll = survivedAll and survived

			for _, entry in reports do
				if entry.stage == "query" then
					refused += 1
				end

				if not distinct[entry.reason] then
					distinct[entry.reason] = true
					kinds += 1
				end
			end

			if #replies ~= PER_BATCH or #reports ~= PER_BATCH then
				fail(`round {round}: {#replies} replies and {#reports} reports for {PER_BATCH} requests`)
			end

			for _, reply in replies do
				if reply.status ~= status then
					fail(`round {round}: call {reply.call} was answered {reply.status}, not {status}`)
					break
				end
			end
		end

		return refused, distinct, kinds
	end

	--[[ Every id already in flight, over and over. ]]
	local repeats, _, repeatKinds = flood(20, 1, PARKED, Batch.REFUSED)

	equals("every repeated call id was refused at query", repeats, 20 * PER_BATCH)
	equals("with one reason between them, whichever id it was", repeatKinds, 1)
	equals("and the fifty still hold exactly their slots", queries.inflight(mallory), PARKED)

	--[[
		Over the limit, with the limit lowered under calls already in flight — which is what a game
		reaching for `callsInFlight` during an attack does. Fresh ids, so none of these is a repeat.

		Ten parked calls are released before each flood but the last, so the count this player holds
		goes 50, 40, 30, 20, 10 against a limit of 10: five different counts, all of them refused.
	]]
	Config.configure({ limits = { callsInFlight = 10 } })

	local busyDistinct: { [string]: boolean } = {}
	local busyKinds = 0
	local busy = 0
	local nextId = 1000

	for step = 1, 5 do
		local refused, distinct = flood(4, nextId, 4 * PER_BATCH, Batch.BUSY)

		nextId += 4 * PER_BATCH
		busy += refused

		for reason in distinct do
			if not busyDistinct[reason] then
				busyDistinct[reason] = true
				busyKinds += 1
			end
		end

		if step < 5 then
			for _ = 1, 10 do
				local thread = table.remove(parked) :: thread
				coroutine.resume(thread)
			end

			equals(`step {step}: ten slots came back`, queries.inflight(mallory), PARKED - step * 10)
		end
	end

	equals("every call past the limit was refused at query", busy, 5 * 4 * PER_BATCH)
	equals("with one reason between them, however many were held", busyKinds, 1)

	--[[ The detail a game needs is the limit, and that survives: the reason is rebuilt when the
	     limit moves, which is a `nw.configure` call rather than a packet. ]]
	local named = false

	for reason in busyDistinct do
		named = named or string.find(reason, "10", 1, true) ~= nil
	end

	check("and it still names the limit", named)
	check("none of it raised", survivedAll)

	for _, thread in parked do
		coroutine.resume(thread)
	end

	equals("the last ten slots come back when their handlers return", queries.inflight(mallory), 0)

	Asked.handler = previous
	Config.reset()
end

-- ---------------------------------------------------------------------------------------------
-- G4 as a property, not as a list of paths that were fixed
-- ---------------------------------------------------------------------------------------------

do
	reset()
	at += 1000
	budget.forget(mallory)

	--[[
		Two receive-path raises reached production before an external review found them: a table in
		the sidecar, and a pooled pending list two loops both believed they owned. Both are fixed,
		and fixing them does nothing for the third.

		So the guarantee is tested as a property. Something raises where nothing should — here the
		resolver, which is netweave's own code and has no business failing — and the batch is
		expected to come back, say so, and leave a decoder the next honest batch still works
		through. That last part is what a leak looks like from outside, and it is the only way to
		see one.
	]]
	local exploding = Inbound.new({
		resolve = function(): any
			error("something inside netweave went wrong")
		end,

		admit = function(): string?
			return nil
		end,

		isServer = true,
	})

	Batch.writePacket(Fixed, { a = 1, b = 2 })

	local packed, carried = takeAsWire()
	local survived = pcall(exploding.receive, packed, carried, mallory)

	check("a raise inside the read phase does not escape the receive path", survived)
	equals("it is reported", #reports, 1)
	equals("at parse", first().stage, "parse")
	check("naming the raise", string.find(first().reason, "read phase raised", 1, true) ~= nil)
end

do
	reset()
	at += 1000
	budget.forget(mallory)

	--[[ And a raise in the dispatch phase, from something `call` does not already guard. A handler
	     is `xpcall`ed; what is not is the loop around it.

	     Read as a *client*, because a reply is what a client receives — on the server the same bytes
	     are a request and fail at parse instead, which is a different case. ]]
	local exploding = Inbound.new({
		resolve = Namespace.channelById,

		admit = function(): string?
			return nil
		end,

		isServer = false,

		queries = {
			spawn = queries.spawn,
			enter = queries.enter,
			answer = queries.answer,
			refuse = queries.refuse,
			abandon = queries.abandon,

			--[[ The one member `dispatch` calls outside `call`'s guard. ]]
			answered = function()
				error("something inside netweave went wrong")
			end,
		},
	})

	Buffer.load(nil)
	Batch.writeReply(Asked, 1, Batch.OK, { v = 1 })

	local packed = Buffer.take()
	local survived = pcall(exploding.receive, packed, nil, nil)

	check("a raise inside the dispatch phase does not escape either", survived)
	equals("it is reported", #reports, 1)
	equals("at handler", first().stage, "handler")

	--[[ The canary: whatever the raise left behind, an honest batch still arrives. A leaked pending
	     list, a stranded cursor or an unrestored sender would all show up here and nowhere else. ]]
	reset()
	at += 1000
	budget.forget(mallory)

	Batch.writePacket(Fixed, { a = 7, b = 9 })
	feed()

	equals("and an honest batch still arrives afterwards", delivered, 1)
	equals("with nothing reported", #reports, 0)
end

-- ---------------------------------------------------------------------------------------------
-- Control traffic
-- ---------------------------------------------------------------------------------------------

do
	reset()
	Buffer.writeU8(Batch.VERSION)
	Buffer.writeVarint(0)

	local survived = feed()

	check("a control packet with no kind does not raise", survived)
	equals("it is refused", #reports, 1)
	check("as truncated", string.find(first().reason, "truncated control", 1, true) ~= nil)
end

do
	reset()
	Buffer.writeU8(Batch.VERSION)
	Buffer.writeVarint(0)
	Buffer.writeU8(Batch.HELLO)
	Buffer.writeVarint(250)
	Buffer.writeU32(1)

	local survived = feed()

	check("a control body running past the batch does not raise", survived)
	equals("it is refused", #reports, 1)
	check("naming the overrun", string.find(first().reason, "past the batch", 1, true) ~= nil)
end

do
	reset()
	at += 1000
	budget.forget(mallory)
	agreement.forget(mallory)

	--[[ A control kind this build has never heard of, sitting in front of a real packet. The length
	     is what makes it steppable, and reserved id 0 is worth nothing without that. ]]
	Buffer.writeU8(Batch.VERSION)
	Buffer.writeVarint(0)
	Buffer.writeU8(200)
	Buffer.writeVarint(2)
	Buffer.writeU8(1)
	Buffer.writeU8(2)
	Batch.writePacket(Fixed, { a = 1, b = 2 })

	local survived = feed()

	check("an unknown control kind does not raise", survived)
	equals("it is stepped over", delivered, 1)
	equals("and said out loud rather than skipped in silence", #reports, 1)
	check("naming the kind", string.find(first().reason, "control kind 200", 1, true) ~= nil)

	--[[ Id, kind, length and the two body bytes. It reported 2, the body alone, while every other
	     refusal counted from the packet's first byte (issue #7). ]]
	equals("measuring the whole control packet, not its body", first().bytes, 5)
end

do
	reset()
	at += 1000
	budget.forget(mallory)
	agreement.forget(mallory)

	--[[ Two of them in one batch. The second takes the constant reason, which is a different line
	     of the reader and has to count the same way: three bytes of header and an empty body. ]]
	Buffer.writeU8(Batch.VERSION)
	Buffer.writeVarint(0)
	Buffer.writeU8(200)
	Buffer.writeVarint(2)
	Buffer.writeU8(1)
	Buffer.writeU8(2)
	Buffer.writeVarint(0)
	Buffer.writeU8(201)
	Buffer.writeVarint(0)

	local survived = feed()

	check("two unknown control kinds do not raise", survived)
	equals("both are reported", #reports, 2)
	equals("the first as its five bytes", reports[1].bytes, 5)
	equals("and the second as its three, though its body is empty", reports[2].bytes, 3)
end

do
	reset()

	--[[
		A control body that fails to parse inside its own declared length. `01 00 02 01 89`: a resync
		whose one-byte body is a varint asking for a second byte the length did not provide. The
		read was refused inside the body's limit, and the refusal was then stepped over without a
		word — the one silent exit on the control path, found by the fuzzer the round its corpus
		learned to write a resync (PLAN-M4-BUG phase 6). Reported now, and the packet behind it
		arrives.
	]]
	Buffer.writeU8(Batch.VERSION)
	Buffer.writeVarint(0)
	--[[ The kind as a literal rather than `Batch.RESYNC`, so the pre-fix tree — which does not export
	     it — reaches the assertions instead of raising at the write. ]]
	Buffer.writeU8(2)
	Buffer.writeVarint(1)
	Buffer.writeU8(0x89)
	Batch.writePacket(Fixed, { a = 1, b = 2 })

	local stood = feed()

	check("a control body that ends mid-value does not raise", stood)
	equals("it is reported rather than stepped over in silence", #reports, 1)
	equals("at parse", first().stage, "parse")
	check("naming the body", string.find(first().reason, "body ends before", 1, true) ~= nil)
	equals("measuring the control packet from its id, not its one-byte body", first().bytes, 4)
	equals("and the packet behind it arrives", delivered, 1)
end

do
	reset()
	at += 1000
	budget.forget(mallory)
	agreement.forget(mallory)

	--[[ A peer on a protocol this one does not share. Their ids map to other channels, so their
	     bytes would not fail to decode — they would decode into whatever channel sits at that number
	     and reach a handler as a well-formed payload (`PLAN-M3` D-7). ]]
	Batch.writeHello(protocol.hash + 1)

	for _ = 1, 3 do
		Batch.writePacket(Fixed, { a = 1, b = 2 })
	end

	local survived = feed()

	check("a mismatched peer does not raise", survived)
	equals("nothing behind the hello was delivered", delivered, 0)
	--[[ Four, not three: the hello itself is reported now (M3 phase 9). A peer that sends a
	     mismatched hello and nothing else used to be refused in silence. ]]
	equals("the hello and all three behind it were refused", #reports, 4)
	equals("at protocol", reportedAt("protocol"), 4)
	check("with both hashes named", string.find(first().reason, Protocol.hex(protocol.hash), 1, true) ~= nil)

	--[[ Id, kind, length and the four-byte hash. It reported 19: the hello and the three packets
	     behind it, because the sink was handed the rest of the batch rather than the control packet
	     — and those three are each reported again on their own, so they were counted twice (issue
	     #7). ]]
	equals("the hello measured as itself, not with the packets behind it", first().bytes, 7)

	agreement.forget(mallory)
end

do
	reset()
	at += 1000
	budget.forget(mallory)
	agreement.forget(mallory)
	announced = 0

	--[[
		Three hundred hellos in one batch, every one of them wrong, no two alike.

		Id 0 is read before `sink.admit`, because resolving 0 would fail and that failure would be
		the unrecoverable one — so nothing charges a hello a rate and the pending ceiling never sees
		it. That made this the cheapest thing a client can send that makes the server work: an
		external review measured 300 mismatched hellos in one 2,101-byte batch producing 300 replies
		and 76 KB of garbage, with nothing reported at all (M3 phase 9).

		What bounds it is the verdict, not a limit: a peer already known to be wrong is not
		re-judged, so the second hello costs a table read.
	]]
	for index = 1, 300 do
		Batch.writeHello(protocol.hash + index)
	end

	local survived = feed()

	check("a batch of nothing but hellos does not raise", survived)
	equals("the first one is answered", announced, 1)
	equals("and reported", #reports, 1)
	equals("at protocol", reportedAt("protocol"), 1)
	check("the peer is refused", agreement.verdict(mallory) ~= nil)

	--[[ And the refusal still works: a payload behind them in a later batch does not land. ]]
	reset()
	at += 1000
	budget.forget(mallory)

	Batch.writePacket(Fixed, { a = 1, b = 2 })
	feed()

	equals("a payload from that peer is still refused", delivered, 0)
	equals("once", #reports, 1)

	agreement.forget(mallory)
	announced = 0
end

-- ---------------------------------------------------------------------------------------------
-- Replication, from the side that must not be able to touch it
-- ---------------------------------------------------------------------------------------------

do
	reset()
	at += 1000
	budget.forget(mallory)

	--[[
		A replicated channel is server-to-client, so **everything in this section is a client
		sending something that cannot legitimately exist**. G6 refuses it before decode, at
		`direction`, and the assertions are about what it costs rather than whether it lands.

		The baseline store is the interesting part. It is memory the server holds per client, and a
		peer that could add to it, or empty it, would have found either a leak or an amplifier.
	]]
	local held = Baseline.new(true)

	local replicated = Inbound.new({
		resolve = Namespace.channelById,

		admit = function(): string?
			return nil
		end,

		isServer = true,
		baselines = held,
	})

	--[[ Seeded the way the tick would, so there is something to lose. ]]
	held.keep(mallory, Replicated, 1, { n = 1 })
	held.keep(mallory, Replicated, 2, { n = 2 })
	equals("the server is holding two baselines", held.held(mallory), 2)

	--[[ Forty packets on the replicated id, which is the shape a client would send if it wanted to
	     be replicated *to* on its own terms. ]]
	for index = 1, 40 do
		Batch.writeChange(Replicated, index, nil, { n = index })
	end

	local changes, alsoCarried = takeAsWire()
	local stood = pcall(replicated.receive, changes, alsoCarried, mallory)

	check("a batch of well-formed changes does not raise", stood)
	equals("every one refused at direction", reportedAt("direction"), 40)
	equals("and none of them decoded", reportedAt("parse"), 0)

	--[[ **A client cannot make the server hold a baseline it did not ask for.** The only thing that
	     writes one is the tick, driven by the store and the audience; there is no packet that
	     reaches `keep`. Forty tried. ]]
	equals("the server holds exactly what it held", held.held(mallory), 2)
	equals("the first is untouched", held.of(mallory, Replicated, 1).n, 1)
	equals("and so is the second", held.of(mallory, Replicated, 2).n, 2)

	--[[
		**And it cannot make the server forget one either**, which is the half that was live until
		this section was written.

		Any refusal of a replicated packet clears the channel and asks for it again — right on the
		client, where a refusal means a change was lost. On the server it meant one malformed byte
		bought a full resend of everything that peer could see, every batch, forever. The endpoint
		that gives up a baseline is now the one that receives changes.
	]]
	equals("and did not forget one because a peer sent rubbish", held.held(mallory), 2)
end

do
	reset()
	at += 1000
	budget.forget(mallory)

	--[[
		The resync control packet, which is the one thing a client sends that makes the server do
		work it did not choose.

		It is bounded rather than refused: clearing a baseline already cleared costs a table lookup,
		and however many arrive in one tick provoke one resend in the tick that follows. The most a
		peer can extract is a whole state per tick, which is what `nw.state` sends unconditionally.

		~~Cleared.~~ An honoured ask marks the peer's baselines stale and leaves them counted
		(`Baseline.stale`): the tick writes each one whole, exactly as it did for a record that was
		gone, and still knows which subjects the peer was told of. So "honoured" is read below as the
		marker, and the count is asserted not to move — a peer cannot free a slot by asking either.
	]]
	local held = Baseline.new(true)

	local replicated = Inbound.new({
		resolve = Namespace.channelById,
		admit = function(): string?
			return nil
		end,
		isServer = true,
		baselines = held,
	})

	held.keep(mallory, Replicated, 1, { n = 1 })

	for _ = 1, 300 do
		Batch.writeResync(Replicated.id)
	end

	local packed = Buffer.take()
	local survived = pcall(replicated.receive, packed, nil, mallory)

	check("three hundred resync requests do not raise", survived)
	check("the baseline is marked to be sent whole", held.of(mallory, Replicated, 1) == Baseline.STALE)
	equals("and is still the one slot it was", held.held(mallory), 1)

	reset()

	--[[ A resync naming something that is not a replicated channel — an ordinary id, and one that
	     is not a channel at all. Refused rather than assumed: a peer that could ask about ids it
	     made up could otherwise walk the server's channel table on demand. ]]
	Batch.writeResync(Fixed.id)
	Batch.writeResync(60000)

	local madeUp = Buffer.take()
	local stood = pcall(replicated.receive, madeUp, nil, mallory)

	check("a resync for a channel that is not replicated does not raise", stood)
	equals("both are refused", reportedAt("replicate"), 2)

	--[[ Each as its own packet: id, kind, length, then a one-byte id in the first and a three-byte
	     one in the second. The first reported 10, itself and the one behind it. ]]
	equals("the first resync measured as itself, not with the one behind it", reports[1].bytes, 4)
	equals("and the second as itself", reports[2].bytes, 6)

	--[[ And an endpoint holding no baselines at all, which returned without a word — the one silent
	     exit on the path, found by the fuzzer the round its corpus learned to write a resync. ]]
	reset()

	local bare = Inbound.new({
		resolve = Namespace.channelById,
		admit = function(): string?
			return nil
		end,
		isServer = true,
	})

	Batch.writeResync(Replicated.id)

	local quiet = Buffer.take()
	local held_ = pcall(bare.receive, quiet, nil, mallory)

	check("a resync at an endpoint with no baselines does not raise", held_)
	equals("and is reported rather than dropped", reportedAt("replicate"), 1)
end

do
	reset()
	at += 1000
	budget.forget(mallory)

	--[[
		**One resync a frame is one full state a frame, and that was the largest amplifier here.**

		The clear is a table drop. What it costs is the *tick after it*, which finds no baseline and
		writes every subject that peer can see — measured with the real tick at a hundred subjects:
		a steady state of 0 bytes a frame became **601 bytes a frame**, bought with five bytes a
		frame, outside every budget netweave has. A replicated channel declares no `rate`, so
		`Budget.admit` has nothing to charge, and control packets are read before `admit` anyway
		(M4 report, first danger).

		The section above asserts the clear is idempotent *within one batch*. That was never the
		attack: the attacker sends one per frame and the tick repopulates in between, so every one of
		them lands on a fresh set of baselines.

		The bound is a coalesce rather than a refusal, and this asserts the difference. A refused
		resync would strand an honest client — it asks once, at the moment it gave up, and nothing
		retries — so the ask is always honoured, at most once per window, and `tick` honours what
		arrived inside one.
	]]
	local held = Baseline.new(true)

	local replicated = Inbound.new({
		resolve = Namespace.channelById,
		admit = function(): string?
			return nil
		end,
		isServer = true,
		baselines = held,
	})

	local function ask()
		Batch.writeResync(Replicated.id)
		replicated.receive((Buffer.take()), nil, mallory)
	end

	local function repopulate()
		held.keep(mallory, Replicated, 1, { n = 1 })
		held.keep(mallory, Replicated, 2, { n = 2 })
	end

	--[[ How many of the two an ask has reached: marked stale, which is what makes the next tick write
	     them whole. It was `held.held(mallory) == 0` while an honoured ask cleared the record. ]]
	local function marked(): number
		local count = 0

		for subject = 1, 2 do
			if held.of(mallory, Replicated, subject) == Baseline.STALE then
				count += 1
			end
		end

		return count
	end

	--[[ The first ask is honoured immediately: a client that just lost a change waits for nothing. ]]
	repopulate()
	ask()
	equals("the first ask is honoured at once", marked(), 2)
	equals("without releasing what the peer is counted for", held.held(mallory), 2)

	--[[ Then the window is shut. Sixty more asks, each on a freshly repopulated set, the way a tick
	     would leave it — and none of them lands. ]]
	local cleared = 0

	for _ = 1, 60 do
		repopulate()
		ask()

		if marked() > 0 then
			cleared += 1
		end
	end

	equals("and sixty more inside the window buy nothing", cleared, 0)
	equals("and every one of them is reported, not swallowed", reportedAt("replicate"), 60)

	--[[ Nothing is dropped, though. The window passes and the ask that arrived inside it is
	     honoured by the tick, without the peer asking again. ]]
	repopulate()

	for _ = 1, 30 do
		replicated.tick()
	end

	equals("what was asked for inside the window is honoured after it", marked(), 2)

	--[[ The window is a limit, not a constant: a game with a large replicated state shrinks what a
	     peer can extract by widening it, and a test shortens it to see the edge. Two ticks. ]]
	Config.configure({ limits = { resyncTicks = 2 } })

	for _ = 1, 30 do
		replicated.tick()
	end

	repopulate()
	ask()
	equals("an ask after a widened window is honoured", marked(), 2)

	repopulate()
	ask()
	equals("the next one inside two ticks is not", marked(), 0)

	replicated.tick()
	replicated.tick()
	equals("and is honoured two ticks later", marked(), 2)

	Config.reset()

	--[[ And a peer already refused at `protocol` gets nothing at all, which is the other half:
	     control packets are read before `admit`, so the verdict is the only thing standing between a
	     peer whose declarations disagree and a full state re-encode. ]]
	reset()

	local refused = Protocol.new({
		hash = function(): number
			return protocol.hash + 1
		end,

		announce = function() end,
		isServer = true,
	})

	local guarded = Inbound.new({
		resolve = Namespace.channelById,
		admit = function(): string?
			return nil
		end,
		isServer = true,
		baselines = held,
		agreement = refused,
	})

	refused.greet(mallory, protocol.hash)
	repopulate()

	Batch.writeHello(protocol.hash)
	Batch.writeResync(Replicated.id)

	local ignored = pcall(guarded.receive, (Buffer.take()), nil, mallory)

	check("a resync from a peer on another protocol does not raise", ignored)
	equals("and does not mark a thing", marked(), 0)
	check("while saying so", reportedAt("protocol") > 0)
end

do
	--[[
		A digest flood (PLAN-M5 D-7). The per-namespace digest is the one control packet whose body
		is a list, so decoding it allocates a table per namespace — and a peer can send as many as it
		likes before `admit` sees anything. The bound: a digest is decoded only for a peer that is
		refused and not yet named, so the first one from a refused peer costs a decode and one named
		report, and the next three hundred cost a table read each. Counted in reports, because a
		decode that happened would have reported something, at `parse` or at `protocol`.
	]]
	reset()

	local refused = Protocol.new({
		hash = function(): number
			return protocol.hash + 1
		end,

		announce = function() end,

		namespaces = function()
			return protocol.namespaces
		end,

		isServer = true,
	})

	local held = Baseline.new(true)

	local guarded = Inbound.new({
		resolve = Namespace.channelById,
		admit = function(): string?
			return nil
		end,
		isServer = true,
		baselines = held,
		agreement = refused,
	})

	--[[ A digest that differs from ours by one namespace's hash, so the first one names it. ]]
	local theirs: { Protocol.NamespaceDigest } = {}
	for index, entry in protocol.namespaces do
		theirs[index] = { name = entry.name, hash = if index == 1 then entry.hash + 1 else entry.hash }
	end

	Batch.writeHello(protocol.hash)
	local greeted = pcall(guarded.receive, (Buffer.take()), nil, mallory)
	check("the mismatched hello does not raise", greeted)
	local before = reportedAt("protocol")

	--[[ What one digest is on the wire, measured as the difference between a batch of two and a
	     batch of one, so the version byte is not in it. ]]
	Batch.writeDigest(theirs)
	local single = buffer.len((Buffer.take()))
	Batch.writeDigest(theirs)
	Batch.writeDigest(theirs)
	local digestBytes = buffer.len((Buffer.take())) - single

	for _ = 1, 300 do
		Batch.writeDigest(theirs)
	end

	local flooded = pcall(guarded.receive, (Buffer.take()), nil, mallory)
	check("three hundred digests do not raise", flooded)
	equals("the first names the namespace and is reported once", reportedAt("protocol") - before, 1)
	equals("and none of them is malformed", reportedAt("parse"), 0)
	--[[ The first of three hundred: it reported all three hundred. ]]
	equals("measured as one digest, not as the batch behind it", reports[#reports].bytes, digestBytes)
	check(
		"the verdict names the namespace",
		string.find(refused.verdict(mallory) or "", `"{protocol.namespaces[1].name}"`, 1, true) ~= nil
	)

	--[[ A peer that agrees sends the same three hundred and pays nothing at all. ]]
	refused.greet(mallory, protocol.hash + 1)
	local agreedBefore = #reports

	for _ = 1, 300 do
		Batch.writeDigest(theirs)
	end

	pcall(guarded.receive, (Buffer.take()), nil, mallory)
	equals("from an agreeing peer they are stepped over without a word", #reports - agreedBefore, 0)
end

do
	--[[
		Hellos that alternate (M6 audit TRACK-1, API-1, TRANSPORT-2).

		The two floods above are bounded by the verdict: a peer already refused is not judged again,
		and a refused peer gets one digest decoded. Both bounds were the refusal itself, and a hello
		that **agrees** lifts the refusal. So a peer that sent right, wrong, right, wrong bought a
		first offence every time — an answer carrying this server's hello and whole digest, a reason
		built, a report made, and a digest decoded for each one it sent between. The auditors
		measured one 2,101-byte batch of 150 pairs returning 39,301 bytes against twenty namespaces,
		and none of it is charged to a budget: control packets are read before `admit`.

		What bounds it now is that the peer *has been* judged, which nothing it sends undoes. The
		numbers below are per peer, for as long as it is connected, however many times it alternates
		and however the hellos are spread over batches: **1** answer, **2** reports at `protocol`
		(the hello, and the digest that names the namespace), **1** digest decoded.

		Decodes are counted at `Batch.readDigest`, which `Inbound` reaches through the module table.
		If that ever becomes a cached local the count reads zero and the assertion fails, which is
		the loud direction.

		Confirmed to fail on the pre-fix `Protocol` and `Inbound`, where thirteen assertions did,
		among them:

			FAIL  a hundred alternations in one batch are answered once: expected 1, got 100
			FAIL  reported twice, the hello and the name: expected 2, got 200
			FAIL  with two reasons between them: expected 2, got 101
			FAIL  and one digest decoded: expected 1, got 100
			FAIL  one malformed digest is read, not a hundred: expected 1, got 200
			FAIL  and reported at parse once: expected 1, got 100
	]]
	reset()

	local answered = 0

	local alternating = Protocol.new({
		hash = function(): number
			return protocol.hash
		end,

		announce = function()
			answered += 1
		end,

		namespaces = function()
			return protocol.namespaces
		end,

		isServer = true,
	})

	local open = Inbound.new({
		resolve = Namespace.channelById,
		admit = function(): string?
			return nil
		end,
		isServer = true,
		agreement = alternating,
	})

	local readDigest = Batch.readDigest
	local decodes = 0

	(Batch :: any).readDigest = function(): { Protocol.NamespaceDigest }?
		decodes += 1
		return readDigest()
	end

	--[[ What a build one namespace apart would send beside its hello. ]]
	local theirs: { Protocol.NamespaceDigest } = {}

	for index, entry in protocol.namespaces do
		theirs[index] = { name = entry.name, hash = if index == 1 then entry.hash + 1 else entry.hash }
	end

	local function distinctReasons(): number
		local set: { [string]: boolean } = {}
		local found = 0

		for _, entry in reports do
			if not set[entry.reason] then
				set[entry.reason] = true
				found += 1
			end
		end

		return found
	end

	--[[ One batch: agree, disagree with a hash not used before, send the digest — a hundred times. ]]
	for index = 1, 100 do
		Batch.writeHello(protocol.hash)
		Batch.writeHello(protocol.hash + index)
		Batch.writeDigest(theirs)
	end

	local stood = pcall(open.receive, (Buffer.take()), nil, mallory)

	check("a hundred alternations in one batch do not raise", stood)
	equals("a hundred alternations in one batch are answered once", answered, 1)
	equals("reported twice, the hello and the name", reportedAt("protocol"), 2)
	equals("and nothing else", #reports, 2)
	equals("with two reasons between them", distinctReasons(), 2)
	equals("and one digest decoded", decodes, 1)
	check("the peer is refused, as the last hello left it", alternating.verdict(mallory) ~= nil)
	check(
		"under the reason that names the namespace",
		string.find(alternating.verdict(mallory) or "", `"{protocol.namespaces[1].name}"`, 1, true) ~= nil
	)

	--[[ The same again, a batch at a time: fifty more alternations over a hundred batches. The peer
	     is the same peer, so the totals do not move. ]]
	for index = 1, 50 do
		Batch.writeHello(protocol.hash)
		pcall(open.receive, (Buffer.take()), nil, mallory)

		Batch.writeHello(protocol.hash + 1000 + index)
		Batch.writeDigest(theirs)
		pcall(open.receive, (Buffer.take()), nil, mallory)
	end

	equals("fifty more, a batch each, are answered no more", answered, 1)
	equals("reported no more", #reports, 2)
	equals("and decoded no more", decodes, 1)

	--[[ What the refusal is for still holds after all of it: refused, its packets are turned away
	     and each of those is reported. ]]
	reset()
	Batch.writePacket(Fixed, { a = 1, b = 2 })
	pcall(open.receive, (Buffer.take()), nil, mallory)

	equals("a payload from the peer while it is refused does not land", delivered, 0)
	equals("and is reported at protocol", reportedAt("protocol"), 1)

	--[[ And a client that was wrong and is now right is accepted — the half D-7 of PLAN-M6 owes it. ]]
	reset()
	Batch.writeHello(protocol.hash)
	Batch.writePacket(Fixed, { a = 1, b = 2 })
	pcall(open.receive, (Buffer.take()), nil, mallory)

	check("a peer that agrees after all that is accepted", alternating.verdict(mallory) == nil)
	equals("and its payload arrives", delivered, 1)
	equals("with nothing reported", #reports, 0)

	--[[ A digest that does not parse is still the one a peer gets. Before the fix a body that failed
	     never spent anything, so a refused peer could have any number of them read as far as they
	     went, each reported at `parse`. A name one byte past the bound, written by the real
	     writer. ]]
	local victor = { Name = "victor" }
	local malformed: { Protocol.NamespaceDigest } = { { name = string.rep("n", 256), hash = 1 } }

	reset()
	decodes = 0
	answered = 0

	for index = 1, 100 do
		Batch.writeHello(protocol.hash)
		Batch.writeHello(protocol.hash + index)
		Batch.writeDigest(malformed)
		Batch.writeDigest(theirs)
	end

	local held = pcall(open.receive, (Buffer.take()), nil, victor)

	check("alternating around malformed digests does not raise", held)
	equals("another peer is answered once of its own", answered, 1)
	equals("one malformed digest is read, not a hundred", decodes, 1)
	equals("and reported at parse once", reportedAt("parse"), 1)
	equals("beside the one report of the hello", reportedAt("protocol"), 1)
	equals("and nothing else", #reports, 2)

	--[[ Per peer, and for as long as it is connected: the one who leaves and comes back is a new
	     peer, and is answered. Without this the bound would be a refusal to tell a real stale
	     client what is wrong with it. ]]
	alternating.forget(mallory)
	reset()
	answered = 0
	decodes = 0

	Batch.writeHello(protocol.hash + 7)
	Batch.writeDigest(theirs)
	pcall(open.receive, (Buffer.take()), nil, mallory)

	equals("a peer that left and came back wrong is answered", answered, 1)
	equals("reported, by hello and by name", reportedAt("protocol"), 2)
	equals("and has its digest decoded", decodes, 1);

	(Batch :: any).readDigest = readDigest
	alternating.forget(mallory)
	alternating.forget(victor)
end

-- ---------------------------------------------------------------------------------------------
-- Replication, at the client: what a server's batch can lie about
-- ---------------------------------------------------------------------------------------------

--[[ One change's bytes, without the batch's version byte, and the instances it wrote — so a case
     can alter a byte of the frame and put the batch back together. ]]
local function changeBytes(channel: any, subject: number, old: any, new: any): ({ number }, { any })
	Buffer.take()
	Buffer.load(nil)
	Batch.writeChange(channel, subject, old, new)

	local packed, instances = Buffer.take()
	local bytes = {}

	for offset = 1, buffer.len(packed) - 1 do
		table.insert(bytes, buffer.readu8(packed, offset))
	end

	return bytes, instances :: any
end

local function batchOf(...: { number }): buffer
	local all = { Batch.VERSION }

	for _, bytes in { ... } do
		for _, byte in bytes do
			table.insert(all, byte)
		end
	end

	local packed = buffer.create(#all)

	for index, byte in all do
		buffer.writeu8(packed, index - 1, byte)
	end

	return packed
end

--[[ A client as `Driver.install` builds one, with the asks it makes counted. `departed` answers no:
     the suite's Instances are stand-ins with no DataModel to be in. ]]
local function clientOf(): (Inbound.Inbound, Baseline.Baseline, { string })
	local store = Baseline.new(false)
	local asked: { string } = {}

	local client = Inbound.new({
		resolve = Namespace.channelById,
		admit = function(): string?
			return nil
		end,
		isServer = false,
		baselines = store,
		desynced = function(channel: any)
			table.insert(asked, channel.qualified)
		end,
		departed = function(): boolean
			return false
		end,
	})

	return client, store, asked
end

local function askedFor(asked: { string }, channel: any): boolean
	return table.find(asked, channel.qualified) ~= nil
end

do
	reset()

	--[[
		A change whose length covers bytes its patch never reads (M6 audit TRANSPORT-11, TRACK-2).
		Every other class refuses the same bytes at `parse`; a change was folded in with nothing
		said. Measured before the fix: the padded patch moved subject 7 to n = 2, and nothing was
		reported. A patch, because a whole value is already at the ceiling and one byte more is
		refused at `budget` instead.
	]]
	check("the frame's offsets below assume one-byte ids and lengths", Ledger.id < 128)

	local client, store, asked = clientOf()
	local heard: { [number]: any } = {}

	Ledger.handler = function(subject: number, value: any)
		heard[subject] = value
	end

	client.receive(
		batchOf(changeBytes(Ledger, 7, nil, { n = 1, m = 1 }), changeBytes(Ledger, 8, nil, { n = 1, m = 1 })),
		{},
		nil
	)

	reset()

	local padded = changeBytes(Ledger, 7, { n = 1, m = 1 }, { n = 2, m = 1 })
	padded[2] += 1
	table.insert(padded, 0xAA)

	local behind = changeBytes(Ledger, 8, { n = 1, m = 1 }, { n = 3, m = 1 })
	local stood = pcall(client.receive, batchOf(padded, behind), {}, nil)

	check("a padded change does not raise", stood)
	equals("it is refused, once", #reports, 1)
	equals("at parse", first().stage, "parse")
	equals("as not ending where its length says", first().reason, Batch.UNCONSUMED)
	equals("on its own channel", first().channel, Ledger.qualified)
	equals("the listener was not told it", if heard[7] then heard[7].n else -1, 1)
	check("and it was not folded in: that subject is given up", store.of(nil, Ledger, 7) == nil)
	equals("the change behind it arrived", if heard[8] then heard[8].n else -1, 3)
	equals("and that subject is kept", if store.of(nil, Ledger, 8) then store.of(nil, Ledger, 8).n else -1, 3)
	equals("the channel is not given up for one subject's packet", #asked, 0)

	--[[ The control: the same patch, its length honest. ]]
	reset()

	local honest = changeBytes(Ledger, 8, { n = 3, m = 1 }, { n = 4, m = 1 })
	client.receive(batchOf(honest), {}, nil)

	equals("an honest patch is refused nowhere", #reports, 0)
	equals("and arrives", if heard[8] then heard[8].n else -1, 4)

	Ledger.handler = handler
end

do
	reset()

	--[[
		A change counting an Instance it does not read (M6 audit CODEC-7, REPL-10). The change
		branch checked "more than counted" only, so the packet behind it took its Instance one
		entry late. Measured before the fix: the server named `a` for subject 2, the listener was
		told `b`, and nothing was reported. The same lie on any other class stops the batch
		(`PLAN-M6` D-8), and so does this one now.
	]]
	local client, _store, asked = clientOf()
	local heard: { [number]: any } = {}

	Pinned.handler = function(subject: number, value: any)
		heard[subject] = value
	end

	local a = harness.instance("a", "Part")
	local b = harness.instance("b", "Part")
	local counting = changeBytes(Pinned, 1, nil, { n = 1 })
	local naming = changeBytes(Pinned, 2, nil, { who = a, n = 2 })

	equals("the first change counts no Instance", counting[3], 0)
	equals("the second counts one", naming[3], 1)

	--[[ The control first: honest counts, honest sidecar. ]]
	client.receive(batchOf(counting, naming), { a }, nil)

	equals("honestly framed, nothing is refused", #reports, 0)
	check("and subject 2 names a", heard[2] ~= nil and heard[2].who == a)

	reset()
	table.clear(heard)
	table.clear(asked)

	counting[3] = 1

	local stood = pcall(client.receive, batchOf(counting, naming), { a, b }, nil)

	check("an overstated count does not raise", stood)
	equals("it is refused, once", #reports, 1)
	check(
		"as reading fewer instances than counted",
		string.find(first().reason, "fewer instances than its packet counted", 1, true) ~= nil
	)
	equals("on its own channel", first().channel, Pinned.qualified)
	check("and the packet behind it is not handed the wrong Instance", heard[2] == nil)
	check("the channel is asked for again", askedFor(asked, Pinned))

	Pinned.handler = handler
end

do
	reset()

	--[[
		A RESYNC arriving at a client (M6 audit TRANSPORT-10, DOC-9). Only a client sends one, so
		this is a server that is not netweave's; it reached `resyncs[nil]`, raised "table index is
		nil" inside the read phase, and cost every packet behind it. Measured before the fix: 1 of
		3 events delivered, and a report naming a source line.
	]]
	local client = clientOf()

	Batch.writePacket(Broadcast, { n = 1 })
	Batch.writeResync(Replicated.id)
	Batch.writePacket(Broadcast, { n = 2 })
	Batch.writePacket(Broadcast, { n = 3 })

	local packed = takeAsWire()
	local stood = pcall(client.receive, packed, {}, nil)

	check("a resync at a client does not raise", stood)
	equals("the events around it arrived", delivered, 3)
	equals("it is refused, once", #reports, 1)
	equals("at direction", first().stage, "direction")
	check("saying what it is", string.find(first().reason, "RESYNC arrived at a client", 1, true) ~= nil)
	equals("and the read phase did not raise", reportedAt("parse"), 0)
end

do
	reset()

	--[[
		A batch that stops with packets behind it, on a client (found with the M6 audit fixes'
		first phase). Only the channel whose packet stopped the batch was given up; a change for
		another one behind the stop was lost while the server believed it arrived, and the next
		patch folded into the value before it. Measured before the fix: no ask, and a listener left
		holding m = 1 where the server held m = 2.
	]]
	local client, store, asked = clientOf()
	local heard: { [number]: any } = {}

	Ledger.handler = function(subject: number, value: any)
		heard[subject] = value
	end

	client.receive(
		batchOf(changeBytes(Replicated, 1, nil, { n = 1 }), changeBytes(Ledger, 7, nil, { n = 1, m = 1 })),
		{},
		nil
	)

	reset()
	check("the frame below assumes a one-byte unknown id", UNKNOWN_ID < 128)

	local stood = pcall(
		client.receive,
		batchOf(
			changeBytes(Replicated, 1, { n = 1 }, { n = 2 }),
			{ UNKNOWN_ID },
			changeBytes(Ledger, 7, { n = 1, m = 1 }, { n = 2, m = 2 })
		),
		{},
		nil
	)

	check("a batch stopping on an unknown id does not raise", stood)
	equals("the stop is reported once", #reports, 1)
	check("a channel behind the stop is asked for again", askedFor(asked, Ledger))
	check("and so is every other this client holds", askedFor(asked, Replicated))
	check("and what it held there is given up", store.of(nil, Ledger, 7) == nil)

	--[[ The patch the server writes next, against what it believes the client holds: refused, not
	     folded into the value from before the stop. ]]
	reset()
	client.receive(batchOf(changeBytes(Ledger, 7, { n = 2, m = 2 }, { n = 3, m = 2 })), {}, nil)

	equals("the next patch is refused", #reports, 1)
	check("rather than folded into a stale value", heard[7] == nil or heard[7].m ~= 1 or heard[7].n ~= 3)

	--[[ The control: a batch whose last packet runs off the end has nothing behind it, and costs
	     only its own channel. ]]
	reset()
	table.clear(asked)

	local cut = changeBytes(Ledger, 8, nil, { n = 1, m = 1 })
	table.remove(cut)
	client.receive(batchOf(cut), {}, nil)

	equals("a truncated last packet is reported once", #reports, 1)
	equals("and costs only its own channel", #asked, 1)
	check("which is that one", askedFor(asked, Ledger))

	Ledger.handler = handler
end

-- ---------------------------------------------------------------------------------------------
-- One valid packet, so the rig is proved to be capable of delivering anything at all
-- ---------------------------------------------------------------------------------------------

suite.passing()

do
	reset()
	at += 1000
	budget.forget(mallory)

	Batch.writePacket(Fixed, { a = 7, b = 9 })

	local survived = feed()

	check("a well-formed packet arrives", survived and delivered == 1)
	equals("with nothing reported", #reports, 0)
end

-- ---------------------------------------------------------------------------------------------
-- A raise between the guards loses its own packet and nothing behind it
-- ---------------------------------------------------------------------------------------------

do
	reset()
	suite.failing()

	--[[
		`call` runs the policy and the handler under `xpcall`, and `dispatch` runs the whole walk
		under one `pcall`. Between those two layers sits code that is under neither — the call-id
		record, the context, the reply — and a raise there used to reach the outer guard, which
		protects the list and not the entries behind the one that raised: the rest of the batch was
		dropped, with a report naming no channel and no player (M4 report, finding 32). G5 is per
		packet in the read phase, and this section says it is per packet here too.

		The fault is injected where the report injected it, into `queries.enter`, because nothing in
		the tree raises there today: the guard is for the raise nobody has thought of yet.
	]]
	local sabotaged = setmetatable({
		enter = function()
			error("injected: a raise between the two guards")
		end,
	}, { __index = queries })

	local endpoint = Inbound.new({
		resolve = Namespace.channelById,
		admit = function(): string?
			return nil
		end,
		isServer = true,
		queries = sabotaged :: any,
	})

	Batch.writePacket(Fixed, { a = 1, b = 2 })
	Batch.writeRequest(Asked, 7, { n = 1 })
	Batch.writePacket(Fixed, { a = 3, b = 4 })

	local packed, carried = takeAsWire()
	local survived = pcall(endpoint.receive, packed, carried, mallory)

	check("the raise does not escape the batch", survived)
	equals("the packet behind it still arrives", delivered, 2)
	equals("and the raise is one report", #reports, 1)
	equals("at handler", first().stage, "handler")
	check("naming the channel it happened on", first().channel == Asked.qualified)
	check("and saying what raised", string.find(first().reason, "injected", 1, true) ~= nil)
	equals("measuring the packet it cost", first().bytes > 0, true)

	suite.passing()
end

-- ---------------------------------------------------------------------------------------------

for _, channel in declared.channels do
	channel.handler = nil
end

Namespace.reset()
Observer.reset()
Config.reset()

suite.finish()

return true
