--!strict

--[[
	The handshake, under lune.

		lune run tests/protocol_runtime

	Two claims are tested here and they pull in opposite directions. The hash has to **move** when
	anything that decides how bytes are read changes — that is the whole point, and it did not move
	before M3 phase 5. And it has to **stay still** when something only one side enforces changes,
	because a hash that moves when the server tunes a rate limit is a hash that forces a client
	redeploy for a server-side edit, which teaches games to stop tuning rate limits.
]]

local Batch = require("../src/transport/Batch")
local Buffer = require("../src/codec/Buffer")
local Driver = require("../src/transport/Driver")
local Inbound = require("../src/transport/Inbound")
local Ir = require("../src/codec/Ir")
local Link = require("../src/transport/Link")
local Namespace = require("../src/api/Namespace")
local Observer = require("../src/api/Observer")
local Outbound = require("../src/transport/Outbound")
local Protocol = require("../src/api/Protocol")
local Recipients = require("../src/transport/Recipients")
local nw = require("../src/netweave")
local t = require("../src/types")

local failures = 0

local function fail(message: string)
	failures += 1
	print(`FAIL  {message}`)
end

local function check(name: string, condition: boolean)
	if not condition then
		fail(name)
	end
end

local function equals(name: string, actual: any, expected: any)
	if actual ~= expected then
		fail(`{name}: expected {tostring(expected)}, got {tostring(actual)}`)
	end
end

local function differs(name: string, a: any, b: any)
	if a == b then
		fail(`{name}: both were {tostring(a)}`)
	end
end

local allows = nw.policy(function()
	return function()
		return nw.allow()
	end
end)

--[[ Declare, seal, take the hash, reset. A channel record carries its qualified name once it is
     declared, so every case builds its own. ]]
--[[ The builder returns `any` rather than `{ [string]: any }`: a sealed table literal is not a
     subtype of an indexer type under the new solver, and every case here is a literal. ]]
local function hashOf(build: () -> any): number
	Namespace.reset()
	Namespace.declare("probe", build())

	local hash = Namespace.protocol().hash

	Namespace.reset()
	return hash
end

local function signatureOf(build: () -> any): string
	Namespace.reset()
	local declared = Namespace.declare("probe", build())
	Namespace.seal()

	local names: { string } = {}
	local byName: { [string]: any } = {}

	for _, channel in declared.channels do
		table.insert(names, channel.qualified)
		byName[channel.qualified] = channel
	end

	table.sort(names)

	local text = Protocol.signature(names, byName)

	Namespace.reset()
	return text
end

-- ---------------------------------------------------------------------------------------------
-- The change that used to be invisible
-- ---------------------------------------------------------------------------------------------

do
	--[[
		One field, `t.u8` to `t.u16`, and nothing else.

		This is D-7's case. Under the name-only hash both sides computed the same number, agreed,
		and then refused each other on every packet for the rest of the session with nothing saying
		why. The old hash is recomputed below so the correction is measured rather than asserted.
	]]
	local narrow = hashOf(function()
		return { shot = nw.signal({ data = t.struct({ seq = t.u8 }), rate = 20 }) }
	end)

	local wide = hashOf(function()
		return { shot = nw.signal({ data = t.struct({ seq = t.u16 }), rate = 20 }) }
	end)

	differs("widening one field moves the hash", narrow, wide)

	--[[ The hash netweave used to compute, rebuilt here: FNV-1a over the sorted qualified names.
	     Both declarations produce the string "probe.shot", so both produce this number. ]]
	local function overNames(names: { string }): number
		local text = table.concat(names, "\n")
		local hash = 2166136261

		for index = 1, #text do
			hash = bit32.bxor(hash, string.byte(text, index))
			hash = bit32.band(hash * 16777619, 0xFFFFFFFF)
		end

		return hash
	end

	equals(
		"and the hash it replaced could not tell them apart",
		overNames({ "probe.shot" }),
		overNames({ "probe.shot" })
	)
end

