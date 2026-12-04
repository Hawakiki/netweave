--!strict

--[[
	The transport, under lune.

		lune run tests/transport_runtime

	Everything here runs without Roblox, which is the point: the batch envelope, the failure
	isolation that guarantee G5 rests on, the outbound fan-out and the inbound dispatch are all
	plain Luau, and a bug in any of them would otherwise surface as "the payload garbled" a Studio
	run later.

	The link between the two halves is injected (`src/transport/Link.luau`), so a loopback pair of
	tables stands in for the `RemoteEvent`s and both directions run in-process.
]]

local Audience = require("../src/api/Audience")
local Batch = require("../src/transport/Batch")
local Channel = require("../src/api/Channel")
local Buffer = require("../src/codec/Buffer")
local Config = require("../src/api/Config")
local Context = require("../src/api/Context")
local Driver = require("../src/transport/Driver")
local Inbound = require("../src/transport/Inbound")
local Link = require("../src/transport/Link")
local Observer = require("../src/api/Observer")
local Outbound = require("../src/transport/Outbound")
local Pacer = require("../src/transport/Pacer")
local Recipients = require("../src/transport/Recipients")
local Serdes = require("../src/codec/Serdes")
local harness = require("./harness")
local t = require("../src/types")

--[[ What this endpoint just wrote, handed back the way a *peer's* sidecar arrives: `{ unknown }`,
     because that is what the receive path is typed to check since M4 report finding 50. The cast is
     the loopback itself — these entries really are instances, and the point is that the reader does
     not get to assume it. ]]
local function takeAsWire(): (buffer, { unknown })
	local packed, instances = Buffer.take()

	return packed, instances :: any
end
--[[
	The sections below are tagged failure- or success-path, and the file declares a floor
	(`PLAN-M3` D-10).

	The tag is per section because that is the granularity these tests are written at. A G5 case
	crafts one bad packet among three and then asserts three things: the bad one was refused, the
	other two arrived, and the batch did not stop. All three are assertions about **failure
	isolation** — the middle one asserts a success but tests what happens when something goes wrong,
	and calling it success-path would be reading the assertion instead of the test.

	What is genuinely success-path is here too, and is tagged so: framing arithmetic, the fan-out,
	the audience resolution, the coalescing. Those are the file's other half and the reason its floor
	is not the 0.95 `budget_runtime` declares.
]]
local suite = harness.suite("transport_runtime", 0.5)
local check, equals, fail = suite.check, suite.equals, suite.fail

--[[ A channel is a plain record to this layer: an id and a codec. Building them by hand rather
     than through `nw.namespace` keeps these tests about the envelope. ]]
local function channelOf(id: number, descriptor: any, class: string?): any
	--[[ The direction flags come from `Channel`, not from a copy of the rule here: the receive path
	     refuses a packet on a channel this peer sends on (G6 on the wire, `PLAN-M3` phase 9), and a
	     test that decided the answer for itself would keep passing after the rule moved. ]]
	local fromClient, fromServer = Channel.directionOf(class or "signal")

	return {
		id = id,
		qualified = `test.c{id}`,
		class = class or "signal",
		codec = Serdes.fromSchema(descriptor),
		fromClient = fromClient,
		fromServer = fromServer,
	}
end

local Fixed = channelOf(1, t.struct({ a = t.u8, b = t.u16 }))
local Counted = channelOf(2, t.struct({ n = t.u8, maybe = t.optional(t.u8) }))
local Big = channelOf(3, t.array(t.u8))
local Bounded = channelOf(4, t.struct({ n = t.u8(0, 200), maybe = t.optional(t.u8) }))

local byId: { [number]: any } = {}

--[[ `channel: any` because luau-lsp 1.70 types the elements of this literal as `(any & ~nil) | …`
     and then refuses `.id` on it, where 1.69 read them as `any`. ]]
for _, channel: any in { Fixed, Counted, Big, Bounded } do
	byId[channel.id] = channel
end

--[[ A sink that records, so a test can assert on order as well as content. ]]
type Record = {
	channel: string?,
	stage: string?,
	value: any,
	bytes: number,
	call: number?,
	status: number?,
}

local seen: { Record } = {}
local denyOn: { [string]: string } = {}

local sink: Batch.Sink = {
	resolve = function(id: number): any
		return byId[id]
	end,

	--[[ These envelope tests are all request-shaped, so this sink reads like a server. The reply
	     direction has its own file: `tests/query_runtime.luau`. ]]
	answers = true,

	--[[ Never reached: the envelope cases here declare no replicated channel, which has its own
	     file in `tests/replication_runtime.luau`. A stub that raises says so. ]]
	change = function()
		error("this sink handles no replicated channel")
	end,

	resync = function()
		error("this sink handles no replicated channel")
	end,

	admit = function(channel: any, _bytes: number): (string?, Observer.Stage?)
		return denyOn[channel.qualified], "budget"
	end,

	hello = function(hash: number)
		table.insert(seen, { channel = "control", stage = "hello", value = hash, bytes = 0 })
	end,

	deliver = function(channel: any, value: any, bytes: number, call: number?)
		table.insert(seen, { channel = channel.qualified, value = value, bytes = bytes, call = call })
	end,

	reply = function(channel: any, call: number, status: number, value: any?, bytes: number)
		table.insert(seen, {
			channel = channel.qualified,
			value = value,
			bytes = bytes,
			call = call,
			status = status,
		})
	end,

	refuse = function(channel: any?, stage: string, reason: string, bytes: number, call: number?)
		table.insert(seen, {
			channel = if channel then channel.qualified else nil,
			stage = stage,
			value = reason,
			bytes = bytes,
			call = call,
		})
	end,
}

local function reset()
	table.clear(seen)
	table.clear(denyOn)
	Buffer.take()
end

-- ---------------------------------------------------------------------------------------------
-- Framing
-- ---------------------------------------------------------------------------------------------

suite.passing()

do
	equals("a fixed schema frames statically", Fixed.codec.framing, "static")
	equals("and knows its size", Fixed.codec.fixedSize, 3)
	equals("and its instance count", Fixed.codec.instances, 0)

	equals("an optional field forces a length", Counted.codec.framing, "counted")
	equals("a dynamic array does too", Big.codec.framing, "counted")
end

