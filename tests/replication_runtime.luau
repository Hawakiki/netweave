--!strict

--[[
	Replication end to end, under lune.

		lune run tests/replication_runtime

	Two peers in one process, the way `tests/query_runtime.luau` does it: the server's `Outbound`
	writes into a queue the client's `Inbound` reads from, so a change goes out over the real
	envelope, through the real ceiling, and is folded into a real baseline on the other side. None
	of that needs Roblox.

	The tick is the real one. What the driver supplies and this file stands in for is only the
	frame: `Tick.new` is handed an outbound, a baseline store, a roster and the channel list, and
	called by hand instead of by `PostSimulation`.

	What is asserted throughout is **the client's view against the server's store**, never the
	packet shape that got it there. A replication layer that is correct only when you know which
	packet it chose is not correct.
]]

local Baseline = require("../src/replication/Baseline")
local Batch = require("../src/transport/Batch")
local Buffer = require("../src/codec/Buffer")
local Config = require("../src/api/Config")
local Inbound = require("../src/transport/Inbound")
local Link = require("../src/transport/Link")
local Namespace = require("../src/api/Namespace")
local Observer = require("../src/api/Observer")
local Outbound = require("../src/transport/Outbound")
local Recipients = require("../src/transport/Recipients")
local Tick = require("../src/replication/Tick")
local nw = require("../src/netweave")
local t = require("../src/types")

local harness = require("./harness")

--[[
	~~0.3~~ **0.16, which is the honest share.** M4-1 re-read every failure-path tag in this file and found
	the floor met by tagging audience-leaving lifecycle and "a tick at rest sends nothing" as failure-path. PLAN-M4-BUG D-5: a floor met by relabelling is lowered
	to what the file measures, not defended; the number here is what counting only refusals, bounds,
	hostile input and failure isolation gives, and it moves up when real refusal cases are written.
]]
local suite = harness.suite("replication_runtime", 0.16)
local check, equals = suite.check, suite.equals

-- ---------------------------------------------------------------------------------------------

local alice = { name = "alice" }
local bob = { name = "bob" }

--[[ The world the game owns. netweave reads it and never writes it. ]]
local world: { [number]: any } = {}

--[[ A second world, replicated to everybody. The tick branches on the audience kind — a broadcast's
     recipients *are* the roster, so the pass that hunts for players who have stopped being
     recipients is skipped outright — and a branch with no test is where the next defect goes. ]]
local commons: { [number]: any } = {}