do
	--[[ Every other shape of change that reaches the wire. Each pair differs in exactly one thing. ]]
	local cases: { { name: string, a: () -> any, b: () -> any } } = {
		{
			name = "a field renamed",
			a = function()
				return { s = nw.signal({ data = t.struct({ seq = t.u8 }), rate = 20 }) }
			end,
			b = function()
				return { s = nw.signal({ data = t.struct({ tick = t.u8 }), rate = 20 }) }
			end,
		},
		{
			name = "a field added",
			a = function()
				return { s = nw.signal({ data = t.struct({ seq = t.u8 }), rate = 20 }) }
			end,
			b = function()
				return { s = nw.signal({ data = t.struct({ seq = t.u8, hp = t.u8 }), rate = 20 }) }
			end,
		},
		{
			name = "a range narrowed, which narrows the storage",
			a = function()
				return { s = nw.signal({ data = t.struct({ n = t.u16 }), rate = 20 }) }
			end,
			b = function()
				return { s = nw.signal({ data = t.struct({ n = t.u16(0, 200) }), rate = 20 }) }
			end,
		},
		{
			name = "an array bound raised",
			a = function()
				return { s = nw.signal({ data = t.struct({ a = t.array(t.u8, 0, 4) }), rate = 20 }) }
			end,
			b = function()
				return { s = nw.signal({ data = t.struct({ a = t.array(t.u8, 0, 5) }), rate = 20 }) }
			end,
		},
		{
			name = "an enum variant added",
			a = function()
				return {
					s = nw.signal({ data = t.struct({ e = t.enum({ a = true, b = true }) }), rate = 20 }),
				}
			end,
			b = function()
				return {
					s = nw.signal({
						data = t.struct({ e = t.enum({ a = true, b = true, c = true }) }),
						rate = 20,
					}),
				}
			end,
		},
		{
			name = "an enum variant renamed",
			a = function()
				return {
					s = nw.signal({ data = t.struct({ e = t.enum({ a = true, b = true }) }), rate = 20 }),
				}
			end,
			b = function()
				return {
					s = nw.signal({ data = t.struct({ e = t.enum({ a = true, z = true }) }), rate = 20 }),
				}
			end,
		},
		{
			name = "a field made optional",
			a = function()
				return { s = nw.signal({ data = t.struct({ n = t.u8 }), rate = 20 }) }
			end,
			b = function()
				return { s = nw.signal({ data = t.struct({ n = t.optional(t.u8) }), rate = 20 }) }
			end,
		},
		{
			name = "a channel renamed",
			a = function()
				return { s = nw.signal({ data = t.struct({ n = t.u8 }), rate = 20 }) }
			end,
			b = function()
				return { other = nw.signal({ data = t.struct({ n = t.u8 }), rate = 20 }) }
			end,
		},
		{
			name = "a channel's class changed",
			a = function()
				return { s = nw.signal({ data = t.struct({ n = t.u8 }), rate = 20 }) }
			end,
			b = function()
				return { s = nw.intent({ data = t.struct({ n = t.u8 }), rate = 20 }) }
			end,
		},
		{
			name = "a query's returns changed, with its args untouched",
			a = function()
				return {
					q = nw.query({
						args = t.u8,
						returns = t.struct({ v = t.u8 }),
						rate = 2,
						timeout = 5,
						authorize = allows,
					}),
				}
			end,
			b = function()
				return {
					q = nw.query({
						args = t.u8,
						returns = t.struct({ v = t.u16 }),
						rate = 2,
						timeout = 5,
						authorize = allows,
					}),
				}
			end,
		},

		--[[
			A default is read on one side and never sent, so the hash is the only place two peers'
			defaults meet — and the two defaults that a truthiness test loses are the two most
			likely to be declared. With `if node.default` in place of `~= nil`, a peer declaring
			`t.optional(t.boolean, false)` and one declaring `t.optional(t.boolean)` hash the same
			and then disagree on every absent field, one reading `false` and the other `nil`, with
			the handshake having said they agree (issue #14). `0` is the same pair for a build that
			takes zero for absent.
		]]
		{
			name = "an optional given a default of false",
			a = function()
				return { s = nw.signal({ data = t.struct({ on = t.optional(t.boolean) }), rate = 20 }) }
			end,
			b = function()
				return { s = nw.signal({ data = t.struct({ on = t.optional(t.boolean, false) }), rate = 20 }) }
			end,
		},
		{
			name = "an optional given a default of 0",
			a = function()
				return { s = nw.signal({ data = t.struct({ n = t.optional(t.u8) }), rate = 20 }) }
			end,
			b = function()
				return { s = nw.signal({ data = t.struct({ n = t.optional(t.u8, 0) }), rate = 20 }) }
			end,
		},
		{
			name = "a default of false against a default of true",
			a = function()
				return { s = nw.signal({ data = t.struct({ on = t.optional(t.boolean, false) }), rate = 20 }) }
			end,
			b = function()
				return { s = nw.signal({ data = t.struct({ on = t.optional(t.boolean, true) }), rate = 20 }) }
			end,
		},
	}

	for _, case in cases do
		differs(case.name, hashOf(case.a), hashOf(case.b))
	end
end

-- ---------------------------------------------------------------------------------------------
-- What must not move it
-- ---------------------------------------------------------------------------------------------

do
	--[[
		Server-side policy, all of it. A hash that moved for these would mean a client redeploy every
		time a rate limit is tuned, which is a good way to make sure rate limits are never tuned.
	]]
	local baseline = hashOf(function()
		return {
			s = nw.signal({ data = t.struct({ n = t.u8 }), rate = 20 }),
			e = nw.event({ data = t.struct({ n = t.u8 }), audience = nw.audience.everyone }),
		}
	end)

	equals(
		"the rate does not move the hash",
		hashOf(function()
			return {
				s = nw.signal({ data = t.struct({ n = t.u8 }), rate = 500 }),
				e = nw.event({ data = t.struct({ n = t.u8 }), audience = nw.audience.everyone }),
			}
		end),
		baseline
	)

	equals(
		"nor the burst",
		hashOf(function()
			return {
				s = nw.signal({ data = t.struct({ n = t.u8 }), rate = 20, burst = 40 }),
				e = nw.event({ data = t.struct({ n = t.u8 }), audience = nw.audience.everyone }),
			}
		end),
		baseline
	)

	equals(
		"nor the audience",
		hashOf(function()
			return {
				s = nw.signal({ data = t.struct({ n = t.u8 }), rate = 20 }),
				e = nw.event({ data = t.struct({ n = t.u8 }), audience = nw.audience.nearby(120) }),
			}
		end),
		baseline
	)

	equals(
		"nor whether the channel is unreliable",
		hashOf(function()
			return {
				s = nw.signal({ data = t.struct({ n = t.u8 }), rate = 20, unreliable = true }),
				e = nw.event({ data = t.struct({ n = t.u8 }), audience = nw.audience.everyone }),
			}
		end),
		baseline
	)

	--[[ Field order in the literal. Both peers sort before writing (`WIRE-FORMAT.md` §5), so two
	     declarations that differ only in the order they were typed are the same protocol — and if
	     they were not, the hash would be a coin flip on table iteration order. ]]
	equals(
		"nor the order the fields were written in",
		hashOf(function()
			return { s = nw.signal({ data = t.struct({ a = t.u8, b = t.u16, c = t.boolean }), rate = 20 }) }
		end),
		hashOf(function()
			return { s = nw.signal({ data = t.struct({ c = t.boolean, b = t.u16, a = t.u8 }), rate = 20 }) }
		end)
	)

	--[[ And the same declaration twice. A hash that is not reproducible is not a handshake. ]]
	local function twice()
		return {
			s = nw.signal({ data = t.struct({ n = t.u8, s = t.string(0, 32) }), rate = 20 }),
			q = nw.query({
				args = t.u8,
				returns = t.struct({ v = t.u16 }),
				rate = 2,
				timeout = 5,
				authorize = allows,
			}),
		}
	end

	equals("the same declarations hash the same", hashOf(twice), hashOf(twice))
end

-- ---------------------------------------------------------------------------------------------
-- The hand-kept attribute list
-- ---------------------------------------------------------------------------------------------

do
	--[[
		`Protocol` lists the node attributes that reach the signature rather than walking whatever a
		`Node` happens to carry, because most of what a node carries is a derived position. A list is
		the shape that drifts — the phase 4 audit found `Config`'s limit list missing an entry — so
		this changes each one in turn on a lowered node and asserts the signature notices.
	]]
	local attributes: { [string]: any } = {
		bits = 3,
		fixedSize = 99,
		instances = 7,
		storage = "u32",
		min = -5,
		max = 12345,
		unit = true,
		class = "BasePart",
		lengthStorage = "u16",
		count = 42,
		step = 0.25,
		utf8 = true,
		pattern = "%d+",
		--[[ `t.u53` against `t.f64(0, 2^53)`: same storage, one refuses a fraction (M4-1). ]]
		whole = true,
		--[[ A literal is nothing on the wire, so the signature is the only place the two peers'
		     values meet (`PLAN-M5` phase 5). ]]
		literal = "v3",
		default = 16,
	}

	--[[ The compact cframe reaches the hash through `bits`, `fixedSize` and the component walk, so
	     it needs no attribute of its own: the two declarations differ on all three. ]]
	differs(
		"a compact cframe is not a bare one",
		Protocol.signatureOf({
			qualified = "probe.s",
			class = "signal",
			codec = { layout = Ir.lower(t.cframe(t.i16(-2048, 2048))) },
		}),
		Protocol.signatureOf({
			qualified = "probe.s",
			class = "signal",
			codec = { layout = Ir.lower(t.cframe) },
		})
	)

	local function channelWith(mutate: ((Ir.Node) -> ())?): any
		local layout = Ir.lower(t.struct({ n = t.u8, s = t.string(0, 32) }))

		if mutate then
			mutate(layout.root)
		end

		return {
			qualified = "probe.s",
			class = "signal",
			codec = { layout = layout },
		}
	end

	local baseline = Protocol.signatureOf(channelWith(nil))

	for name, value in attributes do
		local moved = Protocol.signatureOf(channelWith(function(root: Ir.Node)
			(root :: any)[name] = value
		end))

		differs(`the signature covers node.{name}`, moved, baseline)
	end

	--[[ A nested node too, not only the root: the walk has to reach into `fields`. ]]
	local nested = Protocol.signatureOf(channelWith(function(root: Ir.Node)
		local fields = root.fields :: { Ir.Field }
		(fields[1].node :: any).storage = "u32"
	end))

	differs("and reaches a field's own node", nested, baseline)
end

-- ---------------------------------------------------------------------------------------------
-- The signature is readable
-- ---------------------------------------------------------------------------------------------

do
	--[[ A hash that differs says nothing about why. Two peers print this and the line that differs
	     is the declaration that differs, which is the only affordance a deploy skew needs. ]]
	local text = signatureOf(function()
		return { s = nw.signal({ data = t.struct({ seq = t.u16 }), rate = 20 }) }
	end)

	check("the signature names the channel", string.find(text, "probe.s", 1, true) ~= nil)
	check("and its class", string.find(text, "signal", 1, true) ~= nil)
	check("and the field", string.find(text, "seq:", 1, true) ~= nil)
	check("and the storage that field lowered to", string.find(text, "storage=u16", 1, true) ~= nil)
	check("and the framing", string.find(text, "static", 1, true) ~= nil)

	equals("hex is eight digits and a prefix", Protocol.hex(0x1a2b3c4d), "0x1a2b3c4d")
	equals("padded", #Protocol.hex(1), 10)
end

do
	--[[ The same text, through the public surface. A signature nobody can reach from `nw` is not an
	     affordance, and "the hashes do not match" without it is a dead end. ]]
	Namespace.reset()
	Namespace.declare("probe", {
		s = nw.signal({ data = t.struct({ seq = t.u16 }), rate = 20 }),
	})

	local text = nw.signature()

	check("nw.signature names the channel", string.find(text, "probe.s|signal", 1, true) ~= nil)
	check("and the storage its field lowered to", string.find(text, "storage=u16", 1, true) ~= nil)

	Namespace.reset()
end

do
	--[[
		The ceiling a map or a set reports, read where a game reads it. Issue #3 was filed from this
		text: a map keyed by `t.boolean` printed `counted/nil/131072/`, because nothing could tell
		`ceiling` that a map holds fewer than the 65,535 entries its count can express. The line is
		`framing/fixedSize/maxSize/`, so the third number is the one a peer's claimed length is
		refused against.
	]]
	Namespace.reset()
	Namespace.declare("probe", {
		bounded = nw.signal({ data = t.map(t.u16, t.u8, 0, 8), rate = 20 }),
		picked = nw.signal({ data = t.set(t.u16, 0, 16), rate = 20 }),
		sided = nw.signal({ data = t.map(t.boolean, t.u8), rate = 20 }),
		slots = nw.signal({ data = t.set(t.enum({ head = true, body = true, feet = true })), rate = 20 }),
		--[[ The control: a key the schema cannot count is still bounded by the count alone. ]]
		named = nw.signal({ data = t.map(t.string(1, 8), t.u8), rate = 20 }),
	})

	local text = nw.signature()

	local function lineOf(name: string): string
		local at = string.find(text, `probe.{name}|signal`, 1, true)
		local line = if at then string.match(text, "data=[^:]*", at) else nil

		return line or `(no data line for {name})`
	end

	equals("a bounded map reports its count and eight entries", lineOf("bounded"), "data=counted/nil/25/0")
	equals("a bounded set reports its count and sixteen", lineOf("picked"), "data=counted/nil/33/0")
	equals("a boolean-keyed map reports two entries", lineOf("sided"), "data=counted/nil/6/0")
	equals("a set of an enum reports one per variant", lineOf("slots"), "data=counted/nil/5/0")
	equals("and a string-keyed map is where it was", lineOf("named"), "data=counted/nil/655352/0")

	Namespace.reset()
end

-- ---------------------------------------------------------------------------------------------
-- The control packet
-- ---------------------------------------------------------------------------------------------

local Ping: any = nil
local byId: { [number]: any } = {}

do
	Namespace.reset()

	local declared = Namespace.declare("probe", {
		ping = nw.signal({ data = t.struct({ seq = t.u8 }), rate = 100 }),
	})

	Namespace.seal()

	Ping = declared.channels.ping
	byId[Ping.id] = Ping
end

type Record = { kind: string, value: any }

local function sinkOf(record: { Record }): Batch.Sink
	return {
		resolve = function(id: number): any
			return byId[id]
		end,

		answers = true,

		--[[ Never reached: this file declares no replicated channel. Present because `Sink` is a
		     closed type, and a stub that raises says so louder than one that quietly does nothing. ]]
		change = function()
			error("protocol_runtime declares no replicated channel")
		end,

		resync = function()
			error("protocol_runtime declares no replicated channel")
		end,

		admit = function(): (string?, Observer.Stage?)
			return nil, "budget"
		end,

		deliver = function(_channel: any, value: any)
			table.insert(record, { kind = "deliver", value = value.seq })
		end,

		reply = function()
			table.insert(record, { kind = "reply", value = 0 })
		end,

		hello = function(hash: number)
			table.insert(record, { kind = "hello", value = hash })
		end,

		refuse = function(_channel: any?, stage: string, reason: string)
			table.insert(record, { kind = "refuse", value = `{stage}: {reason}` })
		end,
	}
end

do
	local record: { Record } = {}

	Buffer.load(nil)
	Batch.writeHello(0xdeadbeef)

	equals("a hello is a version byte, id 0, a kind, a length and four bytes", buffer.len((Buffer.take())), 8)

	Buffer.load(nil)
	Batch.writeHello(0xdeadbeef)
	Batch.writePacket(Ping, { seq = 5 })

	local packed = Buffer.take()

	equals("and it batches with what follows it", buffer.len(packed), 10)

	Batch.read(packed, nil, sinkOf(record))

	equals("two packets came out", #record, 2)
	equals("the hello first", record[1].kind, "hello")
	equals("carrying the hash", record[1].value, 0xdeadbeef)
	equals("and the packet behind it decoded", record[2].value, 5)
end

do
	--[[
		A control kind this build has never heard of.

		Reserved id 0 is meant to carry "whatever v2 needs", and a reserved slot that cannot be
		extended without breaking every v1 reader is not reserved for anything. The length prefix is
		what makes the unknown one steppable, so this writes one by hand and checks the batch
		survives it.
	]]
	local record: { Record } = {}

	Buffer.load(nil)
	Buffer.writeU8(Batch.VERSION)
	Buffer.writeVarint(0)
	Buffer.writeU8(99)
	Buffer.writeVarint(3)
	Buffer.writeU8(1)
	Buffer.writeU8(2)
	Buffer.writeU8(3)
	Batch.writePacket(Ping, { seq = 6 })

	local packed = Buffer.take()

	Batch.read(packed, nil, sinkOf(record))

	equals("the unknown kind was reported and stepped over", #record, 2)
	equals("reported", record[1].kind, "refuse")
	check("naming the kind", string.find(tostring(record[1].value), "control kind 99", 1, true) ~= nil)
	equals("and the packet behind it still arrived", record[2].value, 6)
end

do
	--[[ A control packet whose declared body runs off the end. There is nothing behind it to
	     resynchronise on, so the batch stops — the same rule as a length that overruns. ]]
	local record: { Record } = {}

	Buffer.load(nil)
	Buffer.writeU8(Batch.VERSION)
	Buffer.writeVarint(0)
	Buffer.writeU8(Batch.HELLO)
	Buffer.writeVarint(200)
	Buffer.writeU32(1)

	local packed = Buffer.take()
	local survived = pcall(Batch.read, packed, nil, sinkOf(record))

	check("an overrunning control body does not raise", survived)
	equals("it is refused", #record, 1)
	equals("at parse", record[1].kind, "refuse")
	check("naming the overrun", string.find(tostring(record[1].value), "past the batch", 1, true) ~= nil)
end

-- ---------------------------------------------------------------------------------------------
-- Agreement
-- ---------------------------------------------------------------------------------------------

do
	local alice = { name = "alice" }
	local bob = { name = "bob" }

	local announced: { any } = {}
	local mine = 0x11223344

	local agreement = Protocol.new({
		hash = function(): number
			return mine
		end,

		announce = function(who: any?)
			table.insert(announced, who)
		end,

		isServer = true,
	})

	check("a peer that has said nothing is accepted", agreement.verdict(alice) == nil)
	equals("and nothing was announced at it", #announced, 0)

	agreement.greet(alice, mine)
	check("a peer that agrees is accepted", agreement.verdict(alice) == nil)
	equals("and is not answered", #announced, 0)

	agreement.greet(bob, 0x99999999)

	local verdict = agreement.verdict(bob)
	check("a peer that disagrees is refused", verdict ~= nil)
	check("the reason carries their hash", string.find(verdict or "", "0x99999999", 1, true) ~= nil)
	check("and this one's", string.find(verdict or "", "0x11223344", 1, true) ~= nil)
	equals("the server answers a mismatch so the other console says so too", #announced, 1)
	equals("addressed to the peer that got it wrong", announced[1], bob)

	check("and the peer that agreed is untouched", agreement.verdict(alice) == nil)

	--[[
		A hello flood, which is the cheapest thing a client can send that makes the server work.

		Id 0 is read before `sink.admit` — resolving it would fail, and that failure would be the
		unrecoverable one — so nothing charges a hello a rate. Every mismatched one used to build a
		fresh reason and answer with a hello of this peer's own; an external review measured 300 in
		one 2,101-byte batch costing 300 replies and 76 KB (M3 phase 9). A peer already known to be
		wrong is not re-judged now, whether it repeats itself or rotates its hash, because the only
		thing that lifts a refusal is a hash that agrees.
	]]
	for index = 1, 300 do
		agreement.greet(bob, if index % 2 == 0 then 0x99999999 else 0x12345678 + index)
	end

	equals("three hundred more hellos are answered no more", #announced, 1)
	check("and the verdict still stands", agreement.verdict(bob) ~= nil)
	check("naming the hash they first claimed", string.find(verdict or "", "0x99999999", 1, true) ~= nil)

	--[[ A rejoin on a fixed build. The refusal is per peer and is cleared, not sticky. ]]
	agreement.greet(bob, mine)
	check("agreeing later clears the refusal", agreement.verdict(bob) == nil)

	--[[
		The refusal is cleared; that the peer was judged is not (M6 audit TRACK-1, API-1,
		TRANSPORT-2).

		The flood above is bounded by "a peer already refused is not judged again", and the line
		above this comment is how a peer stops being refused. So right, wrong, right, wrong was a
		first offence every time: a reason built and an answer written per pair, and the answer is
		this peer's hello and whole digest. Wrong again after agreeing, a peer is refused again —
		under the sentence it already has, which costs a table write and tells nobody anything new.

		Confirmed to fail on the pre-fix `greet`, which cleared everything on an agreeing hash:

			FAIL  wrong again after agreeing, no second reason is built
			FAIL  the sentence is the one it was first given
			FAIL  and it is answered no more: expected 1, got 2
			FAIL  three hundred alternations are answered no more: expected 1, got 302
			FAIL  and build no reason: expected 0, got 300
	]]
	local again = agreement.greet(bob, 0x77777777)

	check("wrong again after agreeing, the peer is refused again", agreement.verdict(bob) ~= nil)
	check("wrong again after agreeing, no second reason is built", again == nil)
	check("the sentence is the one it was first given", agreement.verdict(bob) == verdict)
	equals("and it is answered no more", #announced, 1)

	local rebuilt = 0

	for index = 1, 300 do
		agreement.greet(bob, mine)
		check("each agreeing hello is accepted", agreement.verdict(bob) == nil)

		if agreement.greet(bob, 0x40000000 + index) ~= nil then
			rebuilt += 1
		end

		check("and each wrong one refused", agreement.verdict(bob) == verdict)
	end

	equals("three hundred alternations are answered no more", #announced, 1)
	equals("and build no reason", rebuilt, 0)

	--[[ Per peer: one peer's history is not another's, and alice — who has only ever agreed — is
	     answered the first time she does not. ]]
	check("a peer wrong for the first time is given a reason", agreement.greet(alice, 0x99999999) ~= nil)
	equals("and an answer of its own", #announced, 2)
	equals("addressed to it", announced[2], alice)

	--[[ For as long as it is connected: the judgment leaves with the peer, so whoever arrives under
	     that key next is told what is wrong like anybody else. ]]
	agreement.forget(bob)
	check("a peer that left is not refused", agreement.verdict(bob) == nil)
	check("and coming back wrong, is given a reason again", agreement.greet(bob, 0x99999999) ~= nil)
	equals("and an answer", #announced, 3)

	--[[ A judgment is about this peer's own protocol. Only `Namespace.reset()` moves that — a test,
	     never a peer — and a peer that disagrees with what was declared after it is owed an answer
	     about that, not the old sentence naming a hash this peer no longer has. ]]
	mine = 0x55667788

	local renewed = agreement.greet(bob, 0x99999999)

	check("against another hash of this peer's own, the peer is judged afresh", renewed ~= nil)
	check(
		"with the reason naming the hash it has now",
		string.find(renewed or "", "0x55667788", 1, true) ~= nil
	)
	equals("and answered", #announced, 4)
end

-- ---------------------------------------------------------------------------------------------
-- Naming the namespace a mismatch is in (PLAN-M5 D-7)
-- ---------------------------------------------------------------------------------------------

--[[
	Two hashes say that two builds disagree. The per-namespace digest beside the hello says where,
	which is what the person at the console can act on. Confirmed to fail on the pre-fix tree by
	absence: `Protocol.difference`, `namespaces` on the protocol and `digest` on the agreement did not
	exist, and the reason named two hashes and nothing else.
]]

do
	--[[ The protocol's own digest: one entry per namespace, in name order, and a change inside one
	     namespace moves that entry alone. ]]
	local function digestOf(declaration: { [string]: { [string]: any } }): Protocol.Protocol
		local names: { string } = {}
		local byName: { [string]: any } = {}

		for space, channels in declaration do
			for key, channel in channels do
				local qualified = `{space}.{key}`
				table.insert(names, qualified)
				byName[qualified] = channel
			end
		end

		table.sort(names)
		return Protocol.digest(names, byName)
	end

	local base = digestOf({
		combat = { fire = nw.signal({ data = t.u8, rate = 1 }), aim = nw.signal({ data = t.u16, rate = 1 }) },
		vault = { open = nw.signal({ data = t.u8, rate = 1 }) },
	})

	equals("one digest entry per namespace", #base.namespaces, 2)
	equals("in name order", base.namespaces[1].name, "combat")
	equals("and the second", base.namespaces[2].name, "vault")

	local widened = digestOf({
		combat = { fire = nw.signal({ data = t.u8, rate = 1 }), aim = nw.signal({ data = t.u32, rate = 1 }) },
		vault = { open = nw.signal({ data = t.u8, rate = 1 }) },
	})

	check("the whole hash moves when a channel widens", widened.hash ~= base.hash)
	check("and so does its namespace's", widened.namespaces[1].hash ~= base.namespaces[1].hash)
	equals("while the other namespace's does not", widened.namespaces[2].hash, base.namespaces[2].hash)

	--[[ The three shapes a difference takes, each said from this peer's side. ]]
	local missing = digestOf({
		combat = { fire = nw.signal({ data = t.u8, rate = 1 }), aim = nw.signal({ data = t.u16, rate = 1 }) },
	})

	local fromBase = Protocol.difference(base.namespaces, missing.namespaces) or ""
	check("a namespace only this peer declares is named", string.find(fromBase, '"vault"', 1, true) ~= nil)
	check("as this peer's", string.find(fromBase, "this peer declares", 1, true) ~= nil)

	local fromMissing = Protocol.difference(missing.namespaces, base.namespaces) or ""
	check("and from the other side it is the peer's", string.find(fromMissing, '"vault"', 1, true) ~= nil)
	check("said so", string.find(fromMissing, "the peer declares", 1, true) ~= nil)

	local inside = Protocol.difference(base.namespaces, widened.namespaces) or ""
	check(
		"a channel differing inside a shared namespace names the namespace",
		string.find(inside, '"combat"', 1, true) ~= nil
	)
	check("and says it is inside", string.find(inside, "inside the namespace", 1, true) ~= nil)

	check(
		"two identical digests differ nowhere",
		Protocol.difference(base.namespaces, base.namespaces) == nil
	)

	--[[ Through the agreement: a refused peer's reason is rewritten once, the second and the three
	     hundredth digest are not decoded, and ~~agreeing later clears the name with the refusal~~
	     agreeing later clears the refusal and keeps the name. Clearing both is what let a hello
	     that agrees buy the next digest a decode (M6 audit TRACK-1, API-1). ]]
	local bob = { name = "bob" }
	local announced = 0

	local agreement = Protocol.new({
		hash = function(): number
			return base.hash
		end,

		announce = function()
			announced += 1
		end,

		namespaces = function()
			return base.namespaces
		end,

		isServer = true,
	})

	check("a peer that has not said hello is not wanted", not agreement.wants(bob))
	check("and its digest changes nothing", agreement.digest(bob, missing.namespaces) == nil)

	agreement.greet(bob, missing.hash)
	check("a refused peer's digest is wanted", agreement.wants(bob))
	check("until it arrives", string.find(agreement.verdict(bob) or "", '"vault"', 1, true) == nil)

	local named = agreement.digest(bob, missing.namespaces)
	check(
		"the first digest names the namespace",
		named ~= nil and string.find(named, '"vault"', 1, true) ~= nil
	)
	check("and the verdict is that reason from now on", agreement.verdict(bob) == named)
	check("and no further digest is wanted", not agreement.wants(bob))

	for _ = 1, 300 do
		check("nor changes anything", agreement.digest(bob, widened.namespaces) == nil)
	end

	check(
		"the reason still names the first one",
		string.find(agreement.verdict(bob) or "", '"vault"', 1, true) ~= nil
	)
	equals("and the answer was one hello, not three hundred", announced, 1)

	agreement.greet(bob, base.hash)
	check("agreeing clears the refusal", agreement.verdict(bob) == nil)
	check("and a peer that agrees has no digest wanted of it", not agreement.wants(bob))

	--[[ Confirmed to fail on the pre-fix `greet`:

			FAIL  wrong again, it is refused under the reason that named the namespace
			FAIL  and no second digest is wanted of it
			FAIL  nor would one change anything
			FAIL  and all of it was answered once: expected 1, got 2
	]]
	agreement.greet(bob, widened.hash)
	check(
		"wrong again, it is refused under the reason that named the namespace",
		agreement.verdict(bob) == named
	)
	check("and no second digest is wanted of it", not agreement.wants(bob))
	check("nor would one change anything", agreement.digest(bob, widened.namespaces) == nil)
	equals("and all of it was answered once", announced, 1)

	--[[ A digest that did not parse arrives as nil, and is still the one the peer gets. It used not
	     to arrive at all, so nothing was spent and the next was decoded too — measured where that
	     happens, in `tests/hostile_runtime.luau`: two hundred decodes for a hundred malformed
	     bodies. Against the pre-fix `digest` this call is not a failed assertion but a raise,
	     `attempt to iterate over a nil value`: nothing handed it a nil, and it took none. ]]
	local carol = { name = "carol" }

	agreement.greet(carol, missing.hash)
	check("a refused peer's digest is wanted", agreement.wants(carol))
	check("one that did not parse names nothing", agreement.digest(carol, nil) == nil)
	check("and is the one this peer gets", not agreement.wants(carol))
	check(
		"so a well-formed one behind it is not looked at",
		agreement.digest(carol, missing.namespaces) == nil
	)
	check(
		"and the reason stays the two hashes",
		string.find(agreement.verdict(carol) or "", '"vault"', 1, true) == nil
			and string.find(agreement.verdict(carol) or "", Protocol.hex(missing.hash), 1, true) ~= nil
	)

	--[[ On the wire: a digest beside a hello round-trips, the packet behind it decodes, and a body
	     claiming more namespaces than a declaration can hold is refused rather than allocated. ]]
	local record: { Record } = {}
	local decoded: { Protocol.NamespaceDigest }? = nil
	local sink = sinkOf(record)

	sink.digest = function()
		decoded = Batch.readDigest()
	end

	Buffer.load(nil)
	Batch.writeHello(base.hash)
	Batch.writeDigest(base.namespaces)
	Batch.writePacket(Ping, { seq = 9 })

	Batch.read(Buffer.take(), nil, sink)

	check("the digest decodes", decoded ~= nil)
	equals("with both namespaces", if decoded then #decoded else 0, 2)
	equals("their names", if decoded then decoded[2].name else "", "vault")
	equals("and their hashes", if decoded then decoded[1].hash else 0, base.namespaces[1].hash)
	equals("and the packet behind it decoded", record[#record].value, 9)

	local many: { Protocol.NamespaceDigest } = {}
	for index = 1, 1025 do
		many[index] = { name = `n{index}`, hash = index }
	end

	decoded = nil
	Buffer.load(nil)
	Batch.writeDigest(many)
	Batch.read(Buffer.take(), nil, sink)
	check("a digest past the namespace bound is refused, not decoded", decoded == nil)

	agreement.greet(bob, 0x99999999)
	agreement.forget(bob)
	check("and leaving clears it", agreement.verdict(bob) == nil)

	--[[ All of it: whoever comes back under that key has a digest of its own to be named by. ]]
	check("a peer that came back wrong is given a reason", agreement.greet(bob, missing.hash) ~= nil)
	check("and its digest is wanted", agreement.wants(bob))
	check(
		"and names the namespace",
		string.find(agreement.digest(bob, missing.namespaces) or "", '"vault"', 1, true) ~= nil
	)
end

do
	--[[
		The namespace named is the one that differs, whatever order either list arrives in (issue 11).

		`protocol().namespaces` comes in channel order, and that is not name order: `-` sorts before
		`.`, so `a-b.x` is numbered before `a.x` and the list reads `a-b, a`. `difference` walked the
		two lists as if both were sorted by name, so with one peer missing `a-b` it paired `a-b`
		against `a`, decided `a` was the one out of place, and sent the reader to a namespace both
		peers declare.

		Confirmed to fail on the pre-fix walk: fourteen of the checks below, starting with
		`the peer lacks a-b, as declared: expected this peer declares "a-b", got: the peer declares a
		namespace "a" that this peer does not`.
	]]
	local function digestOf(declaration: { [string]: { [string]: any } }): { Protocol.NamespaceDigest }
		local names: { string } = {}
		local byName: { [string]: any } = {}

		for space, channels in declaration do
			for key, channel in channels do
				local qualified = `{space}.{key}`
				table.insert(names, qualified)
				byName[qualified] = channel
			end
		end

		table.sort(names)
		return Protocol.digest(names, byName).namespaces
	end

	local function reversed(list: { Protocol.NamespaceDigest }): { Protocol.NamespaceDigest }
		local out: { Protocol.NamespaceDigest } = {}

		for index = #list, 1, -1 do
			table.insert(out, list[index])
		end

		return out
	end

	local both = digestOf({
		a = { x = nw.signal({ data = t.u8, rate = 1 }) },
		["a-b"] = { x = nw.signal({ data = t.u8, rate = 1 }) },
	})

	equals("the premise: the digest is in channel order", both[1].name, "a-b")
	equals("which puts a after a-b", both[2].name, "a")

	local onlyA = digestOf({ a = { x = nw.signal({ data = t.u8, rate = 1 }) } })
	local onlyAB = digestOf({ ["a-b"] = { x = nw.signal({ data = t.u8, rate = 1 }) } })

	local widenedA = digestOf({
		a = { x = nw.signal({ data = t.u32, rate = 1 }) },
		["a-b"] = { x = nw.signal({ data = t.u8, rate = 1 }) },
	})

	local widenedAB = digestOf({
		a = { x = nw.signal({ data = t.u8, rate = 1 }) },
		["a-b"] = { x = nw.signal({ data = t.u32, rate = 1 }) },
	})

	--[[ Each case in all four arrangements of the two lists: the answer is a property of the two
	     sets, and a stale peer on the other end may send either order. ]]
	local function names(
		label: string,
		mine: { Protocol.NamespaceDigest },
		theirs: { Protocol.NamespaceDigest },
		namespace: string,
		phrase: string
	)
		type Arrangement = {
			order: string,
			mine: { Protocol.NamespaceDigest },
			theirs: { Protocol.NamespaceDigest },
		}

		local arrangements: { Arrangement } = {
			{ order = "as declared", mine = mine, theirs = theirs },
			{ order = "theirs reversed", mine = mine, theirs = reversed(theirs) },
			{ order = "mine reversed", mine = reversed(mine), theirs = theirs },
			{ order = "both reversed", mine = reversed(mine), theirs = reversed(theirs) },
		}

		for _, arrangement in arrangements do
			local reason = Protocol.difference(arrangement.mine, arrangement.theirs) or "nil"

			if
				string.find(reason, `"{namespace}"`, 1, true) == nil
				or string.find(reason, phrase, 1, true) == nil
			then
				fail(`{label}, {arrangement.order}: expected {phrase} "{namespace}", got: {reason}`)
			end
		end
	end

	names("the peer lacks a-b", both, onlyA, "a-b", "this peer declares")
	names("this peer lacks a-b", onlyA, both, "a-b", "the peer declares")
	names("the peer lacks a", both, onlyAB, "a", "this peer declares")
	names("this peer lacks a", onlyAB, both, "a", "the peer declares")
	names("a-b differs inside", both, widenedAB, "a-b", "inside the namespace")
	names("a differs inside", both, widenedA, "a", "inside the namespace")

	--[[ More than one difference: the first in name order, from either side and in any order, so
	     the two consoles point at the same namespace. ]]
	names("disjoint, from a", onlyA, onlyAB, "a", "this peer declares")
	names("disjoint, from a-b", onlyAB, onlyA, "a", "the peer declares")

	for _, arrangement in { { both, both }, { both, reversed(both) }, { reversed(both), both } } do
		check(
			"the same set in another order differs nowhere",
			Protocol.difference(arrangement[1], arrangement[2]) == nil
		)
	end

	--[[
		`theirs` is wire data (G4): `Batch.readDigest` bounds the count and the name length and
		nothing else, so duplicates, any order and any bytes reach `difference` as they were sent.
		None of them may raise, and each still yields a verdict a reader can follow.
	]]
	local function survives(label: string, theirs: { Protocol.NamespaceDigest }): string?
		local ok, reason = pcall(Protocol.difference, both, theirs)

		if not ok then
			fail(`{label}: difference raised: {tostring(reason)}`)
			return nil
		end

		return reason
	end

	check(
		"an empty list names this peer's first",
		string.find(survives("empty", {}) or "", '"a"', 1, true) ~= nil
	)

	local duplicated = survives("duplicates", { both[2], both[1], both[2], both[1], both[1] })
	check("duplicates of what agrees differ nowhere", duplicated == nil)

	--[[ The first entry of a name is the one compared; a peer contradicting itself further down has
	     said nothing this peer has to resolve. ]]
	local contradicted = survives("a contradicting duplicate", {
		both[1],
		both[2],
		{ name = "a", hash = bit32.bxor(both[2].hash, 1) },
	})
	check("a contradicting duplicate after an agreeing entry is not a difference", contradicted == nil)

	local strange = survives("strange names", {
		{ name = "", hash = 0 },
		{ name = '"', hash = 0 },
		{ name = "\0\255\n", hash = 0 },
		{ name = string.rep(".", 255), hash = 0 },
		both[1],
		both[2],
	})
	check("names no declaration could carry are the peer's, not a raise", strange ~= nil)

	--[[ The most a digest packet can carry: 1,024 entries, 255-byte names, in descending order with
	     this peer's two buried in the middle and repeated at the end. ]]
	local long: { Protocol.NamespaceDigest } = {}

	--[[ ~~The index last~~ The index first, so the name a reason shows — the first 64 bytes, since
	     the M6 audit's TRANSPORT-3 — still says which one it is. ]]
	for index = 1022, 1, -1 do
		table.insert(long, { name = string.format("%05d", index) .. string.rep("z", 250), hash = index })

		if index == 511 then
			table.insert(long, both[2])
			table.insert(long, both[1])
		end
	end

	equals("the long list is the bound", #long, 1024)

	local longest = survives("the longest list", long) or ""
	check(
		"the longest list names the first of the peer's own in name order",
		string.find(longest, '"00001' .. string.rep("z", 59) .. '..."', 1, true) ~= nil
			and string.find(longest, "the peer declares", 1, true) ~= nil
	)

	check("and against itself, differs nowhere", Protocol.difference(long, long) == nil)

	--[[ Through the agreement, which is how it arrives: the hostile list names something once and
	     the refusal stands. ]]
	local mallory = { name = "mallory" }

	local agreement = Protocol.new({
		hash = function(): number
			return 1
		end,

		announce = function() end,

		namespaces = function()
			return both
		end,

		isServer = true,
	})

	agreement.greet(mallory, 2)

	local ok, named = pcall(agreement.digest, mallory, long)
	check("the agreement does not raise on it", ok)
	check("and names a namespace", ok and type(named) == "string")
	check("and the peer stays refused", agreement.verdict(mallory) ~= nil and not agreement.wants(mallory))
end

do
	--[[ The client's side: one peer, no player, and `nil` is not a table key. ]]
	local agreement = Protocol.new({
		hash = function(): number
			return 7
		end,

		announce = function()
			fail("a client must not answer a mismatch; there is nobody it could tell")
		end,

		isServer = false,
	})

	agreement.greet(nil, 8)
	check("the client refuses a server it disagrees with", agreement.verdict(nil) ~= nil)

	agreement.greet(nil, 7)
	check("and accepts one it agrees with", agreement.verdict(nil) == nil)
end

-- ---------------------------------------------------------------------------------------------
-- Refusal, end to end
-- ---------------------------------------------------------------------------------------------

do
	local bob = { name = "bob" }
	local reported: { string } = {}
	local delivered: { number } = {}

	Observer.reset()
	Observer.observe(function(rejection)
		table.insert(reported, `{rejection.stage}:{rejection.reason}`)
	end)

	local mine = Namespace.protocol().hash

	local agreement = Protocol.new({
		hash = function(): number
			return mine
		end,

		announce = function() end,
		isServer = true,
	})

	local inbound = Inbound.new({
		resolve = function(id: number): any
			return byId[id]
		end,

		admit = function(): string?
			return nil
		end,

		isServer = true,
		agreement = agreement,
	})

	Ping.handler = function(_ctx, value)
		table.insert(delivered, value.seq)
	end

	--[[
		The hello and three payloads, in one batch, from a peer on the wrong build.

		The packets behind the hello are the ones that matter. They are in the same batch, so a check
		that ran per batch rather than per packet would let all three land — and they would land as
		well-formed payloads, because a wrong id resolves to a real channel whose schema happens to
		accept those bytes. That is worse than a decode failure, and it is what D-7 is written
		against.
	]]
	Buffer.load(nil)
	Batch.writeHello(mine + 1)

	for seq = 1, 3 do
		Batch.writePacket(Ping, { seq = seq })
	end

	local packed = Buffer.take()
	local survived = pcall(inbound.receive, packed, nil, bob)

	check("the batch did not raise", survived)
	equals("nothing behind the hello was delivered", #delivered, 0)
	--[[ Four, not three: the hello itself is reported now. Until M3 phase 9 a mismatch was recorded
	     silently and first surfaced on a data packet behind it, so a peer that sent a hello and
	     nothing else disagreed with this one forever without either console saying so. ]]
	equals("the hello and all three behind it were refused", #reported, 4)
	check("at stage protocol", string.find(reported[1], "protocol:", 1, true) ~= nil)
	check("with both hashes in the reason", string.find(reported[1], Protocol.hex(mine), 1, true) ~= nil)

	--[[ Once at join, not per packet: a later batch from the same peer is refused from the
	     recorded verdict, without a second hello and without re-hashing anything. ]]
	table.clear(reported)

	Buffer.load(nil)
	Batch.writePacket(Ping, { seq = 9 })

	local later = Buffer.take()
	inbound.receive(later, nil, bob)

	equals("a later batch is refused too", #reported, 1)
	equals("and still delivered nothing", #delivered, 0)

	--[[ And the peer on the right build, through the same inbound. ]]
	local alice = { name = "alice" }
	table.clear(reported)

	Buffer.load(nil)
	Batch.writeHello(mine)
	Batch.writePacket(Ping, { seq = 4 })

	inbound.receive(Buffer.take(), nil, alice)

	equals("a peer that agrees is delivered", #delivered, 1)
	equals("its payload", delivered[1], 4)
	equals("with nothing reported", #reported, 0)

	--[[ A peer that never says hello. Accepted, deliberately: the handshake diagnoses deploy skew
	     and is not an authorization boundary, so refusing a silent peer would cost a real client
	     whose hello was lost and gain nothing against one that simply omits it. ]]
	local carol = { name = "carol" }

	Buffer.load(nil)
	Batch.writePacket(Ping, { seq = 8 })
	inbound.receive(Buffer.take(), nil, carol)

	equals("a silent peer is accepted", #delivered, 2)
	equals("its payload", delivered[2], 8)

	Ping.handler = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A peer's namespace name is shown escaped, and its asks spend no one else's console (M6 audit
-- TRANSPORT-3)
-- ---------------------------------------------------------------------------------------------

do
	--[[
		The name in a digest is the peer's, and it became that peer's refusal reason for the rest of
		the session: in the console, on every channel it touched, and in every `nw.observe`
		callback's `rejection.reason`. Raw, a name holding a newline and a whole `[netweave]` line
		printed a forged entry. Measured before the fix: 21 of 22 reasons carried the raw name, and 16
		console writes the forged line.
	]]
	local mallory = { Name = "mallory" }
	local reasons: { string } = {}
	local lines: { string } = {}

	Observer.reset()
	Observer.setSink(function(line: string)
		table.insert(lines, line)
	end)
	Observer.observe(function(rejection)
		table.insert(reasons, rejection.reason)
	end)

	local mine = Namespace.protocol().hash

	local function serverWith(agreement: Protocol.Agreement): Inbound.Inbound
		return Inbound.new({
			resolve = function(id: number): any
				return byId[id]
			end,

			admit = function(): string?
				return nil
			end,

			isServer = true,
			agreement = agreement,
		})
	end

	local agreement = Protocol.new({
		hash = function(): number
			return mine
		end,

		announce = function() end,

		namespaces = function()
			return { { name = "probe", hash = 1 } }
		end,

		isServer = true,
	})

	local inbound = serverWith(agreement)
	local FORGED = "[netweave] game.c1 refused at authorize from Builderman: denied"
	local name = "\n" .. FORGED .. "\n" .. string.rep("A", 150)

	Buffer.load(nil)
	Batch.writeHello(mine + 1)
	Batch.writeDigest({ { name = name, hash = 2 } })

	for seq = 1, 3 do
		Batch.writePacket(Ping, { seq = seq })
	end

	inbound.receive(Buffer.take(), nil, mallory)

	equals("the hello, the digest and the three packets are reported", #reasons, 5)

	local escaped = 0

	for _, reason in reasons do
		check("no reason carries a raw newline", string.find(reason, "\n", 1, true) == nil)
		check("nor the name past 64 bytes", string.find(reason, string.rep("A", 40), 1, true) == nil)

		if string.find(reason, '"\\n' .. FORGED, 1, true) then
			escaped += 1
		end
	end

	--[[ The digest's report and the three packets refused under the reason it rewrote. ]]
	equals("the name is shown, escaped, wherever it is the reason", escaped, 4)
	check(
		"and cut, saying so",
		string.find(reasons[2] or "", FORGED .. '..." that this peer', 1, true) ~= nil
	)

	for _, line in lines do
		check("no console line holds a forged entry", string.find(line, "\n" .. FORGED, 1, true) == nil)
	end

	check("the console did print the namespace line", #lines >= 2)

	--[[
		The other half. A refusal naming no channel keys the console's repeat bound at "?", which
		every peer shares, and a refused peer's RESYNC was reported there: a wrong hello and three
		asks, twenty bytes, and the next stale player's mismatch printed nothing. Measured before the
		fix: 0 console lines for the second player. The ask is now reported against the channel it
		names.
	]]
	Observer.reset()
	table.clear(lines)
	table.clear(reasons)
	Observer.setSink(function(line: string)
		table.insert(lines, line)
	end)

	local Mirror = { id = 250, qualified = "probe.mirror", class = "replicate" }
	byId[Mirror.id] = Mirror

	local fresh = serverWith(Protocol.new({
		hash = function(): number
			return mine
		end,

		announce = function() end,
		isServer = true,
	}))

	local channels: { string } = {}

	Observer.observe(function(rejection)
		table.insert(channels, rejection.channel)
	end)

	Buffer.load(nil)
	Batch.writeHello(mine + 1)

	for _ = 1, 3 do
		Batch.writeResync(Mirror.id)
	end

	fresh.receive(Buffer.take(), nil, mallory)

	equals("the hello and the three asks are reported", #channels, 4)
	equals("the hello names no channel", channels[1], "?")

	for index = 2, 4 do
		equals("a refused peer's ask is reported on the channel it names", channels[index], Mirror.qualified)
	end

	local before = #lines
	local stale = { Name = "stale" }

	Buffer.load(nil)
	Batch.writeHello(mine + 1)
	fresh.receive(Buffer.take(), nil, stale)

	check(
		"a second stale player's mismatch still reaches the console",
		#lines > before and string.find(lines[#lines], "from stale", 1, true) ~= nil
	)

	byId[Mirror.id] = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- The client's hello is owed to the protocol, not to whoever sealed it (issue #10)
-- ---------------------------------------------------------------------------------------------

--[[
	`Driver.opening` is the step the real driver runs before every send and every receive, built
	here over a real `Outbound` and a link that keeps what it is handed — so what is asserted is the
	first batch's bytes, read back the way a server reads them.

	Since the M6 audit the hello is a batch of its own, sent by the step itself (TRANSPORT-4, below):
	where these cases said `hello digest deliver` in one batch they say `hello digest` and then
	`deliver`. What issue #10 fixed is asserted as it was — the hello is owed to the protocol.

	The defect: the hello went out from the call that *sealed*, and `nw.protocol()` and
	`nw.signature()` seal too. A client that printed its hash before its first packet was found
	sealed and never said hello, so a server on another build had nothing to refuse it by.

	Confirmed to fail against the pre-fix code by putting the old body back inside `Driver.opening`
	— return when `Namespace.sealed()`, greet only in the call that sealed — and running this file:
	fourteen assertions, every one of them in a case where something other than the step sealed.
	The first batch read `deliver` where `hello digest deliver` was expected, a sealed listen-only
	client sent nothing at all, and end to end the server reported nothing and handed its handler
	127, 126, 125 where the client had sent -1, -2, -3. The controls — an untouched client, the
	second batch, the server — passed before and after, which is what makes them controls.
]]

type Frame = { reliable: boolean, packed: buffer }

local function wireInto(frames: { Frame }): Link.Link
	return {
		send = function(reliable, _destination, packed, _instances)
			table.insert(frames, { reliable = reliable, packed = packed })
		end,

		sendAll = function(reliable, packed, _instances)
			table.insert(frames, { reliable = reliable, packed = packed })
		end,

		receive = function() end,
	}
end

local nobody: Recipients.Roster = {
	all = function()
		return {}
	end,

	owner = function(subject: any): any?
		return subject
	end,

	within = function(_subject: any, _studs: number, _out: { any }): number
		return 0
	end,
}

--[[ One endpoint of the real driver, as far as its first step: the outbound, what it put on the
     wire, and the step. A send is `open()` and then a push, which is what `Driver.install` does. ]]
local function endpointOf(isServer: boolean): ({ Frame }, Outbound.Outbound, () -> ())
	local frames: { Frame } = {}
	local outbound = Outbound.new(wireInto(frames), nobody)

	return frames, outbound, Driver.opening(isServer, outbound)
end

--[[ A batch, as the packets a reader finds in it, in order. The digest is recorded rather than
     decoded: it rides beside every hello, and here it only has to be seen to be there. ]]
local function packetsOf(packed: buffer): { Record }
	local record: { Record } = {}
	local sink = sinkOf(record)

	sink.resolve = Namespace.channelById
	sink.digest = function()
		table.insert(record, { kind = "digest", value = 0 })
	end

	Batch.read(packed, nil, sink)

	return record
end

local function kindsOf(packed: buffer): string
	local kinds: { string } = {}

	for _, packet in packetsOf(packed) do
		table.insert(kinds, packet.kind)
	end

	return table.concat(kinds, " ")
end

local function declareShot(name: string): any
	return Namespace.declare(name, {
		shot = nw.signal({ data = t.struct({ seq = t.u8 }), rate = 100 }),
	}).channels.shot
end

do
	--[[ The control: a client nothing sealed before its first send. This passed before the fix and
	     is what every case below has to look like. ]]
	Namespace.reset()

	local shot = declareShot("greet")
	local frames, outbound, open = endpointOf(false)

	open()
	equals("an untouched client's step sends its hello before it returns", #frames, 1)

	outbound.push(shot, Outbound.SERVER, { seq = 1 })
	outbound.flush()

	equals("its first send is the hello and then one batch", #frames, 2)
	check("the hello on the reliable remote", frames[1].reliable)
	equals("a batch of its own, with its digest", kindsOf(frames[1].packed), "hello digest")
	equals("carrying this build's hash", packetsOf(frames[1].packed)[1].value, Namespace.protocol().hash)
	equals("and the packet behind it", if frames[2] then kindsOf(frames[2].packed) else "", "deliver")
end

do
	--[[ The regression, both ways in: each public call seals, and the first batch behind either
	     still has to open with the hello. ]]
	local sealers: { [string]: () -> () } = {
		["nw.protocol()"] = function()
			nw.protocol()
		end,

		["nw.signature()"] = function()
			nw.signature()
		end,
	}

	for name, sealFirst in sealers do
		Namespace.reset()

		local shot = declareShot("greet")
		local frames, outbound, open = endpointOf(false)

		sealFirst()
		check(`{name} seals`, Namespace.sealed())

		open()
		outbound.push(shot, Outbound.SERVER, { seq = 2 })
		outbound.flush()

		equals(`a client that called {name} first still greets, then sends one batch`, #frames, 2)
		check(`{name} first: on the reliable remote`, #frames >= 1 and frames[1].reliable)
		equals(
			`{name} first: the first reliable batch is the hello`,
			if frames[1] then kindsOf(frames[1].packed) else "",
			"hello digest"
		)
		equals(
			`{name} first: and its packet is the batch behind`,
			if frames[2] then kindsOf(frames[2].packed) else "",
			"deliver"
		)
		equals(
			`{name} first: and the hello carries the hash that call returned`,
			if frames[1] then packetsOf(frames[1].packed)[1].value else nil,
			Namespace.protocol().hash
		)
	end
end

do
	--[[ A client that only listens. Its hello leaves on the first batch to *arrive*, where the driver
	     runs the same step, and a `nw.protocol()` before that must not have spent it. ]]
	Namespace.reset()
	declareShot("greet")

	local frames, outbound, open = endpointOf(false)

	nw.protocol()
	open()
	outbound.flush()

	equals("a sealed listen-only client greets on its first receive", #frames, 1)
	equals(
		"with the hello and nothing else",
		if frames[1] then kindsOf(frames[1].packed) else "",
		"hello digest"
	)
end

do
	--[[ Once per protocol, and again for the next one: a reset is a new protocol to greet for,
	     whether the declarations behind it are the same or not, and whoever seals it. ]]
	Namespace.reset()

	local shot = declareShot("greet")
	local frames, outbound, open = endpointOf(false)

	nw.protocol()

	open()
	outbound.push(shot, Outbound.SERVER, { seq = 1 })
	outbound.flush()

	local first = Namespace.protocol().hash

	equals("the first batch greets", kindsOf(frames[1].packed), "hello digest")
	equals("and the send follows it", if frames[2] then kindsOf(frames[2].packed) else "", "deliver")

	--[[ Every later send and receive, and a game asking for its hash again in between. ]]
	for seq = 2, 4 do
		nw.protocol()
		nw.signature()
		open()
		open()
		outbound.push(shot, Outbound.SERVER, { seq = seq })
		outbound.flush()
	end

	equals("three more sends are three more batches", #frames, 5)

	for index = 3, 5 do
		equals(
			`batch {index} does not greet a second time`,
			if frames[index] then kindsOf(frames[index].packed) else "",
			"deliver"
		)
	end

	--[[ The same declarations again. Sealed by the step itself this time. ]]
	Namespace.reset()
	shot = declareShot("greet")

	open()
	outbound.push(shot, Outbound.SERVER, { seq = 5 })
	outbound.flush()

	--[[ Read while this protocol is the sealed one: a batch is read back against the numbering. ]]
	local function kindsAt(index: number): string
		return if frames[index] then kindsOf(frames[index].packed) else ""
	end

	local function hashAt(index: number): any
		return if frames[index] then packetsOf(frames[index].packed)[1].value else nil
	end

	equals("after a reset the next protocol greets again", kindsAt(6), "hello digest")
	equals("with the same hash for the same declarations", hashAt(6), first)
	equals("ahead of the send that provoked it", kindsAt(7), "deliver")

	open()
	outbound.push(shot, Outbound.SERVER, { seq = 6 })
	outbound.flush()

	equals("and once for that one too", kindsAt(8), "deliver")

	--[[ Other declarations, sealed by `nw.protocol()` before the step sees them: the two things the
	     old driver could not do at once. ]]
	Namespace.reset()

	local wider = Namespace.declare("greet", {
		shot = nw.signal({ data = t.struct({ seq = t.u16 }), rate = 100 }),
	}).channels.shot

	local second = nw.protocol().hash

	differs("the second protocol is another one", second, first)

	open()
	outbound.push(wider, Outbound.SERVER, { seq = 7 })
	outbound.flush()

	equals("a protocol sealed by nw.protocol() after a reset greets", kindsAt(9), "hello digest")
	equals("with its own hash, not the last one's", hashAt(9), second)
	equals("and its packet follows", kindsAt(10), "deliver")

	open()
	outbound.flush()

	equals("and a step with nothing to say sends nothing", #frames, 10)
end

do
	--[[
		The server's half, which this fix must not move: it never greets — at install there is nobody
		to greet, and it answers a mismatch instead — and its step is still the seal and then every
		policy's server stage, once, whoever sealed (`PLAN-M5` D-5).
	]]
	Namespace.reset()

	local staged = 0
	local stagedPolicy = nw.policy(function()
		return function()
			return nw.allow()
		end, function()
			staged += 1
		end
	end)

	local declared = Namespace.declare("greet", {
		buy = nw.command({ data = t.struct({ seq = t.u8 }), rate = 1, authorize = stagedPolicy }),
		tell = nw.event({ data = t.struct({ seq = t.u8 }), audience = nw.audience.owner }),
	})

	local alice = { name = "alice" }
	local frames, outbound, open = endpointOf(true)

	nw.protocol()
	equals("nw.protocol() seals without running a server stage", staged, 0)

	open()
	equals("the server's step runs the stage behind a seal it did not make", staged, 1)

	open()
	open()
	equals("once", staged, 1)

	outbound.flush()
	equals("and puts nothing on the wire: a server does not greet", #frames, 0)

	outbound.push(declared.channels.tell, alice, { seq = 3 })
	outbound.flush()

	equals("its first batch to a player is one batch", #frames, 1)
	equals("holding the packet and no hello", if frames[1] then kindsOf(frames[1].packed) else "", "deliver")

	--[[ And across a reset, sealed here rather than by the game: the next protocol's stages run, and
	     the server still has nothing to say. ]]
	Namespace.reset()

	local restaged = 0

	local later = Namespace.declare("greet", {
		buy = nw.command({
			data = t.struct({ seq = t.u8 }),
			rate = 1,
			authorize = nw.policy(function()
				return function()
					return nw.allow()
				end, function()
					restaged += 1
				end
			end),
		}),
		tell = nw.event({ data = t.struct({ seq = t.u8 }), audience = nw.audience.owner }),
	})

	check("a reset leaves the numbering open", not Namespace.sealed())

	open()
	check("the server's step seals it", Namespace.sealed())
	equals("and runs the new protocol's stage", restaged, 1)
	equals("not the old one's again", staged, 1)

	outbound.push(later.channels.tell, alice, { seq = 4 })
	outbound.flush()

	equals("one more batch", #frames, 2)
	equals("still without a hello", if frames[2] then kindsOf(frames[2].packed) else "", "deliver")
end

do
	--[[
		End to end, and the effect the issue measured: one channel's schema differs on the client
		only, and the server has to refuse that client at `protocol` whether or not it asked for its
		hash first.

		One process holds one set of declarations, so the client's batch is written under its own,
		kept as bytes, and read after a reset under the server's.

		The change is `t.u8` to `t.i8` because that pair is the failure the handshake exists for at
		its plainest: one byte either way, so nothing about the framing moves and the server's own
		validation has nothing to object to. Without the hello the three packets are not refused at
		all — they arrive, well formed, as numbers the client never sent.
	]]
	local function batchFrom(sealFirst: boolean): { buffer }
		Namespace.reset()

		local shot = Namespace.declare("skew", {
			shot = nw.signal({ data = t.struct({ seq = t.i8 }), rate = 100 }),
		}).channels.shot

		local frames, outbound, open = endpointOf(false)

		if sealFirst then
			nw.protocol()
		end

		for seq = 1, 3 do
			open()
			outbound.push(shot, Outbound.SERVER, { seq = -seq })
		end

		outbound.flush()
		Namespace.reset()

		--[[ The hello, sent by the first `open()`, and then the frame's batch. ]]
		local batches: { buffer } = {}

		for _, frame in frames do
			table.insert(batches, frame.packed)
		end

		return batches
	end

	local untouched = batchFrom(false)
	local sealedFirst = batchFrom(true)

	Namespace.reset()

	local shot = Namespace.declare("skew", {
		shot = nw.signal({ data = t.struct({ seq = t.u8 }), rate = 100 }),
	}).channels.shot

	local stages: { string } = {}
	local delivered: { number } = {}

	Observer.reset()
	Observer.observe(function(rejection)
		table.insert(stages, rejection.stage)
	end)

	shot.handler = function(_ctx, value)
		table.insert(delivered, value.seq)
	end

	local announced = 0

	local agreement = Protocol.new({
		hash = function(): number
			return Namespace.protocol().hash
		end,

		announce = function()
			announced += 1
		end,

		namespaces = function()
			return Namespace.protocol().namespaces
		end,

		isServer = true,
	})

	local inbound = Inbound.new({
		resolve = Namespace.channelById,

		admit = function(): string?
			return nil
		end,

		isServer = true,
		agreement = agreement,
	})

	local function refusedAtProtocol(name: string, batches: { buffer })
		local player = { name = name }

		table.clear(stages)
		table.clear(delivered)
		announced = 0

		local survived = true

		for _, packed in batches do
			survived = pcall(inbound.receive, packed, nil, player) and survived
		end

		check(`{name}: no batch raises`, survived)
		equals(`{name}: nothing it sent reaches the handler`, table.concat(delivered, ","), "")
		--[[ The hello, the digest naming the namespace, and the three packets behind them. ]]
		equals(
			`{name}: every packet is refused at protocol`,
			table.concat(stages, " "),
			"protocol protocol protocol protocol protocol"
		)
		equals(`{name}: and the server answers once, so the client's console says so too`, announced, 1)
		check(
			`{name}: the verdict names the namespace`,
			string.find(agreement.verdict(player) or "", '"skew"', 1, true) ~= nil
		)
	end

	refusedAtProtocol("a client left alone", untouched)
	refusedAtProtocol("a client that called nw.protocol() first", sealedFirst)

	check(
		"and the two clients put the same bytes on the wire",
		#sealedFirst == 2
			and #untouched == 2
			and buffer.tostring(sealedFirst[1]) == buffer.tostring(untouched[1])
			and buffer.tostring(sealedFirst[2]) == buffer.tostring(untouched[2])
	)

	shot.handler = nil
	Observer.reset()
	Namespace.reset()
end

-- ---------------------------------------------------------------------------------------------
-- The hello leaves before anything else does, on either remote (M6 audit TRANSPORT-4, API-6)
-- ---------------------------------------------------------------------------------------------

do
	--[[
		The hello was the first packet of the first *reliable batch*, and that batch waits for the
		frame's flush. An `unreliable` packet is a batch of its own and leaves at the send. So a stale
		client whose first sends were unreliable had them on the wire before its hello, and the
		server, with nothing to refuse them by, read them as its own schema said: `lean x = -1, -2,
		-3` against `t.u8` reached the handler as 127, 126, 125 — issue #10's outcome by another
		route.

		The link here keeps the remote calls in the order they were made, which is the best case for
		the hello and all that this code decides; what a real connection does with two remotes is the
		Studio half's to measure (`WIRE-FORMAT.md` §4).

		Confirmed to fail against the pre-fix `Outbound.hello`, which parked the hello in the server's
		batch — the old body put back, and this file run:

			FAIL  the step sends the hello before it returns: expected 1, got 0
			FAIL  the frame is five remote calls: expected 5, got 4
			FAIL  the first remote call is the reliable one: the hello
			FAIL  and it is the hello and its digest: expected hello digest, got deliver
			FAIL  call 4 is an unreliable send, behind it
			FAIL  and the reliable batch is last
			FAIL  a stale client's unreliable sends never reach the handler: expected , got 125
			FAIL  every packet it sent is refused at protocol: expected protocol protocol protocol protocol protocol protocol, got protocol protocol protocol

		125 and not all three: `lean` is an intent, and the tick hands over the newest. The same run
		failed twenty-three assertions of the issue #10 cases above, which is those cases saying
		where the hello is.
	]]
	local function declareMove(field: any): (any, any)
		Namespace.reset()

		--[[ Through `any`: the field's type arrives in a parameter, and a schema the type functions
		     cannot read is one they refuse. What is under test is the bytes. ]]
		local data = (t.struct :: any)({ x = field })

		local declared = Namespace.declare("move", {
			lean = (nw.intent :: any)({ data = data, rate = 60, unreliable = true }),
			step = (nw.signal :: any)({ data = data, rate = 60 }),
		})

		return declared.channels.lean, declared.channels.step
	end

	--[[ The stale client: one frame, three unreliable sends and then a reliable one. ]]
	local lean, step = declareMove(t.i8)
	local frames, outbound, open = endpointOf(false)

	open()
	equals("the step sends the hello before it returns", #frames, 1)

	for x = 1, 3 do
		open()
		outbound.push(lean, Outbound.SERVER, { x = -x })
	end

	open()
	outbound.push(step, Outbound.SERVER, { x = -4 })
	outbound.flush()

	equals("the frame is five remote calls", #frames, 5)
	check("the first remote call is the reliable one: the hello", #frames >= 1 and frames[1].reliable)
	equals(
		"and it is the hello and its digest",
		if frames[1] then kindsOf(frames[1].packed) else "",
		"hello digest"
	)

	for index = 2, 4 do
		check(
			`call {index} is an unreliable send, behind it`,
			frames[index] ~= nil and not frames[index].reliable
		)
	end

	check("and the reliable batch is last", frames[5] ~= nil and frames[5].reliable)

	--[[ The server, on the other build, reading the calls in the order they were made. ]]
	local serverLean, serverStep = declareMove(t.u8)

	local stages: { string } = {}
	local delivered: { number } = {}

	Observer.reset()
	Observer.observe(function(rejection)
		table.insert(stages, rejection.stage)
	end)

	serverLean.handler = function(_ctx, value)
		table.insert(delivered, value.x)
	end

	serverStep.handler = function(_ctx, value)
		table.insert(delivered, value.x)
	end

	local agreement = Protocol.new({
		hash = function(): number
			return Namespace.protocol().hash
		end,

		announce = function() end,

		namespaces = function()
			return Namespace.protocol().namespaces
		end,

		isServer = true,
	})

	local inbound = Inbound.new({
		resolve = Namespace.channelById,

		admit = function(): string?
			return nil
		end,

		isServer = true,
		agreement = agreement,
	})

	local stale = { name = "stale" }

	for _, frame in frames do
		inbound.receive(frame.packed, nil, stale)
	end

	inbound.tick()

	equals("a stale client's unreliable sends never reach the handler", table.concat(delivered, ","), "")
	--[[ The hello, the digest naming the namespace, three leans and the step. ]]
	equals(
		"every packet it sent is refused at protocol",
		table.concat(stages, " "),
		"protocol protocol protocol protocol protocol protocol"
	)

	serverLean.handler = nil
	serverStep.handler = nil
	Observer.reset()
	Namespace.reset()
end

do
	--[[
		The other direction's half that the code decides (API-6). A server's answer to a mismatched
		hello was parked under its player, and that frame's broadcast under "everyone"; the flush
		walked the two in table order, so the client could be handed one more batch to misread after
		the server already knew. The answer leaves at once now, from inside the read that judged the
		hello, so nothing the server sends that client afterwards is ahead of it.

		What this does not close is the round trip before the server has heard the client at all:
		`WIRE-FORMAT.md` §4 says so, and that sentence is the fix for it.

		Confirmed to fail against the pre-fix `Outbound.hello`:

			FAIL  the answer has left by the time the read returns: expected 1, got 0
			FAIL  the answer is the first call, on the reliable remote, to that player
			FAIL  a hello and a digest: expected hello digest, got
	]]
	Namespace.reset()

	local declared = Namespace.declare("skew", {
		shot = nw.signal({ data = t.struct({ seq = t.u8 }), rate = 100 }),
		tell = nw.event({ data = t.struct({ seq = t.u8 }), audience = nw.audience.everyone }),
	})

	type Call = { reliable: boolean, to: any, packed: buffer }

	local calls: { Call } = {}

	local outbound = Outbound.new({
		send = function(reliable, destination, packed, _instances)
			table.insert(calls, { reliable = reliable, to = destination, packed = packed })
		end,

		sendAll = function(reliable, packed, _instances)
			table.insert(calls, { reliable = reliable, to = "everyone", packed = packed })
		end,

		receive = function() end,
	}, nobody)

	local agreement = Protocol.new({
		hash = function(): number
			return Namespace.protocol().hash
		end,

		announce = function(who: any?)
			local protocol = Namespace.protocol()
			outbound.hello(who, protocol.hash, protocol.namespaces)
		end,

		namespaces = function()
			return Namespace.protocol().namespaces
		end,

		isServer = true,
	})

	Observer.reset()
	Observer.setSink(function() end)

	local inbound = Inbound.new({
		resolve = Namespace.channelById,

		admit = function(): string?
			return nil
		end,

		isServer = true,
		agreement = agreement,
	})

	local stale = { name = "stale" }

	Buffer.load(nil)
	Batch.writeHello(bit32.bxor(Namespace.protocol().hash, 1))
	inbound.receive(Buffer.take(), nil, stale)

	equals("the answer has left by the time the read returns", #calls, 1)
	check(
		"the answer is the first call, on the reliable remote, to that player",
		calls[1] ~= nil and calls[1].reliable and calls[1].to == stale
	)
	equals("a hello and a digest", if calls[1] then kindsOf(calls[1].packed) else "", "hello digest")

	--[[ The same frame's broadcast, which is the batch the table order used to put first. ]]
	outbound.broadcast(declared.channels.tell, { seq = 9 })
	outbound.flush()

	equals("the broadcast is the call behind it", #calls, 2)
	check("to everyone", calls[2] ~= nil and calls[2].to == "everyone")

	Observer.setSink(nil)
	Observer.reset()
	Namespace.reset()
end

-- ---------------------------------------------------------------------------------------------
-- Every layout a channel carries, not every attribute of one of them
-- ---------------------------------------------------------------------------------------------

do
	--[[
		The attribute walk above changes each field of a lowered *node* and asserts the signature
		notices. It cannot notice a **second layout**, because a second layout is not an attribute of
		the first one's nodes — and that is how `nw.replicate`'s `subject` schema stayed out of the
		hash for the whole of M4.

		A change packet is `id length [instances] subject flags [fields]`. A peer reading `t.u8`
		where the sender wrote `t.u16` is one byte short for every change on that channel, and for a
		subject id below 256 the byte it takes for the flags is `0x00` — a **removal**, well formed,
		delivered to the handler. The one failure the handshake exists to catch, arriving through the
		one schema it was not reading.

		So this walks the channel rather than the node: every codec a class can carry, changed alone,
		with the hash asserted to move. A seventh class that adds an eighth codec fails here until it
		is described.
	]]
	--[[ Each declaration is written out rather than built from parameters: `nw.replicate`'s
	     `subject` and `data` are read by type functions at analysis, and a schema arriving through an
	     `any` parameter is not a schema they can read. The four cases differ by one field each. ]]
	local function shapeOf(channels: { [string]: any }): (number, string)
		Namespace.reset()

		local declared = Namespace.declare("shape", channels)
		local protocol = Namespace.seal()

		return protocol.hash, Protocol.signatureOf(declared.channels.mirrored)
	end

	local base, baseText = shapeOf({
		mirrored = nw.replicate({
			subject = t.u16,
			data = t.struct({ n = t.u8 }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		}),
	})

	local narrowed, narrowedText = shapeOf({
		mirrored = nw.replicate({
			subject = t.u8,
			data = t.struct({ n = t.u8 }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		}),
	})

	differs("narrowing the subject moves the hash", narrowed, base)
	differs("and the signature says so", narrowedText, baseText)

	--[[ ~~`t.struct({ a = t.u8, b = t.u8 })`.~~ A struct cannot be a subject since `PLAN-M6` D-17: it
	     decodes to a new table on every packet, so the client never finds the value it stored. A
	     string is as far from `t.u16` as a kind that can be a key gets — another storage, a length
	     prefix — and what this line asks is only that the subject's schema is in the hash. ]]
	local restructured = shapeOf({
		mirrored = nw.replicate({
			subject = t.string(0, 8),
			data = t.struct({ n = t.u8 }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		}),
	})

	differs("so does changing its shape entirely", restructured, base)

	--[[ The control: the schema that was always covered still moves it, so a hash that moves for
	     everything would not pass this section either. ]]
	local moved = shapeOf({
		mirrored = nw.replicate({
			subject = t.u16,
			data = t.struct({ n = t.u16 }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		}),
	})

	differs("the data schema still moves it too", moved, base)

	local again = shapeOf({
		mirrored = nw.replicate({
			subject = t.u16,
			data = t.struct({ n = t.u8 }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		}),
	})

	equals("and the same declarations still hash the same", again, base)

	--[[
		**Two quantised fields that lower identically and mean different things.**

		`t.quantized(-1, 1, 2 / 254)` and `t.quantized(-1, 1, 2 / 200)` both take one byte, both
		declare `-1..1`, and both lower to `storage = u8`. Every attribute the signature described
		before phase 8 was the same for the two, and every byte on the wire meant something different
		— a peer decoding with the wrong step gets a plausible number, silently, for ever.

		That is the `subject` failure in a third place, and it is why the walk above gained `step`.
		This is the end-to-end half: through `t.quantized` rather than by poking a node, so a `step`
		that stopped reaching the lowered node would fail here too.
	]]
	local coarse = shapeOf({
		mirrored = nw.replicate({
			subject = t.u16,
			data = t.struct({ n = t.quantized(-1, 1, 2 / 200) }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		}),
	})

	local fine = shapeOf({
		mirrored = nw.replicate({
			subject = t.u16,
			data = t.struct({ n = t.quantized(-1, 1, 2 / 254) }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		}),
	})

	differs("two steps in the same byte and the same bounds hash differently", fine, coarse)

	--[[
		**A union's branches, which the walk over `variants` alone cannot see.**

		The branch *names* reach the signature through `variants`, because that is the tag order. What
		each name carries is a second layer, and two builds agreeing on the names while disagreeing on
		one branch's schema is the same failure as two builds disagreeing on a struct field — with the
		tag reading correctly and the bytes under it read as something else.
	]]
	--[[
		The pair is `u8` against `i8` rather than `u8` against `u16`, and the difference is the point.

		A widened branch changes the union's own `fixedSize` and `maxSize`, which are on the layout
		header the signature prints before it walks a single node — so that pair moves the hash
		whether or not anything reads `branches`, and asserting it would have been asserting nothing.
		Measured: with the branch walk deleted, the widened pair still passed.

		`t.i8` and `t.u8` both narrow to one unsigned byte. Same bits, same fixed size, same ceiling;
		what differs is the branch's declared range, which is reachable only through the branch.
	]]
	local narrow = shapeOf({
		mirrored = nw.replicate({
			subject = t.u16,
			data = t.struct({ act = t.union({ move = t.u8, wait = t.u8 }) }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		}),
	})

	local signed = shapeOf({
		mirrored = nw.replicate({
			subject = t.u16,
			data = t.struct({ act = t.union({ move = t.i8, wait = t.u8 }) }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		}),
	})

	differs("one branch's range moves the hash, at the same size", signed, narrow)

	--[[ And a branch renamed, which moves the tag order under every other branch. ]]
	local renamed = shapeOf({
		mirrored = nw.replicate({
			subject = t.u16,
			data = t.struct({ act = t.union({ move = t.u8, zzz = t.u8 }) }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		}),
	})

	differs("and a branch renamed moves it too", renamed, narrow)

	--[[ A vector's component schema is a node under `element`, so the walk that already reaches an
	     array's element reaches this one — and two vectors of the same kind carrying different
	     components read different bytes for the same three axes. ]]
	local loose = shapeOf({
		mirrored = nw.replicate({
			subject = t.u16,
			data = t.struct({ at = t.vector3 }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		}),
	})

	local bounded = shapeOf({
		mirrored = nw.replicate({
			subject = t.u16,
			data = t.struct({ at = t.vector3(t.i16(-2048, 2048)) }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		}),
	})

	local tighter = shapeOf({
		mirrored = nw.replicate({
			subject = t.u16,
			data = t.struct({ at = t.vector3(t.i16(-1024, 1024)) }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		}),
	})

	--[[ The second pair is the one that is load-bearing, and the first would have passed without the
	     walk: naming a component takes a `vector3` from twelve bytes to six, which is on the layout
	     header the signature prints before it reaches a node. Two six-byte vectors differing only in
	     their components' range is what isolates it — measured, by deleting the walk. ]]
	differs("naming a vector's components moves the hash", bounded, loose)
	differs("and so does narrowing them further, at the same size", tighter, bounded)

	--[[ The patch layout is derived from `data`, so it cannot move on its own — what it earns is a
	     cross-check: two peers whose data schemas somehow agreed while their derivations did not
	     would differ here. Asserted as *presence* in the text rather than as a difference, because
	     an assertion that it moves alone would be asserting the derivation is not a derivation. ]]
	check("the change layout is described", string.find(baseText, "change", 1, true) ~= nil)
	check("and so is the subject", string.find(baseText, "subject", 1, true) ~= nil)

	Namespace.reset()
end

-- ---------------------------------------------------------------------------------------------

Namespace.reset()

if failures > 0 then
	error(`{failures} protocol assertions failed`)
end

print("OK      protocol_runtime")

return true