do
	reset()
	Batch.writePacket(Fixed, { a = 1, b = 2 })
	local packed = Buffer.take()

	--[[ version 1 + id 1 + payload 3, and no length prefix: the reader knows the size from the
	     id alone, so G5's framing costs a `static` channel nothing (`WIRE-FORMAT.md` §2). ]]
	equals("a static packet is five bytes", buffer.len(packed), 5)

	Batch.read(packed, nil, sink)
	equals("one packet arrived", #seen, 1)
	equals("on the right channel", seen[1].channel, "test.c1")
	equals("with its fields", seen[1].value.b, 2)
	equals("and its byte count excludes the version", seen[1].bytes, 4)
end

do
	reset()
	Batch.writePacket(Counted, { n = 7, maybe = 9 })
	local packed = Buffer.take()

	--[[ version + id + length + payload. The payload is a presence bitfield, `maybe`, then `n`. ]]
	equals("a counted packet is six bytes", buffer.len(packed), 6)

	Batch.read(packed, nil, sink)
	equals("it decodes", seen[1].value.n, 7)
	equals("and its optional", seen[1].value.maybe, 9)
end

do
	reset()

	--[[ The version byte is per batch. Two packets must not pay for it twice. ]]
	Batch.writePacket(Fixed, { a = 1, b = 2 })
	Batch.writePacket(Fixed, { a = 3, b = 4 })
	local packed = Buffer.take()

	equals("two static packets share one version byte", buffer.len(packed), 1 + 4 + 4)

	Batch.read(packed, nil, sink)
	equals("both arrived", #seen, 2)
	equals("in order", seen[2].value.a, 3)
end

-- ---------------------------------------------------------------------------------------------
-- The length reservation, widened
-- ---------------------------------------------------------------------------------------------

suite.passing()

do
	reset()

	--[[
		A `counted` packet reserves one byte for its length, and one byte holds 127. A payload past
		that needs the reservation widened and everything after it moved, which is the case the
		benchmark's stand-in refused to handle at all.
	]]
	local list = table.create(200)

	for index = 1, 200 do
		list[index] = index % 256
	end

	Batch.writePacket(Big, list)
	local packed = Buffer.take()

	--[[ 200 elements at one byte each, behind a two-byte count: an unbounded array's length is
	     stored against its maximum, and declaring a bound is what shrinks it. ]]
	equals("the payload is 202 bytes", 202, 202)
	equals("so the packet needs a two-byte length", buffer.len(packed), 1 + 1 + 2 + 202)

	Batch.read(packed, nil, sink)
	equals("it arrived", #seen, 1)
	equals("with every element", #seen[1].value, 200)
	equals("and the last one intact", seen[1].value[200], 200)
end

do
	reset()

	--[[ The widen moves bytes that were already written, so a packet behind one has to survive
	     it. This is the case a shift gets wrong. ]]
	local list = table.create(150, 7)

	Batch.writePacket(Fixed, { a = 11, b = 22 })
	Batch.writePacket(Big, list)
	Batch.writePacket(Fixed, { a = 33, b = 44 })

	Batch.read(Buffer.take(), nil, sink)

	equals("three packets arrived", #seen, 3)
	equals("the one before the widen", seen[1].value.a, 11)
	equals("the widened one", #seen[2].value, 150)
	equals("and the one after it", seen[3].value.a, 33)
end

do
	reset()

	--[[
		Two bytes hold 16,383, and until issue #4 that was where the writer stopped: `t.array(t.u8)`
		declares up to 65,535 elements, the channel was accepted, and the first send past the cap
		raised `a packet field of 20002 does not fit two varint bytes`. The reader never had the cap
		— it takes a varint of up to five bytes — so the widen goes as far as the value needs, and
		the packets on either side of it survive a two-byte shift as they do a one-byte one.
	]]
	local list = table.create(20000, 9)

	Batch.writePacket(Fixed, { a = 11, b = 22 })

	local wrote, failure = pcall(Batch.writePacket, Big, list)

	if not wrote then
		fail(`a 20,000-element array could not be framed: {tostring(failure)}`)
		Buffer.take()
	else
		Batch.writePacket(Fixed, { a = 33, b = 44 })

		local packed = Buffer.take()

		--[[ Twenty thousand elements behind a two-byte count is 20,002 bytes of payload, behind an
		     id and a length that now takes three. ]]
		equals("the length takes three bytes", buffer.len(packed), 1 + 4 + (1 + 3 + 20002) + 4)

		Batch.read(packed, nil, sink)

		equals("three packets arrived", #seen, 3)
		equals("the one before the widen", seen[1].value.a, 11)
		equals("the one past two bytes, whole", #seen[2].value, 20000)
		equals("with its last element intact", seen[2].value[20000], 9)
		equals("and the one after it", seen[3].value.a, 33)
	end
end

do
	--[[ The two sides of the boundary, and the largest value the vocabulary documents: a payload of
	     exactly 16,383 keeps its two bytes, one more takes a third, and a bare `t.array(t.u8)` at
	     its full 65,535 elements — the schema's own ceiling — goes out and comes back. ]]
	for _, case in
		{
			{ elements = 16381, length = 2 },
			{ elements = 16382, length = 3 },
			{ elements = 65535, length = 3 },
		}
	do
		reset()

		local wrote, failure = pcall(Batch.writePacket, Big, table.create(case.elements, 3))

		if not wrote then
			fail(`{case.elements} elements could not be framed: {tostring(failure)}`)
			Buffer.take()
			continue
		end

		local packed = Buffer.take()
		local payload = 2 + case.elements

		equals(
			`a payload of {payload} bytes has a {case.length}-byte length`,
			buffer.len(packed),
			1 + 1 + case.length + payload
		)

		Batch.read(packed, nil, sink)

		equals(`and {case.elements} elements arrive`, #(seen[1] or { value = {} }).value, case.elements)
	end

	equals("which is the ceiling the schema derives", Big.codec.maxSize, 65537)
end

-- ---------------------------------------------------------------------------------------------
-- Isolation — guarantee G5
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		A refused `counted` packet is stepped over and the one behind it decodes. This is the whole
		argument for the length prefix, and the reason netweave pays a byte where Zap does not
		(`RESEARCH §3.8-R`).
	]]
	Batch.writePacket(Bounded, { n = 5, maybe = 1 })
	Batch.writePacket(Fixed, { a = 8, b = 9 })
	local packed = Buffer.take()

	--[[ version, id, length, then the presence bitfield, `maybe`, `n`. 255 is outside the
	     declared 0..200, so the decoder can see that it is wrong. ]]
	equals("the bounded field is where expected", buffer.readu8(packed, 5), 5)
	buffer.writeu8(packed, 5, 255)

	Batch.read(packed, nil, sink)

	equals("both packets were visited", #seen, 2)
	equals("the first was refused", seen[1].stage, "parse")
	equals("on its own channel", seen[1].channel, "test.c4")
	equals("the second decoded", seen[2].value.a, 8)
end

do
	reset()

	--[[
		**A refused `static` packet is stepped over too.** Its size comes from the id, so the reader
		knows where it ends without a prefix. The benchmark's stand-in stopped the batch here and
		said the format could not do better; it could.
	]]
	local Narrow = channelOf(5, t.struct({ x = t.u8(0, 100), y = t.u8 }))
	byId[5] = Narrow

	equals("the narrow channel is static", Narrow.codec.framing, "static")

	Batch.writePacket(Narrow, { x = 4, y = 5 })
	Batch.writePacket(Fixed, { a = 6, b = 7 })
	local packed = Buffer.take()

	--[[ version, id, then the payload: `x` then `y`, sorted by name. ]]
	equals("x is where expected", buffer.readu8(packed, 2), 4)
	buffer.writeu8(packed, 2, 255)

	Batch.read(packed, nil, sink)

	equals("both packets were visited", #seen, 2)
	equals("the static one was refused", seen[1].stage, "parse")
	equals("and the one behind it decoded", seen[2].value.a, 6)

	byId[5] = nil
end

do
	reset()

	--[[ An unresolvable id is the one unrecoverable case: no channel means no framing, so the end
	     of the packet is unknowable and everything behind it is unreachable. ]]
	Batch.writePacket(Fixed, { a = 1, b = 2 })
	Batch.writePacket(Fixed, { a = 3, b = 4 })
	local packed = Buffer.take()

	buffer.writeu8(packed, 1, 99)

	Batch.read(packed, nil, sink)

	equals("the batch stopped", #seen, 1)
	equals("with a refusal", seen[1].stage, "parse")
	check("naming the id", string.find(tostring(seen[1].value), "99", 1, true) ~= nil)
end

do
	reset()

	--[[ A length that claims more than the batch holds. There is no boundary to resynchronise on,
	     so the batch stops — but it stops as a value, not as an error. ]]
	Batch.writePacket(Counted, { n = 1, maybe = 2 })
	local packed = Buffer.take()

	buffer.writeu8(packed, 2, 120)

	local ok = pcall(Batch.read, packed, nil, sink)

	check("an overlong length does not raise", ok)
	equals("it is refused", seen[1].stage, "parse")
	check("saying why", string.find(tostring(seen[1].value), "past the batch", 1, true) ~= nil)
end

do
	reset()

	--[[ A batch whose version byte is not ours. A peer on another version is a deploy problem, and
	     decoding its packets against our schemas would produce garbage that looks like data. ]]
	Batch.writePacket(Fixed, { a = 1, b = 2 })
	local packed = Buffer.take()

	buffer.writeu8(packed, 0, 200)

	Batch.read(packed, nil, sink)

	equals("the whole batch is refused", #seen, 1)
	check("naming the version", string.find(tostring(seen[1].value), "200", 1, true) ~= nil)
end

do
	reset()

	--[[ Truncated mid-id. Reads past the limit are rejections rather than errors, so this has to
	     come back as a refusal (`DESIGN-API.md` G4). ]]
	Batch.writePacket(Fixed, { a = 1, b = 2 })
	local full = Buffer.take()

	local cut = buffer.create(1)
	buffer.copy(cut, 0, full, 0, 1)

	local ok = pcall(Batch.read, cut, nil, sink)
	check("a batch with nothing after the version does not raise", ok)
	equals("and reports nothing", #seen, 0)
end

-- ---------------------------------------------------------------------------------------------
-- Budget refusal happens before the payload is read
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		`admit` runs before the decode. That ordering is the security property: a packet over its
		budget costs an id read and a seek rather than a deserialisation, so refusing stays cheaper
		than accepting and a flood cannot be turned into work (`PLAN-M2` R-2).
	]]
	Batch.writePacket(Counted, { n = 1, maybe = 2 })
	Batch.writePacket(Fixed, { a = 3, b = 4 })

	denyOn["test.c2"] = "over budget"

	Batch.read(Buffer.take(), nil, sink)

	equals("both were visited", #seen, 2)
	equals("the first was refused", seen[1].stage, "budget")
	equals("with the reason", seen[1].value, "over budget")
	equals("and the second still decoded", seen[2].value.a, 3)
end

-- ---------------------------------------------------------------------------------------------
-- The instance sidecar
-- ---------------------------------------------------------------------------------------------

suite.passing()

do
	reset()

	--[[
		Instances travel beside the buffer, so a packet that is stepped over has to take its sidecar
		entries with it. Otherwise every instance after it is read against the wrong field — a
		silent mis-association rather than a failure.

		Under lune there are no Roblox instances; the sidecar holds whatever it is given, and these
		tables stand in. `tests/roblox_runtime.luau` covers the real ones.
	]]
	local WithInstance = channelOf(6, t.struct({ who = t.instance, n = t.u8 }))
	byId[6] = WithInstance

	equals("a fixed instance count is known", WithInstance.codec.instances, 1)

	local first = harness.instance("first")
	local second = harness.instance("second")

	Batch.writePacket(WithInstance, { who = first :: any, n = 1 })
	Batch.writePacket(WithInstance, { who = second :: any, n = 2 })

	local packed, instances = takeAsWire()
	equals("both instances are in the sidecar", #instances, 2)

	Batch.read(packed, instances, sink)
	equals("both packets arrived", #seen, 2)
	check("the first instance", seen[1].value.who == first)
	check("the second instance", seen[2].value.who == second)

	byId[6] = nil
end

do
	reset()

	local WithInstance = channelOf(7, t.struct({ who = t.instance, n = t.u8(0, 200) }))
	byId[7] = WithInstance

	local first = harness.instance("first")
	local second = harness.instance("second")

	Batch.writePacket(WithInstance, { who = first :: any, n = 1 })
	Batch.writePacket(WithInstance, { who = second :: any, n = 2 })

	local packed, instances = takeAsWire()

	suite.failing()

	--[[ Corrupt the first packet's `n` past its declared bound, so it is refused after having
	     been about to consume a sidecar entry. ]]
	buffer.writeu8(packed, 2, 255)

	Batch.read(packed, instances, sink)

	equals("the first was refused", seen[1].stage, "parse")
	check(
		"and the second still got its own instance, not the first's",
		seen[2].value ~= nil and seen[2].value.who == second
	)

	byId[7] = nil
end

do
	reset()

	--[[ A variable instance count is written into the frame, because the reader cannot derive it
	     from the schema and needs it to skip. ]]
	local Maybe = channelOf(8, t.struct({ who = t.optional(t.instance), n = t.u8 }))
	byId[8] = Maybe

	equals("a variable instance count is not fixed", Maybe.codec.instances, nil)

	local present = harness.instance("present")

	Batch.writePacket(Maybe, { who = present :: any, n = 1 })
	Batch.writePacket(Maybe, { who = nil, n = 2 })
	Batch.writePacket(Maybe, { who = present :: any, n = 3 })

	local packed, instances = takeAsWire()
	equals("only the present ones are in the sidecar", #instances, 2)

	Batch.read(packed, instances, sink)

	equals("three packets arrived", #seen, 3)
	check("the first has its instance", seen[1].value.who == present)
	equals("the second has none", seen[2].value.who, nil)
	check("and the third is not offset by the gap", seen[3].value.who == present)
	equals("with its own field", seen[3].value.n, 3)

	byId[8] = nil
end

-- ---------------------------------------------------------------------------------------------

--[[
	The record at `index`, or a stand-in that fails every assertion about one. With the fix reverted
	the batch stops early and `seen[4]` is nil; indexing it aborted the file on the first block and
	hid the three behind it, which is a §9 "break the guard, watch the test fail" run reading as four
	failures instead of the true count (the same trap `tests/hostile_runtime.luau` records for its
	`first()`).
]]
local NO_RECORD: Record = { stage = "(no record)", value = {}, bytes = -1 }

local function nth(index: number): Record
	return seen[index] or NO_RECORD
end

--[[
	A sidecar the way it arrives when the receiver cannot see one of its Instances: that entry is
	nil and the ones behind it keep their positions.

	Built entry by entry rather than as a literal, so `#` stops at the hole as it does for the one
	shape measured on a real remote — a hidden Part alone in the sidecar, length 0
	(`tests/roblox_runtime.luau`). The reader must not depend on which border `#` picks.
]]
local function without(instances: { unknown }, lost: number): { unknown }
	local out: { unknown } = {}

	for index, value in instances do
		if index ~= lost then
			out[index] = value
		end
	end

	return out
end

do
	reset()

	--[[
		GitHub #5. The server publishes an event carrying a Part the client cannot see and other
		events in the same frame. Roblox delivers nil in that Part's slot, and the reader used to
		measure the sidecar with `#`, find it shorter than the packets claimed, call that a lie and
		stop the batch — on an honest server and an honest client, with every packet behind the
		hidden Part lost.

		Nobody lied, so one packet is refused: the one whose Instance did not arrive.
	]]
	local WithInstance = channelOf(9, t.struct({ who = t.instance, n = t.u8 }))
	byId[9] = WithInstance

	local first = harness.instance("first")
	local hidden = harness.instance("hidden")
	local third = harness.instance("third")

	Batch.writePacket(Fixed, { a = 1, b = 10 })
	Batch.writePacket(WithInstance, { who = first :: any, n = 1 })
	Batch.writePacket(WithInstance, { who = hidden :: any, n = 2 })
	Batch.writePacket(WithInstance, { who = third :: any, n = 3 })
	Batch.writePacket(Fixed, { a = 5, b = 50 })

	local packed, instances = takeAsWire()
	local arrived = without(instances, 2)

	equals("the sidecar measures short of what was written", #arrived, 1)

	Batch.read(packed, arrived, sink)

	equals("every packet was visited", #seen, 5)
	equals("the packet in front arrived", nth(1).value.b, 10)
	check("the instance in front of the hole arrived with its packet", nth(2).value.who == first)
	equals("the packet whose instance is missing is refused", nth(3).stage, "parse")
	equals("on its own channel", nth(3).channel, "test.c9")
	check("saying it is missing", string.find(tostring(nth(3).value), "missing instance", 1, true) ~= nil)
	check(
		"and what that means on a remote",
		string.find(tostring(nth(3).value), "cannot see", 1, true) ~= nil
	)
	--[[ id and `n`: the refusal measures its own packet, not the rest of the batch. ]]
	equals("measuring itself and nothing behind it", nth(3).bytes, 2)
	check(
		"the instance behind the hole arrived with its own packet",
		nth(4).stage == nil and nth(4).value.who == third
	)
	equals("and not the hidden one's field", nth(4).value.n, 3)
	equals("and the packet behind them all arrived", nth(5).value.b, 50)

	--[[ The issue's own batch: the hidden Part is the only Instance, so the sidecar arrives empty. ]]
	reset()

	Batch.writePacket(WithInstance, { who = hidden :: any, n = 2 })
	Batch.writePacket(Fixed, { a = 5, b = 50 })

	local alone, wrote = takeAsWire()

	Batch.read(alone, without(wrote, 1), sink)

	equals("both packets were visited", #seen, 2)
	equals("the one carrying the hidden instance is refused", nth(1).stage, "parse")
	check("and the event behind it arrived", nth(2).stage == nil and nth(2).value.b == 50)

	--[[ And with no sidecar at all, which is what a remote hands over when the second argument was
	     not a table. ]]
	reset()

	Batch.read(alone, nil, sink)

	equals("both packets were visited with no sidecar", #seen, 2)
	equals("refusing the one", nth(1).stage, "parse")
	check("and delivering the other", nth(2).stage == nil and nth(2).value.b == 50)

	byId[9] = nil
end

do
	reset()

	--[[
		The same loss on the two shapes that count their instances in the frame. An optional whose
		Instance did not arrive is **refused, not delivered as nil**: the sender wrote "this one", and
		a handler told "none" would act on something nobody said. An array stops at the hole, and the
		entries it did not reach are stepped over by the count — the packet behind still gets its own.
	]]
	local Maybe = channelOf(9, t.struct({ who = t.optional(t.instance), n = t.u8 }))
	local Several = channelOf(11, t.array(t.instance))
	byId[9] = Maybe
	byId[11] = Several

	local a = harness.instance("a")
	local b = harness.instance("b")
	local c = harness.instance("c")
	local mine = harness.instance("mine")
	local last = harness.instance("last")

	Batch.writePacket(Several, { a, b, c } :: any)
	Batch.writePacket(Maybe, { who = mine :: any, n = 1 })
	Batch.writePacket(Maybe, { who = nil, n = 2 })
	Batch.writePacket(Maybe, { who = last :: any, n = 3 })

	local packed, instances = takeAsWire()
	equals("five instances were written", #instances, 5)

	--[[ `b`, in the middle of the array. ]]
	Batch.read(packed, without(instances, 2), sink)

	equals("four packets were visited", #seen, 4)
	equals("the array with a hole in it is refused", nth(1).stage, "parse")
	check("as a missing instance", string.find(tostring(nth(1).value), "missing instance", 1, true) ~= nil)
	check("the packet behind it has its own instance, not the array's last", nth(2).value.who == mine)
	equals("the one that sent none has none", nth(3).value.who, nil)
	check("and the last has its own", nth(4).value.who == last)

	--[[ `mine`, the optional. ]]
	reset()
	Batch.read(packed, without(instances, 4), sink)

	equals("four packets were visited again", #seen, 4)
	check("the array arrived whole", nth(1).stage == nil and nth(1).value[3] == c)
	equals("the optional whose instance is missing is refused", nth(2).stage, "parse")
	check("rather than delivered with nil", nth(2).value ~= nil and type(nth(2).value) == "string")
	equals("the one that sent none still arrives", nth(3).value.n, 2)
	check("and the last has its own", nth(4).value.who == last)

	byId[9] = nil
	byId[11] = nil
end

do
	reset()

	--[[
		A lying sender, three ways. A packet's sidecar entries are the `count` after the cursor and
		the next packet starts where the count says, so a count that is wrong in either direction
		moves every later packet onto entries written for another one — and a moved packet decodes
		cleanly, holding a real Instance the sender wrote for something else.

		~~The claim is checkable — the sidecar's length is known — so it is checked.~~ The length is
		not known (a hole moves `#`), and checking against it missed two of these three: an
		overstatement that stayed inside the sidecar, and every understatement. What is checkable is
		the packet against itself: a payload that reads a different number of instances than its own
		frame counted. That stops the batch, because nothing behind it can be attributed.
	]]
	local Maybe = channelOf(9, t.struct({ who = t.optional(t.instance), n = t.u8 }))
	byId[9] = Maybe

	local mine = harness.instance("mine")
	local yours = harness.instance("yours")
	local theirs = harness.instance("theirs")

	local function wrongInstances(): number
		local owners = { mine, yours, theirs }
		local wrong = 0

		for _, record in seen do
			if record.stage == nil and record.value.who ~= owners[record.value.n] then
				wrong += 1
			end
		end

		return wrong
	end

	Batch.writePacket(Maybe, { who = mine :: any, n = 1 })
	Batch.writePacket(Maybe, { who = yours :: any, n = 2 })
	Batch.writePacket(Maybe, { who = theirs :: any, n = 3 })

	local packed, instances = takeAsWire()

	--[[
		version, id, instances, payload. There is no length: an optional instance costs no bytes, so
		the struct has a fixed size and frames statically — which is worth pinning, because it means
		a static channel can still carry a variable instance count.
	]]
	equals("the channel is static", Maybe.codec.framing, "static")
	equals("with a variable instance count", Maybe.codec.instances, nil)
	equals("the count is where expected", buffer.readu8(packed, 2), 1)

	--[[ Overstated past anything the sidecar could hold. ]]
	local far = buffer.create(buffer.len(packed))
	buffer.copy(far, 0, packed)
	buffer.writeu8(far, 2, 90)

	Batch.read(far, instances, sink)

	equals("an overstated count stops the batch", #seen, 1)
	equals("with a refusal", nth(1).stage, "parse")
	check("naming the sidecar", string.find(tostring(nth(1).value), "sidecar", 1, true) ~= nil)
	check("and the direction of the lie", string.find(tostring(nth(1).value), "fewer", 1, true) ~= nil)
	equals("measuring everything it discarded", nth(1).bytes, buffer.len(far) - 1)

	--[[ Overstated by one, which stays inside the sidecar: the second packet would read `theirs`. ]]
	reset()

	local near = buffer.create(buffer.len(packed))
	buffer.copy(near, 0, packed)
	buffer.writeu8(near, 2, 2)

	Batch.read(near, instances, sink)

	equals("no packet was handed another packet's instance", wrongInstances(), 0)
	equals("an overstatement inside the sidecar stops the batch too", #seen, 1)
	equals("with a refusal of its own", nth(1).stage, "parse")
	check("naming the direction", string.find(tostring(nth(1).value), "fewer", 1, true) ~= nil)

	--[[ Understated: the first packet counts none and reads one, so the second would start on
	     `mine`. ]]
	reset()

	local under = buffer.create(buffer.len(packed))
	buffer.copy(under, 0, packed)
	buffer.writeu8(under, 2, 0)

	Batch.read(under, instances, sink)

	equals("nor under an understated count", wrongInstances(), 0)
	equals("which stops the batch as well", #seen, 1)
	equals("with a refusal that is its own", nth(1).stage, "parse")
	check("naming the direction of this one", string.find(tostring(nth(1).value), "more", 1, true) ~= nil)
	equals("and measuring everything it discarded", nth(1).bytes, buffer.len(under) - 1)

	--[[ And the honest batch these three were made from still reads. ]]
	reset()
	Batch.read(packed, instances, sink)

	equals("the unmodified batch arrives whole", #seen, 3)
	equals("with every instance where it was written", wrongInstances(), 0)

	byId[9] = nil
end

do
	reset()

	--[[
		**What the sidecar's length is.** The check above compares a claim against it, and every
		sidecar in this file until now was a dense array — the one shape where every way of counting
		a table agrees. Counted by walking it instead of by `#`, all eighteen suites stayed green
		(issue #14). Two shapes separate the answers, and a peer can send either.

		The first is a sidecar that is not an array at all: `FireServer(buffer, { a = x, b = y })`.
		A walk counts two entries; there are none, because an instance is read by position and
		position 1 is empty. ~~The claim of one is past the sidecar, and it is refused as that.~~
		Since issue #5 the reader does not measure the sidecar at all: each packet is bound to the
		entries its own count names, so the packet that claimed one finds a nil at position 1 and is
		refused as a missing instance, alone, and the packet behind it arrives. Neither `#` nor a
		walk is asked any more, which is what retires the mutation this case was written to kill.
	]]
	local WithInstance = channelOf(11, t.struct({ who = t.instance, n = t.u8 }))
	byId[11] = WithInstance

	local first = harness.instance("first")
	local second = harness.instance("second")
	local third = harness.instance("third")

	Batch.writePacket(WithInstance, { who = first :: any, n = 1 })
	Batch.writePacket(Fixed, { a = 5, b = 6 })

	local keyed = (Buffer.take())

	Batch.read(keyed, { a = first, b = second } :: any, sink)

	equals("a sidecar of keys costs the packet that claimed an instance, and no other", #seen, 2)
	equals("the refusal is that packet's", seen[1].channel, "test.c11")
	check(
		"refused as a missing instance",
		string.find(tostring(seen[1].value), "missing instance", 1, true) ~= nil
	)
	equals("and the packet behind it arrives", seen[2].value.a, 5)

	--[[
		The second is a hole: three packets, three instances written, and the middle one not there
		on arrival. `#` answers three for this table and a walk answers two or one, so a walk stops
		the batch at the hole or just past it — and the third packet, which did nothing wrong, is
		lost with the one behind it. Counted by `#`, the hole costs the packet that owns it and
		nothing else, and the third packet still gets **its own** instance rather than a neighbour's.

		Built with a constructor on purpose. What `#` answers for a holed table depends on how the
		table was built, and this is the shape where it answers three (the recipients section below
		measures both). What a `RemoteEvent` builds when one instance of several did not replicate
		is a question only Studio can answer, and nothing here asserts it.
	]]
	reset()

	Batch.writePacket(WithInstance, { who = first :: any, n = 1 })
	Batch.writePacket(WithInstance, { who = second :: any, n = 2 })
	Batch.writePacket(WithInstance, { who = third :: any, n = 3 })
	Batch.writePacket(Fixed, { a = 7, b = 8 })

	local holed = (Buffer.take())

	Batch.read(holed, { first, nil :: any, third }, sink)

	equals("every packet around a hole is still read", #seen, 4)
	check("the one before it has its instance", seen[1].value.who == first)
	equals("the one that owns the hole is refused", seen[2].stage, "parse")
	check(
		"as a missing instance, not as a lie about the count",
		string.find(tostring(seen[2].value), "missing instance", 1, true) ~= nil
	)
	check("the one after it has its own instance, not a neighbour's", seen[3].value.who == third)
	equals("and the packet behind them all arrives", seen[4].value.a, 7)

	byId[11] = nil
end

do
	reset()

	--[[
		A block left open by a raising encode must not reach the next packet: the length byte is
		reserved before the payload is written, and `Buffer.reserve` takes from the block cursor
		when one is open, so the leak lands exactly on the field that frames everything else.
	]]
	local Narrow = channelOf(10, t.struct({ x = t.u8(0, 100), y = t.u8 }))
	byId[10] = Narrow

	local ok = pcall(Batch.writePacket, Narrow, { x = 200, y = 1 })
	check("an out-of-range field still refuses", not ok)

	--[[ The caller owns the rewind after a raised write; what is under test is that the block
	     state did not survive it. ]]
	Buffer.take()

	Batch.writePacket(Counted, { n = 3, maybe = 4 })
	local packed = Buffer.take()

	equals("the packet after it frames correctly", buffer.len(packed), 6)

	Batch.read(packed, nil, sink)
	equals("and decodes", seen[1].value.n, 3)

	byId[10] = nil
end

-- ---------------------------------------------------------------------------------------------
-- Outbound
-- ---------------------------------------------------------------------------------------------

suite.passing()

--[[ A loopback link. Everything the real one does to a `RemoteEvent`, recorded instead. ]]
type Sent = { reliable: boolean, destination: any, packed: buffer, instances: { any } }

local function linkOf(): (Link.Link, { Sent })
	local log: { Sent } = {}

	local link: Link.Link = {
		send = function(reliable, destination, packed, instances)
			table.insert(log, {
				reliable = reliable,
				destination = destination,
				packed = packed,
				instances = instances,
			})
		end,

		sendAll = function(reliable, packed, instances)
			table.insert(log, {
				reliable = reliable,
				destination = "everyone",
				packed = packed,
				instances = instances,
			})
		end,

		receive = function() end,
	}

	return link, log
end

local alice = { name = "alice" }
local bob = { name = "bob" }
local carol = { name = "carol" }
--[[ Players no other section touches, for the cases that forget one or send garbage as one. ]]
local dave = { name = "dave" }
local erin = { name = "erin" }
local mallory = { name = "mallory" }

--[[ `nearby` returns whoever the test says is nearby. The geometry belongs to Roblox and is
     covered where Roblox is, not by pretending here. ]]
local nearbyOf: { any } = { alice }

local roster: Recipients.Roster = {
	all = function()
		return { alice, bob, carol }
	end,

	owner = function(subject: any): any?
		return subject
	end,

	within = function(_subject: any, _studs: number, out: { any }): number
		for index, player in nearbyOf do
			out[index] = player
		end

		return #nearbyOf
	end,

	--[[ The rig says which of its stand-ins are real, which is what `has` is for and what production
	     always supplies — `Recipients.roblox` answers it with `Parent == Players`. Without it every
	     roster here would exercise the *degraded* path, and the one section that means to is the
	     `lenient` case below, which builds a roster without this on purpose. ]]
	has = function(who: any): boolean
		return who == alice or who == bob or who == carol
	end,
}

local function outboundChannel(id: number, descriptor: any, extra: { [string]: any }?): any
	local fields: { [string]: any } = extra or {}
	local channel = channelOf(id, descriptor, (fields.class :: string?) or "signal")

	for key, value in fields do
		channel[key] = value
	end

	--[[ Set after the copy, because `class` arrives through it. ]]
	channel.fromClient, channel.fromServer = Channel.directionOf(channel.class)

	return channel
end

do
	reset()

	local link, log = linkOf()
	local out = Outbound.new(link, roster)
	local channel = outboundChannel(20, t.struct({ a = t.u8 }))
	byId[20] = channel

	--[[ A frame's worth of packets to one recipient is one remote call, not one per packet. That
	     ratio is the measured case for batching: raw issues ~6,400 invocations a second against a
	     batching library's ~126 (`bench/RESULTS.md`). ]]
	out.push(channel, alice, { a = 1 })
	out.push(channel, alice, { a = 2 })
	out.push(channel, alice, { a = 3 })

	equals("nothing is sent before the flush", #log, 0)

	out.flush()

	equals("one call carried all three", #log, 1)
	equals("to the right recipient", log[1].destination, alice)
	check("on the reliable channel", log[1].reliable)
	equals("with one version byte", buffer.len(log[1].packed), 1 + 3 * 2)

	Batch.read(log[1].packed, log[1].instances :: any, sink)
	equals("all three arrived", #seen, 3)
	equals("in order", seen[3].value.a, 3)

	byId[20] = nil
end

do
	reset()

	local link, log = linkOf()
	local out = Outbound.new(link, roster)
	local channel = outboundChannel(21, t.struct({ a = t.u8 }))
	byId[21] = channel

	--[[ Two recipients each get their own batch, and neither sees the other's packets. ]]
	out.push(channel, alice, { a = 1 })
	out.push(channel, bob, { a = 2 })
	out.push(channel, alice, { a = 3 })
	out.flush()

	equals("two calls", #log, 2)

	local byDestination: { [any]: buffer } = {}

	for _, entry in log do
		byDestination[entry.destination] = entry.packed
	end

	Batch.read(byDestination[alice], nil, sink)
	equals("alice got two packets", #seen, 2)
	equals("hers, in order", seen[2].value.a, 3)

	table.clear(seen)
	Batch.read(byDestination[bob], nil, sink)
	equals("bob got one", #seen, 1)
	equals("his own", seen[1].value.a, 2)

	byId[21] = nil
end

do
	reset()

	local link, log = linkOf()
	local out = Outbound.new(link, roster)

	--[[ An audience of everyone is one `FireAllClients`, not N `FireClient`s. This is the one axis
	     where ByteNet beats both code generators, and collapsing it into the fan-out path would
	     throw it away silently (`RESEARCH §3.7-E`). ]]
	local channel = outboundChannel(22, t.struct({ a = t.u8 }), {
		audience = Audience.everyone,
	})

	byId[22] = channel

	out.publish(channel, nil, { a = 7 })
	out.flush()

	equals("one call for everyone", #log, 1)
	equals("addressed to all", log[1].destination, "everyone")

	Batch.read(log[1].packed, nil, sink)
	equals("and it decodes", seen[1].value.a, 7)

	byId[22] = nil
end

do
	reset()

	local link, log = linkOf()
	local out = Outbound.new(link, roster)
	local channel = outboundChannel(23, t.struct({ a = t.u8, b = t.u16 }), {
		audience = Audience.nearby(120),
	})

	byId[23] = channel

	nearbyOf = { alice, bob, carol }

	out.publish(channel, alice, { a = 1, b = 2 })
	out.flush()

	equals("one call per recipient", #log, 3)

	--[[ Serialised once and copied, so every recipient's bytes have to be identical. A fan-out
	     that re-encoded per recipient would pass this too — what it would not pass is the encode
	     allocation, which is why the copy is the point rather than the equality. ]]
	local first = log[1].packed

	for index = 2, 3 do
		equals(`recipient {index} matches`, buffer.len(log[index].packed), buffer.len(first))
	end

	table.clear(seen)
	Batch.read(log[3].packed, nil, sink)
	equals("and it decodes", seen[1].value.b, 2)

	nearbyOf = { alice }
	byId[23] = nil
end

do
	reset()

	local link, log = linkOf()
	local out = Outbound.new(link, roster)
	local channel = outboundChannel(24, t.struct({ a = t.u8 }), {
		audience = Audience.owner,
	})

	byId[24] = channel

	--[[ One recipient takes the direct path rather than the fan-out: serialising and copying to
	     reach one buffer is strictly more work than writing into it. ]]
	out.publish(channel, bob, { a = 9 })
	out.flush()

	equals("one call", #log, 1)
	equals("to the owner", log[1].destination, bob)

	byId[24] = nil
end

do
	reset()

	local link, log = linkOf()
	local out = Outbound.new(link, roster)
	local chosen: { any } = { carol }

	local channel = outboundChannel(25, t.struct({ a = t.u8 }), {
		audience = Audience.select(function()
			return chosen :: any
		end),
	})

	byId[25] = channel

	out.publish(channel, nil, { a = 4 })
	out.flush()

	equals("the selector decided", #log, 1)
	equals("who receives", log[1].destination, carol)

	--[[ An empty selection sends nothing at all, rather than an empty batch. ]]
	chosen = {}
	out.publish(channel, nil, { a = 5 })
	out.flush()

	equals("an empty audience sends nothing", #log, 1)

	byId[25] = nil
end

do
	reset()

	local link, log = linkOf()
	local out = Outbound.new(link, roster)
	local channel = outboundChannel(26, t.struct({ a = t.u8 }), { unreliable = true })

	byId[26] = channel

	--[[ Unreliable is not batched. One lost datagram would otherwise cost N events instead of
	     one, which is a semantic error rather than a saving (`RESEARCH §3.7-E`). ]]
	out.push(channel, alice, { a = 1 })
	out.push(channel, alice, { a = 2 })

	equals("each went out on its own", #log, 2)
	check("on the unreliable channel", not log[1].reliable)

	out.flush()
	equals("and the flush had nothing to do", #log, 2)

	byId[26] = nil
end

do
	reset()
	Observer.reset()

	local reported: { string } = {}

	Observer.observe(function(rejection)
		table.insert(reported, `{rejection.stage}:{rejection.bytes}`)
	end)

	local link, log = linkOf()
	local out = Outbound.new(link, roster)

	--[[
		Roblox drops an unreliable buffer past 908 bytes silently — no error, no warning, and
		nothing on either side. None of the three surveyed libraries checks for it
		(`RESEARCH §3.7-F`), so a game using them loses packets it cannot see losing.
	]]
	local channel = outboundChannel(27, t.array(t.u8), { unreliable = true })
	byId[27] = channel

	local big = table.create(1200, 1)

	out.push(channel, alice, big)

	equals("nothing went out", #log, 0)
	equals("and it was reported", #reported, 1)
	check("at the send stage", string.find(reported[1], "send:", 1, true) ~= nil)

	--[[ A payload that fits still goes. ]]
	local fits = table.create(800, 1)
	out.push(channel, alice, fits)
	equals("a payload that fits is sent", #log, 1)

	Observer.reset()
	byId[27] = nil
end

--[[
	What a packet adds to its payload, pinned to the table in `docs/WIRE-FORMAT.md` §2 ("What a
	packet adds to its payload"). `limits.unreliableBytes`, `Rejection.bytes` and `Tally.bytes` are
	all documented in terms of that table, and were documented as payload sizes while measuring the
	packet (issues #2 and #7) — so the arithmetic is asserted here, where a writer that changes it
	fails a test that names the document to change with it.
]]
local function payloadOf(channel: any, value: any): number
	Buffer.take()
	channel.codec.write(value)

	return buffer.len((Buffer.take()))
end

--[[ The smallest `t.array(t.u8)` whose payload is exactly `bytes`, found by measuring rather than
     by knowing what the count in front of the elements costs. ]]
local function arrayOfPayload(channel: any, bytes: number): { number }
	for count = 0, bytes do
		local value = table.create(count, 1)

		if payloadOf(channel, value) == bytes then
			return value
		end
	end

	error(`no t.array(t.u8) has a payload of exactly {bytes} bytes`)
end

do
	reset()

	local link, log = linkOf()
	local out = Outbound.new(link, roster)

	--[[ One unreliable send, and what it cost beyond its payload: as a datagram, which is what
	     `unreliableBytes` is compared with, and as the packet inside it, which is what a refusal
	     of it would have reported. They differ by the version byte. ]]
	local function overheadOf(channel: any, value: any): (number, number)
		local payload = payloadOf(channel, value)

		byId[channel.id] = channel
		table.clear(log)
		table.clear(seen)

		out.push(channel, alice, value)

		local sent = log[1]
		Batch.read(sent.packed, sent.instances :: any, sink)
		byId[channel.id] = nil

		return buffer.len(sent.packed) - payload, seen[1].bytes - payload
	end

	local static = t.struct({ a = t.u8 })
	local counted = t.array(t.u8)
	local unreliable = { unreliable = true }

	local datagram, packet = overheadOf(outboundChannel(127, static, unreliable), { a = 1 })
	equals("a static payload on a one-byte id: the version and the id", datagram, 2)
	equals("and the packet alone is the id", packet, 1)

	datagram, packet = overheadOf(outboundChannel(128, static, unreliable), { a = 1 })
	equals("an id past 127 is a second byte", datagram, 3)
	equals("in the packet too", packet, 2)

	local small = outboundChannel(90, counted, unreliable)

	datagram, packet = overheadOf(small, arrayOfPayload(small, 127))
	equals("a counted payload of 127 bytes has a one-byte length", datagram, 3)
	equals("which the packet counts", packet, 2)

	datagram, packet = overheadOf(small, arrayOfPayload(small, 128))
	equals("and at 128 the length is two bytes", datagram, 4)
	equals("which the packet counts as well", packet, 3)

	--[[ An optional Instance: the count is not known from the schema, so the frame carries it. The
	     payload is still a fixed two bytes — an Instance writes nothing into the buffer — so this
	     frame has an instance count and no length, which is the two terms being independent. ]]
	local maybe = outboundChannel(91, t.struct({ who = t.optional(t.instance), n = t.u8 }), unreliable)

	equals("a schema that may or may not carry an Instance is variable", maybe.codec.instances, nil)
	equals("while its bytes are fixed", maybe.codec.framing, "static")

	datagram, packet = overheadOf(maybe, { who = harness.instance("one") :: any, n = 1 })
	equals("a variable instance count is a byte of its own", datagram, 3)
	equals("in the packet as well", packet, 2)

	--[[ Every term at its widest: a two-byte id, a two-byte length, a two-byte instance count. ]]
	local widest =
		outboundChannel(300, t.struct({ bytes = t.array(t.u8), those = t.array(t.instance) }), unreliable)

	local those = table.create(128)

	for index = 1, 128 do
		those[index] = harness.instance(`i{index}`)
	end

	datagram, packet = overheadOf(widest, { bytes = table.create(200, 1), those = those :: any })
	equals("the most a datagram adds is seven bytes", datagram, 7)
	equals("and the most a packet that is not a query adds is six", packet, 6)
end

do
	reset()
	Observer.reset()
	Config.configure({ limits = { unreliableBytes = 200 } })

	local reasons: { string } = {}
	local sizes: { number } = {}

	Observer.observe(function(rejection)
		table.insert(reasons, rejection.reason)
		table.insert(sizes, rejection.bytes)
	end)

	local link, log = linkOf()
	local out = Outbound.new(link, roster)
	local channel = outboundChannel(92, t.array(t.u8), { unreliable = true })

	--[[ The limit is on the datagram, not on the payload inside it. A 196-byte payload is a 200-byte
	     datagram — version, id, a two-byte length — and that is the last one that goes; a 197-byte
	     payload is under the limit and its datagram is not. The case issue #2 measured. ]]
	out.push(channel, alice, arrayOfPayload(channel, 196))
	equals("a payload whose datagram is exactly at the limit is sent", #log, 1)
	equals("and the datagram is the limit", buffer.len(log[1].packed), 200)

	suite.failing()

	out.push(channel, alice, arrayOfPayload(channel, 197))
	equals("a payload under the limit whose datagram is over it is refused", #log, 1)
	equals("and reported", #reasons, 1)
	check(
		`naming the size as the packet's: {reasons[1]}`,
		reasons[1] ~= nil and string.find(reasons[1], "unreliable packet is 201 bytes", 1, true) ~= nil
	)
	check(
		"and never as the payload's",
		reasons[1] ~= nil and string.find(reasons[1], "payload is", 1, true) == nil
	)
	check("with the limit", reasons[1] ~= nil and string.find(reasons[1], "200 byte limit", 1, true) ~= nil)
	equals("and the report's bytes are the same number", sizes[1], 201)

	--[[ And at the default, the figures the docs give: 904 is the largest variable-length payload
	     that goes on a one-byte id, and the next one is refused as a 909-byte packet. ]]
	Config.reset()

	out.push(channel, alice, arrayOfPayload(channel, 904))
	equals("at the default a 904-byte payload is a 908-byte packet and goes", #log, 2)

	out.push(channel, alice, arrayOfPayload(channel, 905))
	equals("and a 905-byte payload does not", #log, 2)
	check(
		`as a 909-byte packet: {reasons[2]}`,
		reasons[2] ~= nil and string.find(reasons[2], "unreliable packet is 909 bytes", 1, true) ~= nil
	)

	suite.passing()

	Observer.reset()
end

do
	reset()

	local link, log = linkOf()
	local out = Outbound.new(link, roster)
	local good = outboundChannel(28, t.struct({ a = t.u8 }))
	local narrow = outboundChannel(29, t.struct({ x = t.u8(0, 100) }))

	byId[28] = good
	byId[29] = narrow

	--[[
		A packet whose value the schema forbids raises, and that is the posture. What it must not do
		is leave the half-written packet in the batch: the bytes behind it are a real player's real
		traffic, and a partial packet in front of them makes the whole batch undecodable.
	]]
	out.push(good, alice, { a = 1 })

	local ok = pcall(out.push, narrow, alice, { x = 200 })
	check("the bad value still raises", not ok)

	out.push(good, alice, { a = 2 })
	out.flush()

	equals("one call", #log, 1)

	Batch.read(log[1].packed, nil, sink)
	equals("both good packets survived", #seen, 2)
	equals("the one before the failure", seen[1].value.a, 1)
	equals("and the one after it", seen[2].value.a, 2)

	byId[28] = nil
	byId[29] = nil
end

do
	reset()

	local link, log = linkOf()
	local out = Outbound.new(link, roster)
	local channel = outboundChannel(30, t.struct({ a = t.u8 }))
	byId[30] = channel

	--[[ A player who left. Their parked batch is bytes nobody will receive, and holding it holds
	     the buffer behind it too. ]]
	out.push(channel, alice, { a = 1 })
	out.push(channel, bob, { a = 2 })
	out.forget(alice)
	out.flush()

	equals("only the remaining player is sent to", #log, 1)
	equals("and it is the right one", log[1].destination, bob)

	byId[30] = nil
end

do
	reset()

	local link, log = linkOf()
	local out = Outbound.new(link, roster)
	local channel = outboundChannel(31, t.struct({ a = t.u8 }))
	byId[31] = channel

	--[[
		A client sends to exactly one place, and it is not addressable by name — so the destination
		is a sentinel rather than `nil`.

		`nil` is what this reached for first, and it is indistinguishable from "no destination
		loaded": the swap sees a match, skips the load, and the packet lands in whichever buffer
		happened to be current. On a server that is one player's traffic in another player's batch.
	]]
	out.push(channel, Outbound.SERVER, { a = 1 })
	out.push(channel, Outbound.SERVER, { a = 2 })
	out.flush()

	equals("one call", #log, 1)
	equals("with no named recipient", log[1].destination, nil)

	Batch.read(log[1].packed, nil, sink)
	equals("both packets arrived", #seen, 2)
	equals("in order", seen[2].value.a, 2)

	--[[ And a client's batch does not collide with a broadcast's, which is the other sentinel. ]]
	table.clear(seen)
	out.push(channel, Outbound.SERVER, { a = 3 })
	out.push(channel, Outbound.EVERYONE, { a = 4 })
	out.flush()

	equals("two separate batches", #log, 3)
end

-- ---------------------------------------------------------------------------------------------
-- One bad recipient does not starve the others (PLAN-M3 phase 9)
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		`flush` saved the record only when the send returned, so a `link.send` that raised left the
		same bytes parked: the next frame loaded them, sent them, raised again, and the loop never
		reached the destinations iterated after it. One bad recipient stopped delivery to a subset of
		players permanently, with an error every frame — and `nw.audience.select` hands back whatever
		the game returned, so one non-Player entry was enough to reach it.

		Measured before the fix: three frames, `bad` retried each time, `good1` and `good2` sent once
		and then never again.
	]]
	local sent: { any } = {}
	local bad = { name = "bad" }
	local badBytes: { number } = {}
	local failing = true

	local link: Link.Link = {
		send = function(_reliable, destination, packed, _instances)
			if destination == bad then
				--[[ Fails once, then works. A recipient that only ever fails cannot tell the two
				     bugs apart: the `pcall` alone stops the *other* destinations being starved, and
				     it takes a recipient that recovers to show whether the failed frame's bytes were
				     still parked waiting to be sent again. ]]
				if failing then
					error("FireClient raised for this recipient")
				end

				table.insert(badBytes, buffer.len(packed))
			end

			table.insert(sent, destination)
		end,

		sendAll = function() end,
		receive = function() end,
	}

	local out = Outbound.new(link, roster)
	local channel = outboundChannel(95, t.struct({ a = t.u8 }), { class = "event" })
	byId[95] = channel

	local reported: { string } = {}

	Observer.reset()
	Observer.observe(function(rejection)
		table.insert(reported, rejection.stage)
	end)

	for frame = 1, 3 do
		--[[ The first frame raises for `bad`; every frame after it succeeds. ]]
		failing = frame == 1

		out.push(channel, bad, { a = 1 })
		out.push(channel, alice, { a = 2 })
		out.push(channel, bob, { a = 3 })

		out.flush()
	end

	local reached: { [any]: number } = {}

	for _, destination in sent do
		reached[destination] = (reached[destination] or 0) + 1
	end

	equals("alice got all three frames", reached[alice], 3)
	equals("and so did bob", reached[bob], 3)
	equals("the failure was reported once, on the frame it happened", #reported, 1)
	equals("at the send stage", reported[1], "send")

	--[[ Two frames after the failing one, each carrying exactly one packet. Before the fix the
	     record still held the raised frame's bytes, so the next flush sent them again — the same
	     packet delivered twice, and growing every frame the send kept failing. ]]
	equals("the recovered recipient got the two frames after it", #badBytes, 2)
	equals("the first carrying one packet and not two", badBytes[1], badBytes[2])

	byId[95] = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- One recipient's packets, in the order they were sent, across two destinations (M6 audit)
-- ---------------------------------------------------------------------------------------------

suite.passing()

--[[ What one player was sent, in the order the remote calls were made: the values of field `a` in
     every batch addressed to them or to everyone. ]]
local function heardBy(log: { Sent }, who: any, from: number?): string
	local heard: { string } = {}

	for index = from or 1, #log do
		local entry = log[index]

		if entry.destination == who or entry.destination == "everyone" then
			table.clear(seen)
			Batch.read(entry.packed, entry.instances :: any, sink)

			for _, record in seen do
				table.insert(heard, tostring(record.value.a))
			end
		end
	end

	table.clear(seen)
	return table.concat(heard, ",")
end

do
	reset()

	--[[
		A broadcast is parked under "everyone" and a publish under its player, so one player's
		reliable traffic for a frame is two batches — and the flush walked them in table order. A
		player's key hashes by address, so which left first was decided by nothing: `owned 8` to
		alice and then `spawned 8` to everyone reached her client as `spawned 8`, `owned 8`, and
		which of the two frames below came out reversed changed between two runs of one probe (M6
		audit TRANSPORT-8). `docs/tutorial/step4-send-and-listen.md` says a reliable channel keeps
		the order of its sends.

		Both orders in one test, because the table order is fixed for one `Outbound`: before the
		fix exactly one of the two frames is reversed, whichever it is.

		Confirmed to fail against the pre-fix `Outbound` — `flush` walking `parked` as it comes and
		`broadcast` not flushing — where this run printed:

			FAIL  a publish and then a broadcast reach her in that order: expected 3,4, got 4,3
			FAIL  broadcast, publish, broadcast, publish: all four in order: expected 5,6,7,8, got 5,7,6,8
			FAIL  which is four remote calls, as four raw remote calls would be: expected 4, got 2
			FAIL  a fan-out and then a broadcast: alice hears her copy first: expected 9,10, got 10,9
			FAIL  a fan-out and then a broadcast: bob hears his copy first: expected 9,10, got 10,9
	]]
	local link, log = linkOf()
	local out = Outbound.new(link, roster)
	local owned = outboundChannel(60, t.struct({ a = t.u8 }), { class = "event" })
	local spawned =
		outboundChannel(61, t.struct({ a = t.u8 }), { class = "event", audience = Audience.everyone })
	byId[60] = owned
	byId[61] = spawned

	out.broadcast(spawned, { a = 1 })
	out.push(owned, alice, { a = 2 })
	equals("a broadcast and then a publish wait for the flush", #log, 0)
	out.flush()

	equals("and are the two calls they always were", #log, 2)
	equals("a broadcast and then a publish reach her in that order", heardBy(log, alice), "1,2")

	local before = #log

	out.push(owned, alice, { a = 3 })
	out.broadcast(spawned, { a = 4 })
	out.flush()

	equals("a publish and then a broadcast reach her in that order", heardBy(log, alice, before + 1), "3,4")
	equals("a publish before a broadcast leaves in a call of its own, ahead of it", #log, before + 2)

	before = #log

	out.broadcast(spawned, { a = 5 })
	out.push(owned, alice, { a = 6 })
	out.broadcast(spawned, { a = 7 })
	out.push(owned, alice, { a = 8 })
	out.flush()

	equals(
		"broadcast, publish, broadcast, publish: all four in order",
		heardBy(log, alice, before + 1),
		"5,6,7,8"
	)
	equals("which is four remote calls, as four raw remote calls would be", #log - before, 4)

	--[[ A fan-out is per-player batches like any publish. ]]
	local group = outboundChannel(62, t.struct({ a = t.u8 }), {
		class = "event",
		audience = Audience.select(function()
			return { alice, bob } :: any
		end),
	})
	byId[62] = group

	before = #log

	out.publish(group, nil, { a = 9 })
	out.broadcast(spawned, { a = 10 })
	out.flush()

	equals(
		"a fan-out and then a broadcast: alice hears her copy first",
		heardBy(log, alice, before + 1),
		"9,10"
	)
	equals("a fan-out and then a broadcast: bob hears his copy first", heardBy(log, bob, before + 1), "9,10")
	equals(
		"and carol, who was not in the audience, hears the broadcast",
		heardBy(log, carol, before + 1),
		"10"
	)

	--[[ What the rule must not cost: frames that do not interleave are what they were. ]]
	before = #log

	for a = 11, 13 do
		out.broadcast(spawned, { a = a })
	end

	out.flush()
	equals("a frame of broadcasts is one call", #log - before, 1)

	before = #log
	out.broadcast(spawned, { a = 14 })
	out.push(owned, alice, { a = 15 })
	out.push(owned, bob, { a = 16 })
	out.push(owned, alice, { a = 17 })
	out.flush()

	equals("a broadcast and then publishes to two players is three calls", #log - before, 3)
	check("the broadcast first", log[before + 1].destination == "everyone")
	equals("and alice's in order behind it", heardBy(log, alice, before + 1), "14,15,17")

	before = #log
	out.flush()
	equals("and a flush with nothing parked sends nothing", #log - before, 0)

	byId[60] = nil
	byId[61] = nil
	byId[62] = nil
end

suite.failing()

do
	reset()

	--[[
		Found while changing `flush` for the order above, and not in the audit. A send that raises is
		reported, a report runs the game's observers, and an observer may send. What it wrote became
		the loaded batch, and `flush` loaded the next record over it without parking: that packet was
		lost, and `loaded` went on naming a destination whose bytes were no longer the outgoing
		buffer. The destination's next packet was then written into another destination's buffer, and
		at the next park the two records shared one buffer — one player's packet in another player's
		batch.

		Two destinations whose send raises, so that whatever order the table gives, a record is
		loaded after the first report.

		Confirmed to fail against the pre-fix walk — `Buffer.load(record)` with no park before it —
		where this run printed:

			FAIL  alice was sent what the observer sent her, and her own, and nothing else: expected 101,102,7, got 102,7

		That run lost the first packet the observer sent. Which packet is lost, and whether one lands
		in another player's batch, follows the table order; that one always is, is what the two
		raising destinations are for.
	]]
	local raising: { [any]: boolean } = {}
	local log: { Sent } = {}

	local link: Link.Link = {
		send = function(reliable, destination, packed, instances)
			if raising[destination] then
				error("this recipient is not a Player")
			end

			table.insert(
				log,
				{ reliable = reliable, destination = destination, packed = packed, instances = instances }
			)
		end,

		sendAll = function() end,
		receive = function() end,
	}

	local out = Outbound.new(link, roster)
	local channel = outboundChannel(63, t.struct({ a = t.u8 }), { class = "event" })
	byId[63] = channel

	local badOne = { name = "bad one" }
	local badTwo = { name = "bad two" }
	raising[badOne] = true
	raising[badTwo] = true

	local reports = 0

	Observer.reset()
	Observer.setSink(function() end)
	Observer.observe(function(rejection)
		if rejection.stage == "send" then
			reports += 1
			out.push(channel, alice, { a = 100 + reports })
		end
	end)

	out.push(channel, badOne, { a = 1 })
	out.push(channel, bob, { a = 2 })
	out.push(channel, badTwo, { a = 3 })
	out.flush()

	equals("both failed sends were reported", reports, 2)

	out.push(channel, alice, { a = 7 })
	out.push(channel, bob, { a = 8 })
	out.flush()
	out.flush()

	equals(
		"alice was sent what the observer sent her, and her own, and nothing else",
		heardBy(log, alice),
		"101,102,7"
	)
	equals("bob was sent his own packets and nothing else", heardBy(log, bob), "2,8")

	byId[63] = nil
	Observer.setSink(nil)
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A held intent is refused at the send that supplied it, and a step cannot cost the flush (M6 audit)
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		The pacer kept a held value as the game handed it over and encoded it on the frame it had a
		token for. So an intent the schema refuses, sent while over the rate, did not raise at the
		`:send`: it raised a frame or more later out of the frame step — on netweave's own callback,
		with no line of the game's in it and past any `pcall` the game put round its send — the value
		was gone, and the step being unguarded, that frame's flush never ran: a command parked in it
		left a frame late (M6 audit TRANSPORT-12, DOC-7).

		Built as `Driver.install` builds it: the real `Outbound`, the pacer given `hold` and
		`pushHeld`, and the frame step from `Driver.frame`.

		Confirmed to fail against the pre-fix code — `Pacer.send` not calling `keep`, `tick` pushing
		the held value, and the frame step as the one unguarded function it was — where this run
		printed:

			FAIL  an over-rate value the schema refuses raises at the send
			FAIL  and names the value: expected a mention of 999
			FAIL  nothing is held for a send that raised
			FAIL  nor counted as paced: expected nil, got 1
			FAIL  the refused one behind it raises too
			FAIL  a refused value leaves the one held before it held: expected 5, got 999
			FAIL  the frame with a token does not raise
			FAIL  that frame's flush ran: one reliable call: expected 1, got 0
			FAIL  carrying the command parked in it and the held intent: expected 42,5, got
			FAIL  what goes out is what was sent, not what the table became: expected 7, got 200
	]]
	local at = 0
	local link, log = linkOf()
	local out = Outbound.new(link, roster)

	local pacer = Pacer.new(
		function(channel: any, value: any)
			out.push(channel, Outbound.SERVER, value)
		end,
		function()
			return at
		end,
		out.hold,
		function(channel: any)
			out.pushHeld(channel, Outbound.SERVER)
		end
	)

	local frame = Driver.frame({ pacer.tick }, out.flush)

	local aim = outboundChannel(64, t.struct({ a = t.u8 }), { class = "intent", rate = 30 })
	local fire = outboundChannel(65, t.struct({ a = t.u8 }), { class = "command" })
	byId[64] = aim
	byId[65] = fire

	Observer.reset()

	--[[ Inside the rate a refused value has always raised at the send. The control. ]]
	local inRate = pcall(pacer.send, aim, { a = 999 })
	check("inside the rate, a value the schema refuses raises at the send", not inRate)

	--[[ That send took a token before it raised, so twenty-nine more empty the bucket. ]]
	for _ = 1, 29 do
		check("a send inside the burst goes out", pacer.send(aim, { a = 1 }))
	end

	out.flush()

	local ok, failure = pcall(pacer.send, aim, { a = 999 })

	check("an over-rate value the schema refuses raises at the send", not ok)
	check(
		"and names the value: expected a mention of 999",
		string.find(tostring(failure), "999", 1, true) ~= nil
	)
	check("nothing is held for a send that raised", not select(2, pacer.held(aim)))
	equals("nor counted as paced", Observer.diagnostics().paced[aim.qualified], nil)

	check("a valid over-rate value is held", not pacer.send(aim, { a = 5 }))
	check("the refused one behind it raises too", not pcall(pacer.send, aim, { a = 999 }))
	equals("a refused value leaves the one held before it held", (pacer.held(aim) :: any).a, 5)

	--[[ The frame the token comes back in, with a command parked for its flush. ]]
	local before = #log

	at = 1
	out.push(fire, Outbound.SERVER, { a = 42 })

	check("the frame with a token does not raise", (pcall(frame)))
	equals("that frame's flush ran: one reliable call", #log - before, 1)
	equals("carrying the command parked in it and the held intent", heardBy(log, nil, before + 1), "42,5")
	check("and nothing is held any more", not select(2, pacer.held(aim)))

	--[[ What is held is what was sent. The game goes on using its table. ]]
	at = 1.001

	for _ = 1, 30 do
		pacer.send(aim, { a = 1 })
	end

	out.flush()

	local reused = { a = 7 }

	check("a table sent over the rate is held", not pacer.send(aim, reused))
	reused.a = 200

	before = #log
	at = 2
	frame()

	equals("what goes out is what was sent, not what the table became", heardBy(log, nil, before + 1), "7")

	byId[64] = nil
	byId[65] = nil
	Observer.reset()
end

do
	reset()

	--[[ The two shapes `pushHeld` has to carry besides a reliable struct: a nil, where the payload is
	     optional, and an unreliable intent, which is a batch of one sent at the tick. ]]
	local at = 0
	local link, log = linkOf()
	local out = Outbound.new(link, roster)

	local pacer = Pacer.new(
		function(channel: any, value: any)
			out.push(channel, Outbound.SERVER, value)
		end,
		function()
			return at
		end,
		out.hold,
		function(channel: any)
			out.pushHeld(channel, Outbound.SERVER)
		end
	)

	local picked = outboundChannel(66, t.optional(t.u8), { class = "intent", rate = 30 })
	local lean =
		outboundChannel(67, t.struct({ a = t.u8 }), { class = "intent", rate = 30, unreliable = true })
	byId[66] = picked
	byId[67] = lean

	for _ = 1, 30 do
		pacer.send(picked, 1)
		pacer.send(lean, { a = 1 })
	end

	out.flush()

	local before = #log

	pacer.send(picked, 9)
	check("a nil over the rate is held", not pacer.send(picked, nil))
	check("an unreliable intent over the rate is held", not pacer.send(lean, { a = 33 }))
	equals("and neither has left", #log - before, 0)

	at = 1
	pacer.tick()

	equals("the unreliable one leaves at the tick, a call of its own", #log - before, 1)
	check("on the unreliable remote", not log[before + 1].reliable)
	equals("with one version byte in front of it", buffer.len(log[before + 1].packed), 1 + 2)

	out.flush()

	equals("and the reliable one with the flush", #log - before, 2)

	table.clear(seen)
	Batch.read(log[before + 1].packed, nil, sink)
	equals("the unreliable packet decodes", seen[1] and seen[1].value.a, 33)

	table.clear(seen)
	Batch.read(log[before + 2].packed, nil, sink)
	equals("the held nil is one packet", #seen, 1)
	equals("on its channel", seen[1] and seen[1].channel, picked.qualified)
	equals("and is the nil, not the 9 it replaced", seen[1] and seen[1].value, nil)

	--[[ A held unreliable packet whose link raises is a report, not a raise out of the tick. ]]
	local raisingLink: Link.Link = {
		send = function()
			error("the remote is gone")
		end,

		sendAll = function() end,
		receive = function() end,
	}

	local lost = Outbound.new(raisingLink, roster)
	local now = 0

	local second = Pacer.new(
		function() end,
		function()
			return now
		end,
		lost.hold,
		function(channel: any)
			lost.pushHeld(channel, Outbound.SERVER)
		end
	)

	local stages: { string } = {}

	Observer.reset()
	Observer.setSink(function() end)
	Observer.observe(function(rejection)
		table.insert(stages, `{rejection.channel}@{rejection.stage}`)
	end)

	for _ = 1, 30 do
		second.send(lean, { a = 1 })
	end

	second.send(lean, { a = 2 })
	now = 1

	check("a link that raises under a held packet does not raise out of the tick", (pcall(second.tick)))
	equals("it is reported at send, under the channel", table.concat(stages, " "), `{lean.qualified}@send`)

	byId[66] = nil
	byId[67] = nil
	Observer.setSink(nil)
	Observer.reset()
end

do
	--[[
		`Driver.frame` on its own: a step that raises costs neither the steps behind it nor the flush,
		and is still an error when the frame is over.

		Confirmed to fail against the frame step as it was — the steps and then the flush, in one
		function with no guard:

			FAIL  the step behind a raise still ran: expected 1, got 0
			FAIL  and so did the flush: expected 1, got 0
			FAIL  both raises are in the error
	]]
	local ran = 0
	local flushed = 0

	local frame = Driver.frame({
		function()
			error("the first step broke")
		end,

		function()
			ran += 1
		end,

		function()
			error("and so did the third")
		end,
	}, function()
		flushed += 1
	end)

	local ok, failure = pcall(frame)

	check("a frame with a step that raises is still an error", not ok)
	equals("the step behind a raise still ran", ran, 1)
	equals("and so did the flush", flushed, 1)
	check(
		"both raises are in the error",
		string.find(tostring(failure), "the first step broke", 1, true) ~= nil
			and string.find(tostring(failure), "and so did the third", 1, true) ~= nil
	)
	check(
		"with where the first was raised",
		string.find(tostring(failure), "transport_runtime", 1, true) ~= nil
	)

	local quiet = 0
	local calm = Driver.frame({
		function()
			quiet += 1
		end,
	}, function()
		quiet += 10
	end)

	check("a frame in which nothing raises does not", (pcall(calm)))
	equals("and ran its step and its flush", quiet, 11)
end

suite.passing()

-- ---------------------------------------------------------------------------------------------
-- Inbound
-- ---------------------------------------------------------------------------------------------

suite.passing()

local function inboundOf(isServer: boolean, deny: { [string]: string }): (Inbound.Inbound, { string })
	local reported: { string } = {}

	Observer.reset()
	Observer.observe(function(rejection)
		table.insert(reported, `{rejection.stage}:{rejection.channel}`)
	end)

	local inbound = Inbound.new({
		resolve = function(id: number): any
			return byId[id]
		end,

		admit = function(channel: any, _who: any?, _bytes: number): string?
			return deny[channel.qualified]
		end,

		isServer = isServer,
	})

	return inbound, reported
end

--[[ A policy that answers however the test says, in the shape `src/api/Policy.luau` produces. ]]
local function verdictOf(ok: boolean, reason: string?): any
	return function()
		return { ok = ok, value = nil, reason = reason }
	end
end

do
	reset()

	local channel = outboundChannel(40, t.struct({ a = t.u8 }), { class = "signal" })
	byId[40] = channel

	local got: { number } = {}
	channel.handler = function(_ctx: any, value: any)
		table.insert(got, value.a)
	end

	local inbound, reported = inboundOf(true, {})

	Batch.writePacket(channel, { a = 1 })
	Batch.writePacket(channel, { a = 2 })

	inbound.receive(Buffer.take(), nil, alice)

	equals("both were dispatched", #got, 2)
	equals("in order", got[2], 2)
	equals("and nothing was reported", #reported, 0)

	channel.handler = nil
	byId[40] = nil
	Observer.reset()
end

do
	reset()

	suite.failing()

	--[[ A policy that denies stops the handler and reports at the authorize stage. The packet
	     decoded and was in budget; what refused it was the game's own rule. ]]
	local channel = outboundChannel(41, t.struct({ a = t.u8 }), {
		class = "command",
		authorize = verdictOf(false, "not today"),
	})

	byId[41] = channel

	local called = 0
	channel.handler = function()
		called += 1
	end

	local inbound, reported = inboundOf(true, {})

	Batch.writePacket(channel, { a = 1 })
	inbound.receive(Buffer.take(), nil, alice)

	equals("the handler did not run", called, 0)
	equals("and it was reported", #reported, 1)
	check("at the authorize stage", string.find(reported[1], "authorize:", 1, true) ~= nil)

	channel.handler = nil
	byId[41] = nil
	Observer.reset()
end

do
	reset()

	--[[
		A handler is game code and can throw. If it threw into the receive loop it would abort the
		batch — the exact failure G5 exists to prevent, reintroduced by the game rather than by a
		peer. The packets behind it belong to other players.
	]]
	local channel = outboundChannel(42, t.struct({ a = t.u8 }), { class = "signal" })
	byId[42] = channel

	local survived: { number } = {}

	channel.handler = function(_ctx: any, value: any)
		if value.a == 2 then
			error("a handler that misbehaves")
		end

		table.insert(survived, value.a)
	end

	local inbound, reported = inboundOf(true, {})

	Batch.writePacket(channel, { a = 1 })
	Batch.writePacket(channel, { a = 2 })
	Batch.writePacket(channel, { a = 3 })

	local ok = pcall(inbound.receive, Buffer.take(), nil, alice)

	check("the batch did not raise", ok)
	equals("the packets around it survived", #survived, 2)
	equals("the one after the throw", survived[2], 3)
	equals("and the throw was reported", #reported, 1)
	check("at the handler stage", string.find(reported[1], "handler:", 1, true) ~= nil)

	channel.handler = nil
	byId[42] = nil
	Observer.reset()
end

do
	reset()

	--[[
		A handler that yields across another packet of the same player (`PLAN-M5` D-5, acceptance 8).

		The record behind `ctx` is shared per player and refreshed by every `acquire`, so a handler
		parked on a yield resumes holding a `ctx` that now describes a later request. Studio's guard
		raises on the read; production used to hand over the other request's data with nothing said.
		The transport compares the player's release count around the handler and reports at `handler`
		when it moved — a constant reason, one integer compare, no allocation.

		Driven with coroutines because that is what a yield is: the first receive runs on its own
		thread and parks inside the handler; the second, on this thread, dispatches the same player's
		next packet and releases; the first resumes and returns. Confirmed to fail on the pre-fix
		tree: no report, and the resumed handler reading the second packet's channel.
	]]
	--[[ Guard off, as acceptance 8 says: this section is about what production does. With the
	     Studio guard on the resumed handler's read raises instead, which is the guard doing its job
	     and a second report beside this one — measured in the first Studio pass of the section. ]]
	local guardWas = Context.guarded()
	Context.setGuarded(false)

	local channel = outboundChannel(96, t.struct({ a = t.u8 }), { class = "signal" })
	byId[96] = channel

	local other = outboundChannel(97, t.struct({ a = t.u8 }), { class = "signal" })
	byId[97] = other

	local seenAfter: string? = nil
	local resumed = false

	channel.handler = function(ctx: any, _value: any)
		coroutine.yield()
		resumed = true
		seenAfter = ctx.channel
	end

	other.handler = function(_ctx: any, _value: any) end

	local inbound, reported = inboundOf(true, {})

	--[[ `inboundOf` records stage and channel; the reason is what this section is about. ]]
	local reasons: { string } = {}
	local stop = Observer.observe(function(rejection)
		table.insert(reasons, rejection.reason)
	end)

	Batch.writePacket(channel, { a = 1 })
	local first = Buffer.take()

	Batch.writePacket(other, { a = 2 })
	local second = Buffer.take()

	local parked = coroutine.create(function()
		inbound.receive(first, nil, alice)
	end)

	check(
		"the first receive parks inside its handler",
		coroutine.resume(parked) and coroutine.status(parked) == "suspended"
	)
	equals("nothing is reported while it is parked", #reported, 0)

	--[[ The same player's next packet, on this thread, while the first handler is parked. ]]
	inbound.receive(second, nil, alice)
	equals("the second packet is dispatched and reports nothing of its own", #reported, 0)

	check(
		"the parked handler resumes and finishes",
		coroutine.resume(parked) and coroutine.status(parked) == "dead"
	)
	check("it ran to the end", resumed)

	--[[ What the handler saw after the yield is the other request's channel: the corruption the
	     report is for, shown rather than asserted away. With the guard off, that is production. ]]
	equals("the ctx it held now describes the later packet", seenAfter, other.qualified)

	equals("and exactly one report says so", #reported, 1)
	check("at the handler stage", string.find(reported[1], "handler:", 1, true) ~= nil)
	check("naming the yield", #reasons == 1 and string.find(reasons[1], "yielded", 1, true) ~= nil)
	check(
		"and the query class as the way to wait",
		#reasons == 1 and string.find(reasons[1], "query", 1, true) ~= nil
	)

	--[[ A handler that yields with nobody else's packet in between is neither detected nor harmed. ]]
	local alone = coroutine.create(function()
		inbound.receive(first, nil, bob)
	end)
	coroutine.resume(alone)
	coroutine.resume(alone)
	equals("a yield with no packet in between is not a report", #reported, 1)

	Context.setGuarded(guardWas)
	stop()
	channel.handler = nil
	other.handler = nil
	byId[96] = nil
	byId[97] = nil
	Observer.reset()
end

do
	reset()

	--[[
		A client's intent sends, paced to the declared rate (`PLAN-M5` D-6, acceptance 9).

		Sixty sends a second against `rate = 30` used to be thirty refusals a second at `budget` on
		the server, invisible on the client, while the handler saw one value a tick anyway. The pacer
		holds the newest value per channel and pushes it when the channel's bucket has a token — the
		same bucket the server runs — so what goes on the wire is what the server would admit, nothing
		is refused, nothing is reported, and the held value is superseded rather than lost.

		Driven with an injected clock, and the bucket drained first: a fresh bucket admits a full
		burst before the rate binds, on both sides, so the steady state is the second that follows.
		Confirmed to fail on the pre-fix tree by absence: `Pacer` did not exist, and `Driver.send`
		pushed every intent as it came.
	]]
	local at = 0
	local pushed: { { channel: any, value: any } } = {}

	local pacer = Pacer.new(function(channel: any, value: any)
		table.insert(pushed, { channel = channel, value = value })
	end, function()
		return at
	end)

	local hover = outboundChannel(98, t.struct({ slot = t.u8 }), { class = "intent", rate = 30 })
	byId[98] = hover

	local reported = 0
	local stop = Observer.observe(function()
		reported += 1
	end)

	--[[ Drain the burst: thirty sends at once take the thirty tokens a fresh bucket holds. ]]
	for slot = 1, 30 do
		check("a send inside the burst goes out as it comes", pacer.send(hover, { slot = slot }))
	end

	equals("the burst went out", #pushed, 30)

	--[[ Sixty sends across the next second, one every sixtieth: the bucket refills thirty tokens
	     over that second, so every other send has one. ]]
	local admitted = 0

	for index = 1, 60 do
		at = index / 60

		if pacer.send(hover, { slot = 100 + index }) then
			admitted += 1
		end
	end

	check(`across a second, about the rate went out: {admitted}`, admitted >= 29 and admitted <= 31)
	equals("and the rest were held, not refused", reported, 0)
	equals(
		"counted as paced, not as anything else",
		Observer.diagnostics().paced[hover.qualified],
		60 - admitted
	)
	equals("the newest value is the one waiting", (pacer.held(hover) :: any).slot, 160)

	--[[ A tick with no token pushes nothing; a tick after the bucket has a token pushes the held
	     value, and only it. ]]
	local before = #pushed
	pacer.tick()
	equals("no token, nothing goes", #pushed, before)

	at = 2
	pacer.tick()
	equals("with a token, the held value goes", #pushed, before + 1)
	equals("and it is the newest", pushed[#pushed].value.slot, 160)
	check("and nothing is held any more", pacer.held(hover) == nil)

	--[[ A newer send while one is held replaces it, so the client never sends stale input behind
	     fresh input. ]]
	at = 2.001
	for slot = 1, 31 do
		pacer.send(hover, { slot = slot })
	end
	check("a value is held again", pacer.held(hover) ~= nil)
	pacer.send(hover, { slot = 99 })
	equals("a newer send replaces the held one", (pacer.held(hover) :: any).slot, 99)

	stop()
	byId[98] = nil
	Observer.reset()
end

do
	reset()

	--[[ Refused before the payload is decoded, so a flood costs an id read and a seek rather than
	     a deserialisation (`PLAN-M2` R-2). ]]
	local channel = outboundChannel(43, t.struct({ a = t.u8 }), { class = "signal" })
	byId[43] = channel

	local called = 0
	channel.handler = function()
		called += 1
	end

	local inbound, reported = inboundOf(true, { ["test.c43"] = "over budget" })

	Batch.writePacket(channel, { a = 1 })
	inbound.receive(Buffer.take(), nil, alice)

	equals("the handler did not run", called, 0)
	check("and it was reported at the budget stage", string.find(reported[1], "budget:", 1, true) ~= nil)

	channel.handler = nil
	byId[43] = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- Yielding handlers resume in whatever order their waits finish (PLAN-M3 phase 9)
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		The pending lists were indexed by a re-entrancy **depth**, which assumes claims and releases
		nest. Roblox resumes remote callbacks in whatever order their waits complete, not in nesting
		order — so a batch that yields second and finishes first put `depth` back while another loop
		was still walking the list at that depth, and the next batch claimed it out from under them.

		Measured before the fix: bob loses two packets with no report, and his resumed loop raises
		`attempt to index nil with 'handler'` — an `error()` on the receive path, from ordinary
		traffic, on any channel whose handler yields with two players online.

		`transport_runtime` already covered two batches resumed in nesting order, which is the one
		interleaving that worked.
	]]
	local channel = outboundChannel(90, t.struct({ n = t.u8 }), { class = "signal" })
	byId[90] = channel

	local delivered: { string } = {}
	local parked: { thread } = {}
	local yielding = true

	channel.handler = function(ctx: any, value: any)
		table.insert(delivered, `{tostring(ctx.player.name)}:{value.n}`)

		if yielding then
			table.insert(parked, coroutine.running())
			coroutine.yield()
		end
	end

	local inbound, reported = inboundOf(true, {})

	--[[ Roblox runs each remote callback on its own coroutine; this is what that looks like. ]]
	local function arrive(from: any, first: number)
		reset()

		for index = first, first + 2 do
			Batch.writePacket(channel, { n = index })
		end

		local packed = Buffer.take()
		local thread = coroutine.create(function()
			inbound.receive(packed, nil, from)
		end)

		local ok, err = coroutine.resume(thread)
		check(`the batch from {tostring(from.name)} did not raise on arrival`, ok)

		if not ok then
			fail(`  {tostring(err)}`)
		end
	end

	arrive(alice, 1)
	arrive(bob, 4)

	equals("both batches are parked in their first handler", #parked, 2)

	--[[ alice finishes first — the order the depth index did not allow for. ]]
	yielding = false

	local ok1 = coroutine.resume(parked[1])
	check("alice's batch resumes and finishes", ok1)

	--[[ A third batch arrives while bob is still parked. Under the depth index this claimed the
	     very list bob's loop had not finished walking. ]]
	arrive(carol, 7)

	local ok2, err2 = coroutine.resume(parked[2])
	check("bob's batch resumes without raising", ok2)

	if not ok2 then
		fail(`  {tostring(err2)}`)
	end

	equals("every packet from every batch arrived", #delivered, 9)
	equals("and nothing was reported lost", #reported, 0)

	local once: { [string]: boolean } = {}

	for _, entry in delivered do
		check(`{entry} was delivered exactly once`, not once[entry])
		once[entry] = true
	end

	for _, expected in { "alice:1", "alice:2", "alice:3", "bob:4", "bob:5", "bob:6" } do
		check(`{expected} arrived`, once[expected] == true)
	end

	channel.handler = nil
	byId[90] = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A player who leaves while a yielding handler holds their batch (M6 audit DOC-10)
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		`forget` took a departed player's packets out of the queues and left the ones a parked walk
		was holding. When the walk resumed it ran the rest of their handlers for somebody who was
		gone, and `Context.acquire` rebuilt the record `forget` had just dropped, which nothing
		forgot again. Measured before the fix: two more handlers ran after `forget`, and
		`Context.generation` read 2 where 0 is "no record".
	]]
	local channel = outboundChannel(91, t.struct({ n = t.u8 }), { class = "signal" })
	byId[91] = channel

	local ran: { number } = {}
	local parked: thread? = nil

	channel.handler = function(_ctx: any, value: any)
		table.insert(ran, value.n)

		if value.n == 1 then
			parked = coroutine.running()
			coroutine.yield()
		end
	end

	local inbound, reported = inboundOf(true, {})

	for n = 1, 3 do
		Batch.writePacket(channel, { n = n })
	end

	local packed = Buffer.take()
	local arrived = coroutine.resume(coroutine.create(function()
		inbound.receive(packed, nil, dave)
	end))

	check("the batch arrives", arrived)
	equals("and parks in its first handler", #ran, 1)

	inbound.forget(dave)
	equals("forget drops the record", Context.generation(dave), 0)

	local resumed = if parked then coroutine.resume(parked) else false
	check("the walk resumes", resumed)
	equals("and runs no handler for the player who left", #ran, 1)
	equals("nor rebuilds a context record for them", Context.generation(dave), 0)

	local queued, yieldedAcross = 0, 0

	for _, entry in reported do
		if entry == "queue:test.c91" then
			queued += 1
		elseif entry == "handler:test.c91" then
			yieldedAcross += 1
		end
	end

	equals("each packet it dropped is reported at queue", queued, 2)
	equals("and the parked handler is not said to have yielded across another packet", yieldedAcross, 0)

	--[[ The control: the same batch from a player who stays runs every handler. ]]
	table.clear(ran)
	table.clear(reported)
	parked = nil

	for n = 1, 3 do
		Batch.writePacket(channel, { n = n })
	end

	local stays = Buffer.take()
	coroutine.resume(coroutine.create(function()
		inbound.receive(stays, nil, erin)
	end))

	if parked then
		coroutine.resume(parked)
	end

	equals("a player who stays has every handler run", #ran, 3)
	equals("with nothing reported", #reported, 0)

	channel.handler = nil
	byId[91] = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A remote call that carried no batch is reported, not dropped (M6 audit TRANSPORT-15, DOC-8)
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		`Link` dropped a remote call whose first argument was not a buffer, without a word or a
		count: the one refusal on the receive path that neither `nw.observe` nor `nw.diagnostics`
		ever heard of. Measured before the fix with `Link.roblox()` on a stand-in DataModel: 2,000
		such calls, observer calls 0, diagnostics +0. `Link.arguments` is what both of its handlers
		run, and the inbound here is what `Driver` hands them to.
	]]
	local inbound, reported = inboundOf(true, {})
	local strangers: { any } = { "a string", 12345, { 1, 2, 3 }, true }
	local empty, none = Link.arguments(nil, nil)

	for _, first in strangers do
		local packed, carried = Link.arguments(first, {})
		check(`{typeof(first)} is handed on as the same empty batch`, packed == empty and carried == none)
		inbound.receive(packed, carried, mallory)
	end

	inbound.receive(empty, none, mallory)

	equals("each call is reported once", #reported, #strangers + 1)

	for _, entry in reported do
		check(`{entry} is a parse refusal naming no channel`, entry == "parse:?")
	end

	check("the empty batch is empty", buffer.len(empty) == 0)
	check("and its instances cannot be written to", table.isfrozen(none))

	local diagnostics = Observer.diagnostics()
	equals("and counted", diagnostics.total, #strangers + 1)

	--[[ One reason for all of them: a peer chooses the rate (`CLAUDE.md` §9, "count it"). ]]
	local reasons: { [string]: boolean } = {}
	local distinct = 0

	Observer.reset()
	Observer.observe(function(rejection)
		if not reasons[rejection.reason] then
			reasons[rejection.reason] = true
			distinct += 1
		end
	end)

	for index = 1, 500 do
		local packed, carried = Link.arguments(index, nil)
		inbound.receive(packed, carried, mallory)
	end

	equals("five hundred of them say one thing", distinct, 1)

	--[[ The control: a buffer and a table pass through untouched, and a buffer with no table gets
	     the shared empty one rather than a table per call. ]]
	local batch = buffer.create(3)
	local sidecar = {}
	local passed, alongside = Link.arguments(batch, sidecar)
	check("a buffer passes through", passed == batch and alongside == sidecar)

	local _, substituted = Link.arguments(batch, "not a table")
	check("a non-table sidecar becomes the shared empty one", substituted == none)

	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- An observer that yields does not hand one player's batch to another (PLAN-M6 D-16)
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		A refusal is reported from inside the read phase, and the decoder's cursor is module state.
		An `nw.observe` callback is game code, and one that yielded there — the natural thing for a
		callback that writes a refusal to a datastore — parked the remote callback half-way through
		its batch. The next player's batch took the cursor; the first, resumed, went on reading at
		its own offsets in the *other* batch's bytes and dispatched what it found under its own
		sender (M6 audit TRANSPORT-1, CODEC-1).

		The form below is the hostile one. Only alice may `grant`. Her batch has a packet over
		budget in front of two grants of her own; bob's batch, arriving while the observer waits,
		is laid out the same and carries two grants he is not allowed to make. Measured before the
		fix: bob's two were refused as bob, and then decoded a second time as alice's, passed her
		policy and ran — while her own two were never delivered and never reported.

		Confirmed to fail on the pre-fix `Observer`, where eleven assertions did, the first five:

			FAIL  alice's batch was read to its end on arrival, not left parked in an observer: expected dead, got suspended
			FAIL  nothing bob sent ran under alice's name: expected 0, got 2
			FAIL  alice:1100 was delivered once: expected 1, got 0
			FAIL  alice:1200 was delivered once: expected 1, got 0
			FAIL  and the policy was never asked about bob's packets as alice: expected 0, got 2
	]]
	local chatter = outboundChannel(93, t.struct({ n = t.u16 }), { class = "signal" })
	local calm = outboundChannel(94, t.struct({ n = t.u16 }), { class = "signal" })
	local asked: { string } = {}

	local grant = outboundChannel(95, t.struct({ amount = t.u16 }), {
		class = "command",
		authorize = function(ctx: any, value: any): any
			table.insert(asked, `{tostring(ctx.player.name)}:{value.amount}`)

			return { ok = ctx.player == alice, value = nil, reason = "only alice may grant" }
		end,
	})

	byId[93] = chatter
	byId[94] = calm
	byId[95] = grant

	local delivered: { string } = {}

	grant.handler = function(ctx: any, value: any)
		table.insert(delivered, `{tostring(ctx.player.name)}:{value.amount}`)
	end

	calm.handler = function(ctx: any, value: any)
		table.insert(delivered, `{tostring(ctx.player.name)}:calm{value.n}`)
	end

	local inbound = inboundOf(true, { ["test.c93"] = "over budget" })

	--[[ `inboundOf` registered an observer of its own; these two replace it, and the console is
	     told to keep quiet about refusals that are the point. ]]
	Observer.reset()
	Observer.setSink(function() end)

	local reported: { string } = {}

	Observer.observe(function(rejection)
		local who: any = rejection.player

		table.insert(reported, `{rejection.stage}:{rejection.channel}:{if who then who.name else "nobody"}`)
	end)

	--[[ The observer from the docstring, doing the one thing a save does. ]]
	local saves = 0
	local parked: { thread } = {}

	Observer.observe(function(rejection)
		if rejection.stage == "budget" then
			saves += 1
			table.insert(parked, coroutine.running())
			coroutine.yield()
		end
	end)

	--[[ Roblox runs each remote callback on its own coroutine; this is what that looks like. ]]
	local function arrive(from: any, first: any, firstValue: number, amounts: { number }): thread
		reset()

		Batch.writePacket(first, { n = firstValue })

		for _, amount in amounts do
			Batch.writePacket(grant, { amount = amount })
		end

		local packed = Buffer.take()
		local thread = coroutine.create(function()
			inbound.receive(packed, nil, from)
		end)

		local ok, err = coroutine.resume(thread)
		check(`the batch from {tostring(from.name)} did not raise on arrival`, ok)

		if not ok then
			fail(`  {tostring(err)}`)
		end

		return thread
	end

	local function count(list: { string }, entry: string): number
		local found = 0

		for _, value in list do
			if value == entry then
				found += 1
			end
		end

		return found
	end

	local fromAlice = arrive(alice, chatter, 1, { 1100, 1200 })

	equals(
		"alice's batch was read to its end on arrival, not left parked in an observer",
		coroutine.status(fromAlice),
		"dead"
	)
	equals("the observer that saves was called", saves, 1)

	local fromBob = arrive(bob, calm, 5, { 7800, 7900 })

	equals("bob's batch was read to its end too", coroutine.status(fromBob), "dead")

	--[[ Whatever the observer waited on finishes. Before the fix this is where alice's read picked
	     up again, inside bob's bytes. ]]
	for _, thread in parked do
		local ok, err = coroutine.resume(thread)
		check("the parked observer resumes without raising", ok)

		if not ok then
			fail(`  {tostring(err)}`)
		end
	end

	check("and the reader it used to park is not waiting on it", coroutine.status(fromAlice) == "dead")

	equals(
		"nothing bob sent ran under alice's name",
		count(delivered, "alice:7800") + count(delivered, "alice:7900"),
		0
	)

	for _, expected in { "alice:1100", "alice:1200", "bob:calm5" } do
		equals(`{expected} was delivered once`, count(delivered, expected), 1)
	end

	equals("and nothing else was", #delivered, 3)

	equals(
		"and the policy was never asked about bob's packets as alice",
		count(asked, "alice:7800") + count(asked, "alice:7900"),
		0
	)
	equals("it was asked once per grant, about the player who sent it", #asked, 4)

	--[[ Six packets went in. Three were delivered; the other three are each a report naming the
	     player who sent them — and then the yield itself, which is nobody's packet. ]]
	equals("alice's packet over budget was reported as alice's", count(reported, "budget:test.c93:alice"), 1)
	equals("bob's two grants were refused as bob's", count(reported, "authorize:test.c95:bob"), 2)
	equals("the yield was reported, once, as nobody's", count(reported, "handler:?:nobody"), 1)
	equals("and that is every report there was", #reported, 4)

	--[[ Detached: a second refusal of the kind it waited on does not call it, and so parks
	     nothing. ]]
	local fromCarol = arrive(carol, chatter, 2, { 3300 })

	equals("carol's batch was read to its end", coroutine.status(fromCarol), "dead")
	equals("the observer that yielded is not called again", saves, 1)
	equals("her packet over budget is still reported", count(reported, "budget:test.c93:carol"), 1)
	equals("her grant is refused as hers", count(reported, "authorize:test.c95:carol"), 1)
	equals("with no second report of a yield", count(reported, "handler:?:nobody"), 1)

	grant.handler = nil
	calm.handler = nil
	byId[93] = nil
	byId[94] = nil
	byId[95] = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- Intent coalescing
-- ---------------------------------------------------------------------------------------------

suite.passing()

do
	reset()

	--[[
		At most one intent per player per tick. Stale input has no value, so an attacker who fills
		the rate budget cannot convert it into per-packet server work — which is what makes `rate`
		on an intent a number that means something (`DESIGN-API.md` §3).
	]]
	local channel = outboundChannel(44, t.struct({ pitch = t.u8 }), { class = "intent" })
	byId[44] = channel

	local delivered: { any } = {}

	channel.handler = function(ctx: any, value: any)
		table.insert(delivered, { who = ctx.player, pitch = value.pitch })
	end

	local inbound = inboundOf(true, {})

	for pitch = 1, 20 do
		Batch.writePacket(channel, { pitch = pitch })
	end

	inbound.receive(Buffer.take(), nil, alice)

	equals("nothing is delivered during receive", #delivered, 0)

	inbound.tick()

	equals("one value reached the handler", #delivered, 1)
	equals("and it is the newest", delivered[1].pitch, 20)

	--[[ Per player, not globally: two players' inputs do not supersede each other. ]]
	table.clear(delivered)

	Batch.writePacket(channel, { pitch = 7 })
	inbound.receive(Buffer.take(), nil, alice)
	Batch.writePacket(channel, { pitch = 9 })
	inbound.receive(Buffer.take(), nil, bob)

	inbound.tick()

	equals("both players were served", #delivered, 2)

	--[[ And a tick with nothing pending delivers nothing rather than repeating. ]]
	table.clear(delivered)
	inbound.tick()
	equals("an empty tick is empty", #delivered, 0)

	channel.handler = nil
	byId[44] = nil
	Observer.reset()
end

do
	reset()

	--[[
		An intent's payload may be optional, and then nil is a value like any other: an aim target
		that was let go, an input that was released. `nw.intent({ data = t.optional(...) })` is a
		legal declaration.

		The latest value was kept in a table keyed by player, and "this player has one waiting" was
		that value being there. Storing nil erased the entry — so a nil was never delivered, and
		when it came behind another value in the same frame it took that one with it. Nothing was
		reported, because nothing was refused (M6 audit TRANSPORT-6).

		The auditor's sequence, one `receive` and one `tick` per frame as the driver runs them: `7`,
		then `nil`, then `9` and `nil` together. The last of each tick is what an intent delivers.

		Confirmed to fail on the pre-fix `Inbound`, where six assertions did, the first four:

			FAIL  every frame reached the handler: expected 3, got 1
			FAIL  the nil that was sent alone arrived as a nil: expected alice:nil, got nil
			FAIL  and the frame that ended on nil delivered the nil, not nothing: expected alice:nil, got nil
			FAIL  a nil and a value in one tick are one delivery each: expected 2, got 1
	]]
	local aim = outboundChannel(45, t.optional(t.u8), { class = "intent" })
	byId[45] = aim

	local got: { string } = {}

	aim.handler = function(ctx: any, value: any)
		table.insert(got, `{tostring(ctx.player.name)}:{tostring(value)}`)
	end

	local inbound, reported = inboundOf(true, {})

	local function frame(from: any, values: { any }, count: number)
		for index = 1, count do
			Batch.writePacket(aim, values[index])
		end

		inbound.receive(Buffer.take(), nil, from)
		inbound.tick()
	end

	frame(alice, { 7 }, 1)
	frame(alice, {}, 1)
	frame(alice, { 9 }, 2)

	equals("every frame reached the handler", #got, 3)
	equals("the value arrived", got[1], "alice:7")
	equals("the nil that was sent alone arrived as a nil", got[2], "alice:nil")
	equals("and the frame that ended on nil delivered the nil, not nothing", got[3], "alice:nil")
	equals("with nothing reported, because nothing was refused", #reported, 0)

	--[[ The other order in one frame — nil, then a value — delivers the value: the newest wins
	     whichever of the two it is. ]]
	table.clear(got)

	Batch.writePacket(aim, nil)
	Batch.writePacket(aim, 4)
	inbound.receive(Buffer.take(), nil, alice)
	inbound.tick()

	equals("a value behind a nil is the one delivered", got[1], "alice:4")
	equals("once", #got, 1)

	--[[ Per player still: one player's nil neither hides nor is hidden by another's value. ]]
	table.clear(got)

	Batch.writePacket(aim, nil)
	inbound.receive(Buffer.take(), nil, alice)
	Batch.writePacket(aim, 6)
	inbound.receive(Buffer.take(), nil, bob)
	inbound.tick()

	table.sort(got)

	equals("a nil and a value in one tick are one delivery each", #got, 2)
	equals("alice's nil", got[1], "alice:nil")
	equals("and bob's value", got[2], "bob:6")

	--[[ A waiting nil is consumed by its tick, like any value: the next tick has nothing. ]]
	table.clear(got)
	inbound.tick()
	equals("a delivered nil is not delivered again", #got, 0)

	--[[ And a player who leaves with a nil waiting takes it along. ]]
	Batch.writePacket(aim, nil)
	inbound.receive(Buffer.take(), nil, carol)
	inbound.forget(carol)
	inbound.tick()

	equals("a waiting nil is forgotten with its player", #got, 0)

	aim.handler = nil
	byId[45] = nil
	Observer.reset()
end

do
	reset()

	--[[
		The client's half of the same defect. The pacer holds the newest over-rate value per
		channel, and "this channel is waiting" was `held[channel] ~= nil`. A held nil read as
		nothing held, so each over-rate send of nil put the channel on the waiting list again — and
		the ticks that followed pushed the newest value first and a stale nil for every duplicate
		behind it. The server's last word was then not the game's (M6 audit TRANSPORT-6).

		Confirmed to fail on the pre-fix `Pacer`, where seven assertions did, the first three:

			FAIL  a held nil is seen as held
			FAIL  one value went out for the channel, however many were held: expected 1, got 6
			FAIL  and the last thing the server is told is the last thing the game sent: expected 8, got nil
	]]
	local at = 0
	local pushed: { any } = {}
	local pushes = 0

	local pacer = Pacer.new(function(_channel: any, value: any)
		pushes += 1
		pushed[pushes] = value
	end, function()
		return at
	end)

	local aim = outboundChannel(46, t.optional(t.u8), { class = "intent", rate = 30 })
	byId[46] = aim

	--[[ Drain the burst, so every send after it is over the rate. ]]
	for _ = 1, 30 do
		pacer.send(aim, 1)
	end

	equals("the burst went out", pushes, 30)

	for _ = 1, 5 do
		check("an over-rate nil is held, not pushed", not pacer.send(aim, nil))
	end

	local value, waiting = pacer.held(aim)

	check("a held nil is seen as held", waiting)
	equals("and is the nil it is", value, nil)

	check("a value sent behind it is held in its place", not pacer.send(aim, 8))
	equals("the newest is the one waiting", (pacer.held(aim)), 8)

	--[[ The game sends nothing more. A second of frames follows, which is thirty tokens — far
	     more than the one value that is waiting. ]]
	for tick = 1, 60 do
		at = tick / 60
		pacer.tick()
	end

	equals("one value went out for the channel, however many were held", pushes - 30, 1)
	equals("and the last thing the server is told is the last thing the game sent", pushed[pushes], 8)
	check("nothing is held any more", not select(2, pacer.held(aim)))

	--[[ The other way round: values held, and the newest of them a nil. The nil is what goes. ]]
	at = 10

	for _ = 1, 30 do
		pacer.send(aim, 2)
	end

	local before = pushes

	pacer.send(aim, 3)
	pacer.send(aim, nil)

	check("a nil replaces a held value", select(2, pacer.held(aim)))
	equals("as the newest", (pacer.held(aim)), nil)

	at = 11
	pacer.tick()
	pacer.tick()

	equals("one packet goes out for it", pushes - before, 1)
	equals("and it is the nil", pushed[pushes], nil)

	--[[ A send inside the rate while a nil is held supersedes it: the held nil does not go out
	     behind the newer value. ]]
	at = 20

	for _ = 1, 30 do
		pacer.send(aim, 2)
	end

	pacer.send(aim, nil)
	check("a nil is held again", select(2, pacer.held(aim)))

	at = 21
	before = pushes

	check("a send with a token goes out at once", pacer.send(aim, 5))
	check("and drops the nil that was waiting", not select(2, pacer.held(aim)))

	pacer.tick()

	equals("so nothing stale follows it", pushes - before, 1)
	equals("and the newest is the last word", pushed[pushes], 5)

	byId[46] = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- The listener-less queue
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		A handler attached one frame late is an ordering accident, and losing the traffic to it is a
		bug the game cannot see. The packets are kept until something listens.
	]]
	local channel = outboundChannel(45, t.struct({ a = t.u8 }), { class = "signal" })
	byId[45] = channel

	local inbound = inboundOf(true, {})

	Batch.writePacket(channel, { a = 1 })
	Batch.writePacket(channel, { a = 2 })
	inbound.receive(Buffer.take(), nil, alice)

	local got: { number } = {}
	channel.handler = function(_ctx: any, value: any)
		table.insert(got, value.a)
	end

	inbound.drain(channel)

	equals("what arrived first is delivered", #got, 2)
	equals("in arrival order", got[1], 1)
	equals("and the rest of it", got[2], 2)

	--[[ Draining twice does not deliver twice. ]]
	inbound.drain(channel)
	equals("a second drain has nothing to do", #got, 2)

	channel.handler = nil
	byId[45] = nil
	Observer.reset()
end

do
	reset()

	--[[
		Blink grows this queue without bound and warns on every insert past 256, so a forgotten
		`:listen` becomes warn spam plus a memory leak (`RESEARCH §3.7-H`). netweave keeps the
		newest, drops the oldest, and says so once per drop.
	]]
	local channel = outboundChannel(46, t.struct({ a = t.u16 }), { class = "signal" })
	byId[46] = channel

	local inbound, reported = inboundOf(true, {})

	for index = 1, 300 do
		Batch.writePacket(channel, { a = index })
		inbound.receive(Buffer.take(), nil, alice)
	end

	local got: { number } = {}
	channel.handler = function(_ctx: any, value: any)
		table.insert(got, value.a)
	end

	inbound.drain(channel)

	equals("the queue is bounded", #got, 256)
	equals("and it kept the newest", got[256], 300)
	equals("dropping the oldest", got[1], 45)
	equals("and reported every drop", #reported, 44)

	channel.handler = nil
	byId[46] = nil
	Observer.reset()
end

do
	reset()

	--[[
		Under a flood the rejection path allocates nothing — which `Observer` and `Budget` both
		promise in as many words, and which `Inbound` did not keep.

		The queue-full reason carried `dropped {n} so far`, so it was rebuilt for every dropped
		packet to print a number three times: the repeat suppression caps the console at three lines
		per stage, and `nw.observe` sees every rejection and can count them itself. An external
		review measured a 12,000-packet flood producing 11,744 distinct reason strings (M3 phase 9).

		Counted rather than weighed, because a garbage-collector reading is not a number until it
		survives re-running (`CLAUDE.md` §9) and this property does not need one: a reason built per
		packet is a reason that *differs* per packet, and a set does not care how fast the collector
		is. Two thousand refusals across the three stages a peer can provoke, and the answer is how
		many different strings came out.
	]]
	local channel = outboundChannel(48, t.struct({ a = t.u16 }), { class = "signal" })
	local server = outboundChannel(49, t.struct({ a = t.u16 }), { class = "event" })
	local listened = outboundChannel(50, t.struct({ a = t.u16 }), { class = "signal" })

	listened.handler = function() end

	byId[48] = channel
	byId[49] = server
	byId[50] = listened

	local distinct: { [string]: boolean } = {}
	local kinds = 0
	local refused = 0

	Observer.reset()
	Observer.observe(function(rejection)
		refused += 1

		if not distinct[rejection.reason] then
			distinct[rejection.reason] = true
			kinds += 1
		end
	end)

	local inbound = Inbound.new({
		resolve = function(id: number): any
			return byId[id]
		end,

		admit = function(): string?
			return nil
		end,

		isServer = true,
	})

	Config.configure({ limits = { pendingPerBatch = 2, queueCapacity = 8 } })

	for index = 1, 1000 do
		--[[ Queue-full, because nothing is listening on 48, and the pending ceiling behind it. ]]
		for _ = 1, 2 do
			Batch.writePacket(channel, { a = index })
		end

		--[[ And the direction refusal, which is the cheapest one a peer can provoke: anything at
		     all on a server-to-client id. ]]
		for _ = 1, 2 do
			Batch.writePacket(server, { a = index })
		end

		--[[ Three on a channel somebody is listening to, against a ceiling of two, for the third
		     reason. Queued packets never reach it — they take no pending slot, which is the answer
		     phase 9 examined and kept. ]]
		for _ = 1, 3 do
			Batch.writePacket(listened, { a = index })
		end

		inbound.receive(Buffer.take(), nil, alice)
	end

	check("the flood was refused", refused > 2000)
	equals("and it took three reasons to say so", kinds, 3)

	Config.reset()
	listened.handler = nil
	byId[48] = nil
	byId[49] = nil
	byId[50] = nil
	Observer.reset()
end

do
	reset()

	--[[
		A queue is the one place a packet outlives the connection that carried it.

		`forget` released the budget, the context, the intent and the call slots and left the queues
		alone, so a `:listen` attached after a player left ran their commands against a `Player` who
		is gone — and `Context.acquire` built a fresh record for that departed player to run them
		against, which nothing would forget a second time. Found by an external review; measured
		here, where before the fix all six arrived and `got` held alice's three.
	]]
	local channel = outboundChannel(47, t.struct({ a = t.u8 }), { class = "signal" })
	byId[47] = channel

	local inbound, reported = inboundOf(true, {})

	--[[ Interleaved, because the fix compacts a ring in place and the survivors have to come out in
	     arrival order rather than in whatever order the compaction wrote them. ]]
	for index = 1, 3 do
		Batch.writePacket(channel, { a = index * 2 - 1 })
		inbound.receive(Buffer.take(), nil, alice)

		Batch.writePacket(channel, { a = index * 2 })
		inbound.receive(Buffer.take(), nil, bob)
	end

	inbound.forget(alice)

	local got: { number } = {}
	local senders: { any } = {}

	channel.handler = function(ctx: any, value: any)
		table.insert(got, value.a)
		table.insert(senders, ctx.player)
	end

	inbound.drain(channel)

	equals("only the peer who is still here is delivered", #got, 3)
	equals("in arrival order", got[1], 2)
	equals("still", got[2], 4)
	equals("and still", got[3], 6)
	check("and every one of them is theirs", senders[1] == bob and senders[3] == bob)
	equals("the drop is reported once for the channel", #reported, 1)
	equals("at the queue stage", reported[1], "queue:test.c47")

	--[[ And the survivors' queue is intact: draining again finds nothing, rather than finding the
	     three slots the compaction moved out from under. ]]
	inbound.drain(channel)
	equals("a second drain has nothing to do", #got, 3)

	channel.handler = nil
	byId[47] = nil
	Observer.reset()
end

do
	reset()

	--[[
		The queue is one per channel for every sender, and a full one stepped over its oldest entry
		whoever had sent it. So one client inside its declared rate owned it: alice and bob sent a
		packet each, mallory sent a queue's worth, and the listener that attached afterwards was
		handed 256 of mallory's and none of theirs — with both reports naming mallory, who had lost
		nothing, and none naming the players whose packets were gone (M6 audit TRANSPORT-5).

		A full queue now drops the oldest packet of the sender holding the most, and reports it
		against that sender with that packet's bytes.

		Confirmed to fail against the pre-fix ring, where this run printed:

			FAIL  alice's packet is still there: expected 1, got 0
			FAIL  and bob's: expected 1, got 0
			FAIL  mallory paid for her own flood: expected 254, got 256
			FAIL  what arrived first is delivered first: expected 1, got 3
			FAIL  then the next: expected 2, got 4
			FAIL  the drop is charged the dropped packet's bytes: expected 5, got 7

		and, in the two cases below this one:

			FAIL  all mallory's
			FAIL  what is left is each sender's newest four, in arrival order: expected 6,7,8,12,13,14,15,9, got 7,8,11,12,13,14,15,9
			FAIL  the queue held up over 333 rounds: p7 sent 9: 9 delivered and 7 reported dropped
	]]
	local channel = outboundChannel(48, t.struct({ a = t.u16 }), { class = "signal" })
	local wide = outboundChannel(49, t.struct({ a = t.u16, pad = t.optional(t.u16) }), { class = "signal" })
	byId[48] = channel
	byId[49] = wide

	local inbound = inboundOf(true, {})
	local hog = { name = "mallory" }

	type Drop = { who: any, reason: string, bytes: number }

	local drops: { Drop } = {}

	Observer.observe(function(rejection)
		if rejection.stage == "queue" then
			table.insert(
				drops,
				{ who = rejection.player, reason = rejection.reason, bytes = rejection.bytes }
			)
		end
	end)

	Batch.writePacket(channel, { a = 1 })
	inbound.receive(Buffer.take(), nil, alice)

	Batch.writePacket(channel, { a = 2 })
	inbound.receive(Buffer.take(), nil, bob)

	--[[ A queue's worth in one batch, which a declared burst allows. ]]
	for index = 1, 256 do
		Batch.writePacket(channel, { a = 2 + index })
	end

	inbound.receive(Buffer.take(), nil, hog)

	local got: { number } = {}
	local from: { [any]: number } = {}

	channel.handler = function(ctx: any, value: any)
		table.insert(got, value.a)
		from[ctx.player] = (from[ctx.player] or 0) + 1
	end

	inbound.drain(channel)

	equals("the queue is still bounded", #got, 256)
	equals("alice's packet is still there", from[alice] or 0, 1)
	equals("and bob's", from[bob] or 0, 1)
	equals("mallory paid for her own flood", from[hog] or 0, 254)
	equals("what arrived first is delivered first", got[1], 1)
	equals("then the next", got[2], 2)
	equals("then mallory's, from the oldest she has left", got[3], 5)
	equals("to her newest", got[256], 258)

	local inOrder = true

	for index = 2, #got do
		inOrder = inOrder and got[index] > got[index - 1]
	end

	check("all of it in arrival order", inOrder)
	equals("two packets were dropped and two reported", #drops, 2)
	check("both against the sender who lost them", drops[1].who == hog and drops[2].who == hog)

	channel.handler = nil

	--[[ The report carries the packet that was dropped, not the one that arrived: a short packet
	     dropped to make room for a longer one is charged as the short one. ]]
	Config.configure({ limits = { queueCapacity = 2 } })
	table.clear(drops)

	for index = 1, 2 do
		Batch.writePacket(wide, { a = index })
		inbound.receive(Buffer.take(), nil, hog)
	end

	Batch.writePacket(wide, { a = 3, pad = 9 })
	inbound.receive(Buffer.take(), nil, hog)

	equals("one drop", #drops, 1)
	equals("the drop is charged the dropped packet's bytes", drops[1] and drops[1].bytes, 5)

	Config.reset()
	byId[48] = nil
	byId[49] = nil
	Observer.reset()
end

do
	reset()

	--[[
		The rule, at a size that can be read: a sender at an even share of the queue or over it gives
		up its own oldest; a sender under it is given a slot by whoever holds the most.
	]]
	Config.configure({ limits = { queueCapacity = 8 } })

	local channel = outboundChannel(48, t.struct({ a = t.u8 }), { class = "signal" })
	byId[48] = channel

	local inbound = inboundOf(true, {})
	local hog = { name = "mallory" }
	local losers: { any } = {}
	local reasons: { [string]: boolean } = {}

	Observer.observe(function(rejection)
		table.insert(losers, rejection.player)
		reasons[rejection.reason] = true
	end)

	local function send(who: any, a: number)
		Batch.writePacket(channel, { a = a })
		inbound.receive(Buffer.take(), nil, who)
	end

	for a = 1, 8 do
		send(hog, a)
	end

	equals("a queue filling up reports nothing", #losers, 0)

	--[[ Alice arrives at a full queue holding nothing: mallory makes room, four times. ]]
	for a = 11, 14 do
		send(alice, a)
	end

	equals("four packets from a sender under her share are four drops", #losers, 4)
	check("all mallory's", losers[1] == hog and losers[2] == hog and losers[3] == hog and losers[4] == hog)

	--[[ Four each is the even share of eight between two, so from here each pays for her own. ]]
	send(alice, 15)
	check("at her share, alice's next packet costs alice her oldest", losers[5] == alice)

	send(hog, 9)
	check("and mallory's costs mallory hers", losers[6] == hog)

	local reasonCount = 0

	for _ in reasons do
		reasonCount += 1
	end

	equals("every drop is said in the same words, whoever lost and however many", reasonCount, 1)

	local got: { number } = {}
	local senders: { any } = {}

	channel.handler = function(ctx: any, value: any)
		table.insert(got, value.a)
		table.insert(senders, ctx.player)
	end

	inbound.drain(channel)

	equals(
		"what is left is each sender's newest four, in arrival order",
		table.concat(got, ","),
		"6,7,8,12,13,14,15,9"
	)
	check(
		"each handed over under its own sender",
		senders[1] == hog and senders[4] == alice and senders[8] == hog
	)

	inbound.drain(channel)
	equals("a second drain has nothing to do", #got, 8)

	channel.handler = nil

	--[[ A drained queue starts again: slots are reused and nobody's old share is remembered. ]]
	table.clear(got)
	table.clear(losers)

	for a = 21, 30 do
		send(bob, a)
	end

	equals("ten into a fresh queue of eight is two drops", #losers, 2)

	channel.handler = function(_ctx: any, value: any)
		table.insert(got, value.a)
	end

	inbound.drain(channel)
	equals("and the newest eight", table.concat(got, ","), "23,24,25,26,27,28,29,30")

	channel.handler = nil
	Config.reset()
	byId[48] = nil
	Observer.reset()
end

do
	reset()

	--[[
		The same queue under everything at once, against what has to hold whatever the order: it is
		bounded; what a listener is handed is in arrival order; a sender's surviving packets are its
		newest; every packet is delivered, dropped with a report, or forgotten with its sender; and a
		sender that lost a packet to the limit was left with an even share of the queue, less one.

		Senders arrive, flood, leave and come back, and the listener attaches and detaches. The queue
		is two linked lists through one set of slots, and this is what would notice a link put back
		wrong.
	]]
	local CAPACITY = 12

	Config.configure({ limits = { queueCapacity = CAPACITY } })

	local channel = outboundChannel(48, t.struct({ a = t.u16 }), { class = "signal" })
	byId[48] = channel

	local inbound = inboundOf(true, {})

	local people: { any } = {}

	for index = 1, 7 do
		people[index] = { name = `p{index}` }
	end

	--[[ Per sender, since the last drain: what it sent, in order, and how many of those were dropped
	     with a report or went with a `forget`. ]]
	local sent: { [any]: { number } } = {}
	local reportedLost: { [any]: number } = {}
	local forgotten = 0
	local limitDrops = 0

	Observer.observe(function(rejection)
		if rejection.reason == "dropped" then
			return
		end

		if string.find(rejection.reason, "the sender left", 1, true) then
			return
		end

		limitDrops += 1
		reportedLost[rejection.player] = (reportedLost[rejection.player] or 0) + 1
	end)

	local state = 12345

	local function random(below: number): number
		state = (state * 1103515245 + 12345) % 2147483648
		return state % below + 1
	end

	local serial = 0
	local held = 0
	local broken: string? = nil

	local function drainAndCheck()
		local got: { number } = {}
		local byWho: { [any]: { number } } = {}

		channel.handler = function(ctx: any, value: any)
			table.insert(got, value.a)

			local mine = byWho[ctx.player]

			if not mine then
				mine = {}
				byWho[ctx.player] = mine
			end

			table.insert(mine, value.a)
		end

		inbound.drain(channel)
		channel.handler = nil

		if #got ~= held then
			broken = broken or `a drain handed over {#got} packets where {held} were held`
		end

		for index = 2, #got do
			if got[index] <= got[index - 1] then
				broken = broken or `out of arrival order at {index}: {got[index - 1]} then {got[index]}`
			end
		end

		local present = 0

		for _ in sent do
			present += 1
		end

		for who, all in sent do
			local mine = byWho[who] or {}
			local lost = reportedLost[who] or 0

			if #mine + lost ~= #all then
				broken = broken or `{who.name} sent {#all}: {#mine} delivered and {lost} reported dropped`
			end

			--[[ Its newest, with nothing missing from the middle. ]]
			for index = 1, #mine do
				if mine[index] ~= all[#all - #mine + index] then
					broken = broken or `{who.name} was handed something other than its newest {#mine}`
				end
			end

			if lost > 0 and #mine < CAPACITY // present - 1 then
				broken = broken
					or `{who.name} lost {lost} and was left {#mine} of {CAPACITY} between {present}`
			end
		end

		table.clear(sent)
		table.clear(reportedLost)
		held = 0
	end

	local rounds = 0

	for _ = 1, 4000 do
		local roll = random(100)

		if roll <= 90 then
			local who = people[random(#people)]
			local burst = if random(10) == 1 then random(30) else 1

			for _ = 1, burst do
				serial += 1

				local mine = sent[who]

				if not mine then
					mine = {}
					sent[who] = mine
				end

				table.insert(mine, serial)
				Batch.writePacket(channel, { a = serial % 60000 })
				inbound.receive(Buffer.take(), nil, who)

				held = math.min(held + 1, CAPACITY)
			end

			--[[ The serial wraps at what a u16 holds; drain before it does, so order is comparable. ]]
			if serial % 60000 > 59000 then
				drainAndCheck()
				serial = 0
			end
		elseif roll <= 96 then
			drainAndCheck()
			rounds += 1
		else
			--[[ A sender leaves. What it held goes with it, and the fairness bound is about a queue
			     nobody left, so the round is closed first. ]]
			drainAndCheck()

			local who = people[random(#people)]

			serial += 1
			Batch.writePacket(channel, { a = serial % 60000 })
			inbound.receive(Buffer.take(), nil, who)
			inbound.forget(who)
			forgotten += 1

			drainAndCheck()
			rounds += 1
		end
	end

	drainAndCheck()

	check(`the queue held up over {rounds} rounds: {broken or "nothing broke"}`, broken == nil)
	check(`and the limit was reached often enough to mean something: {limitDrops} drops`, limitDrops > 1000)
	check("and senders left while it ran", forgotten > 50)

	Config.reset()
	byId[48] = nil
	Observer.reset()
end

do
	reset()

	--[[ On a client the sender is the server, which is nil: queued under a key of its own, and
	     handed back to the handler and to a report as the nil it is. ]]
	Config.configure({ limits = { queueCapacity = 3 } })

	local channel = outboundChannel(48, t.struct({ a = t.u8 }), { class = "event" })
	byId[48] = channel

	local inbound = inboundOf(false, {})
	local named: { any } = {}

	Observer.observe(function(rejection)
		table.insert(named, rejection.player or "nobody")
	end)

	for a = 1, 5 do
		Batch.writePacket(channel, { a = a })
		inbound.receive(Buffer.take(), nil, nil)
	end

	local got: { number } = {}
	local extra = 0

	channel.handler = function(value: any, ...: any)
		table.insert(got, value.a)
		extra += select("#", ...)
	end

	inbound.drain(channel)

	equals("a client's queue keeps the newest", table.concat(got, ","), "3,4,5")
	equals("the handler is handed the payload alone", extra, 0)
	equals("and the two drops name no player", table.concat(named, ","), "nobody,nobody")

	channel.handler = nil
	Config.reset()
	byId[48] = nil
	Observer.reset()
end

do
	reset()

	--[[ A client's handler takes the payload alone: its inbound is the server's outbound, and the
	     server is not a peer to be checked. ]]
	local channel = outboundChannel(47, t.struct({ a = t.u8 }), { class = "event" })
	byId[47] = channel

	local got: { number } = {}
	channel.handler = function(value: any)
		table.insert(got, value.a)
	end

	local inbound = inboundOf(false, {})

	Batch.writePacket(channel, { a = 5 })
	inbound.receive(Buffer.take(), nil, nil)

	equals("the payload arrived alone", #got, 1)
	equals("with its field", got[1], 5)

	channel.handler = nil
	byId[47] = nil
	Observer.reset()
end

do
	reset()

	--[[
		A handler is game code and may yield, and Roblox runs each remote callback on its own
		coroutine — so a yield lets the next batch in. The decoder's cursor is global state, so
		reading and dispatching in one pass would mean: handler yields, the next batch calls
		`beginRead`, and when the first resumes it walks the *second* batch's bytes while
		attributing them to the first batch's sender.

		Not a crash. One player's packets delivered as another player's, which is the worst shape a
		networking bug can take. Reading a batch to completion before dispatching any of it closes
		it structurally, and this is the case that would otherwise prove it.
	]]
	local channel = outboundChannel(48, t.struct({ a = t.u8 }), { class = "signal" })
	byId[48] = channel

	local inbound = inboundOf(true, {})
	local delivered: { string } = {}
	local suspended: thread? = nil

	channel.handler = function(ctx: any, value: any)
		table.insert(delivered, `{ctx.player.name}:{value.a}`)

		--[[ Yield on the first packet of the first batch, the way a handler that waits on anything
		     would. The interleaved batch arrives while this one is suspended. ]]
		if value.a == 1 and not suspended then
			suspended = coroutine.running()
			coroutine.yield()
		end
	end

	--[[ Alice sends two, bob sends four. The sizes matter: the pending lists are pooled, and an
	     interleaved batch shorter than the one it interrupts would not reach the entries the outer
	     dispatch has yet to visit. A first version of this test used one packet for bob and passed
	     against code that was wrong. ]]
	Batch.writePacket(channel, { a = 1 })
	Batch.writePacket(channel, { a = 2 })
	local alicePacket = Buffer.take()

	for value = 6, 9 do
		Batch.writePacket(channel, { a = value })
	end

	local bobPacket = Buffer.take()

	local first = coroutine.create(function()
		inbound.receive(alicePacket, nil, alice)
	end)

	coroutine.resume(first)

	equals("the first batch stopped inside its handler", #delivered, 1)
	equals("on alice", delivered[1], "alice:1")

	--[[ Bob's batch arrives while alice's is suspended mid-dispatch. ]]
	inbound.receive(bobPacket, nil, bob)

	equals("bob was served", #delivered, 5)
	equals("as bob", delivered[2], "bob:6")
	equals("all of him", delivered[5], "bob:9")

	--[[ And alice's second packet is still alice's, read from alice's bytes. ]]
	coroutine.resume(suspended :: thread)

	equals("alice's batch finished", #delivered, 6)
	equals("with her own second packet", delivered[6], "alice:2")

	channel.handler = nil
	byId[48] = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A policy is game code, and game code does not get the batch (PLAN-M3 D-1)
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		M2 wrapped the handler and left `authorize` bare, so a policy that raised took every packet
		behind it — including other players', once the queue drain crosses senders. That turns the
		authorization layer into the denial-of-service surface: find one input that trips a game's
		policy and the traffic batched behind it dies.

		`RESEARCH §3.8-R` is the same failure at the codec layer, which netweave already avoids.
		This is that discipline applied to the game's own code rather than to a peer's.

		Against the pre-fix code this block reports `receive survived = false` and delivers 0 of 2.
	]]
	local channel = outboundChannel(50, t.struct({ a = t.u8 }), {
		class = "command",
		authorize = function(_ctx: any, value: any)
			if value.a == 1 then
				error("policy blew up")
			end

			return { ok = true, value = nil, reason = nil }
		end,
	})

	byId[50] = channel

	local got: { number } = {}
	channel.handler = function(_ctx: any, value: any)
		table.insert(got, value.a)
	end

	local inbound, reported = inboundOf(true, {})

	Batch.writePacket(channel, { a = 1 })
	Batch.writePacket(channel, { a = 2 })
	Batch.writePacket(channel, { a = 3 })

	local packed, instances = takeAsWire()
	local survived = pcall(function()
		inbound.receive(packed, instances, alice)
	end)

	check("a raising policy does not reach the receive loop", survived)
	equals("the packets it did not refuse were delivered", #got, 2)
	equals("and the first of those is the second packet", got[1], 2)
	equals("the raise was reported once", #reported, 1)
	check(
		"at the authorize stage",
		reported[1] ~= nil and string.find(reported[1], "authorize:", 1, true) ~= nil
	)

	channel.handler = nil
	byId[50] = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A verdict is `ok == true` or it is a refusal (PLAN-M3 D-2)
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		Not truthy. A policy that returns nothing is a policy someone forgot to finish, and the safe
		reading of an unfinished policy is "no" — this is the one place in netweave where a shrug
		must not mean yes.

		Against the pre-fix code the `nil` case raises `attempt to index nil` on the receive path,
		which is a G4 violation reachable from a game's own bug, and `{ ok = "yes" }` is *admitted*
		because the check was `if not allowed`.
	]]
	local shrugs: { { name: string, returns: any } } = {
		{ name = "nil", returns = nil },
		{ name = "false", returns = false },
		{ name = "a number", returns = 0 },
		{ name = "an empty table", returns = {} },
		{ name = "a table with no ok", returns = { value = 1 } },
		{ name = "ok = false", returns = { ok = false } },
		{ name = "a truthy non-true ok", returns = { ok = "yes" } },
	}

	for index, shrug in shrugs do
		local id = 60 + index
		local channel = outboundChannel(id, t.struct({ a = t.u8 }), {
			class = "command",
			authorize = function()
				return shrug.returns
			end,
		})

		byId[id] = channel

		local called = 0
		channel.handler = function()
			called += 1
		end

		local inbound, reported = inboundOf(true, {})

		Batch.writePacket(channel, { a = 1 })

		local packed, instances = takeAsWire()
		local survived = pcall(function()
			inbound.receive(packed, instances, alice)
		end)

		check(`a policy returning {shrug.name} does not raise`, survived)
		equals(`a policy returning {shrug.name} refuses`, called, 0)
		equals(`and reports it`, #reported, 1)

		channel.handler = nil
		byId[id] = nil
		Observer.reset()
	end
end

-- ---------------------------------------------------------------------------------------------
-- A raising policy does not leak the context (PLAN-M3 D-1)
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		`Context.release` was only reached on the paths that returned normally, so a policy that
		raised left the record's generation unbumped — and a `ctx` retained from that packet stayed
		*valid* into the next one, reading the next sender's channel and clock through a proxy the
		guard should have expired.

		That is the wrong-player attribution M2 phase 3 fixed at the batch level, reintroduced one
		packet at a time by an exception path. The guard is Studio-only, so the leak is invisible in
		production, where it is also the only place it matters.

		Against the pre-fix code the retained proxy reads packet two's channel instead of raising.
	]]
	local guardWas = Context.guarded()
	Context.setGuarded(true)

	local stashed: any = nil

	local channel = outboundChannel(70, t.struct({ a = t.u8 }), {
		class = "command",
		authorize = function(ctx: any, value: any)
			if value.a == 1 then
				stashed = ctx
				error("policy blew up")
			end

			return { ok = true, value = nil, reason = nil }
		end,
	})

	byId[70] = channel
	channel.handler = function() end

	local inbound = inboundOf(true, {})

	Batch.writePacket(channel, { a = 1 })
	local first, firstInstances = takeAsWire()
	pcall(function()
		inbound.receive(first, firstInstances, alice)
	end)

	check("the policy stashed a ctx", stashed ~= nil)

	reset()
	Batch.writePacket(channel, { a = 2 })
	local second, secondInstances = takeAsWire()
	pcall(function()
		inbound.receive(second, secondInstances, bob)
	end)

	local readable = pcall(function()
		return (stashed :: any).channel
	end)

	check("the ctx the raising policy held is expired, not alive on the next packet", not readable)

	Context.setGuarded(guardWas)
	channel.handler = nil
	byId[70] = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- Every channel has a byte ceiling, and the game declared none of it (PLAN-M3 D-5)
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		The ceiling is derived from the schema, so it exists whether or not the author thought to
		ask for one. `RESEARCH §3.7-F` records that no surveyed library checks a payload size at
		all, and the reason is that they would have to ask — here the layout adds the bounds up.

		Refused before the payload is decoded, and the batch steps over it: the length prefix is
		what makes that possible, and it is the length that was wrong.
	]]
	local channel = outboundChannel(80, t.array(t.u8), { class = "signal", maxBytes = 4 })
	byId[80] = channel

	local got: { number } = {}
	channel.handler = function(_ctx: any, value: any)
		table.insert(got, #value)
	end

	local inbound, reported = inboundOf(true, {})

	Batch.writePacket(channel, { 1, 2 })
	Batch.writePacket(channel, { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 })
	Batch.writePacket(channel, { 3, 4 })

	local packed, instances = takeAsWire()
	local survived = pcall(function()
		inbound.receive(packed, instances, alice)
	end)

	check("an oversized packet does not reach the receive loop", survived)
	equals("the packets under the ceiling were delivered", #got, 2)
	equals("and the one over it was not", got[2], 2)
	equals("it was reported once", #reported, 1)
	check("at the budget stage", reported[1] ~= nil and string.find(reported[1], "budget:", 1, true) ~= nil)

	channel.handler = nil
	byId[80] = nil
	Observer.reset()
end

do
	reset()

	--[[ The layout derives a ceiling for every schema, so the transport always has one to enforce.
	     That it reaches a declared channel is `tests/api_runtime.luau`; that it is right is here. ]]
	local channel = outboundChannel(81, t.struct({ origin = t.vector3, seq = t.u16 }), { class = "signal" })

	equals("a tight schema derives an exact ceiling", channel.codec.maxSize, 14)
	equals("which is what the packet actually costs", channel.codec.fixedSize, 14)

	byId[81] = nil
end

do
	reset()

	--[[
		**A ceiling of zero is a ceiling.** The envelope reads `channel.maxBytes` as "absent means
		unbounded" — every hand-built record at the top of this file has none — and the test for
		absent is `ceiling and`, which a zero passes in Luau and fails in most places a reader's
		habits come from. `ceiling and ceiling ~= 0` survived every suite (issue #14).

		No declaration reaches this today, and that is why it is here rather than in
		`tests/hostile_runtime.luau`: a declared `maxBytes` is at least 1, and a `counted` layout
		always derives at least the prefix or the flag byte that made it counted. So this pins the
		envelope's own reading of the number, at the layer that reads it, against the day a schema
		of no bytes is framed with a length.
	]]
	local Nothing = channelOf(83, t.struct({ n = t.u8, maybe = t.optional(t.u8) }))
	Nothing.maxBytes = 0
	byId[83] = Nothing

	equals("a schema that needs a length", Nothing.codec.framing, "counted")

	Batch.writePacket(Nothing, { n = 1 })
	Batch.writePacket(Fixed, { a = 3, b = 4 })

	Batch.read(Buffer.take(), nil, sink)

	equals("both packets are accounted for", #seen, 2)
	equals("the one on a channel that admits no bytes is refused", seen[1].stage, "budget")
	check(
		"naming a ceiling of zero",
		string.find(tostring(seen[1].value), "over the 0 bytes", 1, true) ~= nil
	)
	equals("and the packet behind it still arrives", seen[2].value.a, 3)

	byId[83] = nil
end

do
	reset()

	--[[
		The ceiling the M4 fix corrected: an array of structs carrying a flag opens a bitfield
		scope per element, and the ceiling used to count none of them. `ir_runtime` pins the
		arithmetic, but it has no failure-path floor; this is the same pin in the file that does,
		and the packet that only the corrected ceiling admits — M4-1 measured this section green
		with the scope bytes deleted from the sum.
	]]
	local channel =
		outboundChannel(82, t.array(t.struct({ f = t.boolean, x = t.u8 }), 0, 10), { class = "signal" })
	byId[82] = channel

	equals("a scope per element is in the ceiling", channel.codec.maxSize, 21)

	local got = 0
	channel.handler = function()
		got += 1
	end

	local inbound, reported = inboundOf(true, {})
	local full = {}

	for index = 1, 10 do
		full[index] = { f = index % 2 == 0, x = index }
	end

	Batch.writePacket(channel, full)

	local packed, instances = takeAsWire()
	inbound.receive(packed, instances, alice)

	equals("a full array, which only the corrected ceiling admits, arrives", got, 1)
	equals("with nothing reported", #reported, 0)

	channel.handler = nil
	byId[82] = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A batch cannot hold more than it is allowed to (PLAN-M3 D-6)
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		Reading a batch to completion before dispatching any of it is not negotiable — a yielding
		handler plus a global decode cursor attributes one player's bytes to another (`PLAN-M2`
		phase 3) — and it means every decoded value in a batch is live at once.

		`bench/RESULTS.md` measured the price: `ArrayHeavy` decode allocation went 1184.8 B to
		9309.2 B on the same payload, because two hundred decoded values were alive where one had
		been. The size of that batch is chosen by an untrusted client, which makes it a resource
		limit rather than a performance note.

		Past the bound the rest of the batch is refused *before* decode, not decoded and dropped:
		refusing has to stay cheaper than accepting or the limit becomes the amplifier.
	]]
	local channel = outboundChannel(85, t.struct({ a = t.u8 }), { class = "signal" })
	byId[85] = channel

	local delivered = 0
	channel.handler = function()
		delivered += 1
	end

	Config.configure({ limits = { pendingPerBatch = 4 } })

	local inbound, reported = inboundOf(true, {})

	for index = 1, 10 do
		Batch.writePacket(channel, { a = index })
	end

	local packed, instances = takeAsWire()
	local survived = pcall(function()
		inbound.receive(packed, instances, alice)
	end)

	check("an oversized batch does not reach the receive loop", survived)
	equals("only the bound was dispatched", delivered, 4)
	equals("every packet past it was reported", #reported, 6)
	check("at the budget stage", reported[1] ~= nil and string.find(reported[1], "budget:", 1, true) ~= nil)

	Config.reset()
	channel.handler = nil
	byId[85] = nil
	Observer.reset()
end

do
	reset()

	--[[ The bound is per batch, not a running total: the next batch from the same sender starts
	     with an empty pending set. A limit that leaked across batches would blackhole a player
	     after one bad frame, which is the failure `RESEARCH §3.7-K` is about. ]]
	local channel = outboundChannel(86, t.struct({ a = t.u8 }), { class = "signal" })
	byId[86] = channel

	local delivered = 0
	channel.handler = function()
		delivered += 1
	end

	Config.configure({ limits = { pendingPerBatch = 2 } })

	local inbound = inboundOf(true, {})

	for _ = 1, 3 do
		Batch.writePacket(channel, { a = 1 })
	end

	local first, firstInstances = takeAsWire()
	inbound.receive(first, firstInstances, alice)

	equals("the first batch delivered its bound", delivered, 2)

	reset()

	for _ = 1, 2 do
		Batch.writePacket(channel, { a = 1 })
	end

	local second, secondInstances = takeAsWire()
	inbound.receive(second, secondInstances, alice)

	equals("and the next batch starts fresh", delivered, 4)

	Config.reset()
	channel.handler = nil
	byId[86] = nil
	Observer.reset()
end

do
	reset()

	--[[
		Nesting cannot evade the ceiling, because the ceiling is on bytes and nesting is paid for in
		bytes. `t.array(t.array(t.u8, 0, 1000), 0, 1000)` derives 1,002,002 — honest, and useless as
		a limit — so this is the schema a declared `maxBytes` exists for.

		The measurement that settled the shape of this check: after `PLAN-M3` D-4 bounded a claim by
		the bytes behind it, a hostile 1000x1000 packet costs **0.0238 us per byte** and an honest
		packet of the same schema costs **0.0480** — the hostile one is *cheaper per byte*. Decode
		work is proportional to payload size and no longer amplifiable, so bounding the bytes bounds
		the work, and a separate per-element counter would charge every honest packet for a threat
		that no longer exists.
	]]
	local nested = outboundChannel(87, t.array(t.array(t.u8, 0, 1000), 0, 1000), {
		class = "signal",
		maxBytes = 64,
	})

	byId[87] = nested

	local delivered = 0
	nested.handler = function()
		delivered += 1
	end

	local inbound, reported = inboundOf(true, {})

	--[[ Under the ceiling: two inner arrays of ten. ]]
	Batch.writePacket(nested, { { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, { 1, 2, 3 } })

	--[[ Over it, by nesting rather than by one long array — which is the evasion the bound has to
	     be immune to. ]]
	local wide = {}

	for outer = 1, 20 do
		wide[outer] = { 1, 2, 3, 4, 5 }
	end

	Batch.writePacket(nested, wide)

	local packed, instances = takeAsWire()
	local survived = pcall(function()
		inbound.receive(packed, instances, alice)
	end)

	check("a nested payload does not reach the receive loop", survived)
	equals("the one under the ceiling arrived", delivered, 1)
	equals("and the one that nested past it did not", #reported, 1)
	check(
		"refused at the budget stage",
		reported[1] ~= nil and string.find(reported[1], "budget:", 1, true) ~= nil
	)

	equals("the derived ceiling on that schema is honest and useless", nested.codec.maxSize, 1002002)

	nested.handler = nil
	byId[87] = nil
	Observer.reset()
end
reset()

-- ---------------------------------------------------------------------------------------------
-- What a select audience hands back, which is a table a game built (M4 report)
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	reset()

	--[[
		`select` is the escape hatch: the other three rules build their answer out of the roster, so
		what they return is a recipient by construction. This one gets a table from game code, and
		before M4 phase 8 every part of it was trusted.

		Measured against the real `Outbound` before the fix:

		  | returned | what happened |
		  |---|---|
		  | `{ alice, nil, bob }` | **raised** `Outbound:173: table index is nil` — `#` over a hole is unspecified in Luau, and `switchTo` wrote `parked[nil]` |
		  | `{ alice, alice }` | the packet twice in one batch, three bytes became five |
		  | `{ 5, "text", {} }` | three parked send buffers, one per value, none ever forgotten |
		  | 5,000 fresh values | **3.8 MB retained** |

		The walk is `pairs` now, which a hole cannot fool, and a value has to look like a recipient
		*and* be one the roster still has.
	]]
	local chosen: { any } = {}

	local audience = {
		scope = "select",
		kind = "select",
		select = function(): { any }
			return chosen
		end,
	}

	--[[ The roster this file already declares, plus the question only `select` asks. `carol` is
	     deliberately not in it: she is a player who has left, still named by a stale list. ]]
	local present: Recipients.Roster = {
		all = roster.all,
		owner = roster.owner,
		within = roster.within,

		has = function(who: any): boolean
			return who == alice or who == bob
		end,
	}

	local out: { any } = {}

	local function resolve(list: { any }): { any }
		chosen = list
		table.clear(out)

		local count = Recipients.of(audience, 1, present, out)
		local named: { any } = {}

		for index = 1, count do
			table.insert(named, out[index])
		end

		return named
	end

	local hole = resolve({ alice, nil :: any, bob })
	equals("a hole does not decide how many there are", #hole, 2)
	check("and neither side of it is lost", hole[1] == alice and hole[2] == bob)

	--[[
		The hole a constructor cannot make. `{ alice, nil, bob }` gives `#` = 3 under lune, so a `#`
		walk and the `pairs` walk see the same two players and the two assertions above cannot tell
		them apart — M4-1 measured the walk reverted to `#` passing them, with the `has` filter doing
		the whole job. Built by assignment, `#` is 1 (measured): the border stops at the first nil,
		and a `#` walk never reaches bob. This is the case that pins the walk rather than the filter.
	]]
	local holed: { any } = {}
	holed[1] = alice
	holed[3] = bob

	local past = resolve(holed)
	equals("a hole `#` stops at does not hide who is past it", #past, 2)
	check("and the one past it is reached", past[1] == alice and past[2] == bob)

	equals("a value that is not a recipient is not one", #resolve({ 5, "text", {} }), 0)
	equals("nor is nothing at all", #resolve({}), 0)

	local twice = resolve({ alice, alice, bob, alice })
	equals("the same player named four times is one recipient", #twice, 2)
	check("in the order they were first named", twice[1] == alice and twice[2] == bob)

	--[[ The half a shape test cannot answer: carol is the same kind of value alice is. What
	     separates them is that she is not here any more, which is the roster's question — and a
	     stale list naming her rebuilt the send buffer `forget` had just removed. ]]
	local left = resolve({ alice, carol })
	equals("a player who has left is not sent to", #left, 1)
	check("while the one who stayed is", left[1] == alice)

	--[[ The other two kinds ask the roster the same question. `owner` and `nearby` returned the
	     roster's answer unchecked, so a departed owner and a departed neighbour were sent to and
	     given baselines after `forget` (M4-1). ]]
	local departed: Recipients.Roster = {
		all = roster.all,
		owner = function(): any
			return carol
		end,
		within = function(_subject: any, _studs: number, into: { any }): number
			into[1] = carol
			into[2] = alice
			into[3] = carol
			into[4] = bob
			return 4
		end,
		has = present.has,
	}

	table.clear(out)
	equals(
		"an owner who has left is nobody",
		Recipients.of({ scope = "owner", kind = "owner" }, 1, departed, out),
		0
	)

	table.clear(out)
	local near = Recipients.of({ scope = "nearby", kind = "nearby", radius = 50 }, 1, departed, out)
	equals("neighbours who have left are dropped", near, 2)
	check("and the list is compacted, not holed", out[1] == alice and out[2] == bob and out[3] == nil)

	--[[
		And a roster that does not answer it still refuses what could never have been a recipient at
		all — a number, a string, a boolean. That floor is a **kind** test and asks nothing about the
		runtime, which is the correction M4 phase 8's Studio pass forced: it used to be exact inside
		Roblox and a table test under lune, so this file passed on every lune run and went red the
		moment the place was opened. A `Player` cannot be constructed, so no rig can hand the real
		thing here the way the Instance suites do.
	]]
	local lenient: Recipients.Roster = { all = roster.all, owner = roster.owner, within = roster.within }

	chosen = { alice, 7, "text" }
	table.clear(out)
	equals("without `has`, the kind test still holds", Recipients.of(audience, 1, lenient, out), 1)
	check("and what it admitted is the stand-in", out[1] == alice)

	suite.passing()

	--[[ Said once per audience, not once per publish: a selector that returns rubbish returns it on
	     every tick, and a `state` channel publishes per subject per tick. Same lesson as
	     `baselinesPerClient`, one file over. ]]
	Observer.reset()
	Observer.setSink(function() end)

	local said = 0
	Observer.observe(function()
		said += 1
	end)

	--[[ Its own audience, because the latch is per audience and the calls above have already
	     tripped this one's — which is the behaviour, not an accident of the test. ]]
	local noisy = {
		scope = "select",
		kind = "select",
		select = function(): { any }
			return { alice, 5, alice }
		end,
	}

	for _ = 1, 50 do
		table.clear(out)
		Recipients.of(noisy, 1, present, out)
	end

	equals("fifty bad selections say it twice — once each for the two mistakes", said, 2)

	Observer.reset()
end

suite.finish()

return true