--[[ Who can see what, standing in for `nw.audience.nearby` — moving a player in or out of a
     subject's audience is one assignment here, where in a game it is a position. ]]
local visible: { [number]: { [any]: boolean } } = {}

--[[ A third world, each subject owned by one player. The tick asks the roster who that is, and
     the roster's `owner` below always answers alice — so the only thing that decides whether
     she is sent to is whether the roster still `has` her. ]]
local owned: { [number]: any } = {}

--[[ Who has left. The roster's `has` consults it, which is what lets this file take a player
     away without rebuilding the rig. ]]
local departed: { [any]: boolean } = {}

--[[ A fourth world whose one field is a byte array, so a subject can be made larger than two
     length bytes hold, or be given an element the schema refuses. ]]
local bulky: { [number]: any } = {}

--[[ A fifth whose value names an Instance. Nothing is ever put in it and the tick is not told about
     the channel: its changes are written by hand, because what is tested is what a client does with
     a sidecar the server did not send. ]]
local holding: { [number]: any } = {}

--[[ A sixth whose value names an Instance too, and which a tick of its own does drive: what is
     tested there is the two ends together, over many frames, when one client cannot see what the
     value names. ]]
local escorted: { [number]: any } = {}

--[[ A seventh whose value holds a struct of nothing but an optional, so a subject can be published
     with that struct there and empty — the value a change against nothing writes no bit for. ]]
local loose: { [number]: any } = {}

--[[ An eighth, keyed by an Instance: here it is the subject itself a client may not be able to see. ]]
local parted: { [any]: any } = {}

--[[ A ninth whose value holds a number nothing else on the wire does, so one subject's value can be
     found in a batch on its way to a client and made into one the reader refuses. ]]
local coded: { [number]: any } = {}

--[[ A tenth whose value holds an exact array and a float. ]]
local gauges: { [number]: any } = {}

local declared = Namespace.declare("game", {
	entities = nw.replicate({
		subject = t.u16,
		data = t.struct({
			hp = t.u8,
			gold = t.u16,
			pos = t.struct({ x = t.u8, y = t.u8 }),
			tag = t.optional(t.u8),
		}),

		--[[ `select` hands the decision back to the game, which is what lets this file move a
		     player in and out of an audience without a position or a `Vector3`. ]]
		audience = nw.audience.select(function(subject: any): { any }
			local seen = visible[subject]
			local out = {}

			for _, who in { alice, bob } do
				if seen and seen[who] then
					table.insert(out, who)
				end
			end

			return out
		end),

		store = nw.store.of(world),
	}),

	--[[ The same shape with the other audience kind. `entities` above is a `select`, which is what
	     lets this file move a player in and out of an audience; this one is the branch where there
	     is no such thing as a player who is not a recipient. ]]
	commons = nw.replicate({
		subject = t.u16,
		data = t.struct({
			hp = t.u8,
			gold = t.u16,
			pos = t.struct({ x = t.u8, y = t.u8 }),
			tag = t.optional(t.u8),
		}),

		audience = nw.audience.everyone,
		store = nw.store.of(commons),
	}),

	--[[ A value that can outgrow two length bytes, and one that can hold an element the encoder
	     refuses. What the tick does with a subject it cannot send is a section below. ]]
	bulk = nw.replicate({
		subject = t.u16,
		data = t.struct({ blob = t.array(t.u8) }),
		audience = nw.audience.everyone,
		store = nw.store.of(bulky),
	}),

	--[[ The third audience kind, the one the M4-1 report found still trusting the roster's answer
	     about a player the roster no longer has. ]]
	personal = nw.replicate({
		subject = t.u16,
		data = t.struct({
			hp = t.u8,
			gold = t.u16,
			pos = t.struct({ x = t.u8, y = t.u8 }),
			tag = t.optional(t.u8),
		}),

		audience = nw.audience.owner,
		store = nw.store.of(owned),
	}),

	held = nw.replicate({
		subject = t.u16,
		data = t.struct({ who = t.optional(t.instance), n = t.u8 }),
		audience = nw.audience.everyone,
		store = nw.store.of(holding),
	}),

	--[[ `who` is required, so a patch that leaves it alone is only readable against a value that has
	     it — which is what makes "kept back" different from "dropped" for the changes that follow.
	     `tag` is the optional a snapshot leaves out when it is absent. ]]
	escort = nw.replicate({
		subject = t.u16,
		data = t.struct({ who = t.instance, n = t.u8, tag = t.optional(t.u8) }),
		audience = nw.audience.everyone,
		store = nw.store.of(escorted),
	}),

	--[[ `n` is the one required field, so a patch that moves it carries everything the schema
	     requires and one that moves only `extra.a` does not. ]]
	sparse = nw.replicate({
		subject = t.u16,
		data = t.struct({ n = t.u8, extra = t.struct({ a = t.optional(t.u8) }) }),
		audience = nw.audience.everyone,
		store = nw.store.of(loose),
	}),

	--[[ Two required fields, so a patch that moves one leaves the other to the baseline and is not a
	     whole value — with one, every patch would be, and a client with no baseline would appear to
	     keep up (the M6 audit's note on REPL-3). ]]
	parts = nw.replicate({
		subject = t.instance,
		data = t.struct({ n = t.u8, m = t.u8, tag = t.optional(t.u8) }),
		audience = nw.audience.everyone,
		store = nw.store.of(parted),
	}),

	--[[ `kind` is two bits of the value's flag byte and has three variants, so the fourth pattern is
	     one the reader refuses and no writer emits. `code` is how the test finds that byte. ]]
	coded = nw.replicate({
		subject = t.u16,
		data = t.struct({ code = t.u32, kind = t.enum({ a = true, b = true, c = true }), n = t.u8, k = t.u8 }),
		audience = nw.audience.everyone,
		store = nw.store.of(coded),
	}),

	--[[ An exact array of non-optionals and a float, so a subject can hold an element past the
	     declared length or a NaN — two values the writer refuses that the tick's gate has to see
	     have not moved since. ]]
	gauged = nw.replicate({
		subject = t.u16,
		data = t.struct({ cells = t.array(t.u8, 3), speed = t.f32 }),
		audience = nw.audience.everyone,
		store = nw.store.of(gauges),
	}),
})

Namespace.seal()

local channel = declared.channels.entities :: any
local shared = declared.channels.commons :: any
local mine = declared.channels.personal :: any
local heavy = declared.channels.bulk :: any
local held = declared.channels.held :: any
local escort = declared.channels.escort :: any
local sparse = declared.channels.sparse :: any
local parts = declared.channels.parts :: any
local codes = declared.channels.coded :: any
local gauged = declared.channels.gauged :: any

local function channelById(id: number): any?
	if id == parts.id then
		return parts
	end

	if id == gauged.id then
		return gauged
	end

	if id == codes.id then
		return codes
	end

	if id == channel.id then
		return channel
	end

	if id == shared.id then
		return shared
	end

	if id == mine.id then
		return mine
	end

	if id == held.id then
		return held
	end

	if id == escort.id then
		return escort
	end

	if id == sparse.id then
		return sparse
	end

	return if id == heavy.id then heavy else nil
end

-- ---------------------------------------------------------------------------------------------
-- The two peers
-- ---------------------------------------------------------------------------------------------

type Frame = { packed: buffer, instances: { any }, to: any }

local toClient: { Frame } = {}
local toServer: { Frame } = {}
local carried: { Frame } = {}

local function linkInto(queue: { Frame }): Link.Link
	return {
		send = function(_reliable, destination, packed, instances)
			table.insert(queue, { packed = packed, instances = instances, to = destination })
		end,

		sendAll = function(_reliable, packed, instances)
			table.insert(queue, { packed = packed, instances = instances, to = "everyone" })
		end,

		receive = function() end,
	}
end

local roster: Recipients.Roster = {
	--[[ Whoever has not left, the way `Players:GetPlayers()` answers it. A broadcast's recipients
	     *are* this list, so a roster that kept naming a departed player would send her snapshots
	     from every `everyone` channel and the departed-owner section below would be measuring
	     the rig. ]]
	all = function()
		local present = {}

		for _, who in { alice, bob } do
			if not departed[who] then
				table.insert(present, who)
			end
		end

		return present
	end,

	owner = function(): any?
		return alice
	end,

	within = function(_subject: any, _studs: number, out: { any }): number
		out[1] = alice
		return 1
	end,

	--[[ Which of the stand-ins are real, which is what `has` is for and what production always
	     supplies. A rig that leaves it out runs the degraded path everywhere — and until M4 phase 8
	     that path was also runtime-dependent, so this file passed on every lune run and went red the
	     moment the place was opened. ]]
	has = function(who: any): boolean
		return (who == alice or who == bob) and not departed[who]
	end,
}

local serverOut = Outbound.new(linkInto(toClient), roster)
local clientOut = Outbound.new(linkInto(toServer), roster)

local serverBaselines = Baseline.new(true)

--[[
	**Two clients, each with its own everything**, and the first draft of this file had one.

	With one, every packet in the outgoing queue was fed to it regardless of who it was addressed
	to — so a client that had been told a subject was gone was handed the *other* client's copy of
	it on the next frame and looked correct. The rig asserted nothing about audiences, which is half
	of what this milestone is.

	`mirror` is what the game on that client ended up with, built only from what its handler was
	told, so asserting on it is asserting what a player sees.
]]
type Peer = {
	who: any,
	inbound: Inbound.Inbound,
	baselines: Baseline.Baseline,
	mirror: { [number]: any },
	broadcast: { [number]: any },
	resyncs: number,
	--[[ The Instances this client once had and no longer does — what its DataModel would answer,
	     which lune has none of. ]]
	gone: { [any]: boolean },
}

local peers: { [any]: Peer } = {}
local receiving: Peer

--[[ One handler for the channel, reading which client it is running for off `receiving`. A real
     game has one client per process and no such indirection; two peers in one process is the test
     artefact, and this is where it is paid for. ]]
channel.handler = function(subject: number, value: any)
	receiving.mirror[subject] = value
end

shared.handler = function(subject: number, value: any)
	receiving.broadcast[subject] = value
end

local function peerFor(who: any): Peer
	local peer: Peer = {
		who = who,
		inbound = nil :: any,
		baselines = Baseline.new(false),
		mirror = {},
		broadcast = {},
		resyncs = 0,
		gone = {},
	}

	peer.inbound = Inbound.new({
		resolve = channelById,

		admit = function(): string?
			return nil
		end,

		isServer = false,
		baselines = peer.baselines,

		desynced = function(lost: any)
			peer.resyncs += 1
			clientOut.resync(lost)
		end,

		--[[ Supplied rather than left to the default, so that this file means the same thing in
		     Studio — where the stand-ins are real Instances parented nowhere, and the default
		     would call every one of them gone. ]]
		departed = function(subject: any): boolean
			return peer.gone[subject] == true
		end,
	})

	peers[who] = peer
	return peer
end

peerFor(alice)
peerFor(bob)

local serverIn = Inbound.new({
	resolve = channelById,

	admit = function(): string?
		return nil
	end,

	isServer = true,
	baselines = serverBaselines,
})

--[[
	The real `Outbound`, with one question asked of it on the way past: **how many times did the tick
	attempt a change.**

	A count rather than a clock, which is `CLAUDE.md` §9 — count it instead of weighing it. The M4
	report's finding was that the tick attempted one encode per (subject, recipient) pair whether or
	not anything had moved, and "the tick got faster" is a claim that needs a machine, a spread and a
	control group. "The tick asked twice where it used to ask a hundred times" needs none of them,
	and it is the same fact.

	`change` is the only thing the tick calls on an outbound, so this is the whole surface — and if
	that stops being true, the tick raises here rather than quietly measuring less than it says.
]]
local attempts = 0

--[[ Only `change` is stood in, because only `change` is counted; the rest of the record is the real
     one. Through `any` because `Tick.Config` names `Outbound.Outbound` since M4 report finding 46,
     and a rig that supplies one method has to say that is what it is doing. ]]
local watched = table.clone(serverOut) :: any

watched.change = function(on: any, destination: any, subject: any, old: any, new: any): (boolean, string?)
	attempts += 1
	return serverOut.change(on, destination, subject, old, new)
end

local tick = Tick.new({
	outbound = watched,
	baselines = serverBaselines,
	roster = roster,
	channels = function()
		return { channel, shared, mine, heavy, gauged }
	end,
})

--[[ One frame, in the order `Driver` runs it: the tick fills the outgoing batches, the flush sends
     them, the client reads and dispatches, and anything the client sent back goes the other way.
     Returns how many bytes reached the client. ]]
local function frame(): number
	tick()
	serverOut.flush()

	local bytes = 0

	table.clear(carried)
	table.move(toClient, 1, #toClient, 1, carried)
	table.clear(toClient)

	for _, sent in carried do
		--[[ Routed by who it was addressed to. Feeding every packet to every client is what the
		     first draft did, and it made an audience test pass by accident. ]]
		local peer = peers[sent.to]

		if peer then
			bytes += buffer.len(sent.packed)
			receiving = peer
			peer.inbound.receive(sent.packed, sent.instances, nil)
			peer.inbound.tick()
		end
	end

	--[[ The client's own upstream — only a resync, and only from whoever asked. Attributed to alice
	     because she is the one whose refusals this file provokes. ]]
	clientOut.flush()

	table.clear(carried)
	table.move(toServer, 1, #toServer, 1, carried)
	table.clear(toServer)

	for _, sent in carried do
		serverIn.receive(sent.packed, sent.instances, alice)
	end

	return bytes
end

local function mirrorOf(who: any): { [number]: any }
	return peers[who].mirror
end

local function sees(subject: number, ...: any)
	local seen: { [any]: boolean } = {}

	for _, who in { ... } do
		seen[who] = true
	end

	visible[subject] = seen
end

local function agrees(who: any, subject: number): boolean
	local truth = world[subject]
	local seen = mirrorOf(who)[subject]

	if truth == nil or seen == nil then
		return truth == seen
	end

	return truth.hp == seen.hp
		and truth.gold == seen.gold
		and truth.pos.x == seen.pos.x
		and truth.pos.y == seen.pos.y
		and truth.tag == seen.tag
end

-- ---------------------------------------------------------------------------------------------
-- A subject arriving, changing, and not changing
-- ---------------------------------------------------------------------------------------------

suite.passing()

do
	world[1] = { hp = 10, gold = 500, pos = { x = 1, y = 1 }, tag = nil }
	sees(1, alice)

	local first = frame()
	check("a client with no baseline is correct after one frame", agrees(alice, 1))
	check(`and it cost {first} bytes`, first > 0)

	--[[ One field. The whole point of the milestone, over the real wire. ]]
	world[1] = { hp = 7, gold = 500, pos = { x = 1, y = 1 }, tag = nil }
	local second = frame()

	check("a change arrives", agrees(alice, 1))
	equals("with the field that moved", mirrorOf(alice)[1].hp, 7)
	check(`and {second} bytes is less than the {first} the arrival cost`, second < first)

	--[[ Nothing moved. Not an empty packet — no packet. ]]
	local third = frame()
	equals("an unchanged frame sends nothing at all", third, 0)
	check("and the client is still correct", agrees(alice, 1))

	--[[ Mutating in place rather than replacing, which is what a game using ReplicaService does —
	     `Replica.Data.hp = 4` and nothing else. The diff has to notice. ]]
	world[1].pos.x = 9
	frame()

	equals("an in-place mutation arrives", mirrorOf(alice)[1].pos.x, 9)
	check("and nothing else moved with it", agrees(alice, 1))
end

-- ---------------------------------------------------------------------------------------------
-- Two clients, two baselines
-- ---------------------------------------------------------------------------------------------

do
	--[[ Bob walks in. He has never seen this subject, so he is sent all of it in the same frame
	     alice is sent nothing — which only works because the baseline is per client. ]]
	equals("the second client has seen nothing yet", mirrorOf(bob)[1], nil)

	sees(1, alice, bob)
	local arrival = frame()

	check("the arriving client is correct", agrees(bob, 1))
	check("and it cost more than a change would have", arrival > 0)
	check("the one already there is still correct", agrees(alice, 1))

	--[[ The frame that arrived for bob sent alice nothing, because her baseline was already right.
	     Two clients, two baselines, one tick — which is the whole reason the store is per client. ]]
	equals("and was sent nothing itself", mirrorOf(alice)[1].pos.x, 9)

	world[1] = { hp = 4, gold = 501, pos = { x = 9, y = 1 }, tag = 3 }
	frame()

	check("and both track the next change", agrees(alice, 1))
	check("both of them", agrees(bob, 1))
	equals("including an optional arriving", mirrorOf(alice)[1].tag, 3)
	equals("on both", mirrorOf(bob)[1].tag, 3)
end

-- ---------------------------------------------------------------------------------------------
-- Leaving, which is the case with nothing on the wire to say it until the root bit
-- ---------------------------------------------------------------------------------------------

suite.passing()

do
	--[[
		Alice walks out. `PLAN-M4` D-4: a client leaving is *told to forget*, and this is the
		assertion that the telling happens — without it the subject would sit on her client at
		whatever value it had, forever, and neither side would know.

		The mirror is what a player sees, so asserting on it rather than on the baseline is
		asserting the thing that matters.
	]]
	sees(1, bob)
	frame()

	equals("a client that left is told the subject is gone", mirrorOf(alice)[1], nil)
	equals("and the server stops remembering", serverBaselines.of(alice, channel, 1), nil)
	equals("as does the client", peers[alice].baselines.of(nil, channel, 1), nil)
	check("while the client that stayed is untouched", agrees(bob, 1))

	--[[ The subject keeps moving while she is away, and none of it reaches her. ]]
	world[1] = { hp = 1, gold = 1, pos = { x = 2, y = 2 }, tag = nil }
	frame()
	equals("and nothing reaches her while she is away", mirrorOf(alice)[1], nil)
	check("while the one who stayed keeps tracking it", agrees(bob, 1))

	--[[ Back in. If the departure had not cleared both sides, this would patch against a value
	     neither has and she would be wrong for the session — silently. ]]
	sees(1, alice, bob)
	frame()

	check("re-entering is correct", agrees(alice, 1))
	equals("with the value as it is now", mirrorOf(alice)[1].hp, 1)
end

do
	--[[ A subject the store stops listing at all — a destroyed replica, a key removed. The tick
	     cannot see it in `subjects()`, so it is found by what was there last frame. ]]
	world[2] = { hp = 3, gold = 3, pos = { x = 3, y = 3 }, tag = nil }
	sees(2, alice)
	frame()

	check("a second subject arrives", agrees(alice, 2))

	world[2] = nil
	frame()

	equals("and a destroyed one is taken off the client", mirrorOf(alice)[2], nil)
	equals("with the server forgetting it too", serverBaselines.of(alice, channel, 2), nil)
	check("while the subject beside it is untouched", agrees(alice, 1))

	--[[ Once, not every frame. A removal that repeats would cost a packet per gone subject per
	     frame for the life of the server. ]]
	local after = frame()
	equals("and it is not said twice", after, 0)
end

suite.failing()

-- ---------------------------------------------------------------------------------------------
-- A change that does not arrive, which is the one failure this class cannot absorb
-- ---------------------------------------------------------------------------------------------

do
	Observer.reset()
	Observer.setSink(function() end)

	peers[alice].resyncs = 0

	--[[
		A change that did not arrive whole is every later change made unreadable, because each one is
		relative to a value the client no longer has. So the client notices — it is the endpoint that
		refused the packet — clears the channel, and asks for it again. `PLAN-M4` D-2 expected a
		sequence number on the wire to find the gap; there is none, because the gap does not have to
		be found.

		~~Provoked with `pendingPerBatch = 1`.~~ **That stopped being reachable in M4 phase 8**: the
		pending ceiling is the server's, because the batch's size is only chosen by an untrusted peer
		when the peer is a client, and applying it here was a livelock at 257 subjects (the section
		below). It was also the wrong provocation for this class — it set a limit no game runs, took
		one frame, and then removed the limit before asserting the recovery.

		The packet is damaged instead, which is what the failure looks like in a game: a change whose
		bytes did not all arrive. Truncation rather than a flipped bit, because a flipped bit may
		decode into a different valid value and this section is about the case that cannot.
	]]
	world[3] = { hp = 5, gold = 5, pos = { x = 5, y = 5 }, tag = nil }
	world[4] = { hp = 6, gold = 6, pos = { x = 6, y = 6 }, tag = nil }
	sees(3, alice)
	sees(4, alice)

	tick()
	serverOut.flush()

	local damaged = 0

	table.clear(carried)
	table.move(toClient, 1, #toClient, 1, carried)
	table.clear(toClient)

	for _, sent in carried do
		if peers[sent.to] == peers[alice] then
			--[[ Half the bytes, so the batch's first packet is intact and whatever follows it runs
			     off the end. ]]
			local half = buffer.create(math.floor(buffer.len(sent.packed) / 2))
			buffer.copy(half, 0, sent.packed, 0, buffer.len(half))
			damaged += 1

			receiving = peers[alice]
			peers[alice].inbound.receive(half, sent.instances, nil)
			peers[alice].inbound.tick()
		end
	end

	clientOut.flush()

	table.clear(carried)
	table.move(toServer, 1, #toServer, 1, carried)
	table.clear(toServer)

	for _, sent in carried do
		serverIn.receive(sent.packed, sent.instances, alice)
	end

	equals("the client was sent something", damaged, 1)
	check("something was refused", peers[alice].resyncs > 0)

	--[[ The resync went out and the server cleared what it believed. The next frame therefore
	     sends both in full, and the client is correct again — without the game having noticed
	     anything beyond a late value. ]]
	frame()
	frame()

	check("the first subject is correct again", agrees(alice, 3))
	check("and so is the second", agrees(alice, 4))

	Observer.reset()
end

suite.passing()

-- ---------------------------------------------------------------------------------------------
-- A change beside fields that are zero, which arrives and is not asked for again
-- ---------------------------------------------------------------------------------------------

do
	--[[
		The section above is a change the client is right to give up on. This is the one it must
		not: every field the patch leaves alone is read back out of the baseline, and a baseline
		field holding `0` is a field that is there.

		A merger that takes `0` for "no baseline" refuses the patch, and from outside it looks like
		the section above working — refused, resynced, correct a frame later. Every assertion that
		looks only at the value after recovery passes. What gives it away is the count and the
		bytes: one resync per change, and a snapshot of everything this client can see where a
		two-byte patch was owed. Issue #14 ran exactly that with all eighteen suites green, because
		every baseline in this file started at a number that was not zero.
	]]
	peers[alice].resyncs = 0

	world[60] = { hp = 0, gold = 0, pos = { x = 0, y = 0 }, tag = nil }
	sees(60, alice)

	local arrival = frame()

	check("a subject whose every field is zero arrives", agrees(alice, 60))
	equals("as zero, not as absent", mirrorOf(alice)[60].hp, 0)

	world[60].pos.y = 4
	local change = frame()

	check("one field moving beside the zeros arrives", agrees(alice, 60))
	equals("with the field that moved", mirrorOf(alice)[60].pos.y, 4)
	equals("and the ones that did not still zero", mirrorOf(alice)[60].gold, 0)
	equals("the client did not give the channel up to read it", peers[alice].resyncs, 0)
	check(`and it cost {change} bytes, a patch, not the {arrival} of a snapshot`, change < arrival)
	equals("with nothing owed on the frame after", frame(), 0)

	--[[ Again, so it is every patch and not the first one that is being asserted. ]]
	world[60].hp = 9
	frame()
	world[60].hp = 0
	frame()

	check("a field going back to zero arrives too", agrees(alice, 60))
	equals("still without a resync", peers[alice].resyncs, 0)

	--[[
		The other side of the same line, which is a refusal and is tagged as one: the baseline
		**really** gone. The client drops what it held and the server goes on believing it holds it,
		so the next patch names one field and leaves the rest to a value that is not there. That one
		has to be refused and asked for again — once — or the assertions above would hold for a
		merger that had stopped refusing anything. Nothing else in this file reaches `Delta`'s
		refusal through the real tick: the section above truncates a packet, which fails earlier.

		~~Asked for again at once, with the channel given up.~~ Since `PLAN-M6` D-18 the refusal costs
		that subject and not the channel: the subjects beside it stay held and keep taking patches,
		and the ask is `tick`'s, one window on, at the gap a kept-back subject uses. What was pinned
		here before — `resyncs == 1` in the frame of the refusal — is now `0` there and `1` a window
		later, and the two subjects beside it are asserted *before* the answer as well as after.
	]]
	suite.failing()

	Observer.reset()
	Observer.setSink(function() end)

	local lostReasons: { string } = {}
	local stopLost = Observer.observe(function(rejection)
		table.insert(lostReasons, rejection.reason)
	end)

	peers[alice].baselines.drop(nil, channel, 60)

	world[60].gold = 7
	frame()

	equals("a patch over a baseline the client no longer holds is refused", #lostReasons, 1)
	check(
		"for want of a baseline",
		lostReasons[1] ~= nil and string.find(lostReasons[1], "no baseline", 1, true) ~= nil
	)
	equals("~~and asked for again~~ and is not an ask in that frame", peers[alice].resyncs, 0)
	equals("without the field it carried reaching the game half-merged", mirrorOf(alice)[60].gold, 0)
	check(
		"the subjects beside it are still held",
		peers[alice].baselines.of(nil, channel, 3) ~= nil
			and peers[alice].baselines.of(nil, channel, 4) ~= nil
	)

	--[[ A subject beside it moving, and the lost one moving again: the first is a patch like any
	     other, the second is refused like the first and is still not an ask. ]]
	world[3].hp = 8

	local beside = frame()

	check("a subject beside it still takes a patch", agrees(alice, 3))
	check(`as {beside} bytes, not the {arrival} one subject arrives in`, beside < arrival)
	equals("with nothing refused in it", #lostReasons, 1)

	world[60].gold = 8
	frame()

	equals("a second patch to the lost subject is refused as well", #lostReasons, 2)
	equals("and reaches the game no more than the first", mirrorOf(alice)[60].gold, 0)
	equals("still without an ask", peers[alice].resyncs, 0)

	--[[ The gap. `frame` runs a client's tick only when something arrives for it, so the frames in
	     which nothing does are run by hand — a client counts its gap in those. ]]
	local window = Config.limitOf("resyncTicks")
	local waited = 0

	while peers[alice].resyncs == 0 and waited < 2 * window do
		receiving = peers[alice]
		peers[alice].inbound.tick()
		waited += 1
	end

	equals("the channel is asked for when the gap passes", peers[alice].resyncs, 1)
	check(`which is inside one window: {waited} frames of {window}`, waited <= window)

	--[[ The ask goes up. This is the second resync alice has sent on this channel, and the server
	     coalesces a second one inside `resyncTicks` rather than acting on it (M4). `frame` drives
	     the tick and not the server's inbound, which is what counts that window — so it is closed
	     by hand here, the way thirty frames of `Driver` would have. ]]
	frame()

	for _ = 1, window do
		serverIn.tick()
	end

	frame()

	check("and the snapshot that answers it puts the client right", agrees(alice, 60))
	equals("with the field both refused patches carried", mirrorOf(alice)[60].gold, 8)
	equals("as one resync, not one a frame", peers[alice].resyncs, 1)
	check("with the other subjects on the channel right again too", agrees(alice, 3) and agrees(alice, 4))

	--[[ And with the subject back there is nothing left to ask about: the gap passes twice over
	     without another. ]]
	for _ = 1, 4 * window do
		receiving = peers[alice]
		peers[alice].inbound.tick()
	end

	frame()

	equals("a subject that came back is not asked about again", peers[alice].resyncs, 1)

	--[[
		A subject lost into a record that is waiting out its gap with nothing owed.

		Such a record is on its way to being dropped, and the gap it has left is whatever is left —
		here four frames. What is most often lost is a patch in flight behind a give-up, with the
		answer already on its way and the server allowed to hold that answer for a window. An ask
		four frames on overtakes it and buys a second resend of the channel. So the first thing an
		idle record is owed waits a full window from the loss, as the first thing a new one does.
	]]
	--[[ By what was said, because the server's own reports — an ask it deferred — reach the same
	     observer. ]]
	local function wanting(): number
		local count = 0

		for _, reason in lostReasons do
			if string.find(reason, "no baseline", 1, true) then
				count += 1
			end
		end

		return count
	end

	peers[alice].resyncs = 0
	peers[alice].baselines.drop(nil, channel, 60)
	world[60].gold = 9
	frame()

	equals("a subject lost again is refused again", wanting(), 3)

	--[[ Put right before its gap passes, by an ask from elsewhere — sent by hand, deferred by the
	     server as the second inside its window, and honoured when that window is closed. ]]
	clientOut.resync(channel)
	frame()

	for _ = 1, window do
		serverIn.tick()
	end

	frame()

	check("an answer that arrives first puts the subject right", agrees(alice, 60))
	equals("with no ask of the client's own", peers[alice].resyncs, 0)

	--[[ Two of her frames have gone by since the loss. Run on to four before the gap. ]]
	for _ = 1, window - 2 - 4 do
		receiving = peers[alice]
		peers[alice].inbound.tick()
	end

	equals("and the gap has not passed", peers[alice].resyncs, 0)

	peers[alice].baselines.drop(nil, channel, 60)
	world[60].gold = 10
	frame()

	equals("a subject lost four frames before an idle record's gap is refused like any other", wanting(), 4)

	local sinceLoss = 1

	while peers[alice].resyncs == 0 and sinceLoss < 3 * window do
		receiving = peers[alice]
		peers[alice].inbound.tick()
		sinceLoss += 1
	end

	equals("and is asked about a full window after it was lost, not four frames after", sinceLoss, window)

	frame()

	for _ = 1, window do
		serverIn.tick()
	end

	frame()

	check("which the answer puts right", agrees(alice, 60))

	for _ = 1, 4 * window do
		receiving = peers[alice]
		peers[alice].inbound.tick()
	end

	frame()

	equals("for that one ask", peers[alice].resyncs, 1)

	stopLost()
	Observer.reset()

	suite.passing()

	--[[ Taken away again, so the sections below count the subjects they made. ]]
	world[60] = nil
	visible[60] = nil
	frame()

	equals("and the subject leaves like any other", mirrorOf(alice)[60], nil)
end

-- ---------------------------------------------------------------------------------------------
-- More subjects than a batch may hold, at the limits a game actually runs
-- ---------------------------------------------------------------------------------------------

suite.passing()

do
	--[[
		**The section above is one frame away from this one, and that is why it passed.**

		It sets `pendingPerBatch = 1`, takes one frame, and then calls `Config.reset()`. The recovery
		it asserts is therefore a recovery *with the limit gone*. A game does not get to remove the
		limit: it is 256 by default and it is 256 on the frame after the refusal too.

		With it in force on the client the channel never converges. The client refuses past the
		ceiling, a refused change gives up the channel, giving up clears the baselines applied
		earlier in the same batch, the resync makes the server clear what it believed, and the next
		tick sends the same oversized batch. Measured before the fix, with the real tick and the
		default limits: 257 subjects → 1,543 bytes down and 5 up **every frame**, mirror stuck at
		256, both sides ending each frame holding nothing; 300 subjects → 1,801 down, 177 up, 44
		refusals and 44 resyncs a frame, forever. One subject over the limit was a channel that never
		worked.

		The fix is that the ceiling is the *server's*: the batch's size is chosen by an untrusted peer
		only when the peer is a client (`src/transport/Inbound.luau`, `refreshCeiling`).

		This section runs at the **default** configuration for that reason. It is the one thing the
		file was not doing.
	]]
	local COUNT = 300
	local before = peers[alice].resyncs

	--[[
		`pendingPerBatch` stays at its default — it is the limit under test. `baselinesPerClient` is
		raised because it is a *different* limit with a defect of its own: past it the tick re-sends
		the whole subject every frame with nothing changing, deep-clones it, throws the clone away
		and reports. Both defaults are 256, so any count that exercises the batch ceiling also
		exercises the baseline ceiling, and leaving them tangled would have this section fail for the
		other one's reason.

		That defect is real and is filed as its own finding; what it is not is this section's
		subject. Raising it is how the two are told apart.
	]]
	Config.configure({ limits = { baselinesPerClient = 1024 } })

	for subject = 100, 100 + COUNT - 1 do
		world[subject] = { hp = 1, gold = 2, pos = { x = 3, y = 4 }, tag = nil }
		sees(subject, alice)
	end

	equals("the limit this runs against is the shipped one", Config.limitOf("pendingPerBatch"), 256)

	frame()

	local arrived = 0

	for subject = 100, 100 + COUNT - 1 do
		if agrees(alice, subject) then
			arrived += 1
		end
	end

	equals(`all {COUNT} subjects arrive in the frame that sent them`, arrived, COUNT)
	equals("and nothing was given up on", peers[alice].resyncs, before)

	--[[ And it stays converged. The livelock's signature was a frame that never went quiet, so the
	     assertion that names it is a second frame carrying no change for a world that did not
	     move. ]]
	local settled = frame()

	equals("a frame that changed nothing sends no change", settled, 0)
	equals("still nothing given up on", peers[alice].resyncs, before)

	for subject = 100, 100 + COUNT - 1 do
		world[subject] = nil
		visible[subject] = nil
	end

	frame()
	Config.reset()
end

-- ---------------------------------------------------------------------------------------------
-- What a tick costs when nothing moved, which was an encode attempt per pair (M4 report)
-- ---------------------------------------------------------------------------------------------

do
	Observer.reset()
	Observer.setSink(function() end)

	--[[
		The finding, in the one unit that needs no machine: **how many times the tick asked
		`Outbound.change` whether there was anything to send.**

		Before M4 phase 8 the answer was subjects × recipients, every tick, for a world at rest — a
		`switchTo`, a `pcall`, a `Buffer.mark`, the whole differ walk and a `rollback` per pair, to
		conclude nothing. `bench/tick.luau` prices it: fifty players and five hundred subjects cost
		36.3 ms a tick with **nothing moving**, twice a frame at 60 FPS, and a tenth of the world
		moving cost the same 36.5. The price was the asking, not the answering.

		What replaced it is one comparison per subject against the snapshot every settled client
		holds, and a pointer comparison per recipient asking whether that is what they hold. So
		almost everything below is about **when the gate must not fire**: a gate that skips one
		packet it owed is worse than every millisecond it saves, because the client is then wrong
		for ever and neither side knows.

		Each of those was confirmed against a gate written one line too eager —
		`local settled = held ~= nil`, which trusts the snapshot instead of comparing it against the
		store — and every "arrives" case here goes red under it.
	]]
	local leftovers: { number } = {}

	for subject in world do
		table.insert(leftovers, subject)
	end

	for _, subject in leftovers do
		world[subject] = nil
		visible[subject] = nil
	end

	frame()

	local function shares(who: any, subject: number): boolean
		local truth = commons[subject]
		local seen = peers[who].broadcast[subject]

		if truth == nil or seen == nil then
			return truth == seen
		end

		return truth.hp == seen.hp and truth.gold == seen.gold
	end

	world[700] = { hp = 10, gold = 500, pos = { x = 1, y = 1 }, tag = 3 }
	sees(700, alice, bob)
	frame()

	check("both clients hold the subject", agrees(alice, 700) and agrees(bob, 700))

	attempts = 0
	local quiet = frame()

	equals("a tick over a world at rest sends nothing", quiet, 0)
	equals("and does not ask whether it should", attempts, 0)

	--[[ One field, then a nested one — the comparison recurses, and a shallow one would pass the
	     second of these and freeze the subject at its old position on every client. ]]
	world[700].hp = 7
	frame()

	equals("a field that moved arrives", mirrorOf(alice)[700].hp, 7)
	equals("at both clients", mirrorOf(bob)[700].hp, 7)

	world[700].pos.x = 9
	frame()
	equals("so does a nested one", mirrorOf(alice)[700].pos.x, 9)

	--[[ And a field *removed*. An optional set to nil is a key that is no longer in the table, which
	     a walk over the current value cannot see — so the comparison walks the baseline as well. ]]
	world[700].tag = nil
	frame()

	equals("and a field that went away", mirrorOf(alice)[700].tag, nil)
	check("with the rest of the subject intact", agrees(alice, 700))

	attempts = 0
	frame()
	equals("after which it is quiet again", attempts, 0)

	--[[ Out of the audience: the removal the gate must never swallow, because the client keeps the
	     subject at whatever value it had when they left and nothing on either side would know. ]]
	sees(700, alice)
	frame()
	equals("a client that walked out is told to forget", mirrorOf(bob)[700], nil)

	--[[
		And back in. `settled` is true — the subject has not moved — and the gate must still not
		fire, because what it proves is "this recipient already holds this value" and bob holds
		nothing.
	]]
	sees(700, alice, bob)
	attempts = 0
	frame()

	check("a client that walked back in is sent it again", agrees(bob, 700))
	equals("and that took one attempt, not one per recipient", attempts, 1)

	--[[
		What he was handed is **the table alice already holds**, not a second one equal to it.

		This is the assertion that makes the gate worth having rather than merely correct. Two
		snapshots put the two clients in different identity classes, and from then on every tick
		costs alice an attempt that writes nothing, for ever — the gate would be present, passing its
		own tests, and buying nothing. Seeding the tick's per-subject copy with the snapshot it
		already had is the one line that prevents it, and this is the only thing that would notice
		that line going away.
	]]
	check(
		"and he was handed the snapshot alice holds, not a copy of it",
		serverBaselines.of(bob, channel, 700) == serverBaselines.of(alice, channel, 700)
	)

	attempts = 0
	frame()
	equals("so the tick after a client joins is quiet too", attempts, 0)

	--[[ A client that gave up on the channel. The gate reads the baseline rather than a flag it
	     keeps, so a baseline that went away is a full send — which is the whole of why a resync
	     works. ]]
	serverBaselines.desync(alice, channel)
	attempts = 0
	frame()

	check("a client that resynced is sent the subject again", agrees(alice, 700))
	equals("and nobody else was asked", attempts, 1)

	--[[
		The other audience kind, and the branch it selects: a broadcast's recipients *are* the
		roster, so the pass that hunts for players who have stopped being recipients is skipped
		outright — it is O(players) `among` scans over an array of the same players, O(players²) per
		subject, to conclude nothing. What a broadcast can still have is the removal below.
	]]
	commons[800] = { hp = 4, gold = 40, pos = { x = 2, y = 2 }, tag = nil }
	frame()

	check("a broadcast subject reaches both clients", shares(alice, 800) and shares(bob, 800))

	attempts = 0
	frame()
	equals("and a broadcast at rest asks nothing either", attempts, 0)

	commons[800] = nil
	frame()

	equals("a broadcast subject that stops existing is removed", peers[alice].broadcast[800], nil)
	equals("from everyone", peers[bob].broadcast[800], nil)

	commons[800] = { hp = 6, gold = 60, pos = { x = 3, y = 3 }, tag = nil }
	frame()
	check("and comes back whole when it exists again", shares(alice, 800) and shares(bob, 800))

	suite.failing()

	--[[
		A value the schema cannot encode, which is the one path where the tick asks and gets neither
		a yes nor a no. `Outbound.change` reports it and answers false, and because nothing was
		written no snapshot is recorded — so the next tick compares against the last value the
		clients actually have and tries again, rather than believing it sent something.

		The guard that skips recording is about allocation rather than correctness, and saying so is
		the point: a subject nobody can see would otherwise deep-clone itself once a tick for the
		life of the server. What this section can check is the behaviour, which is that a refused
		encode is loud and is retried.
	]]
	local reported = 0

	Observer.observe(function()
		reported += 1
	end)

	world[700].hp = 300
	frame()

	check("a value the schema refuses is reported", reported > 0)
	equals("and does not reach the client", mirrorOf(alice)[700].hp, 7)

	suite.passing()

	world[700].hp = 9
	frame()

	equals("and the next value that fits arrives", mirrorOf(alice)[700].hp, 9)
	check("at both clients", agrees(bob, 700))

	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- The value a handler is given, which is this client's baseline (M4 report)
-- ---------------------------------------------------------------------------------------------

do
	--[[
		`:listen` hands the client the whole value, and until M4 phase 8 nothing said what that value
		*is*. It is the baseline — `Delta`'s merger folds the patch into what the client already had
		and returns every untouched subtree by reference, which is why one field of twelve costs
		three bytes — and `Inbound` records the same table it dispatches.

		So the habit every state library teaches wrote straight into it. Measured before the fix:
		`seen.hp = 3`, then a patch carrying only `gold`, and the server says hp=10 while the client
		sees hp=3 — for ever, because every later patch is folded into the corrupted base, and
		neither end has anything to compare.

		A deep defensive copy per subject per patch is the sharing thrown away to protect it. The
		value is frozen instead, which allocates nothing and moves the failure to the line that
		causes it.
	]]
	world[900] = { hp = 10, gold = 5, pos = { x = 1, y = 1 }, tag = nil }
	sees(900, alice)
	frame()

	local seen = mirrorOf(alice)[900]

	check(
		"the handler was given this client's own baseline",
		seen == peers[alice].baselines.of(nil, channel, 900)
	)

	suite.failing()

	check("which is frozen", table.isfrozen(seen))
	check("and so is what is nested inside it", table.isfrozen(seen.pos))

	local wrote = pcall(function()
		seen.hp = 3
	end)

	check("so the write that used to corrupt it raises", not wrote)

	local nested = pcall(function()
		seen.pos.x = 3
	end)

	check("and the one a shallow freeze would have missed raises too", not nested)

	suite.passing()

	--[[ The report's measurement, replayed with the write refused: a patch that carries only `gold`
	     leaves `hp` at what the server has, rather than at what the game wrote. ]]
	world[900].gold = 6
	frame()

	equals("a later patch carries only what moved", mirrorOf(alice)[900].gold, 6)
	equals("and the field the game tried to write is still the server's", mirrorOf(alice)[900].hp, 10)

	--[[ And netweave still folds into it. `table.clone` hands back an unfrozen copy, which is what
	     lets the merger keep working over a frozen base — the one property this whole approach rests
	     on, asserted rather than assumed. ]]
	world[900].pos.x = 4
	frame()

	local moved = mirrorOf(alice)[900]

	equals("a nested change folds into a frozen baseline", moved.pos.x, 4)
	check("and what comes out is frozen as well", table.isfrozen(moved) and table.isfrozen(moved.pos))

	--[[ The sharing, which is both the reason the hazard existed and the reason the fix is cheap: a
	     subtree the patch did not touch is the *same table*, already frozen, so the walk stops
	     there. ]]
	world[900].gold = 7
	frame()

	local after = mirrorOf(alice)[900]

	check("a subtree the patch did not touch comes back by reference", after.pos == moved.pos)
	check("so freezing it a second time has nothing to visit", table.isfrozen(after.pos))
end

-- ---------------------------------------------------------------------------------------------
-- A snapshot that arrives before anyone is listening
-- ---------------------------------------------------------------------------------------------

do
	--[[
		Every other class queues a packet for a handler attached one frame late. `replicate` bypassed
		that queue: the snapshot was folded into the baseline, then dispatched to a nil handler —
		reported as the game's own handler raising, with a traceback — and never sent again, because
		the baseline already said the client had it. A static subject was invisible for the session,
		on the join path, in exactly the module order the queue exists for (M4-1, 중대). The baseline
		is the queue (PLAN-M4-BUG D-3), and `drain` walks it.

		The report's five-step probe, on the broadcast channel so no audience is in play. Two
		subjects: one that will change, so the patch path is seen to still work, and one that never
		does, which is the one that used to vanish.
	]]
	Observer.reset()
	Observer.setSink(function() end)

	local blamed = 0

	Observer.observe(function(rejection)
		if rejection.stage == "handler" then
			blamed += 1
		end
	end)

	--[[ What the game on that client was handed for the subject, or a stand-in that fails every
	     assertion about it — indexing a subject that never arrived would abort the file instead. ]]
	local NOTHING = { hp = "(never delivered)" }

	local function handed(who: any, subject: number): any
		return peers[who].broadcast[subject] or NOTHING
	end

	local listening = shared.handler
	shared.handler = nil

	commons[950] = { hp = 1, gold = 1, pos = { x = 1, y = 1 }, tag = nil }
	commons[951] = { hp = 2, gold = 2, pos = { x = 2, y = 2 }, tag = nil }
	frame()

	equals("no handler is blamed for a packet nobody was listening to", blamed, 0)
	check(
		"the client holds the first subject in its baseline",
		peers[alice].baselines.of(nil, shared, 950) ~= nil
	)
	check("and the second", peers[alice].baselines.of(nil, shared, 951) ~= nil)
	equals("and the game has seen neither", peers[alice].broadcast[950], nil)

	shared.handler = listening

	for _, who in { alice, bob } do
		receiving = peers[who]
		peers[who].inbound.drain(shared)
	end

	equals("a listener attached late is handed the first subject", handed(alice, 950).hp, 1)
	equals("and the second, which will never change", handed(alice, 951).hp, 2)
	equals("on the other client too", handed(bob, 951).hp, 2)

	commons[950].hp = 9

	for _ = 1, 3 do
		frame()
	end

	equals("a later change still arrives as a patch", handed(alice, 950).hp, 9)
	equals("and the static subject is still what it was", handed(alice, 951).hp, 2)
	equals("with nobody blamed along the way", blamed, 0)

	commons[950] = nil
	commons[951] = nil
	frame()
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- The tick reads the schema's keys and nothing else
-- ---------------------------------------------------------------------------------------------

do
	--[[
		The phase 8 gate compared the game's whole table, so a key the schema never reads but which
		changes every frame — `lastSeen = os.clock()`, a `Character` reference — made every subject
		"moved" and brought back the per-pair attempt the gate removed: 31 ms a tick at 50 × 500
		with nothing the schema reads moving (`bench/tick`, `extra key`, M4-1). A subtree the schema
		never reads was cloned into every baseline. And a cycle through such a key overflowed the
		stack, a fourth way for game data to abort the frame's flush.
	]]
	Observer.reset()
	Observer.setSink(function() end)

	commons[960] =
		{ hp = 1, gold = 1, pos = { x = 1, y = 1 }, tag = nil, lastSeen = 0, inventory = { 1, 2, 3 } }
	commons[960].self = commons[960]

	--[[ Under `pcall`, because the pre-fix walk overflowed the stack here and a raise would abort
	     the file rather than fail the assertion. ]]
	local survived = pcall(frame)

	check("a cycle through a non-schema key does not abort the frame", survived)
	equals("and the subject is sent", (peers[alice].broadcast[960] or {}).hp, 1)

	local kept = serverBaselines.of(alice, shared, 960) or { lastSeen = "(no baseline)" }
	check("its baseline carries only the schema's keys", kept.lastSeen == nil and kept.inventory == nil)
	check("and not the cycle", kept.self == nil)

	--[[ Removed before the frames below, so that over the pre-fix tick the rest of this section
	     fails on its own assertions instead of overflowing again. ]]
	commons[960].self = nil

	for _ = 1, 5 do
		commons[960].lastSeen += 1
		attempts = 0
		frame()
	end

	equals("a non-schema key changing every frame costs no attempt", attempts, 0)

	commons[960].hp = 2
	attempts = 0
	frame()
	equals("while a schema key moving still arrives", peers[alice].broadcast[960].hp, 2)
	check("with one attempt per recipient", attempts == 2)

	commons[960] = nil
	frame()
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A raise inside game code loses one channel's frame, not every channel's flush
-- ---------------------------------------------------------------------------------------------

do
	--[[
		A store, a selector or a subject that is NaN raising inside the tick used to stall every
		outbound channel for every player, because `Driver` runs the tick before `outbound.flush`
		and nothing caught it (M4 report, finding 20). Each channel's tick is under its own guard
		now: the raising channel is skipped and reported, the others go out.
	]]
	Observer.reset()
	Observer.setSink(function() end)

	local blamed: { string } = {}

	Observer.observe(function(rejection)
		if rejection.stage == "replicate" then
			table.insert(blamed, rejection.reason)
		end
	end)

	local honest = mine.store
	owned[975] = { hp = 5, gold = 5, pos = { x = 5, y = 5 }, tag = nil }

	mine.store = {
		subjects = honest.subjects,
		read = function(subject: any): any
			if subject == 975 then
				error("the game's store raised")
			end

			return honest.read(subject)
		end,
	}

	commons[961] = { hp = 7, gold = 7, pos = { x = 7, y = 7 }, tag = nil }

	local survived = pcall(frame)

	suite.failing()

	check("the frame does not raise", survived)
	equals("the other channel's change still went out", (peers[alice].broadcast[961] or {}).hp, 7)
	equals("and the raise is one report", #blamed, 1)
	check("naming what raised", string.find(blamed[1] or "", "the game's store raised", 1, true) ~= nil)

	suite.passing()

	mine.store = honest
	owned[975] = nil
	commons[961] = nil
	frame()
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A subject no packet can carry is tried once per value, not once per recipient per frame
-- ---------------------------------------------------------------------------------------------

do
	--[[
		A change the writer refuses used to be attempted again for every recipient on every frame,
		for ever, with the same report each time (M4 report, finding 24: 5 of 5 false, the subject
		never advances). It is attempted once per value now and left alone until it moves.

		~~A change past the two-byte length prefix~~ was the value this section was written with,
		and since issue #4 that one is framed and arrives — the section below. What still cannot be
		written is a value the schema refuses, so the subject here holds a byte that is not one.
	]]
	Observer.reset()
	Observer.setSink(function() end)

	local refusals = 0
	local said = ""

	Observer.observe(function(rejection)
		if rejection.stage == "replicate" then
			refusals += 1
			said = rejection.reason
		end
	end)

	heavy.handler = function(subject: number, value: any)
		receiving.mirror[subject] = value
	end

	bulky[1] = { blob = { 1, 2, 300 } }

	attempts = 0
	frame()

	suite.failing()

	equals("the first frame tries every recipient", attempts, 2)
	check("and each attempt is reported", refusals >= 1)
	check(
		"as the value the schema refused",
		string.find(said, "300 is outside the declared range", 1, true) ~= nil
	)

	local afterwards = 0
	for _ = 1, 5 do
		attempts = 0
		frame()
		afterwards += attempts
	end

	equals("the frames after it try nobody", afterwards, 0)
	equals("nothing reached a client", mirrorOf(alice)[1], nil)

	suite.passing()

	--[[ When the value moves it is tried again, and a value that fits arrives. ]]
	bulky[1] = { blob = { 1, 2, 3 } }
	attempts = 0
	frame()

	equals("a value that fits is tried", attempts, 2)
	equals("and arrives", #(mirrorOf(alice)[1] or { blob = {} }).blob, 3)

	bulky[1] = nil
	frame()
	heavy.handler = nil
	Observer.reset()
end

do
	--[[
		The two values the gate above did not hold for, because the tick's `moved` could not see that
		they had not moved since they were refused.

		A NaN is not equal to itself, so a float left holding one was "moved" every tick and tried
		and reported once per recipient per tick for ever (M6 audit REPL-8: 600 reports in 60 ticks
		to ten recipients). And an exact array of non-optionals was walked to its declared length,
		so an element past it — which the writer refuses — was not seen at all until another field
		moved (found in M6 phase 1).
	]]
	Observer.reset()
	Observer.setSink(function() end)

	local refusals = 0
	local said = ""

	Observer.observe(function(rejection)
		if rejection.stage == "replicate" then
			refusals += 1
			said = rejection.reason
		end
	end)

	local got: { [number]: any } = {}

	gauged.handler = function(subject: number, value: any)
		got[subject] = value
	end

	gauges[1] = { cells = { 1, 2, 3 }, speed = 1 }
	frame()
	check("a value that fits arrives", got[1] ~= nil and got[1].speed == 1)

	suite.failing()

	gauges[1].speed = 0 / 0
	attempts = 0
	refusals = 0
	frame()

	equals("a NaN is tried for every recipient once", attempts, 2)
	check(
		"and refused, as the value it is",
		refusals >= 1 and string.find(said, "nan is outside the declared range", 1, true) ~= nil
	)

	local afterwards, reported = 0, refusals

	for _ = 1, 60 do
		attempts = 0
		frame()
		afterwards += attempts
	end

	equals("sixty frames left holding it try nobody", afterwards, 0)
	equals("and say nothing more", refusals, reported)
	equals("the client keeps the last value it was sent", got[1].speed, 1)

	gauges[1].speed = 2
	attempts = 0
	frame()

	equals("a number again is tried", attempts, 2)
	equals("and arrives", got[1].speed, 2)

	--[[ One element past the length: in place, so nothing the walk reads up to the length moves. ]]
	gauges[1].cells[4] = 9
	attempts = 0
	refusals = 0
	frame()

	equals("an element past an exact length is seen, and tried for every recipient", attempts, 2)
	check(
		"and refused for the length",
		refusals >= 1 and string.find(said, "must hold exactly 3, got 4", 1, true) ~= nil
	)

	afterwards, reported = 0, refusals

	for _ = 1, 60 do
		attempts = 0
		frame()
		afterwards += attempts
	end

	equals("sixty frames left holding it try nobody", afterwards, 0)
	equals("and say nothing more", refusals, reported)

	suite.passing()

	gauges[1].cells[4] = nil
	attempts = 0
	frame()

	equals("taken away again, the value is tried", attempts, 2)
	check("and the client holds the length it was declared with", #got[1].cells == 3)

	gauges[1] = nil
	frame()
	gauged.handler = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A change larger than two length bytes hold arrives
-- ---------------------------------------------------------------------------------------------

do
	--[[
		A change is always framed by its length, and the writer widened that length to two bytes
		and raised past them: 16,383. `t.array(t.u8)` declares 65,535, so the channel was accepted
		and a subject that grew past the cap was reported and never sent — the one above, before
		issue #4. The reader takes a varint of up to five bytes and always did, so the writer
		widens as far as the value needs and the subject arrives.
	]]
	Observer.reset()
	Observer.setSink(function() end)

	local refusals = 0

	Observer.observe(function()
		refusals += 1
	end)

	heavy.handler = function(subject: number, value: any)
		receiving.mirror[subject] = value
	end

	bulky[2] = { blob = table.create(20000, 1) }

	attempts = 0
	frame()

	local arrived = mirrorOf(alice)[2] or { blob = {} }

	equals("a 20,000-byte subject is tried for both recipients", attempts, 2)
	equals("and arrives whole", #arrived.blob, 20000)
	equals("with its last byte", arrived.blob[20000], 1)
	equals("and nothing is reported", refusals, 0)

	--[[ A change against it is a change like any other: the next frame says what moved and no
	     more than that, which is one element out of twenty thousand resent as the array. ]]
	local moved = table.create(20000, 1)
	moved[20000] = 2
	bulky[2] = { blob = moved }
	frame()

	equals("a later change to it arrives too", (mirrorOf(alice)[2] or { blob = {} }).blob[20000], 2)
	equals("still with nothing reported", refusals, 0)

	bulky[2] = nil
	frame()
	heavy.handler = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A player who has left stays gone, through the real tick
-- ---------------------------------------------------------------------------------------------

do
	--[[
		`Baseline.forget` has no guard against `keep` recreating the entry, so what keeps a departed
		player's baselines gone is the tick never naming them again. 2ea8c90 made that true for a
		`select` audience; `owner` returned the roster's answer unchecked, and the roster's answer
		for a `Player`-keyed subject is the instance itself, connected or not. A store that lists
		the departed player's subject for one more tick — a profile save that yields — rebuilt one
		baseline per subject and one parked send record, for the life of the server (M4 report,
		finding 19; M4-1). No test ran `forget` against the real `Tick` and looked the next frame.
	]]
	Observer.reset()
	Observer.setSink(function() end)

	mine.handler = function(subject: number, value: any)
		receiving.mirror[subject] = value
	end

	owned[970] = { hp = 3, gold = 30, pos = { x = 7, y = 7 }, tag = nil }
	frame()

	equals("the owner is sent her subject", mirrorOf(alice)[970].hp, 3)
	check("and holds a baseline for it", serverBaselines.of(alice, mine, 970) ~= nil)

	--[[ She leaves, the way `Driver` sees it: the roster stops having her and every store forgets
	     her — but the game's own store still lists her subject for this tick. ]]
	departed[alice] = true
	serverBaselines.forget(alice)
	serverOut.forget(alice)

	local sent = frame()

	equals("nothing is sent to a player who has left", sent, 0)
	equals("and no baseline is rebuilt for her", serverBaselines.held(alice), 0)

	frame()
	equals("nor on the frame after", serverBaselines.held(alice), 0)

	departed[alice] = nil
	owned[970] = nil
	frame()
	mine.handler = nil
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A replicated value naming an Instance this client cannot see
-- ---------------------------------------------------------------------------------------------

suite.failing()

do
	--[[
		GitHub #5, for the class where it costs most. A change is read by the sink, in the middle of
		the batch, against a baseline — so a sidecar read from the wrong place is not a packet refused
		but a wrong Instance folded into state the client keeps.

		The changes are written by hand and fed straight to the client: the server half is not what
		is tested, and the loss happens between the two.
	]]
	Observer.reset()
	Observer.setSink(function() end)

	local refusals: { Observer.Rejection } = {}
	local stop = Observer.observe(function(rejection)
		table.insert(refusals, table.clone(rejection))
	end)

	local got: { [number]: any } = {}

	held.handler = function(subject: number, value: any)
		got[subject] = value
	end

	local peer = peers[alice]
	local first = harness.instance("first")
	local hidden = harness.instance("hidden")
	local third = harness.instance("third")

	local function feed(packed: buffer, instances: { unknown })
		receiving = peer
		peer.inbound.receive(packed, instances, nil)
		peer.inbound.tick()
	end

	Buffer.take()
	Buffer.load(nil)
	Batch.writeChange(held, 1, nil, { who = first, n = 1 })
	Batch.writeChange(held, 2, nil, { who = hidden, n = 2 })
	Batch.writeChange(held, 3, nil, { who = third, n = 3 })

	local packed, written = Buffer.take()

	--[[ As it arrives: the hidden one's slot is nil and the one behind it has not moved. ]]
	local arrived: { unknown } = { [1] = first, [3] = third }

	equals("three instances were written", #written, 3)

	peer.resyncs = 0
	feed(packed, arrived)

	check("the subject in front arrived with its instance", got[1] ~= nil and got[1].who == first)
	equals("the subject whose instance is missing did not arrive", got[2], nil)
	check("and is not held as a baseline", peer.baselines.of(nil, held, 2) == nil)
	check("the subject in front is still held as one", peer.baselines.of(nil, held, 1) ~= nil)
	check("the subject behind it arrived with its own instance", got[3] ~= nil and got[3].who == third)
	equals("one refusal", #refusals, 1)
	equals("at parse", if refusals[1] then refusals[1].stage else nil, "parse")
	check(
		"as a missing instance",
		refusals[1] ~= nil and string.find(refusals[1].reason, "missing instance", 1, true) ~= nil
	)

	--[[ ~~What it costs, stated rather than hidden: a change this client could not read is a channel
	     it asks for again, and it will be refused again for as long as it cannot see the Instance.
	     The ask is coalesced (`resyncTicks`), so this is one resend a window and not one a frame.~~
	     **That was a standing loop, and this assertion pinned it at 1** (`PLAN-M6`, found while
	     fixing #5). The change is read with the Instance missing and kept back under its subject, so
	     there is nothing here the client has lost track of and nothing to ask for. What it does ask,
	     and when, is the section below. ]]
	equals("and the channel is not asked for again", peer.resyncs, 0)

	--[[
		The count, understated. Each change counts one instance; the first is rewritten to count
		none, so its change reads past its own count. It must not be folded in — the entry it
		reached is, by the frame it was sent in, the next packet's — and nothing behind it can be
		attributed, so the second is never read.
	]]
	table.clear(got)
	table.clear(refusals)

	Buffer.take()
	Buffer.load(nil)
	Batch.writeChange(held, 11, nil, { who = first, n = 1 })
	Batch.writeChange(held, 12, nil, { who = third, n = 2 })

	local lying, carriedBeside = Buffer.take()

	--[[ version, id, length, then the count. ]]
	equals("the count is where expected", buffer.readu8(lying, 3), 1)
	buffer.writeu8(lying, 3, 0)

	feed(lying, carriedBeside :: { unknown })

	equals("a change reading past its count is not delivered", got[11], nil)
	check("nor folded into a baseline", peer.baselines.of(nil, held, 11) == nil)
	equals("and the change behind it is never read", got[12], nil)
	check("nor that one", peer.baselines.of(nil, held, 12) == nil)
	equals("the change is refused, and then everything behind it", #refusals, 2)
	--[[ The second reason opens with the first one's words, so "more instances" alone is true of
	     both — and while this list kept the observer's one shared record instead of a copy, both
	     entries were the second refusal and this pair passed on it (measured). ]]
	check(
		"the first for reading past its count, and no more than that",
		refusals[1] ~= nil
			and string.find(refusals[1].reason, "more instances", 1, true) ~= nil
			and string.find(refusals[1].reason, "sidecar", 1, true) == nil
	)
	check(
		"the second naming the sidecar",
		refusals[2] ~= nil and string.find(refusals[2].reason, "sidecar", 1, true) ~= nil
	)

	stop()
	held.handler = nil
	peer.baselines.drop(nil, held, 1)
	peer.baselines.drop(nil, held, 3)
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- The same, through the real tick, for as long as the Instance stays unseen
-- ---------------------------------------------------------------------------------------------

do
	--[[
		`PLAN-M6`, "found while fixing, not fixed": a replicated value naming an Instance part of its
		audience cannot see was a **standing resync loop**. The client refused the change, gave the
		channel up and asked for it again; the server wrote every subject against nothing; the value
		still named the Instance; and round it went, one full channel resend per `resyncTicks` per
		client, with every other subject on the channel cleared and re-delivered each time.

		The section above feeds one batch by hand and cannot see a loop. This one runs both ends
		through the real tick for hundreds of frames, and counts: asks, bytes, and what the listener
		was told. One client sees every Instance and is the control; the other is handed nil where
		Roblox would hand it nil.
	]]
	Observer.reset()
	Observer.setSink(function() end)

	local refusals: { Observer.Rejection } = {}
	local stop = Observer.observe(function(rejection)
		table.insert(refusals, table.clone(rejection))
	end)

	--[[ Shorter than the shipped thirty, so that forty windows is three hundred frames and not twelve
	     hundred. One number for both ends, as in a game that configures in a shared module. ]]
	local window = 8
	local widest = 64 * window

	Config.configure({ limits = { resyncTicks = window } })

	local near = harness.instance("near")
	local far = harness.instance("far")
	local farther = harness.instance("farther")
	local other = harness.instance("other")

	--[[ What alice cannot see. ]]
	local unseen: { [any]: boolean } = { [far] = true, [farther] = true }

	local got: { [any]: { [number]: any } } = { [alice] = {}, [bob] = {} }

	--[[ How often alice's listener ran, and how often it was handed something that is not one of the
	     four Instances above — the stand-in the reader uses must never get this far. ]]
	local told = 0
	local strange = 0

	local function listener(subject: number, value: any)
		got[receiving.who][subject] = value

		if receiving.who == alice then
			told += 1

			local who = if value then value.who else near

			if who ~= near and who ~= far and who ~= farther and who ~= other then
				strange += 1
			end
		end
	end

	escort.handler = listener

	local function seen(who: any, subject: number, key: string): any
		local value = got[who][subject]
		return if value then value[key] else nil
	end

	local function holds(who: any, subject: number): any
		return peers[who].baselines.of(nil, escort, subject)
	end

	local escortTick = Tick.new({
		outbound = serverOut,
		baselines = serverBaselines,
		roster = roster,
		channels = function()
			return { escort }
		end,
	})

	--[[ One frame of both ends, each in the order `Driver` runs it — the server's inbound tick, which
	     is what counts its resync window; the replication tick; the flush — and then each client's
	     own frame whether or not anything arrived in it, because a client counts its gaps in those.
	     Returns the bytes that reached alice. ]]
	local function turn(): number
		serverIn.tick()
		escortTick()
		serverOut.flush()

		local bytes = 0

		table.clear(carried)
		table.move(toClient, 1, #toClient, 1, carried)
		table.clear(toClient)

		for _, sent in carried do
			local peer = peers[sent.to]

			if peer then
				local instances: { unknown } = sent.instances

				if peer.who == alice then
					--[[ As Roblox delivers it: nil at the index of what she cannot see, and the
					     entries behind it where they were written (`WIRE-FORMAT.md` §5, row 5). ]]
					local arrived: { unknown } = {}

					for index, instance in sent.instances do
						if not unseen[instance] then
							arrived[index] = instance
						end
					end

					instances = arrived
					bytes += buffer.len(sent.packed)
				end

				receiving = peer
				peer.inbound.receive(sent.packed, instances, nil)
			end
		end

		for _, who in { alice, bob } do
			receiving = peers[who]
			peers[who].inbound.tick()
		end

		clientOut.flush()

		table.clear(carried)
		table.move(toServer, 1, #toServer, 1, carried)
		table.clear(toServer)

		for _, sent in carried do
			serverIn.receive(sent.packed, sent.instances, alice)
		end

		return bytes
	end

	suite.failing()

	escorted[1] = { who = near, n = 1, tag = nil }
	escorted[2] = { who = far, n = 2, tag = 7 }
	escorted[3] = { who = other, n = 3, tag = nil }

	peers[alice].resyncs = 0

	local arrival = turn()

	check(
		"the client that sees everything is sent all three",
		seen(bob, 1, "n") == 1 and seen(bob, 3, "n") == 3
	)
	check("with the Instance the other cannot see", seen(bob, 2, "who") == far)
	check("the one that cannot is told the subject in front", seen(alice, 1, "who") == near)
	check("and the subject behind", seen(alice, 3, "who") == other)
	equals("and not the one that names it", got[alice][2], nil)
	check("she holds a baseline for the subject in front", holds(alice, 1) ~= nil)
	check("and for the one behind", holds(alice, 3) ~= nil)
	equals("and none for the one kept back", holds(alice, 2), nil)
	equals("it is said once", #refusals, 1)
	equals("at parse", if refusals[1] then refusals[1].stage else nil, "parse")
	check(
		"as a missing instance",
		refusals[1] ~= nil and string.find(refusals[1].reason, "missing instance", 1, true) ~= nil
	)
	equals("and the channel is not asked for again", peers[alice].resyncs, 0)

	--[[ A subject that was never in doubt, moving while the other is kept back. Giving the channel
	     up took its baseline too, so this arrived as a resend of all three. ]]
	escorted[1].n = 11

	local change = turn()

	equals("a subject beside it still takes a change", seen(alice, 1, "n"), 11)
	check(`as {change} bytes of patch, not the {arrival} the channel costs whole`, change < arrival)
	equals("still without asking", peers[alice].resyncs, 0)

	--[[ And the kept-back subject moving, in a field that is not the Instance. The patch carries `n`
	     and leaves `who` — which is required — to the value it was written against. A client that
	     had dropped the subject instead of keeping it has nothing there, and is back to asking. ]]
	table.clear(refusals)
	escorted[2].n = 22
	turn()

	equals("a change to the subject kept back reaches the client that sees it", seen(bob, 2, "n"), 22)
	equals("and is not handed to the one that does not", got[alice][2], nil)
	equals("which is said", #refusals, 1)
	check(
		"as the same condition",
		refusals[1] ~= nil and string.find(refusals[1].reason, "missing instance", 1, true) ~= nil
	)
	equals("and is not a reason to ask", peers[alice].resyncs, 0)

	suite.passing()

	--[[ The value stops naming it. One field on the wire, and what arrives is the whole value as the
	     server has it — including what moved while it was kept back, which no packet since has
	     carried. This is what the kept-back copy is for. ]]
	escorted[2].who = other
	turn()

	check("a change to an Instance she can see is delivered at once", seen(alice, 2, "who") == other)
	equals("with the field that moved while it was kept back", seen(alice, 2, "n"), 22)
	equals("and the optional that came with the first refusal", seen(alice, 2, "tag"), 7)
	equals("without asking", peers[alice].resyncs, 0)
	check("it is her baseline now", holds(alice, 2) ~= nil and holds(alice, 2) == got[alice][2])
	check("frozen like any other", got[alice][2] ~= nil and table.isfrozen(got[alice][2]))

	suite.failing()

	--[[ Out of sight again, from a value she had. ]]
	escorted[2].who = far
	escorted[2].n = 23
	turn()

	check("a subject she had keeps the value she last had", seen(alice, 2, "who") == other)
	equals("in every field, not only the one she cannot have", seen(alice, 2, "n"), 22)

	local late: { [number]: any } = {}

	escort.handler = function(subject: number, value: any)
		late[subject] = value
	end

	receiving = peers[alice]
	peers[alice].inbound.drain(escort)
	escort.handler = listener

	check("a listener attached late is handed that value too", late[2] ~= nil and late[2].who == other)
	check("and the subjects beside it", late[1] ~= nil and late[3] ~= nil)

	--[[
		Forty windows with nothing moving, which is the measurement.

		Before: an ask a window, each answered with the whole channel. Now the only reason left to
		ask is that the Instance may have arrived since — nothing on the wire will say so — and the
		gap between asks doubles: 1, 2, 4, 8 and 16 windows is five asks inside forty.
	]]
	local periods = 40
	local resent = 0

	told = 0

	for _ = 1, periods * window do
		resent += turn()
	end

	local asked = peers[alice].resyncs

	equals(`{periods} windows at rest are five asks, not {periods}`, asked, 5)
	check(
		`and {resent} bytes down, where a resend a window was {periods} times the {arrival} it arrived in`,
		resent < 8 * arrival
	)
	equals("each resend tells her the two subjects she can have, and nothing for the third", told, 2 * asked)
	check("which she still holds as she last had it", seen(alice, 2, "who") == other)
	check("while the client that sees everything was never behind", seen(bob, 2, "n") == 23)

	--[[ And the gap stops growing: sixty-four windows, then sixty-four again. ]]
	for _ = 1, 160 * window do
		resent += turn()
	end

	equals("a hundred and sixty more windows are three more", peers[alice].resyncs - asked, 3)
	equals("nothing that is not an Instance ever reached her listener", strange, 0)

	suite.passing()

	--[[ The Instance arrives — streamed in, or parented somewhere she can see. The server's value
	     has not moved, so nothing is sent; the next ask is what finds it. ]]
	unseen[far] = nil

	local before = peers[alice].resyncs
	local waited = 0

	while seen(alice, 2, "who") ~= far and waited <= widest do
		turn()
		waited += 1
	end

	check("an Instance that arrives later is found by the next ask", seen(alice, 2, "who") == far)
	equals("with the server's value", seen(alice, 2, "n"), 23)
	equals("for one ask", peers[alice].resyncs, before + 1)
	check(`inside the widest gap: {waited} frames of {widest}`, waited <= widest)

	local quiet = 0

	for _ = 1, 3 * widest do
		quiet += turn()
	end

	equals("and with nothing kept back, nothing more is asked", peers[alice].resyncs, before + 1)
	equals("or sent", quiet, 0)

	--[[ A subject that goes away while it is kept back is a removal like any other. ]]
	escorted[2].who = farther
	turn()

	check("kept back once more", seen(alice, 2, "who") == far)

	escorted[2] = nil
	turn()

	equals("a subject removed while kept back is taken off the client", got[alice][2], nil)
	equals("and off her baselines", holds(alice, 2), nil)

	for _ = 1, 3 * window do
		quiet += turn()
	end

	equals("with nothing left to ask about", peers[alice].resyncs, before + 1)

	suite.failing()

	--[[
		What keeping a change back must not excuse: a change that is *also* broken. The stand-in is
		only worth keeping when every byte around it was read, so an unseen Instance beside a short
		payload is the old refusal — reported for what is wrong with it, nothing kept, and ~~the
		channel asked for again~~ the subject given up.

		The subject, since `PLAN-M6` D-18, and not the channel: the frame around the change is whole,
		so the subject is known and the loss is that subject's. What this pinned before was one more
		ask at once and every baseline on the channel gone; it is now no ask in that frame, the
		baselines beside it still held, and the ask `tick` makes when the gap passes.
	]]
	table.clear(refusals)

	Buffer.take()
	Buffer.load(nil)
	Batch.writeChange(escort, 9, nil, { who = far, n = 9, tag = 9 })

	local honest = Buffer.take()
	local short = buffer.create(buffer.len(honest) - 1)

	buffer.copy(short, 0, honest, 0, buffer.len(short))

	--[[ version, id, then the length. ]]
	buffer.writeu8(short, 2, buffer.readu8(honest, 2) - 1)

	receiving = peers[alice]
	peers[alice].inbound.receive(short, {}, nil)

	equals("an unseen Instance beside a short payload is one refusal", #refusals, 1)
	check(
		"for the payload, not for the Instance",
		refusals[1] ~= nil and string.find(refusals[1].reason, "missing instance", 1, true) == nil
	)
	equals("nothing of it reaches the listener", got[alice][9], nil)
	equals("and nothing of it is held", holds(alice, 9), nil)
	equals(
		"~~and the channel is given up, as for any change that cannot be read~~ and it is not an ask at once",
		peers[alice].resyncs,
		before + 1
	)
	check(
		"~~with the baselines it held~~ nor the baselines beside it",
		holds(alice, 1) ~= nil and holds(alice, 3) ~= nil
	)

	--[[ A subject beside it, moving before anything is asked: still a patch. ]]
	escorted[1].n = 12

	local besideShort = turn()

	equals("a subject beside it still takes a change", seen(alice, 1, "n"), 12)
	check(`as {besideShort} bytes of patch, not the {arrival} the channel costs whole`, besideShort < arrival)

	local untilAsked = 0

	while peers[alice].resyncs == before + 1 and untilAsked < 2 * window do
		turn()
		untilAsked += 1
	end

	equals("the subject is asked about when the gap passes", peers[alice].resyncs, before + 2)
	check(`inside one window: {untilAsked} frames of {window}`, untilAsked <= window)

	for _ = 1, 2 * window do
		turn()
	end

	check("and the resend puts her right", seen(alice, 1, "n") == 12 and holds(alice, 1) ~= nil)
	equals("with nothing for a subject the server never had", holds(alice, 9), nil)

	--[[ The answer held nothing for the subject, because the server never had one — so the gap
	     passes again with nothing owed, and is not an ask. ]]
	for _ = 1, 6 * window do
		turn()
	end

	equals("and nothing more is asked", peers[alice].resyncs, before + 2)

	--[[
		The server's side of it, which is that there is none. Everything above is the client deciding
		what to do with what it was sent, and the one packet it sends is the resync it could always
		send — so a client that is not honest has the same two things to try that it had before.
	]]
	table.clear(refusals)

	Buffer.take()
	Buffer.load(nil)
	Batch.writeChange(escort, 1, nil, { who = far, n = 1, tag = nil })

	local forged = Buffer.take()

	serverIn.receive(forged, {}, alice)

	equals("the same change sent upstream is refused", #refusals, 1)
	equals("at direction, before it is decoded", if refusals[1] then refusals[1].stage else nil, "direction")
	equals("and buys nothing", turn(), 0)

	--[[ And asking every frame for three windows is a resend a window, as it was. ]]
	local resends = 0

	for _ = 1, 3 * window do
		clientOut.resync(escort)

		if turn() > 0 then
			resends += 1
		end
	end

	check(`a client asking every frame gets {resends} resends in three windows`, resends <= 4)

	for _ = 1, 2 * window do
		turn()
	end

	stop()
	escort.handler = nil
	escorted[1] = nil
	escorted[3] = nil
	turn()
	Config.reset()
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- What the asks cost when the value alternates, when the ask is late, and when the client is fast
-- ---------------------------------------------------------------------------------------------

do
	--[[
		Two findings on the gap D-12 asks at, each measured at rest and not elsewhere.

		M6 audit TRANSPORT-7: the gap restarted whenever the kept-back set emptied, so a value that
		named an Instance alice cannot see for nine frames and one she can for the tenth — an NPC
		whose target moves in and out of her streaming radius — held the asks at one a window: 32
		in 320 frames at `resyncTicks = 8`, against 5 with the part hidden throughout.

		M6 audit REPL-5: the ask gave the channel up, so every patch for a healthy subject still on
		its way when it was made was refused for want of a baseline, and her listener fell behind on
		subjects nothing was wrong with until the answer landed — with any latency on the ask, and
		more with a client that ticks faster than its server.

		Ten subjects on the escort channel; the tenth is the one whose value names what she cannot
		see. Her asks reach the server `lag` frames late, and she runs `ticks` client ticks a frame.
	]]
	Observer.reset()
	Observer.setSink(function() end)

	local window = 8

	Config.configure({ limits = { resyncTicks = window } })

	local near = harness.instance("near")
	local far = harness.instance("far")
	local hidden: { [any]: boolean } = { [far] = true }
	local got: { [number]: any } = {}

	escort.handler = function(subject: number, value: any)
		if receiving.who == alice then
			got[subject] = value
		end
	end

	local escortTick = Tick.new({
		outbound = serverOut,
		baselines = serverBaselines,
		roster = roster,
		channels = function()
			return { escort }
		end,
	})

	--[[ What alice has sent and the server has not had yet, with the frame it arrives in. ]]
	local inFlight: { { packed: buffer, instances: { any }, at: number } } = {}
	local now = 0

	local function turn(lag: number, ticks: number)
		now += 1
		serverIn.tick()
		escortTick()
		serverOut.flush()

		table.clear(carried)
		table.move(toClient, 1, #toClient, 1, carried)
		table.clear(toClient)

		for _, sent in carried do
			local peer = peers[sent.to]

			if peer then
				local instances: { unknown } = sent.instances

				if peer.who == alice then
					local arrived: { unknown } = {}

					for index, instance in sent.instances do
						if not hidden[instance] then
							arrived[index] = instance
						end
					end

					instances = arrived
				end

				receiving = peer
				peer.inbound.receive(sent.packed, instances, nil)
			end
		end

		for _, who in { alice, bob } do
			receiving = peers[who]

			for _ = 1, ticks do
				peers[who].inbound.tick()
			end
		end

		clientOut.flush()

		for _, sent in toServer do
			table.insert(inFlight, { packed = sent.packed, instances = sent.instances, at = now + lag })
		end

		table.clear(toServer)

		local index = 1

		while index <= #inFlight do
			local sent = inFlight[index]

			if sent.at <= now then
				table.remove(inFlight, index)
				serverIn.receive(sent.packed, sent.instances, alice)
			else
				index += 1
			end
		end
	end

	--[[ Frames on which one of the nine healthy subjects was not what the server holds. ]]
	local function behind(): boolean
		for subject = 1, 9 do
			local seen = got[subject]

			if seen == nil or seen.n ~= escorted[subject].n then
				return true
			end
		end

		return false
	end

	local function run(
		frames: number,
		lag: number,
		ticks: number,
		visibleAt: (frame: number) -> boolean
	): (number, number)
		for subject = 1, 10 do
			escorted[subject] = { who = near, n = subject, tag = nil }
		end

		escorted[10].who = far

		for _ = 1, 2 do
			turn(0, 1)
		end

		local before = peers[alice].resyncs
		local late = 0

		for step = 1, frames do
			for subject = 1, 9 do
				escorted[subject].n = (escorted[subject].n + 1) % 200
			end

			escorted[10].who = if visibleAt(step) then near else far
			turn(lag, ticks)

			if behind() then
				late += 1
			end
		end

		local asks = peers[alice].resyncs - before

		for subject = 1, 10 do
			escorted[subject] = nil
		end

		--[[ Long enough for every record to wait out its gap and go, so the next run starts clean. ]]
		for _ = 1, 4 * 64 * window do
			turn(0, 1)
		end

		inFlight = {}
		return asks, late
	end

	suite.failing()

	local steadyAsks = run(320, 0, 1, function()
		return false
	end)

	equals("hidden throughout, 40 windows are five asks", steadyAsks, 5)

	local flapAsks = run(320, 0, 1, function(step: number): boolean
		return step % 10 == 0
	end)

	check(
		`hidden nine frames and seen the tenth, the gap still grows: {flapAsks} asks, not one a window`,
		flapAsks <= steadyAsks + 1
	)

	local _, lateWithLag = run(320, 3, 1, function()
		return false
	end)

	equals("an ask three frames late leaves no healthy subject behind", lateWithLag, 0)

	local fastAsks, lateWhenFast = run(320, 3, 4, function()
		return false
	end)

	equals("nor does a client ticking four times a frame", lateWhenFast, 0)
	check(`which asks {fastAsks} times, not once per patch in flight`, fastAsks <= 2 * steadyAsks)

	escort.handler = nil
	Config.reset()
	Observer.reset()
end

do
	--[[
		M6 audit TRANSPORT-13 (M4 finding 75): a client asked for a channel once per refused change,
		not once per batch. D-18 moved most refusals onto the tick's schedule; what is left is a
		refusal that cannot be pinned on a subject — here a subject whose sidecar entry is not an
		Instance at all — and forty of those in one batch asked forty times, which the server
		answered with one resend, thirty-nine deferrals and, a window later, a second resend.
	]]
	Observer.reset()
	Observer.setSink(function() end)

	Buffer.take()
	Buffer.load(nil)

	for index = 1, 40 do
		Batch.writeChange(parts, harness.instance(`part{index}`), nil, { n = index, m = 1, tag = nil })
	end

	local packed, sidecar = Buffer.take()

	--[[ Every subject a number where an Instance belongs. ]]
	local wrong: { unknown } = {}

	for index in sidecar :: { any } do
		wrong[index] = index
	end

	local peer = peers[alice]
	local before = peer.resyncs

	receiving = peer
	peer.inbound.receive(packed, wrong, nil)

	suite.failing()

	equals("forty changes the client cannot place, in one batch, are one ask", peer.resyncs - before, 1)

	clientOut.flush()
	table.clear(toServer)

	--[[ And the next batch may ask again: once per batch, not once per refusal. ]]
	peer.inbound.receive(packed, wrong, nil)
	equals("the next batch asks once more", peer.resyncs - before, 2)

	clientOut.flush()
	table.clear(toServer)
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A subject whose nested struct holds nothing, which could never arrive
-- ---------------------------------------------------------------------------------------------

--[[ Success-path, and tagged so: an honest value arriving. The refusal it must not have cost is the
     one block below that is not. ]]
suite.passing()

do
	--[[
		`PLAN-M6`, "found while fixing, not fixed": **a second standing loop, on honest data.**

		`{ n = 1, extra = {} }` is written against nothing as two bytes with `extra`'s bit clear,
		because nothing inside `extra` is there to write. The client read the clear bit as a
		sub-struct it had no baseline for, refused the change, gave the channel up and asked again;
		the server wrote the same two bytes. One full channel resend per `resyncTicks` per client,
		for as long as the subject existed, with the subject beside it cleared and re-delivered each
		round and the one that caused it never delivered at all.

		`tests/delta_runtime.luau` has the round trip. This is both ends through the real tick for
		forty windows, and what it counts is asks, bytes and refusals.
	]]
	Observer.reset()
	Observer.setSink(function() end)

	local refusals: { Observer.Rejection } = {}
	local stop = Observer.observe(function(rejection)
		table.insert(refusals, table.clone(rejection))
	end)

	local window = 8

	Config.configure({ limits = { resyncTicks = window } })

	local got: { [any]: { [number]: any } } = { [alice] = {}, [bob] = {} }

	sparse.handler = function(subject: number, value: any)
		got[receiving.who][subject] = value
	end

	local sparseTick = Tick.new({
		outbound = serverOut,
		baselines = serverBaselines,
		roster = roster,
		channels = function()
			return { sparse }
		end,
	})

	--[[ One frame of both ends, as the section above runs it. Returns the bytes that reached alice. ]]
	local function turn(): number
		serverIn.tick()
		sparseTick()
		serverOut.flush()

		local bytes = 0

		table.clear(carried)
		table.move(toClient, 1, #toClient, 1, carried)
		table.clear(toClient)

		for _, sent in carried do
			local peer = peers[sent.to]

			if peer then
				if peer.who == alice then
					bytes += buffer.len(sent.packed)
				end

				receiving = peer
				peer.inbound.receive(sent.packed, sent.instances, nil)
			end
		end

		for _, who in { alice, bob } do
			receiving = peers[who]
			peers[who].inbound.tick()
		end

		clientOut.flush()

		table.clear(carried)
		table.move(toServer, 1, #toServer, 1, carried)
		table.clear(toServer)

		for _, sent in carried do
			serverIn.receive(sent.packed, sent.instances, alice)
		end

		return bytes
	end

	--[[ The client's view against the server's store, the nested struct included: there, and
	     holding what the store's holds. ]]
	local function tracks(who: any, subject: number): boolean
		local truth = loose[subject]
		local seen = got[who][subject]

		if truth == nil or seen == nil then
			return truth == seen
		end

		return truth.n == seen.n and type(seen.extra) == "table" and truth.extra.a == seen.extra.a
	end

	--[[ What a client was told the optional inside the struct holds, or nil where it was told
	     nothing — so a line that asks reads as a failed assertion and not as an index of nil. ]]
	local function inside(who: any, subject: number): any
		local seen = got[who][subject]
		return if seen and type(seen.extra) == "table" then seen.extra.a else nil
	end

	local function empty(who: any, subject: number): boolean
		local seen = got[who][subject]
		return seen ~= nil and type(seen.extra) == "table" and next(seen.extra) == nil
	end

	local function asks(): number
		return peers[alice].resyncs + peers[bob].resyncs
	end

	loose[1] = { n = 1, extra = {} }
	loose[2] = { n = 2, extra = { a = 7 } }

	peers[alice].resyncs = 0
	peers[bob].resyncs = 0

	local arrival = turn()

	check("a subject whose nested struct holds nothing arrives", tracks(alice, 1) and got[alice][1] ~= nil)
	check("with the struct there and empty", empty(alice, 1))
	check("on both clients", tracks(bob, 1) and got[bob][1] ~= nil)
	check("beside a subject whose struct holds something", tracks(alice, 2) and got[alice][2] ~= nil)
	check("and is held as a baseline", peers[alice].baselines.of(nil, sparse, 1) ~= nil)
	equals("nothing was refused", #refusals, 0)
	equals("and the channel is not asked for again", asks(), 0)

	--[[ Forty windows with nothing moving, which is the measurement. Before: an ask a window, each
	     answered with the whole channel — 42 asks from alice and 574 bytes down to her, measured on
	     the merger as it was, with 85 refusals reported. (One from bob and no more, which is the rig:
	     every upstream packet here is attributed to alice, so his ask cleared her baselines.) ]]
	local periods = 40
	local resent = 0

	for _ = 1, periods * window do
		resent += turn()
	end

	equals(`{periods} windows at rest are no asks, not one a window`, asks(), 0)
	equals(`and no bytes, after the {arrival} the channel arrived in`, resent, 0)
	equals("with nothing refused in any of them", #refusals, 0)

	--[[ And it is a baseline that works: a field arriving inside the empty struct, and leaving. ]]
	loose[1].extra.a = 4

	local change = turn()

	check("a field arriving inside the empty struct is a change", tracks(alice, 1))
	equals("with its value", inside(alice, 1), 4)
	check(`as {change} bytes of patch, not the {arrival} of the channel`, change > 0 and change < arrival)

	loose[1].extra.a = nil
	turn()

	check("and it leaves again", tracks(alice, 1) and empty(alice, 1))

	--[[ A subject created empty after the channel is up, which is the same packet later. ]]
	loose[3] = { n = 3, extra = {} }
	turn()

	check("a subject published empty later arrives too", tracks(alice, 3) and got[alice][3] ~= nil)
	equals("still without an ask", asks(), 0)
	equals("or a refusal", #refusals, 0)

	--[[
		The refusal this must not have cost, through the real tick: the baseline really gone, and a
		patch that moves only the optional — so the one field the schema requires is left to a value
		this client no longer holds. Refused, asked for once, and put right by the answer.

		~~Asked for in the frame of the refusal.~~ Asked for when the gap passes (`PLAN-M6` D-18): the
		refusal costs the subject, the empty subjects beside it stay held throughout, and the one ask
		is `tick`'s.
	]]
	suite.failing()

	peers[alice].baselines.drop(nil, sparse, 2)

	loose[2].extra.a = 8
	turn()

	equals("a patch that leaves the required field to a baseline that is gone is refused", #refusals, 1)
	check(
		"for want of a baseline",
		refusals[1] ~= nil and string.find(refusals[1].reason, "no baseline", 1, true) ~= nil
	)
	equals(
		"~~and the channel is asked for, once~~ and the channel is not given up for it",
		peers[alice].resyncs,
		0
	)
	check("the empty subject beside it is still held", peers[alice].baselines.of(nil, sparse, 1) ~= nil)
	equals("without the patch reaching the game half-merged", inside(alice, 2), 7)

	local sparseWait = 0

	while peers[alice].resyncs == 0 and sparseWait < 2 * window do
		turn()
		sparseWait += 1
	end

	equals("the channel is asked for, once, when the gap passes", peers[alice].resyncs, 1)
	check(`inside one window: {sparseWait} frames of {window}`, sparseWait <= window)

	for _ = 1, 6 * window do
		turn()
	end

	check("the answer puts her right", tracks(alice, 2) and inside(alice, 2) == 8)
	check("with the empty subjects beside it back as well", tracks(alice, 1) and tracks(alice, 3))
	check("held again", peers[alice].baselines.of(nil, sparse, 1) ~= nil)
	equals("for one ask and one refusal, and no loop behind them", peers[alice].resyncs + #refusals, 2)
	equals("while the client that lost nothing never asked", peers[bob].resyncs, 0)

	suite.passing()

	stop()
	sparse.handler = nil
	loose[1] = nil
	loose[2] = nil
	loose[3] = nil
	turn()
	Config.reset()
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- Around a resync: what the answer is folded into, and what is gone by the time it is written
-- ---------------------------------------------------------------------------------------------

do
	--[[
		`PLAN-M6`, "found while fixing, not fixed" — two defects, both silent, both about the gap
		between a client giving a channel up and the server's answer landing on it.

		`frame` cannot open that gap: it delivers everything the moment it is written and never runs
		the server's inbound tick, which is what counts the resync window. So the steps are taken
		apart here, in the order `Driver` runs them, and a packet is held where a network would be
		holding it.
	]]
	Observer.reset()
	Observer.setSink(function() end)

	local reasons: { string } = {}
	local stop = Observer.observe(function(rejection)
		table.insert(reasons, rejection.reason)
	end)

	local function said(fragment: string): number
		local count = 0

		for _, reason in reasons do
			if string.find(reason, fragment, 1, true) then
				count += 1
			end
		end

		return count
	end

	local window = 6

	Config.configure({ limits = { resyncTicks = window } })

	local leftovers: { number } = {}

	for subject in world do
		table.insert(leftovers, subject)
	end

	for _, subject in leftovers do
		world[subject] = nil
		visible[subject] = nil
	end

	--[[ Whatever window an earlier section left shut is open again, so the first ask below is the
	     one that is honoured at once. ]]
	for _ = 1, 31 do
		serverIn.tick()
	end

	frame()

	--[[ The server's frame, and what it wrote for the clients — taken, not delivered. ]]
	local function serverTurn(): { Frame }
		serverIn.tick()
		tick()
		serverOut.flush()

		local written = table.clone(toClient)
		table.clear(toClient)
		return written
	end

	--[[ Those packets arriving, one byte short for alice when `damaged`, and what she sent back —
	     again taken rather than delivered. ]]
	local function down(written: { Frame }, damaged: boolean?): { Frame }
		for _, sent in written do
			local peer = peers[sent.to]

			if peer then
				local packed = sent.packed

				if damaged and peer.who == alice then
					packed = buffer.create(buffer.len(sent.packed) - 1)
					buffer.copy(packed, 0, sent.packed, 0, buffer.len(packed))
				end

				receiving = peer
				peer.inbound.receive(packed, sent.instances, nil)
				peer.inbound.tick()
			end
		end

		clientOut.flush()

		local asked = table.clone(toServer)
		table.clear(toServer)
		return asked
	end

	local function up(asked: { Frame })
		for _, sent in asked do
			serverIn.receive(sent.packed, sent.instances, alice)
		end
	end

	local function whole()
		up(down(serverTurn()))
	end

	local function make(subject: number, tag: number?)
		world[subject] = { hp = 1, gold = 1, pos = { x = 1, y = 1 }, tag = tag }
		sees(subject, alice, bob)
	end

	suite.failing()

	-- A subject gone, and an audience left, between the ask and the answer ---------------------

	--[[
		The server answered a resync by clearing what it believed the client had, and the tick's two
		removal passes both ask that record who to tell. So a subject destroyed after the ask and
		before the tick was told to nobody: the server had forgotten the client was told of it, the
		client had cleared its own baselines in order to ask, and the listener's copy stayed for the
		session. The same for a client that left a subject's audience in that gap.

		Bob is the control: he asked for nothing, so his removals always arrived.
	]]
	make(1001)
	make(1002)
	make(1003)
	whole()

	check(
		"three subjects arrive",
		agrees(alice, 1001) and agrees(alice, 1002) and agrees(alice, 1003) and agrees(bob, 1002)
	)

	peers[alice].resyncs = 0
	world[1001].hp = 2
	up(down(serverTurn(), true))

	equals("a change that does not arrive whole is asked for again", peers[alice].resyncs, 1)
	equals("and the client holds nothing meanwhile", peers[alice].baselines.of(nil, channel, 1002), nil)
	check("while its listener still has what it was told", mirrorOf(alice)[1002] ~= nil)

	world[1002] = nil
	sees(1003, bob)
	whole()

	equals(
		"a subject destroyed before the answer is taken off the client that asked",
		mirrorOf(alice)[1002],
		nil
	)
	equals("as it is off the one that did not", mirrorOf(bob)[1002], nil)
	equals("an audience left before the answer is taken off her too", mirrorOf(alice)[1003], nil)
	check("while the client still in it keeps the subject", agrees(bob, 1003))
	check("and the subject still there is put right", agrees(alice, 1001))
	equals("the server forgets the one that is gone", serverBaselines.of(alice, channel, 1002), nil)
	equals("and the one she left", serverBaselines.of(alice, channel, 1003), nil)
	check(
		"and holds a value, not the marker, for the one it answered",
		serverBaselines.of(alice, channel, 1001) ~= Baseline.STALE
	)
	check(
		"the same table the other client's baseline is",
		serverBaselines.of(alice, channel, 1001) == serverBaselines.of(bob, channel, 1001)
	)

	attempts = 0

	local quiet = 0

	for _, sent in serverTurn() do
		quiet += buffer.len(sent.packed)
	end

	equals("none of it is said twice", quiet, 0)
	equals("or asked about", attempts, 0)

	--[[ And an ask that was deferred, honoured by the server's own tick a window later, with a subject
	     destroyed in that frame. The second ask is sent by hand: a client that asks twice inside a
	     window is the next block, where it is honest. ]]
	make(1004)
	whole()
	check("another subject arrives", agrees(alice, 1004))

	clientOut.resync(channel)
	up(down({}))

	equals("an ask inside the window is deferred", said("inside the window"), 1)
	check("and marks nothing yet", serverBaselines.of(alice, channel, 1004) ~= Baseline.STALE)

	local closed = 0

	repeat
		serverIn.tick()
		closed += 1
	until serverBaselines.of(alice, channel, 1004) == Baseline.STALE or closed > 4 * window

	check(`the window closes and the ask is honoured, {closed} ticks on`, closed <= window)

	world[1004] = nil
	tick()
	serverOut.flush()

	local late = table.clone(toClient)

	table.clear(toClient)
	up(down(late))

	equals(
		"a subject destroyed in the frame a deferred ask is honoured is taken off too",
		mirrorOf(alice)[1004],
		nil
	)
	check("with everything else as the server has it", agrees(alice, 1001))

	-- An optional cleared in the frame the answer is written ----------------------------------

	--[[
		The answer is a change written against nothing, and "nothing" is the server's belief. It is
		wrong whenever a second ask is honoured after the first answer has landed — and a second ask
		needs no dishonesty, only a network: ~~the change the server wrote in the frame before the
		first ask reached it arrives at a client that has just cleared its baselines, is refused for
		want of one, and is asked about.~~ a subject still lost, or still kept back, when its gap
		passes is asked about while the first answer is on its way down.

		**Until `PLAN-M6` D-18 the change in flight was itself the second ask**, and this block pinned
		it as one (`resyncs == 2`). It is refused as before and is not an ask now: it costs its
		subject, which the first answer is already carrying. The second ask is sent by hand below,
		as the block above sends one, and what it is honoured with is unchanged.

		The differ, run against nil, called an absent optional unmoved and left its bit clear. Folded
		into a client that held `tag = 9`, clear is "unchanged", and the tag stayed for as long as
		the server left it absent. Nothing was refused and nothing was reported.
	]]
	for _ = 1, window do
		whole()
	end

	table.clear(reasons)
	peers[alice].resyncs = 0

	make(1010, 9)
	whole()

	equals("a subject with its optional set arrives", mirrorOf(alice)[1010].tag, 9)

	--[[ The change that is lost, and the ask for it — still on its way up. ]]
	world[1010].hp = 2

	local first = down(serverTurn(), true)

	equals("the first ask", peers[alice].resyncs, 1)

	--[[ The server's next frame is written before that ask arrives, against the baseline it still
	     believes in; then the ask lands and is honoured; then the change reaches a client that holds
	     nothing. ]]
	world[1010].gold = 2

	local flying = serverTurn()

	up(first)
	up(down(flying))

	equals(
		"a change in flight when the client gave up is refused ~~, and asked about~~ and is not a second ask",
		peers[alice].resyncs,
		1
	)
	equals("for want of a baseline", said("no baseline"), 1)
	equals("without reaching the game", mirrorOf(alice)[1010].gold, 1)

	whole()

	check("the first answer puts her right", agrees(alice, 1010))
	equals("with the optional", mirrorOf(alice)[1010].tag, 9)
	equals("and with the field the refused change carried", mirrorOf(alice)[1010].gold, 2)

	clientOut.resync(channel)
	up(down({}))

	equals(
		"~~and the second ask is deferred~~ a second ask inside the window is deferred",
		said("inside the window"),
		1
	)

	closed = 0

	repeat
		serverIn.tick()
		closed += 1
	until serverBaselines.of(alice, channel, 1010) == Baseline.STALE or closed > 4 * window

	check("the second ask is honoured when its window closes", closed <= window)

	--[[ And in that frame the game clears the optional. ]]
	world[1010].tag = nil
	tick()
	serverOut.flush()
	late = table.clone(toClient)
	table.clear(toClient)
	up(down(late))

	equals(
		"an optional cleared in the frame the answer is written is cleared on the client",
		mirrorOf(alice)[1010].tag,
		nil
	)
	check("which is the value the server has", agrees(alice, 1010))
	check("on the client that never asked as well", agrees(bob, 1010))
	equals("with no ~~third~~ ask of her own behind the first", peers[alice].resyncs, 1)

	-- A change in flight that moves every required field --------------------------------------

	--[[
		`PLAN-M6` D-18, the M6 audit's REPL-7. Until it, a reader holding nothing took a change for
		the whole value if it carried every field the schema *requires*. A patch in flight behind a
		give-up that happened to move all of them was therefore read as the value, with every
		optional it left alone absent: the listener was told `tag = nil` for a subject the server
		has never held without its tag, and kept that until the answer landed — a frame or two, up
		to `resyncTicks` when the ask is deferred.

		Since D-14 a change written against nothing sets every presence bit, so whole is every bit,
		and that patch is one bit short of it.
	]]
	for _ = 1, window do
		whole()
	end

	table.clear(reasons)
	peers[alice].resyncs = 0

	make(1030, 9)
	whole()

	equals("another subject with its optional set arrives", mirrorOf(alice)[1030].tag, 9)

	--[[ Every value her listener is handed for the subject, so that one it held for a single frame
	     is still counted. ]]
	local handed = 0
	local withoutTag = 0
	local plain = channel.handler

	channel.handler = function(subject: number, value: any)
		if receiving.who == alice and subject == 1030 then
			handed += 1

			if value ~= nil and value.tag == nil then
				withoutTag += 1
			end
		end

		plain(subject, value)
	end

	world[1030].hp = 2

	local lostAsk = down(serverTurn(), true)

	equals("a change that does not arrive whole is asked for", peers[alice].resyncs, 1)

	--[[ Every field the schema requires moves, and the optional does not. Written before the ask
	     arrives, so against the baseline the server still believes in. ]]
	world[1030].hp = 3
	world[1030].gold = 3
	world[1030].pos.x = 3
	world[1030].pos.y = 3

	local everyRequired = serverTurn()

	up(lostAsk)
	up(down(everyRequired))

	equals("a patch moving every required field, read against nothing, is refused", said("no baseline"), 1)
	equals("and her listener is handed nothing by it", handed, 0)
	equals("so it still has the value the server last gave it", mirrorOf(alice)[1030].hp, 1)
	equals("optional and all", mirrorOf(alice)[1030].tag, 9)
	equals("and it is not a second ask", peers[alice].resyncs, 1)

	whole()

	check("the answer puts her right", agrees(alice, 1030))
	equals("with the optional the server held all along", mirrorOf(alice)[1030].tag, 9)
	equals("and her listener was never handed the subject without it", withoutTag, 0)

	channel.handler = plain

	--[[ Taken away here, so the block below counts the subjects it makes against its limit. ]]
	world[1030] = nil
	visible[1030] = nil
	whole()

	equals("and the subject leaves like any other", mirrorOf(alice)[1030], nil)

	-- The same, with no resync anywhere: a client past `baselinesPerClient` ---------------------

	--[[
		Past the limit the server keeps no record of a subject for that client and writes it against
		nothing on **every** tick, while the client holds what the last tick sent. So this is the
		defect above without the timing: an optional cleared at any moment stayed on the client, on
		honest traffic, at a limit a game reaches by having many subjects.
	]]
	for _ = 1, window do
		whole()
	end

	Config.configure({ limits = { baselinesPerClient = 1 } })

	make(1020, 9)
	make(1021, 9)
	whole()
	whole()

	check("subjects past the limit arrive", agrees(alice, 1020) and agrees(alice, 1021))
	check(
		"and the server has no record of at least one of them",
		serverBaselines.of(alice, channel, 1020) == nil or serverBaselines.of(alice, channel, 1021) == nil
	)

	world[1020].tag = nil
	world[1021].tag = nil
	whole()

	equals("an optional cleared past the limit is cleared on the client", mirrorOf(alice)[1020].tag, nil)
	equals("whichever of them had no record", mirrorOf(alice)[1021].tag, nil)
	check("and both are what the server has", agrees(alice, 1020) and agrees(alice, 1021))

	--[[ Back under the limit before they are taken away, so the removals below have a record to be
	     written from. A subject removed while it has none is not told to that client, which is a
	     different defect and not this section's (reported with this change, not fixed by it). ]]
	Config.configure({ limits = { baselinesPerClient = 1024, resyncTicks = window } })
	whole()

	suite.passing()

	for _, subject in { 1001, 1003, 1010, 1020, 1021 } do
		world[subject] = nil
		visible[subject] = nil
	end

	whole()

	--[[ Named one by one: an earlier section's `personal` channel left a subject of its own in her
	     mirror, and that is not this section's to count. ]]
	local remaining = 0

	for _, subject in { 1001, 1002, 1003, 1004, 1010, 1020, 1021, 1030 } do
		if mirrorOf(alice)[subject] ~= nil or mirrorOf(bob)[subject] ~= nil then
			remaining += 1
		end
	end

	equals("and every subject this section made leaves both clients", remaining, 0)

	stop()
	Config.reset()
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A change that costs its subject and not its channel
-- ---------------------------------------------------------------------------------------------

--[[ One frame of both ends for a channel with a tick of its own, in the order `Driver` runs it — the
     escort section's `turn`, with what is on its way to alice handed to `alter` first, the way a
     network or a streaming radius would have altered it. Returns the bytes that reached her. ]]
local function turnOf(
	replicate: () -> (),
	alter: (packed: buffer, instances: { unknown }) -> (buffer, { unknown })
): number
	serverIn.tick()
	replicate()
	serverOut.flush()

	local bytes = 0

	table.clear(carried)
	table.move(toClient, 1, #toClient, 1, carried)
	table.clear(toClient)

	for _, sent in carried do
		local peer = peers[sent.to]

		if peer then
			local packed: buffer, instances: { unknown } = sent.packed, sent.instances

			if peer.who == alice then
				packed, instances = alter(packed, instances)
				bytes += buffer.len(packed)
			end

			receiving = peer
			peer.inbound.receive(packed, instances, nil)
		end
	end

	for _, who in { alice, bob } do
		receiving = peers[who]
		peers[who].inbound.tick()
	end

	clientOut.flush()

	table.clear(carried)
	table.move(toServer, 1, #toServer, 1, carried)
	table.clear(toServer)

	for _, sent in carried do
		serverIn.receive(sent.packed, sent.instances, alice)
	end

	return bytes
end

suite.failing()

do
	--[[
		`PLAN-M6` D-18, the M6 audit's REPL-3: the D-12 section's shape with the **subject** unseen.

		A change is a subject and then a value, and a subject that is an Instance this client does
		not have arrives as nil. There is no key to keep the change under, so it was refused, and a
		refused change cost the channel: every frame the unseen part moved, the client cleared every
		baseline it held, asked, and then refused the patches for the parts it *could* see, for
		having nothing to fold them into. Measured on the code as it was: 290 of 300 frames behind
		on those parts and about nine asks a frame, wherever in the batch the unseen one fell.

		Three parts, every one moving every frame, one of them out of alice's sight. Bob sees all
		three and is the control.
	]]
	Observer.reset()

	--[[ The console is kept, not silenced: one line per channel and stage is what the repeat
	     suppression promises, and a refusal a frame for as long as a part is out of range is the
	     traffic that would break it. ]]
	local lines: { string } = {}

	Observer.setSink(function(line: string)
		table.insert(lines, line)
	end)

	--[[ The reason and the stage, copied out: the record an observer is handed is the one shared
	     record, overwritten by the next refusal. ]]
	local reasons: { string } = {}
	local stages: { string } = {}
	local stop = Observer.observe(function(rejection)
		table.insert(reasons, rejection.reason)
		table.insert(stages, rejection.stage)
	end)

	local function said(fragment: string): number
		local count = 0

		for _, reason in reasons do
			if string.find(reason, fragment, 1, true) then
				count += 1
			end
		end

		return count
	end

	--[[ `CLAUDE.md` §9, count it: a reason built per packet differs per packet. ]]
	local function distinct(): number
		local seen: { [string]: boolean } = {}
		local count = 0

		for _, reason in reasons do
			if not seen[reason] then
				seen[reason] = true
				count += 1
			end
		end

		return count
	end

	local window = 8
	local widest = 64 * window

	Config.configure({ limits = { resyncTicks = window } })

	local near = harness.instance("near")
	local far = harness.instance("far")
	local other = harness.instance("other")

	--[[ What does not reach alice. ]]
	local hidden: { [any]: boolean } = { [far] = true }

	local got: { [any]: { [any]: any } } = { [alice] = {}, [bob] = {} }

	--[[ How often alice's listener was handed, for the far part, a value the server did not hold at
	     that moment. Nothing in this rig is in flight when a frame ends, so anything else is a
	     change folded into the wrong thing. ]]
	local untrue = 0

	--[[ How often alice's listener was told each part was gone. ]]
	local removed: { [any]: number } = {}

	parts.handler = function(subject: any, value: any)
		got[receiving.who][subject] = value

		if receiving.who == alice and value == nil then
			removed[subject] = (removed[subject] or 0) + 1
		end

		if receiving.who == alice and subject == far and value ~= nil then
			local truth = parted[far]

			if truth == nil or truth.n ~= value.n or truth.m ~= value.m or truth.tag ~= value.tag then
				untrue += 1
			end
		end
	end

	local partsTick = Tick.new({
		outbound = serverOut,
		baselines = serverBaselines,
		roster = roster,
		channels = function()
			return { parts }
		end,
	})

	--[[ As Roblox delivers it: nil at the index of what she cannot see, and the entries behind it
	     where they were written (`WIRE-FORMAT.md` §5, row 5). ]]
	local function streamed(packed: buffer, instances: { unknown }): (buffer, { unknown })
		local arrived: { unknown } = {}

		for index, instance in instances do
			if not hidden[instance] then
				arrived[index] = instance
			end
		end

		return packed, arrived
	end

	local function turn(): number
		return turnOf(partsTick, streamed)
	end

	local function tracks(who: any, part: any): boolean
		local truth = parted[part]
		local seen = got[who][part]

		if truth == nil or seen == nil then
			return truth == seen
		end

		return truth.n == seen.n and truth.m == seen.m and truth.tag == seen.tag
	end

	local function holds(part: any): any
		return peers[alice].baselines.of(nil, parts, part)
	end

	local step = 0

	--[[ Every part moves its one field. `m` is required and at rest, so each of these is a patch
	     that is not a whole value. ]]
	local function move()
		step += 1

		for _, value in parted do
			value.n = step % 200
		end
	end

	parted[near] = { n = 1, m = 5, tag = nil }
	parted[far] = { n = 2, m = 5, tag = 7 }
	parted[other] = { n = 3, m = 5, tag = nil }

	peers[alice].resyncs = 0

	local arrival = turn()

	check(
		"the client that sees every part is sent all three",
		got[bob][far] ~= nil and tracks(bob, near) and tracks(bob, far) and tracks(bob, other)
	)
	check(
		"the one that cannot is told the two parts she can see",
		got[alice][near] ~= nil and tracks(alice, near) and got[alice][other] ~= nil and tracks(alice, other)
	)
	equals("and nothing for the part she cannot", got[alice][far], nil)
	check("she holds a baseline for each of the two", holds(near) ~= nil and holds(other) ~= nil)
	equals("it is said once", #reasons, 1)
	equals("at parse", stages[1], "parse")
	check(
		"as a missing instance, and as the subject",
		reasons[1] ~= nil
			and string.find(reasons[1], "missing instance", 1, true) == 1
			and string.find(reasons[1], "subject", 1, true) ~= nil
	)
	equals("and the channel is not given up for it", peers[alice].resyncs, 0)

	--[[
		Forty windows with all three moving, which is the measurement. The two she can see take a
		patch every frame; the third is stepped over every frame; and the only reason to ask is that
		the part may have arrived since, at the gap D-12 uses — 1, 2, 4, 8 and 16 windows is five
		asks inside forty.
	]]
	local periods = 40
	local behind = 0
	local resent = 0

	for _ = 1, periods * window do
		move()
		resent += turn()

		if not (tracks(alice, near) and tracks(alice, other)) then
			behind += 1
		end
	end

	local asked = peers[alice].resyncs

	equals(`in {periods * window} frames the two parts she can see are never behind`, behind, 0)
	equals(`and {periods} windows are five asks, not one a frame`, asked, 5)
	check(
		`for {resent} bytes down, where five resends and a patch a frame for two parts is the most it can be`,
		resent < (periods * window + 5) * arrival
	)
	equals("the part she cannot see never reaches her listener", got[alice][far], nil)
	equals("and is never held", holds(far), nil)
	check("while the client that sees it was never behind on it", tracks(bob, far))
	equals(`one refusal a frame, {#reasons} of them`, #reasons, 1 + periods * window)
	equals("every one saying the same thing", distinct(), 1)
	equals(
		"and the console said it as often as it says anything, not once a frame",
		#lines,
		Config.limitOf("repeatsPerDiagnostic")
	)

	--[[ And the gap stops growing, as it does for a subject kept back. ]]
	for _ = 1, 160 * window do
		move()
		turn()
	end

	equals("a hundred and sixty more windows are three more asks", peers[alice].resyncs - asked, 3)

	--[[
		The part streams in. Its changes can be read now, and each is a patch against nothing: it
		meets D-18's rule and is refused, where before the rule a patch moving every required field
		would have been taken for the part's value. The next ask is what brings it, whole.
	]]
	hidden[far] = nil

	local before = peers[alice].resyncs
	local patched = said("no baseline")
	local waited = 0

	while got[alice][far] == nil and waited <= widest do
		move()
		turn()
		waited += 1
	end

	check("a part that arrives later is found by the next ask", got[alice][far] ~= nil and tracks(alice, far))
	equals(
		"whole: with the field no patch has carried",
		if got[alice][far] then got[alice][far].m else nil,
		5
	)
	equals("and the optional", if got[alice][far] then got[alice][far].tag else nil, 7)
	equals("for one ask", peers[alice].resyncs, before + 1)
	check(`inside the widest gap: {waited} frames of {widest}`, waited <= widest)
	check(
		"the patches that reached her before it were refused for want of a baseline",
		said("no baseline") > patched
	)
	equals("so her listener was never handed a value the server did not hold", untrue, 0)

	suite.passing()

	before = peers[alice].resyncs
	behind = 0

	for _ = 1, 3 * widest do
		move()
		turn()

		if not (tracks(alice, near) and tracks(alice, far) and tracks(alice, other)) then
			behind += 1
		end
	end

	equals("with every part in sight nothing more is asked", peers[alice].resyncs, before)
	equals("and none of the three is ever behind", behind, 0)

	suite.failing()

	--[[
		Out of sight again — **from a value she holds**, which the first half of this section cannot
		reach and which is the half that could go wrong quietly.

		The change she misses moves the server's copy on, and she cannot tell which subject it was
		for. Left alone, the baseline she holds under that part is now a value the server no longer
		believes she has, and the first patch after the part streams back in is folded into it: `m`
		still 5 beside the new `tag`, handed to her listener, with nothing refused. So what she holds
		under an Instance she no longer has is dropped when a change goes unread (`Inbound`'s
		`sweep`), and that patch finds nothing to be folded into.

		~~Her listener keeps what it was last handed.~~ **Her listener is told the part is gone**
		(the owner's choice, with the Destroy case below): that is what she holds for it until it
		is back, and the one way a destroyed subject's removal reaches her at all.
	]]
	hidden[far] = true
	peers[alice].gone[far] = true

	local last = got[alice][far]
	local told = removed[far] or 0

	parted[far].m = 9
	turn()

	equals("a part she held and can no longer see is not held any more", holds(far), nil)
	check("the two beside it still are", holds(near) ~= nil and holds(other) ~= nil)
	check("and her listener, which had a value for it", last ~= nil)
	equals("is told it is gone", got[alice][far], nil)
	equals("once", (removed[far] or 0) - told, 1)

	for _ = 1, 3 do
		move()
		turn()
	end

	check("the two beside it take their patches meanwhile", tracks(alice, near) and tracks(alice, other))

	hidden[far] = nil
	peers[alice].gone[far] = nil
	patched = said("no baseline")

	parted[far].tag = 8
	turn()

	equals("a patch after it comes back is refused for want of a baseline", said("no baseline"), patched + 1)
	equals("and not folded into the value she had when it left", got[alice][far], nil)
	equals("nor told gone a second time", (removed[far] or 0) - told, 1)

	waited = 0

	while not tracks(alice, far) and waited <= widest do
		turn()
		waited += 1
	end

	check(`the next ask brings it whole, {waited} frames on`, tracks(alice, far))
	equals(
		"with the field that moved while it was out of sight",
		if got[alice][far] then got[alice][far].m else nil,
		9
	)
	equals("and her listener was still never handed a value the server did not hold", untrue, 0)

	--[[
		**Destroyed** (found in M6 phase 1). The game destroys a part that is a subject: it leaves the
		store and the DataModel in one frame, the server writes the removal naming it, and by the time
		that reaches alice the part is gone on her side too, so the subject arrives as nil — every
		removal behind a `Destroy`. It was stepped over like any unread change, and 400 frames later
		her mirror still held the part. Bob, who is handed the removal with its subject intact, is the
		control.
	]]
	local toldNear = removed[near] or 0

	parted[near] = nil
	hidden[near] = true
	peers[alice].gone[near] = true
	turn()

	equals("a destroyed part her listener held is told gone", got[alice][near], nil)
	equals("once", (removed[near] or 0) - toldNear, 1)
	equals("as it is for the client that saw the removal whole", got[bob][near], nil)
	equals("and she holds nothing for it", holds(near), nil)

	for _ = 1, 400 do
		move()
		turn()
	end

	equals("four hundred frames on, it has not come back", got[alice][near], nil)
	equals("nor been told gone again", (removed[near] or 0) - toldNear, 1)
	check("and the parts still there are tracked", tracks(alice, far) and tracks(alice, other))

	stop()
	parts.handler = nil
	parted[near] = nil
	parted[far] = nil
	parted[other] = nil
	turn()
	Config.reset()
	Observer.reset()
end

do
	--[[
		`PLAN-M6` D-18, the M6 audit's REPL-2: **a value the reader refuses, on one subject of
		twenty.**

		The audit's was a vector with a NaN in it, which the writer sent and the reader would not
		take. The client refused the change and gave the channel up; the server resent all twenty;
		the value was still that value. The nineteen subjects beside it were cleared and re-delivered
		on every resend, their patches refused in between for want of a baseline — 290 of 300 frames
		behind and nineteen asks a frame, measured, for every client, for as long as the value stayed.

		Which values a writer still lets through is the codec's half. This is the other half, and it
		is written not to wait on that one: the value is made unreadable *on its way to alice* — the
		fourth pattern of an enum with three variants, which no writer emits — so it holds for
		anything a reader refuses, whatever the reason and whoever is at fault.
	]]
	Observer.reset()
	Observer.setSink(function() end)

	local reasons: { string } = {}
	local stop = Observer.observe(function(rejection)
		table.insert(reasons, rejection.reason)
	end)

	local function said(fragment: string): number
		local count = 0

		for _, reason in reasons do
			if string.find(reason, fragment, 1, true) then
				count += 1
			end
		end

		return count
	end

	local function distinct(): number
		local seen: { [string]: boolean } = {}
		local count = 0

		for _, reason in reasons do
			if not seen[reason] then
				seen[reason] = true
				count += 1
			end
		end

		return count
	end

	local window = 8
	local widest = 64 * window

	Config.configure({ limits = { resyncTicks = window } })

	local SUBJECTS = 20
	local BAD = 7

	--[[ Four bytes nothing else in a batch of these holds. `kind` is two bits of the flag byte in
	     front of them (`0x30`), so setting both names the variant that does not exist. ]]
	local SENTINEL = 0xDEADBEEF

	local spoiling = true
	local spoiled = 0

	local function spoil(packed: buffer, instances: { unknown }): (buffer, { unknown })
		if not spoiling then
			return packed, instances
		end

		local length = buffer.len(packed)

		for at = 1, length - 4 do
			if buffer.readu32(packed, at) == SENTINEL then
				local copy = buffer.create(length)

				buffer.copy(copy, 0, packed)
				buffer.writeu8(copy, at - 1, bit32.bor(buffer.readu8(copy, at - 1), 0x30))
				spoiled += 1
				return copy, instances
			end
		end

		return packed, instances
	end

	local got: { [any]: { [number]: any } } = { [alice] = {}, [bob] = {} }
	local handed = 0

	codes.handler = function(subject: number, value: any)
		got[receiving.who][subject] = value

		if receiving.who == alice and subject == BAD then
			handed += 1
		end
	end

	local codesTick = Tick.new({
		outbound = serverOut,
		baselines = serverBaselines,
		roster = roster,
		channels = function()
			return { codes }
		end,
	})

	local function turn(): number
		return turnOf(codesTick, spoil)
	end

	local function tracks(who: any, subject: number): boolean
		local truth = coded[subject]
		local seen = got[who][subject]

		if truth == nil or seen == nil then
			return truth == seen
		end

		return truth.code == seen.code and truth.kind == seen.kind and truth.n == seen.n and truth.k == seen.k
	end

	--[[ How many of the nineteen alice can read she does not have as the server has them. ]]
	local function astray(): number
		local count = 0

		for subject = 1, SUBJECTS do
			if subject ~= BAD and not (got[alice][subject] ~= nil and tracks(alice, subject)) then
				count += 1
			end
		end

		return count
	end

	local function holds(subject: number): any
		return peers[alice].baselines.of(nil, codes, subject)
	end

	local step = 0

	--[[ Every subject moves `n`. `k` is required and at rest, so each of these is a patch that is
	     not a whole value — and none of them carries `code`, so none of them is spoiled. ]]
	local function move()
		step += 1

		for _, value in coded do
			value.n = step % 200
		end
	end

	for subject = 1, SUBJECTS do
		coded[subject] = { code = subject, kind = "a", n = 0, k = 5 }
	end

	coded[BAD].code = SENTINEL

	peers[alice].resyncs = 0

	local arrival = turn()

	equals("the value was found on its way to her", spoiled, 1)
	equals("one refusal", #reasons, 1)
	check("for the value", reasons[1] ~= nil and string.find(reasons[1], "enum", 1, true) ~= nil)
	equals("the nineteen subjects beside it arrive, in front of it and behind", astray(), 0)
	equals("the one she cannot read does not", got[alice][BAD], nil)
	equals("and is not held", holds(BAD), nil)
	check("while the subjects either side of it are", holds(BAD - 1) ~= nil and holds(BAD + 1) ~= nil)
	equals("and the channel is not given up for it", peers[alice].resyncs, 0)
	check("the client whose copy nothing touched has all twenty", got[bob][BAD] ~= nil and tracks(bob, BAD))

	--[[
		Forty windows with all twenty moving. The nineteen take a patch a frame. The twentieth's
		patches are readable — they do not carry the field that is spoiled — and are refused for
		want of a baseline, which costs nothing more. The channel is asked for at the doubling gap,
		and each answer carries the value she still cannot read.
	]]
	local periods = 40
	local behind = 0
	local resent = 0

	for _ = 1, periods * window do
		move()
		resent += turn()
		behind += astray()
	end

	local asked = peers[alice].resyncs

	equals(`in {periods * window} frames none of the nineteen is ever behind`, behind, 0)
	equals(`and {periods} windows are five asks, not nineteen a frame`, asked, 5)
	equals("each answered with the value she still cannot read", spoiled, 1 + asked)
	check(
		`for {resent} bytes down, where six resends and a patch a frame is the most it can be`,
		resent < (periods * window + 6) * arrival
	)
	equals("which never reaches her listener", handed, 0)
	equals("or her baselines", holds(BAD), nil)
	equals("refused every time it was sent whole", said("enum"), 1 + asked)
	equals(
		"and every patch to it between, for want of a baseline",
		said("no baseline"),
		periods * window - asked
	)
	equals("which is two things said, however often", distinct(), 2)
	check("the client that can read it was never behind", tracks(bob, BAD))

	suite.passing()

	--[[ The value becomes one she can read — the game put a number where the NaN was. Nothing on
	     the wire says so, and the next ask is what finds it. ]]
	spoiling = false

	local before = peers[alice].resyncs
	local waited = 0

	while got[alice][BAD] == nil and waited <= widest do
		move()
		turn()
		waited += 1
	end

	check(
		"a value she can read again is found by the next ask",
		got[alice][BAD] ~= nil and tracks(alice, BAD)
	)
	equals("for one ask", peers[alice].resyncs, before + 1)
	check(`inside the widest gap: {waited} frames of {widest}`, waited <= widest)
	equals("handed to her listener once, whole", handed, 1)
	check("and held", holds(BAD) ~= nil)

	behind = 0

	for _ = 1, 2 * widest do
		move()
		turn()
		behind += astray()

		if not tracks(alice, BAD) then
			behind += 1
		end
	end

	equals("after which nothing more is asked", peers[alice].resyncs, before + 1)
	equals("and all twenty keep up", behind, 0)

	suite.failing()

	--[[
		The one refused value that still costs the channel: under a subject no table can be keyed by.
		A float subject can decode to NaN, and marking NaN as lost is an assignment Luau raises on —
		in the read phase, over a peer's bytes. There is nothing held under such a subject and no
		way to say which it was, so it is the channel that is asked for, at once, as before D-18.

		The subject's reader is stood in for here rather than a float subject declared, because
		which kinds a subject may be is `PLAN-M6` D-17's to decide and this is only about what
		`Inbound` does with one.
	]]
	local realSubject = codes.subjectCodec
	local standIn = table.clone(realSubject)

	standIn.read = function(): (any, string?)
		realSubject.read()
		return 0 / 0, nil
	end

	Buffer.take()
	Buffer.load(nil)
	Batch.writeChange(codes, BAD, nil, { code = SENTINEL, kind = "a", n = 1, k = 5 })

	spoiling = true

	local unkeyed = spoil((Buffer.take()), {})

	spoiling = false
	table.clear(reasons)
	before = peers[alice].resyncs
	codes.subjectCodec = standIn
	receiving = peers[alice]
	peers[alice].inbound.receive(unkeyed, {}, nil)
	codes.subjectCodec = realSubject

	equals("a refused value under a subject that is NaN is one refusal", #reasons, 1)
	check("for the value, not a raise in the read phase", said("enum") == 1 and said("raised") == 0)
	equals("and costs the channel, there being no subject to pin it on", peers[alice].resyncs, before + 1)

	turn()
	turn()

	equals("which the answer puts right", astray(), 0)

	suite.passing()

	stop()
	codes.handler = nil

	for subject = 1, SUBJECTS do
		coded[subject] = nil
	end

	turn()
	Config.reset()
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------

channel.handler = nil
shared.handler = nil
Namespace.reset()
Buffer.take()
Buffer.load(nil)

suite.finish()

return true
