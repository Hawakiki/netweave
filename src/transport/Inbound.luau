--!strict
--!optimize 2

--[=[
	@class Inbound

	The receive half. Walks each arriving batch, decides what to admit, and dispatches what
	survives.

	Internal.
]=]

--[[
	Ten stages can refuse a packet here (`Observer.Stage`), which is why `nw.observe` reports a
	stage rather than a boolean. `RESEARCH §3-G6`, as corrected, records that the only surveyed
	library to attempt reporting rejections is Warp and that it gets it wrong, and `§3.7-K` records
	what that costs: Warp blackholes a player whose packet fails and nothing anywhere says so.

	Nothing on this path raises. The bytes came from a peer, so every failure — including one thrown
	by the game's own handler — is caught and reported, because a batch is other players' traffic
	and one bad packet must not take it (`DESIGN-API.md` G4, G5).
]]

local Baseline = require("../replication/Baseline")
local Batch = require("./Batch")
local Buffer = require("../codec/Buffer")
--[[ Aliased, because this module already exports a type named `Config` for its own constructor
     options and two `Config`s in one file is a reading hazard even where Luau permits it. ]]
local Settings = require("../api/Config")
local Context = require("../api/Context")
local Observer = require("../api/Observer")
local Protocol = require("../api/Protocol")
local Query = require("./Query")
local Serdes = require("../codec/Serdes")

local Inbound = {}

--[[
	Blink's queue for a listener-less event is `table.insert` with no bound: past 256 it warns on
	every insert and keeps inserting, so a missing listener becomes warn spam plus unbounded memory
	(`Generator/init.luau:413-418`, `RESEARCH §3.7-H`). Zap uses read and write cursors and grows by
	doubling, which is better and is what this takes — with one change.

	**A full queue drops the oldest and says so.** Growing without bound turns a forgotten `:listen`
	into a memory leak that looks like a networking library, and the packets worth keeping when a
	handler finally attaches are the recent ones, not the ones from a minute ago.

	~~The oldest~~ **The oldest packet of whoever holds the most** (M6 audit TRANSPORT-5). That
	sentence weighed old against new and not one sender against another, and the queue is one per
	channel for every sender: alice and bob sent a packet each, mallory sent 256 inside her declared
	burst, and the listener that attached afterwards was handed 256 of mallory's and none of theirs —
	with both reports naming mallory, the sender of the packet that *arrived*, and nothing naming
	the players whose packets were gone. See `Queue`.
]]
--[[ A default rather than a constant since M3: `nw.configure` moves it, and it is read when a
     queue is first created so a game that raises it before declaring gets the queue it asked for.
     Stored on the queue itself, because changing the limit must not desynchronise the ring
     arithmetic of a queue that already exists. ]]
local DEFAULT_QUEUE_CAPACITY = 256

--[[ Constant like every other refusal reason, and reached only by an endpoint that was handed a
     replicated channel without anywhere to keep what the other end has — which is a wiring mistake
     rather than anything a peer can provoke. ]]
local NO_BASELINES = "a replicated packet arrived at an endpoint with no baseline store, so there "
	.. "is nothing to fold it into. Pass `baselines` to Inbound.new"

--[[ A peer asked for a channel that is not replicated, or is not a channel at all. Constant,
     because it is the one thing about replication a hostile peer can send at will. ]]
local NOT_REPLICATED = "a peer asked to be resynchronised on an id that is not a replicated channel"

--[[ Constant, though a departure is not a peer's choice of rate: one string, however many entries a
     parked walk was holding for the player who left. ]]
local LEFT_DURING_DISPATCH = "the sender left while a handler that yielded held this packet's batch, so it "
	.. "was dropped rather than run for a player who is gone"

--[[ Constant: a hostile server chooses how often it is said. ]]
local RESYNC_AT_CLIENT = "a RESYNC arrived at a client, and only a client asks to be resynchronised: the "
	.. "server sending it is not netweave, or not this build"

--[[ Constant because a flood is exactly when it is said. It used to carry `dropped {n} so far`,
     which allocated a string per dropped packet to print a number three times — the repeat
     suppression caps the console at three lines per stage, and `nw.observe` sees every one and can
     count them itself (M3 phase 9). ]]
local QUEUE_FULL = "no handler is attached and the queue is full, so the oldest packet of the sender "
	.. "holding the most of it was dropped. Attach a :listen, or raise the queueCapacity limit"

--[[ What a packet from the server is queued under on a client, where the sender is nil and nil is
     not a table key. Never a player, and never handed to a handler or a report: both are given the
     nil it stands for. ]]
local THE_SERVER: any = table.freeze({})

--[[
	A query with no handler, said on the server (issue #6).

	At `queue`, not a stage of its own and not `handler`. `queue` already means "the game attached no
	listener" (`PLAN-M3`, the pending-ceiling task, which moved off it for exactly that reason), and
	a query is the class whose backlog is zero deep: its first request is the overflow. `handler`
	means the game's code ran and raised, defaults to `error`, and would spend a traceback of
	netweave's own receive path on a mistake that has no line in it — and because the repeat
	suppression is per channel and stage, three of these would have silenced the first real raise
	once the handler was attached. On a query channel `queue` counts nothing else.

	Constant for the reason `QUEUE_FULL` is: the handler is missing for as long as the game leaves it
	missing, and how often that is said is up to whoever keeps asking.
]]
local QUERY_UNHANDLED = "no handler is attached, and a query is declined rather than queued because "
	.. "its caller is waiting on a deadline. Attach a :handle on the server"

--[[
	A replicated change that named an Instance this peer cannot see. It opens with the words every
	other class's refusal of the same entry uses (`Serdes`), so one search finds both, and then says
	the half that is this class's alone. Constant, because how often it is said is the sender's choice.
]]
local HELD_BACK = "missing instance: the sidecar holds nil here, which is what Roblox delivers for an "
	.. "Instance this peer cannot see. The change was read and is kept back — the listener keeps what "
	.. "it last had for this subject — until its value names only Instances that arrived, and the "
	.. "channel is asked for again at a widening interval in case this one has. Replicate an id "
	.. "instead, or narrow the audience to the players who can see the Instance"

--[[ The change behind that one: nothing wrong with it, and still not delivered. Said, because a
     packet that reaches no handler without a word is the thing `CLAUDE.md` §9 forbids. ]]
local STILL_HELD_BACK = "missing instance: a change to a subject that is kept back for naming an "
	.. "Instance this peer cannot see. It was read and folded in beside the others, and the listener "
	.. "is still not told, because the value still names that Instance"

--[[
	The words `Serdes`' reader refuses a nil sidecar entry with, which is how that refusal is told
	from every other one a subject's reader can make. `sink.refuse` is handed a reason and nothing
	else, and `Batch.read` hands it the subject reader's own.

	~~Matched by its opening rather than whole, like the two reasons above that open with it: the
	sentence behind the colon is `Serdes`' to reword.~~ Compared whole, against `Serdes`' own
	constant: matched by its opening, it held only while nothing else a reader says began with the
	same words, and that was a promise kept in two files by hand (found in M6 phase 1).
]]
local MISSING_INSTANCE = Serdes.MISSING_INSTANCE

--[[
	A replicated change whose *subject* is an Instance this peer cannot see. It opens with the same
	words as the two above, for the same search, and says what this one costs. Constant, because how
	often it is said is the sender's choice.
]]
local SUBJECT_UNSEEN = "missing instance: the sidecar holds nil here, which is what Roblox delivers for "
	.. "an Instance this peer cannot see, and that Instance is the subject of this change — so there "
	.. "is nothing to keep the change under and it was stepped over. Every other subject on the "
	.. "channel is untouched, and the channel is asked for again at a widening interval in case this "
	.. "one has arrived. Replicate an id as the subject instead, or narrow the audience to the "
	.. "players who can see the Instance"

--[[
	The longest the gap between two asks for a channel holding such a subject grows, in `resyncTicks`
	windows. The gap starts at one window and doubles, so at the default thirty ticks this is half a
	second, one, two … thirty-two, and thirty-two from then on — ~~seconds~~ in this client's ticks,
	which are its rendered frames: seconds at sixty a second, less on a faster client, whose second
	ask can then reach the server inside the window the first opened and be deferred to its end
	(M6 audit REPL-5; `DESIGN-API.md` §3 has the cost).

	Both ends are a trade. The short end is for the Instance that was a moment behind its own
	mention — streamed in a frame late — and costs a handful of resends in the first minute. The long
	end is for the one that never arrives (a part in `ServerStorage`, a model across the map), where
	every ask buys a full channel resend and nothing else: one a window was the standing loop this
	replaces, and 64 windows is a sixty-fourth of it. Not a `Config` limit of its own: it moves with
	`resyncTicks`, which is the one number a game already tunes this path by.
]]
local UNSEEN_WINDOWS = 64

local UNSEEN = Buffer.UNSEEN
local allowUnseen = Buffer.allowUnseen
local unseenRead = Buffer.unseen

--[[
	Does: answers whether `value` is the `Buffer.UNSEEN` stand-in, or an unfrozen table that holds
	      one at any depth, as a key or as a value. A frozen table is answered false without being
	      walked.
	Effects: none
	On error: none
	Requires: `value` is a decoded value — a tree, with no cycle through unfrozen tables — and every
	          frozen table inside it was frozen by `harden`, so it cannot hold a stand-in. Reached
	          from `sink.change`, over a value read off the wire, so it must stay unable to raise.

	Whether a value still names an Instance that did not arrive.

	Walked only for a subject already kept back, and only as deep as the change made it: everything
	frozen is this endpoint's baseline, hardened when it was delivered, and nothing that holds a
	stand-in is ever delivered — so a frozen table cannot hold one and the walk stops there. The
	stand-in is itself frozen, which is why it is asked about first.
]]
local function holdsUnseen(value: any): boolean
	if value == UNSEEN then
		return true
	end

	if type(value) ~= "table" or table.isfrozen(value) then
		return false
	end

	--[[ Keys as well: a map may be keyed by Instance. ]]
	for key, inner in value do
		if holdsUnseen(key) or holdsUnseen(inner) then
			return true
		end
	end

	return false
end

--[[
	What one replicated channel is keeping back, and when it next asks.

	`subjects` holds, per subject, the value **the server believes this endpoint has**: every change
	since the first one that named an unseen Instance, folded together, with `Buffer.UNSEEN` where
	that Instance would be. It is not a baseline — the store is only ever given what a listener was
	given — but it is what the next change is folded into, because that is the value the sender
	computed it against.

	`from` is whose changes these are. On a client that is always the server; it is kept rather than
	assumed because `Baseline` is keyed by it.

	Since `PLAN-M6` D-18 the same record holds the two other things a channel can be owed, on the same
	schedule. `lost` is the subjects this endpoint refused a change for and so holds **nothing** for:
	no baseline and no kept-back value, where the sender believes it holds the value it wrote. `unread`
	is that a change arrived whose subject could not be read at all — an Instance this endpoint cannot
	see — since the channel was last asked for; there is no key to put it under, so it is a flag.
	Either one, like a kept-back subject, is put right only by the sender writing the subject whole,
	which it does when asked.

	`swept` is the batch in which this channel's subjects were last checked for Instances that have
	gone from view (`sweep`), so a batch carrying fifty unread changes checks once.

	`busy` is whether the channel has been owed anything since its gap last began, so a gap that
	passes with nothing owed at its end — but something owed during it — is not taken for a quiet one
	(`tick`).
]]
type Unseen = {
	from: any,
	subjects: { [any]: any },
	count: number,
	lost: { [any]: boolean },
	losses: number,
	unread: boolean,
	swept: number,
	busy: boolean,
	wait: number,
	due: number,
}

--[[
	One sender's packets in a queue: the slots of its oldest and its newest, and how many. A slot is
	an index into the queue's arrays and 0 is "none". Three numbers, and the only thing a queue
	holds per sender, so what a sender costs here does not grow with what it sends.
]]
type Lane = {
	head: number,
	tail: number,
	count: number,
}

--[[
	What arrived on a channel before its handler was attached: at most `capacity` packets over every
	sender, and **no sender able to push another's out** (M6 audit TRANSPORT-5).

	It was one ring: a full queue stepped over its oldest entry, whoever had sent it. So the limit
	was fair between old and new and not between senders, and one client inside its declared rate
	owned the queue — 256 packets in a burst, or 30 a second for nine seconds, and every other
	player's packets were gone when the listener attached.

	Now a full queue drops the oldest packet **of the sender holding the most**. A sender at or over
	an even share of the queue — the capacity over the senders in it — pays for its next packet
	with its own oldest; a sender under that share is given a slot by whoever holds the most. So a
	flood takes what nobody else is using and no more, a sender within an even share loses nothing,
	and the drop is reported against the sender whose packet was lost, with that packet's bytes.

	**The limit a game configures keeps its shape**: `queueCapacity` is still packets per channel,
	and memory is still bounded per channel, not per sender. A limit per sender was the other fix,
	and it multiplies what a channel can hold by the number of players for the sake of a queue that
	exists for one late frame; a share of one total does not.

	To drop from the middle and still deliver in arrival order, the packets sit in slots threaded
	onto two lists: `older`/`newer` is every packet in arrival order, which `drain` walks; `after`
	is the next packet of the same sender, which makes a sender's oldest one read away. Dropping
	any packet is a constant number of writes. The arrays grow to the most packets ever held at
	once and a freed slot is reused before a new one is taken, so a queue holding three packets is
	three slots however many have passed through it.

	What that costs is in `bench/queue`, measured under lune for a queue of 256 bare numbers, to
	the eighth of a kilobyte its instrument resolves: 1.3 KB holding one packet and 25.9 KB full
	from one sender; about 260 bytes for each further sender, which is its lane and its place in
	`lanes` — 91.1 KB for one packet from each of 256. The ring was two arrays of 256 made with the
	queue, 8,192 bytes of slots from its first packet on (arithmetic, not a reading). So three
	times the ring when full, a sixth of it for the one late frame it exists for, and all of it
	given back when the listener attaches (`drain`), where the ring was kept for the life of the
	endpoint.
]]
type Queue = {
	--[[ Per slot: the decoded payload, what its packet cost on the wire, and the sender's key. ]]
	values: { any },
	sizes: { number },
	owners: { any },
	--[[ Per slot: the same sender's next packet, or 0. A free slot's is the next free slot. ]]
	after: { number },
	--[[ Per slot: its neighbours in arrival order, or 0 at either end. ]]
	older: { number },
	newer: { number },
	oldest: number,
	newest: number,
	--[[ The first free slot, or 0; and how many slots have ever been taken. ]]
	free: number,
	top: number,
	--[[ By sender. A record stays once made, empty or not, until `forget` or `drain`: making one
	     per packet would be an allocation at a rate the sender chooses. `senders` counts the ones
	     that hold something. ]]
	lanes: { [any]: Lane },
	senders: number,
	count: number,
	capacity: number,
	dropped: number,
}

export type Config = {
	--[[ The channel with that wire id, or nil. ]]
	resolve: (id: number) -> any,
	--[[ nil to accept the packet, or a reason to refuse it. Runs before the payload is decoded. ]]
	admit: (channel: any, sender: any?, bytes: number) -> string?,
	--[[ Server-side handlers receive a context; client-side ones receive the payload alone. ]]
	isServer: boolean,
	--[[ Request/response, when this endpoint does any. One record rather than four callbacks: an
	     endpoint either serves queries or refuses them, and there is no half of it that makes
	     sense on its own. Absent, a query packet is reported and dropped. ]]
	queries: Query.Queries?,
	--[[ Who has agreed on the declarations. Absent, every peer is taken at its word — which is what
	     a test that is not about the handshake wants. ]]
	agreement: Protocol.Agreement?,
	--[[ What each peer has, per replicated subject. On a client this is what arrived; on a server
	     it is what was sent, and the same store serves both because "the other end has this" is
	     one fact seen from two directions. Absent, a replicated packet is reported and dropped. ]]
	baselines: Baseline.Baseline?,
	--[[ Called when a replicated packet was refused, which means this endpoint's picture of that
	     channel is now unknowable. The driver wires it to the packet that asks for everything
	     again; a test that does not care leaves it out and the baseline is simply cleared. ]]
	desynced: ((channel: any) -> ())?,
	--[[ Whether a replicated subject is an Instance this endpoint once had and no longer does.
	     Asked on a client when a change arrives whose subject is an Instance it cannot see, about
	     every subject it holds on that channel, so that what it holds for the one it missed does not
	     outlive the miss. Absent, it is asked of the DataModel, which is what a game wants; a test
	     under lune has no DataModel and supplies its own. ]]
	departed: ((subject: any) -> boolean)?,
}

export type Inbound = {
	--[[ `{ unknown }`, because the sidecar is wire data and the read phase is what checks it
	     (M4 report finding 50). ]]
	receive: (packed: buffer, instances: { unknown }?, sender: any?) -> (),
	drain: (channel: any) -> (),
	tick: () -> (),
	forget: (sender: any) -> (),
	--[[ How many pending lists are parked in the free list right now. For `bench/residue`, which
	     counts the pool rather than weighing it: lune cannot force a collection, so what the pool
	     retains is not otherwise observable. ]]
	pooled: () -> number,
}

--[[
	Does: answers whether `subject` is an Instance that is not in this peer's DataModel: streamed
	      out, destroyed, or moved somewhere this peer is not sent. False for anything that is not
	      an Instance, which is everything under lune.
	Effects: none
	On error: none
	Requires: none. `game` is read only once `typeof` has said the value is an Instance, so the
	          global need not exist where nothing is one.

	The default for `Config.departed`. **Inferred, not measured** (`PLAN-M6`, the Studio half): that
	an Instance a client held and lost answers false to `IsDescendantOf(game)` there, and that one
	streamed back in is the same object it was. If it comes back as a different object the question
	is never asked about it, and nothing here is wrong; `game` itself is its own exception because
	nothing is its own descendant.
]]
local function departedFromGame(subject: any): boolean
	if typeof(subject) ~= "Instance" then
		return false
	end

	--[[ Named as an Instance rather than left as the refined `any`: the new solver cannot call a
	     method on that refinement. ]]
	local instance = subject :: Instance

	return instance ~= game and not instance:IsDescendantOf(game)
end

--[[ `pcall` of a function whose return pack is empty is typed as returning `boolean` alone, so the
     error cannot be destructured out of it. The alias widens the pack without changing what runs,
     and is hoisted so neither guard builds one per batch. ]]
local read: (...any) -> ...any = Batch.read

--[[ `xpcall` with a shared handler allocates no closure per call. A traceback is worth the string
     because a handler error is a game bug and the line is the whole of the diagnosis. ]]
local function traceback(message: any): string
	return `{tostring(message)}\n{debug.traceback("", 2)}`
end

--[[ A digest whose body does not parse inside its declared length, or claims more than a
     declaration can hold. One string, for the same reason as the next one. ]]
local MALFORMED_DIGEST = "a digest's body ends before the namespaces it counts do, or claims more "
	.. "namespaces or a longer name than any declaration can hold"

--[[ One string for every report of its kind, because a flood of yielding handlers is a flood, and
     a reason built per packet is a reason that differs per packet (`CLAUDE.md` §9, "count it"). ]]
local YIELDED_ACROSS_PACKET = "the handler yielded, and another packet of this player was dispatched "
	.. "before it resumed, so the ctx it held was refreshed under it and every read after the yield "
	.. "was that later request's. Copy the fields you need before yielding — local player = "
	.. "ctx.player — or declare the channel a query, whose handler may yield on a thread of its own"

--[[
	Does: freezes `value` and every unfrozen table reachable through its values, deepest first. A
	      value that is not a table, or is already frozen, is left alone and not walked.
	Effects: the tables are frozen in place, for good: a later write to any of them raises on the
	         line that wrote. Nothing is copied. A buffer inside the value is not frozen, and a
	         table used as a key is not visited.
	On error: none. `table.freeze` raises only on a table with a protected metatable, and a decoded
	          value has no metatable.
	Requires: `value` is one the replicated reader built (`channel.delta.apply`), not a table game
	          code owns or still writes to. Called before the value is kept as a baseline and
	          before a handler sees it. On the receive path, so it must stay unable to raise.

	What a `replicate` handler is given **is** this endpoint's baseline, and until M4 phase 8 it
	could be written to.

	`Delta`'s merger returns the value and whether it is a new one, so a subtree the patch did not
	touch comes back by reference — and that sharing is the whole reason a twelve-field subject with
	one field moved costs three bytes. The consequence nobody wrote down is that the table handed to
	`:listen` is the same table `store.keep` records. The habit every state library teaches —
	`Replica.Data.hp = 4`, a client-side prediction, `value.hp -= 1` — writes straight into it, and
	the next patch carries only the fields the server changed while the rest are read back out of the
	corrupted base. Measured: `seen.hp = 3`, then a gold-only patch, and the server says hp=10 while
	the client sees hp=3 — silently, and for ever (M4 report).

	A defensive copy is the other way out and it is the wrong one: it would have to be deep, it would
	run per subject per patch, and it is precisely the sharing thrown away to protect it. Freezing
	allocates nothing and turns a silent corruption into a raise on the line that caused it.

	It is also nearly free for the same reason the hazard exists. An untouched subtree is already
	frozen by the patch that built it, so the walk stops there and visits only what this patch made —
	`table.clone` hands back an unfrozen copy, which is what lets the merger keep working above.

	`table.freeze` is shallow in Luau, hence the recursion. A `t.buffer` field is carried by
	reference and cannot be frozen at all, which is the same hole `Tick.snapshot` documents from the
	sending end.
]]
local function harden(value: any)
	if type(value) ~= "table" or table.isfrozen(value) then
		return
	end

	for _, inner in value do
		harden(inner)
	end

	table.freeze(value)
end

--[[
	A batch is read to completion **before** anything is dispatched, and that is a correctness
	requirement rather than a tidiness one.

	A handler is game code and may yield. Roblox runs each remote callback on its own coroutine, so
	a yield lets the next batch in — and the decoder's cursor is global state (`src/codec/Buffer`,
	which is global on purpose so a write costs one upvalue rather than a parameter chain). Reading
	and dispatching in one pass therefore means: handler yields, the next batch calls `beginRead`,
	and when the first resumes it walks the *second* batch's bytes while attributing them to the
	first batch's sender.

	That is not a crash. It is one player's packets delivered as another player's, which is the
	worst shape a networking bug can take.

	Reading first closes it structurally. ~~The read phase calls no game code and therefore cannot
	yield~~; by the time a handler runs, this batch's bytes are already values and nothing shared is
	still being consumed. Each pending entry carries its own sender, so nothing is attributed by
	timing.

	**The struck half was false for as long as `nw.observe` has existed** (`PLAN-M6` D-16; M6 audit
	TRANSPORT-1, CODEC-1). The read phase does call game code: every refusal it makes goes to
	`Observer.emit`, which runs the game's observers, and a refusal is the one event here whose
	timing a peer chooses. An observer that yielded parked this thread with the cursor half-way
	through a batch, and the outcome was the one described above, through the path this comment said
	was closed — measured: a command dispatched a second time under another player's `ctx`, past
	that player's policy.

	What holds now is narrower and is kept by `Observer`, not here: **the read phase cannot yield**,
	because `emit` calls each observer on a thread of its own and returns when one yields. Nothing
	else the read phase reaches is game code — the policy, the handler and a query's resume are
	dispatch; a policy's server stage runs in `Driver`'s opening step, before `Batch.read`; the
	codecs, the budget, the agreement, the baseline store and the outbound writers call nothing a
	game supplied.
]]
--[[
	`calls` and `statuses` carry the query correlation through the same wait.

	A reply is delivered on the caller's side by resuming a parked thread, and that thread is game
	code that may yield — so resuming it during the read phase would reintroduce the exact bug this
	structure exists to prevent, one packet later. A reply waits its turn in the pending list like
	everything else.

	`statuses` is `-1` for anything that is not a reply, never nil: a stale positive left over from
	a previous batch would make an ordinary packet dispatch as somebody's answer.
]]
type Pending = {
	channels: { any },
	senders: { any },
	values: { any },
	--[[ Which replicated value this is. Its own array rather than packed into `values`, because
	     packing would allocate a table per packet on the one path whose whole argument is that it
	     does not. Empty for every other class. ]]
	subjects: { any },
	sizes: { number },
	calls: { number },
	statuses: { number },
	count: number,
	--[[ How many entries `walk` took from this list when it started, while it is being walked; 0
	     otherwise. What `forget` reads to find a departed player's entries the walk has not reached. ]]
	walking: number,
}

local function emptyPending(): Pending
	return {
		channels = {},
		senders = {},
		values = {},
		subjects = {},
		sizes = {},
		calls = {},
		statuses = {},
		count = 0,
		walking = 0,
	}
end

--[=[
	@within Inbound
	@function new
	@param config Config
	@return Inbound
]=]
function Inbound.new(config: Config): Inbound
	local resolve = config.resolve
	local admit = config.admit
	local isServer = config.isServer
	local queries = config.queries
	local baselines = config.baselines
	local onDesync = config.desynced
	local departed = config.departed or departedFromGame
	local agreement = config.agreement

	--[[
		The sender of the batch currently being **read**.

		Safe as shared state precisely because of the split above: ~~the read phase runs no game
		code, so~~ the read phase cannot yield — its one call into game code, a report to the
		observers, comes back at once whatever they do (`Observer`) — so there is no window in which
		another batch can change this while it is still being used. It is never read after a handler
		has run.
	]]
	local sender: any = nil

	local queues: { [any]: Queue } = {}

	--[[
		Pending lists, held by whoever is walking one.

		~~Indexed by re-entrancy depth.~~ **That assumed claims and releases nest, and they do not.**
		Roblox resumes remote callbacks in whatever order their waits complete, not in nesting order,
		so a batch that yielded second and finished first put the depth back while another loop was
		still walking the list at that depth — and the next batch to arrive claimed that list out
		from under it, reset its count, and overwrote the entries it had not reached. Silent loss,
		then `attempt to index nil with 'handler'` on the receive path from ordinary traffic
		(`PLAN-M3` phase 9; found by an external review, reproduced in `transport_runtime`).

		A free list has no order to get wrong. A list is taken by a `receive`, `drain` or `tick` that
		is going to walk it, and given back when that walk ends; two overlapping walks hold different
		lists because neither has returned its own. The high-water mark is the number of dispatches
		in flight at once, which is what the depth counter was reaching for and could not express.

		At one batch a frame — every ordinary frame — this is still the same seven arrays reused
		forever and still costs nothing.

		Capped on the way back in. The pool used to keep every list it ever needed, so the most walks
		ever in flight at once — a burst of yielding handlers — set its size for the life of the
		server, each list seven arrays sized by the largest batch it carried (M4-1; `bench/residue`
		counts it). Past the cap a returning list is dropped for the collector, and the walk that
		needs one more than the cap allocates it: game code that yields in a handler pays for the
		overlap it creates, once per overlap, rather than the server keeping the peak.
	]]
	local POOLED = 8
	local free: { Pending } = { emptyPending() }

	--[[ The lists being walked right now, in no order: more than one only while a handler that
	     yielded has let another batch dispatch. An array rather than a set so that a walk starting
	     and ending writes a slot rather than a key; `forget` reads it to find a departed player's
	     entries a parked walk has not reached yet. ]]
	local walks: { Pending } = {}

	--[[
		At most one `intent` per player per tick reaches the handler. Stale input has no value, so an
		attacker who fills the rate budget cannot convert it into per-packet server work — and that
		is what makes `rate` on an intent a number that means something rather than a cap nobody
		hits (`DESIGN-API.md` §3).

		This is the one place merging is semantically safe. `RESEARCH §3.7-E` argues batching
		unreliable traffic is a semantic error in general, because losing one datagram loses N
		events; an intent is the exception, because losing a superseded input costs nothing.

		**A player has a value waiting when `coalescedBytes` has an entry for them, and for no other
		reason.** It was the value being there, and nil is a value: `nw.intent({ data =
		t.optional(...) })` is a legal declaration and a released input is a natural nil. Storing it
		erased the entry instead, so a nil was never delivered and took the value before it along —
		`7`, then `nil`, then `9` and `nil` in one frame reached the handler as `7` and nothing
		else, with no report, where a signal delivered every one (M6 audit TRANSPORT-6). The size is
		never nil, a packet being at least its id, so it is the mark; the value beside it is read
		and not asked whether it exists. The same two tables as before, refilled in place.
	]]
	local coalescedValue: { [any]: { [any]: any } } = {}
	local coalescedBytes: { [any]: { [any]: number } } = {}

	--[[
		Does: reports one refusal to `Observer.emit`, under the channel's qualified name, or "?" when
		      `channel` is nil.
		Effects: the observer's counters for that channel and stage go up, every `nw.observe`
		         callback runs (game code, each under `xpcall`, on a thread of `Observer`'s own),
		         and the console sink prints until its repeat limit. No state of this endpoint
		         changes. It does not yield: an observer that does is left parked on its own
		         thread, detached and reported, and this returns as if it had not.
		On error: none. An observer that raises is caught inside `Observer.emit`.
		Requires: none. Reached for every packet a hostile peer has refused, so `reason` should be a
		          constant or a string built once: one built per packet is an allocation at a rate
		          the peer chooses.
	]]
	local function report(channel: any, who: any?, stage: Observer.Stage, reason: string, bytes: number)
		Observer.emit(if channel then channel.qualified else "?", who, stage, reason, bytes)
	end

	--[[ Per replicated channel, the subjects kept back for naming an Instance this endpoint cannot
	     see ~~. Empty on a server, which reads no changes, and on any client whose every Instance
	     arrived.~~, and since D-18 the subjects it refused a change for. Empty on a server, which
	     reads no changes, and on any client that has read every change it was sent. ]]
	local unseen: { [any]: Unseen } = {}

	--[[ Every replicated channel a change has arrived on, so that a batch abandoned part-way can
	     give up the ones whose changes may have been behind the stop (`receive`). One entry per
	     channel, set on its first change and never removed: a channel's own count, not a peer's. ]]
	local replicating: { [any]: boolean } = {}

	--[[ For `ask` alone: a count moved once at the start of every batch read and every `tick`, so
	     that two asks in the same one share a value; per channel, the value at its last ask; and the
	     value the last `tick` moved it to, so that tick's ask can tell whether a batch since asked. ]]
	local period = 0
	local tickedAt = 0
	local asked: { [any]: number } = {}

	--[[
		Does: asks the other end to send all of `channel` again — the `desynced` callback, which under
		      `Driver` writes a RESYNC packet into the outgoing batch — unless it was already asked for
		      in the same batch, or the same `tick`, in which case nothing happens.
		Effects: records the ask in `asked`, then runs the callback.
		On error: raises only what the `desynced` callback raises.
		Requires: on a client.

		**Once per channel per batch, not once per refusal** (M6 audit TRANSPORT-13; M4 finding 75).
		A batch of forty changes the client cannot place asked forty times, and the server honoured
		the first, deferred the other thirty-nine, and honoured the deferred one when its window
		closed: two full resends for one loss. The first ask is answered with every subject written
		whole as the server holds it when the ask lands, which answers every loss behind it too.
	]]
	local function ask(channel: any)
		if asked[channel] == period then
			return
		end

		asked[channel] = period

		if onDesync then
			onDesync(channel)
		end
	end

	--[[
		Does: on a client, gives up replicated `channel`: forgets every baseline held for it and
		      asks the other end to send all of it again. On a server it returns at once and does
		      nothing.
		Effects: on a client only — `baselines.desync(who, channel)` drops every subject kept for
		         that channel; the kept-back record `unseen[channel]`, if there is one, has its
		         subjects and its lost subjects cleared, both counts set to 0 and `unread` to
		         false, and keeps its `wait` and `due`; then `ask`, which runs the `desynced`
		         callback — under `Driver`, a RESYNC packet into the outgoing batch for the server —
		         at most once per channel between two `tick`s. The listener is told nothing and
		         keeps the values it was last given.
		On error: raises only what the `desynced` callback raises; nothing here raises on its own. On
		          a server it is reachable from a hostile peer's bytes (`sink.refuse`, a packet on a
		          replicated id) and is the early return.
		Requires: `who` is the peer the baselines are keyed by — the sender of the batch being read,
		          which on a client is nil, the server.

		Everything this endpoint believed about a replicated channel, given up.

		A change is only meaningful against the value it was computed from, so a change that did not
		arrive — refused at any stage, for any reason — makes every change after it unreadable. There
		is no partial recovery and no way to notice later: the values would simply be wrong.

		So the baseline goes and the other end is asked to start again. `PLAN-M4` D-2 called this a
		break detector and expected a sequence number on the wire to find the gap; there is none,
		because **this endpoint already knows** — it is the one that refused the packet.

		~~Refused at any stage, for any reason.~~ One reason is not this: a change naming an Instance
		this endpoint cannot see is read whole and kept back under its subject (`sink.change`), so
		nothing after it is unreadable and the channel is not given up for it.

		~~One reason is not this.~~ Since `PLAN-M6` D-18 most are not. A change is one subject's, in a
		frame of its own, so what a refused one makes unreadable is the changes after it *to that
		subject* — and since D-18 a change against no baseline is refused unless it is whole, so
		dropping that one subject's baseline is enough to make them refused rather than misread
		(`lose`). What still costs the channel is a refusal that cannot be pinned on a subject this
		endpoint can name: a frame that does not parse, a packet refused before its subject was read,
		a batch abandoned part-way ~~— and the ask `tick` makes when a gap has passed~~. The ask `tick`
		makes when a gap has passed is not a give-up any more: since D-14 its answer is every subject
		written whole, which a reader takes over whatever it holds, so it keeps what it holds
		(`tick`).
	]]
	local function desync(channel: any, who: any)
		--[[
			**Only the end that receives changes gives one up**, and the asymmetry is a bound rather
			than a tidiness.

			Replication flows server to client, so the client is the one that can lose a change. On
			the server a packet on a replicated id is a client sending something it must not — G6
			refuses it before decode — and the server's baseline is authoritative: nothing was lost.
			Clearing it there would let any peer force a full resend of everything it can see with
			one malformed byte, which is a cheaper amplifier than the resync packet that at least
			has to name a real channel.
		]]
		if isServer then
			return
		end

		local store = baselines

		if store then
			store.desync(who, channel)
		end

		--[[ What was kept back goes with the baselines, for the reason they go: the sender is about
		     to be told this endpoint holds nothing, and will write every subject against nothing.
		     The record itself stays, with the gap it had grown to. A resend that names the same
		     unseen Instance must find that gap rather than a fresh one, or any second cause of a
		     resync — a patch still in flight when this one was asked for is enough — would put the
		     asks back to one a window. ]]
		local held = unseen[channel]

		if held then
			table.clear(held.subjects)
			held.count = 0

			--[[ And what was lost or went unread, for the same reason: the answer to this ask is
			     every subject written whole, which is all either of them was waiting for. One the
			     answer does not put right is refused again when it arrives, and is back in here. ]]
			table.clear(held.lost)
			held.losses = 0
			held.unread = false
		end

		ask(channel)
	end

	--[[
		Does: on a client, gives up every replicated channel a change has ever arrived on
		      (`replicating`), with `desync`: one ask each.
		Effects: what `desync` does, once per such channel. The `replicating` set is not changed.
		On error: raises what the `desynced` callback raises; the channels after it are not given up.
		          `receive`, the one caller, runs it under `pcall`.
		Requires: a client with `baselines`, after a batch from the server was abandoned part-way.
		          `sender` is nil there, which is what `desync` keys a client's baselines by.
	]]
	local function abandon()
		for channel in replicating do
			desync(channel, nil)
		end
	end

	--[[
		Does: runs the channel's policy, `channel.authorize(ctx, value)`, and returns whether it
		      allowed the packet and the value it narrowed to: `true, nil` when the channel has no
		      policy, `true, verdict.value` when the verdict is a table whose `ok` is exactly true,
		      `false, nil` for anything else.
		Effects: game code runs (the policy), under `xpcall`. Reports at stage `authorize` when the
		         policy raised, denied, returned something that is not a verdict, or yielded across
		         another packet of the same player. Reads `Context.generation(who)` before and after.
		On error: none raised. A policy that raises is a report and a `false`.
		Requires: the dispatch phase, never the read phase, because it runs game code; `ctx` is the
		          context for `who`. `value` is a decoded payload a client chose, already valid
		          against the schema.

		The policy, and whether it said yes.

		Factored out of `call` because `serveQuery` needs the identical decision on a different
		thread, and D-1 and D-2 are exactly the kind of rule that gets one of its two copies fixed.
		The narrowed value is returned rather than assigned through, so neither caller can forget
		which of the two things a verdict carries.
	]]
	local function decide(channel: any, who: any?, ctx: any, value: any, bytes: number): (boolean, any)
		--[[ Annotated because it is read off an `any` channel and truth-tested, which narrows to a
		     type that is not callable. ]]
		local authorize: ((any, any) -> any)? = channel.authorize

		if not authorize then
			return true, nil
		end

		--[[
			A policy is game code, and game code does not get the batch.

			M2 wrapped the handler and left this call bare, which made the authorization layer a
			denial-of-service surface: one input that trips a game's policy takes every packet
			batched behind it, and the queue drain crosses senders, so those packets are not
			necessarily the same player's. `RESEARCH §3.8-R` is this failure at the codec layer,
			which netweave already avoids; `PLAN-M3` D-1 is the same discipline applied to the
			game's own code.

			`xpcall` with the module-level `traceback` handler allocates no closure per call.
		]]
		local generation = Context.generation(who)
		local ran, verdict = xpcall(authorize, traceback, ctx, value)

		--[[ A check that yielded across another packet of this player read a refreshed record after
		     the yield; the policy's own docstring forbids the yield, and this is where breaking that
		     stops being silent. One integer compare, one constant reason (`PLAN-M5` D-5). Growth
		     only: a generation that fell is a record `forget` dropped, not another packet. ]]
		if Context.generation(who) > generation then
			report(channel, who, "authorize", YIELDED_ACROSS_PACKET, bytes)
		end

		if not ran then
			report(channel, who, "authorize", `the policy raised: {tostring(verdict)}`, bytes)
			return false, nil
		end

		--[[
			`ok == true`, not truthy, and only off a table.

			A policy that returns nothing is a policy someone forgot to finish, and the safe
			reading of an unfinished policy is "no" — this is the one place in netweave where a
			shrug must not mean yes. The pre-fix check was `if not allowed`, which admitted
			`ok = "yes"` and raised outright on `nil` (`PLAN-M3` D-2).

			Read out of the shared verdict record before anything else can overwrite it
			(`src/api/Policy.luau`).
		]]
		local shaped = if type(verdict) == "table" then verdict else nil

		if shaped == nil or shaped.ok ~= true then
			local reason = if shaped then shaped.reason else nil

			report(
				channel,
				who,
				"authorize",
				reason
					or (if shaped then "denied" else `the policy returned {typeof(verdict)}, not a verdict`),
				bytes
			)

			return false, nil
		end

		return true, shaped.value
	end

	--[[
		Does: serves one query request on the server: builds a context of its own, runs the policy,
		      then the handler, and answers the caller. Every exit ends in exactly one
		      `serving.answer`: REFUSED when the policy said no, UNHANDLED when the handler has gone,
		      FAILED when it raised, OK with what it returned.
		Effects: game code runs (the policy, then the handler), and the handler may yield, so this
		         may return long after it was started. Allocates one detached context, which reads
		         the player's `Character`. `serving.answer` gives back the call slot `serving.enter`
		         took and writes the reply into that player's outgoing batch. Reports at `authorize`,
		         `queue` or `handler`.
		On error: none raised by the policy or the handler; each runs under `xpcall` and a raise
		          becomes a reply and a report. Nothing else here is guarded, and this runs on a
		          thread of its own: a raise outside those two would end the thread with the call
		          slot still held, until `Query.forget`.
		Requires: on the server; `serving.enter(channel, who, id)` returned true for this call, so
		          the slot is held; started through `serving.spawn`, not from the dispatch loop.
		          `value` is a decoded request a client chose.

		One request, from the policy to the answer, on a thread of its own.

		`nw.query` is the only class whose handler is allowed to yield, and that permission forces
		everything unusual here. It runs off the dispatch loop, so a datastore read does not hold up
		the rest of the batch or the frame's flush; it gets a detached context, because the shared
		per-player one is refreshed out from under a handler that yields; and every exit writes a
		reply, because the caller is parked on a deadline and silence costs it the whole timeout.

		The query record is a parameter rather than an upvalue so that the non-nil narrowing survives
		into it — this is spawned from a place where the field is still `Queries?`.
	]]
	local function serveQuery(
		serving: Query.Queries,
		channel: any,
		who: any,
		value: any,
		bytes: number,
		id: number
	)
		local ctx = Context.detached(who, channel.qualified)
		local allowed, narrowed = decide(channel, who, ctx, value, bytes)

		if not allowed then
			serving.answer(channel, who, id, Batch.REFUSED, nil)
			return
		end

		if narrowed ~= nil then
			value = narrowed
		end

		local handler: (...any) -> ...any = channel.handler

		--[[ Attached when the packet was read and gone by the time this ran. `:handle` cannot be
		     detached, but a namespace can be reset out from under an in-flight call, and calling nil
		     here would raise on a thread with nobody to catch it. ]]
		if not handler then
			report(channel, who, "queue", QUERY_UNHANDLED, bytes)
			serving.answer(channel, who, id, Batch.UNHANDLED, nil)
			return
		end

		local ok, result = xpcall(handler, traceback, ctx, value)

		if not ok then
			report(channel, who, "handler", tostring(result), bytes)
			serving.answer(channel, who, id, Batch.FAILED, nil)
			return
		end

		serving.answer(channel, who, id, Batch.OK, result)
	end

	--[[
		Does: hands one decoded packet to the game. On a client: the handler alone, as
		      `handler(value)`, or `handler(subject, value)` for a replicated channel — no context,
		      no policy. On a server, for a query: takes a call slot (`serving.enter`) and starts
		      `serveQuery` through `serving.spawn`; with no `queries` configured it reports at
		      `handler` and stops. On a server, for anything else: acquires the player's shared
		      context, runs the policy (`decide`), and if it allowed, `handler(ctx, value)`.
		Effects: game code runs (the policy and the handler) and may yield. `Context.acquire`
		         refreshes the one record shared by every packet of this player, and
		         `Context.release` moves its generation, so a `ctx` kept past this call is stale.
		         Reports at `handler` when the handler raised, or yielded across another packet of
		         the same player. `serving.enter` may itself write a BUSY or REFUSED reply.
		On error: a raise from the policy or the handler is caught and reported. A handler that has
		          become nil since the packet was read is reported the same way, by `xpcall`. The
		          code between those — the context, the call slot — is not guarded here: `walk`
		          calls this under `pcall`, per entry.
		Requires: the dispatch phase, never the read phase. `who` is the packet's sender (nil on a
		          client). `value` is a decoded payload the peer chose, already valid against the
		          schema.
	]]
	local function call(channel: any, who: any?, value: any, bytes: number, id: number, subject: any?)
		--[[ Annotated so `xpcall` resolves: a handler read off an `any` channel is narrowed to "not
		     false or nil" by the caller's check, which is not a callable type. ]]
		local handler: (...any) -> ...any = channel.handler

		if not isServer then
			--[[ A client's inbound is the server's outbound, and the server is not a peer to be
			     checked. No context, no policy — the payload alone, and for a replicated channel
			     the subject in front of it, because the client keeps one value per subject and a
			     handler that could not tell them apart would be useless. A `nil` value there is the
			     subject going away. ]]
			--[[ Two statements rather than an `if` expression, which yields one value where this
			     needs two. ]]
			local ok, failure

			if channel.class == "replicate" then
				ok, failure = xpcall(handler, traceback, subject, value)
			else
				ok, failure = xpcall(handler, traceback, value)
			end

			if not ok then
				report(channel, nil, "handler", tostring(failure), bytes)
			end

			return
		end

		if channel.class == "query" then
			local serving = queries

			if not serving then
				report(channel, who, "handler", "this endpoint does not serve queries", bytes)
				return
			end

			--[[ The slot is taken here, synchronously, rather than on the spawned thread. Taking it
			     there would run the check after the thread it exists to prevent. ]]
			if serving.enter(channel, who, id) then
				serving.spawn(serveQuery, serving, channel, who, value, bytes, id)
			end

			return
		end

		local ctx = Context.acquire(who, channel.qualified)
		local allowed, narrowed = decide(channel, who, ctx, value, bytes)

		if not allowed then
			Context.release(who)
			return
		end

		if narrowed ~= nil then
			value = narrowed
		end

		local generation = Context.generation(who)
		local ok, failure = xpcall(handler, traceback, ctx, value)

		if not ok then
			report(channel, who, "handler", tostring(failure), bytes)
		end

		--[[
			The handler yielded, and while it was parked another packet of the same player was
			dispatched: `acquire` refreshed the shared record and `release` moved its generation, so
			every `ctx` read the handler made after resuming was that later request's. The batch
			survives — reading and dispatching are separate passes for this reason — and until now
			the corruption did too, silently, everywhere the Studio guard is not. Reported with a
			constant reason so a flood of them allocates nothing (`CLAUDE.md` §9, "count it").

			~~`~=`~~ `>`, because a generation only grows while its record lives: one that went *down*
			is a record `forget` dropped while the handler was parked — the player left, and no other
			packet of theirs ran — and saying another one did was a false report (M6 audit DOC-10).
		]]
		if Context.generation(who) > generation then
			report(channel, who, "handler", YIELDED_ACROSS_PACKET, bytes)
		end

		Context.release(who)
	end

	--[[
		Does: returns a pending list for the caller to fill, with its `count` set to 0: the last one
		      parked in the `free` pool, or a new one when the pool is empty.
		Effects: removes the list from `free`. From here it is the caller's alone, until `dispatch`
		         gives it back. A new list is seven arrays allocated.
		On error: none
		Requires: the caller passes the list to `dispatch` exactly once and does not touch it after.
		          A list never passed on is simply lost to the collector; one touched after it went
		          back may by then be another walk's.

		Hand a pending list to the caller, run it dry, and give it back.

		The entries are cleared as they are dispatched rather than afterwards, so a handler that
		raises — already caught, but still — cannot leave a value referenced by a list that will be
		reused for the next frame.
	]]
	local function claim(): Pending
		local taken: Pending? = table.remove(free)
		local list = taken or emptyPending()

		list.count = 0
		return list
	end

	--[[
		Does: dispatches every entry of `list`, in order. An entry whose status is 0 or more is a
		      query reply and goes to `queries.answered`, which resumes the thread parked in
		      `:invoke`; every other entry goes to `call`, under a `pcall` of its own.
		Effects: sets `list.count` to 0 before the first entry, records the count it took in
		         `list.walking` and adds the list to `walks`, and clears each entry's channel,
		         sender, value and subject before dispatching it. An entry `forget` cleared while
		         this walk was parked has no channel and is skipped. Game code runs and may yield, so
		         this may yield: other batches can be read and dispatched before it returns, each on
		         a list of its own. A raise out of `call` is reported at `handler` as "dispatch
		         raised" and the loop carries on. The list is not given back here; `dispatch` does
		         that.
		On error: a raise from `call` is caught per entry. `queries.answered` is not guarded: a raise
		          from it leaves this function, and the entries behind it in the list are not
		          dispatched. `dispatch` catches that raise and reports it.
		Requires: `list` came from `claim` and has not been given back; the read phase that filled
		          it is over. Called only through `dispatch`.
	]]
	local function walk(list: Pending)
		local channels = list.channels
		local senders = list.senders
		local values = list.values
		local subjects = list.subjects
		local sizes = list.sizes
		local calls = list.calls
		local statuses = list.statuses
		local count = list.count

		list.count = 0
		list.walking = count
		table.insert(walks, list)

		for index = 1, count do
			local channel = channels[index]
			local who = senders[index]
			local value = values[index]
			local subject = subjects[index]
			local id = calls[index]
			local status = statuses[index]

			channels[index] = nil
			senders[index] = nil
			values[index] = nil
			subjects[index] = nil

			--[[ Taken out by `forget` while this walk was parked: its sender has left, and running
			     the handler for them would rebuild the context record `forget` just dropped, for a
			     `Player` nothing would forget again (M6 audit DOC-10). Already reported there. ]]
			if channel == nil then
				continue
			end

			--[[ A status of zero or more is a reply, and a reply resumes a thread instead of calling
			     a handler. Anything else — including a query *request* — goes to `call`. ]]
			if status >= 0 then
				local waiting = queries

				--[[ Not guarded: `answered` resumes a thread, and a resume returns false rather
				     than raising. ]]
				if waiting then
					waiting.answered(channel, id, status, value)
				end
			else
				--[[
					Guarded per entry, not only per batch. `call` runs the policy and the handler
					under `xpcall`, but the code between those two — the call-id record, the
					context, the reply — is not, and a raise there used to reach `dispatch`'s one
					`pcall`, which protects the list and not the entries behind the one that raised:
					the rest of the batch was dropped with a report naming no channel and no player
					(M4 report, finding 32). G5 is per packet in the read phase; this makes it per
					packet here too. `pcall` with arguments allocates no closure.
				]]
				local ok, failure = pcall(call, channel, who, value, sizes[index], id, subject)

				if not ok then
					report(channel, who, "handler", `dispatch raised: {tostring(failure)}`, sizes[index])
				end
			end
		end

		--[[
			The list goes back **after** the loop, not before it.

			Returning it first looks harmless — the entries have already been read into locals — and
			is not: a handler that yields lets the next batch in, and that batch would then `claim`
			this very list and overwrite the entries this loop has not reached yet. The failure is
			silent and size-dependent, which is why it survived a first test: the interleaved batch
			only corrupts the outer one when it is at least as long.

			A raise inside the loop leaks one list rather than corrupting one, which is the trade the
			free list buys over the counter it replaced — and `dispatch` below takes even that back.
		]]
	end

	--[[
		Guarantee G4, structurally.

		`walk` calls game code through `call`, which `xpcall`s the policy and the handler, so the
		raises anyone thought of are already values. The two that broke G4 were the ones nobody
		thought of — a table in the sidecar, and a pooled list two loops both believed they owned —
		and both are fixed above. What is not fixed by fixing them is that the *next* one inherits
		the same shape: a raise here would leave the list unreturned and the rest of the batch
		undelivered with nothing said.

		So the claim stops resting on inspection. One `pcall` per dispatch, the list returned either
		way, and a raise that reaches here is reported like any other failure rather than escaping
		into the remote callback that called it. `PLAN-M3` phase 9.
	]]
	local attempt: (...any) -> ...any = walk

	--[[
		Does: runs `walk(list)` under one `pcall`, takes the list out of `walks` and sets its
		      `walking` to 0, then gives the list back to the `free` pool, or
		      drops it for the collector when the pool already holds `POOLED` lists.
		Effects: everything `walk` does — game code runs and may yield, so this may yield, and the
		         read-phase upvalues (`sender`, `filling`, `full`) may have been used by other
		         batches by the time it returns. Afterwards the list is the pool's: the caller must
		         not read or write it again.
		On error: none raised. A raise that leaves `walk` is reported at `handler` with no channel
		          and no player, and the entries `walk` had not reached are not delivered.
		Requires: `list` came from `claim` and has not been given back. Called outside the read
		          phase: `receive` restores its three upvalues first.

		The reason it is shaped this way is the block above `attempt`.
	]]
	local function dispatch(list: Pending)
		local ok, failure = pcall(attempt, list)

		--[[ Out of `walks` here rather than at the end of `walk`, so a walk that raised leaves too.
		     Swapped with the last, because the order means nothing and a shift would. ]]
		list.walking = 0

		for index = #walks, 1, -1 do
			if walks[index] == list then
				walks[index] = walks[#walks]
				walks[#walks] = nil
				break
			end
		end

		if #free < POOLED then
			table.insert(free, list)
		end

		if not ok then
			report(nil, nil, "handler", `dispatch raised: {tostring(failure)}`, 0)
		end
	end

	--[[
		Does: takes the packet in `slot` out of a queue: off the arrival list, and the slot onto the
		      free list.
		Effects: rewrites the neighbours' `older`/`newer` and the queue's `oldest`/`newest`; clears
		         the slot's value and owner; threads the slot onto `free` through `after`; takes one
		         from `queue.count`. It does not touch the sender's lane.
		On error: none
		Requires: `slot` holds a packet. The caller has read `queue.after[slot]` if it needs it, and
		          puts the lane right itself.
	]]
	local function unlink(queue: Queue, slot: number)
		local before = queue.older[slot]
		local behind = queue.newer[slot]

		if before == 0 then
			queue.oldest = behind
		else
			queue.newer[before] = behind
		end

		if behind == 0 then
			queue.newest = before
		else
			queue.older[behind] = before
		end

		--[[ Cleared rather than left: a queued value holds every table and Instance the packet
		     decoded into, and the owner is a `Player`. ]]
		queue.values[slot] = nil
		queue.owners[slot] = nil

		queue.after[slot] = queue.free
		queue.free = slot
		queue.count -= 1
	end

	--[[
		Does: keeps one decoded packet for a channel that has no handler yet, in arrival order. A
		      full queue first drops one packet to make room: the oldest of the arriving sender if
		      that sender holds an even share of the queue or more, the oldest of the sender
		      holding the most otherwise (`Queue`).
		Effects: creates `queues[channel]` on the channel's first packet, with the `queueCapacity`
		         limit as it is at that moment and never resized after; creates the sender's lane
		         on that sender's first packet. Holds `value` and `who` until `drain` delivers them,
		         `forget` removes that sender's, or a later packet drops them. A drop is counted on
		         the queue and reported at `queue` — after the new packet is in, under the sender
		         whose packet was dropped, with that packet's bytes.
		On error: none. A full queue is a report, and the new packet is still kept.
		Requires: the read phase; the caller has checked that `channel.handler` is nil. A replicated
		          channel never comes here: `Batch.read` hands it to `sink.change`, and its queue is
		          the baseline. Reached by any client that sends on a channel nobody listens to yet,
		          at the rate the channel's budget allows: a constant number of table writes for a
		          sender at its share, and one walk of the senders in the queue for one under it.

		A channel nobody is listening to yet. The packets are kept rather than dropped, because a
		handler attached one frame late is an ordering accident and losing the traffic to it is a
		bug the game cannot see.
	]]
	local function enqueue(channel: any, who: any?, value: any, bytes: number)
		local queue = queues[channel]

		if not queue then
			queue = {
				values = {},
				sizes = {},
				owners = {},
				after = {},
				older = {},
				newer = {},
				oldest = 0,
				newest = 0,
				free = 0,
				top = 0,
				lanes = {},
				senders = 0,
				count = 0,
				capacity = Settings.limitOf("queueCapacity") or DEFAULT_QUEUE_CAPACITY,
				dropped = 0,
			}

			queues[channel] = queue
		end

		local key: any = if who == nil then THE_SERVER else who
		local lane = queue.lanes[key]

		if not lane then
			lane = { head = 0, tail = 0, count = 0 }
			queue.lanes[key] = lane
		end

		local loser: any = nil
		local lost = 0
		local dropped = false

		if queue.count == queue.capacity then
			--[[
				Who gives up a slot. At or over an even share, the sender that is arriving: its
				own oldest, found without looking at anybody else, so what a flood costs here is
				what one packet costs. Under it, whoever holds the most — and somebody holds more
				than this sender does, because the queue is full and this sender has less than the
				average.

				The walk is over the senders that have used this queue, once per packet from a
				sender under its share. A sender cannot make it happen more often than it is
				allowed to send, and cannot make it happen at all once it holds its share.
			]]
			local victimKey: any = key
			local victim = lane

			if lane.count < queue.capacity // queue.senders then
				local most = 0

				for candidateKey, candidate in queue.lanes do
					if candidate.count > most then
						most = candidate.count
						victimKey = candidateKey
						victim = candidate
					end
				end
			end

			local slot = victim.head

			loser = victimKey
			lost = queue.sizes[slot]
			dropped = true

			victim.head = queue.after[slot]
			victim.count -= 1

			if victim.count == 0 then
				victim.tail = 0
				queue.senders -= 1
			end

			unlink(queue, slot)
			queue.dropped += 1
		end

		local slot = queue.free

		if slot == 0 then
			slot = queue.top + 1
			queue.top = slot
		else
			queue.free = queue.after[slot]
		end

		queue.values[slot] = value
		queue.sizes[slot] = bytes
		queue.owners[slot] = key
		queue.after[slot] = 0
		queue.older[slot] = queue.newest
		queue.newer[slot] = 0

		if queue.newest == 0 then
			queue.oldest = slot
		else
			queue.newer[queue.newest] = slot
		end

		queue.newest = slot

		if lane.count == 0 then
			lane.head = slot
			queue.senders += 1
		else
			queue.after[lane.tail] = slot
		end

		lane.tail = slot
		lane.count += 1
		queue.count += 1

		--[[ Last, with the queue whole again: a report runs the game's observers. Reported once per
		     drop so a forgotten `:listen` is visible rather than merely quiet, and under the sender
		     that lost the packet — it named the sender of the packet that arrived, which told
		     alice's operator nothing while her packets went. ]]
		if dropped then
			report(channel, if loser == THE_SERVER then nil else loser, "queue", QUEUE_FULL, lost)
		end
	end

	--[[ One string per class rather than one per packet.

	     This is the reason a hostile peer can provoke most cheaply — send anything at all on a
	     `state` or `event` id and every packet in the batch lands here — so building it per refusal
	     would have made the check that stops the flood the thing the flood costs. Seven classes, and
	     `isServer` is fixed for the life of this `Inbound`, so the table cannot grow. ]]
	local directionReasons: { [string]: string } = {}

	--[[
		Does: returns the sentence that refuses a packet on a channel of `class` for arriving from
		      the wrong side, built the first time that class is refused here and kept.
		Effects: writes `directionReasons[class]` on the first call for a class. One entry per
		         channel class at most, so the table cannot grow with traffic.
		On error: none
		Requires: none. Reached by a hostile peer's bytes — any packet on a `state` or `event` id —
		          which is why the string is not built per packet.
	]]
	local function directionReason(class: string): string
		local reason = directionReasons[class]

		if not reason then
			reason = `{class} is sent by the {if isServer then "server" else "client"}, so nothing `
				.. `may arrive on it here — netweave guarantee G6, which the declaration enforces at `
				.. `analysis and this enforces on the wire`
			directionReasons[class] = reason
		end

		return reason
	end

	--[[ The list the read phase is filling. Set for the duration of one `Batch.read`, which cannot
	     yield, for the same reason `sender` is safe. ]]
	local filling: Pending = emptyPending()

	--[[ Set when the pending set fills, cleared when a batch starts. Not a field on `Pending`
	     because a batch that arrives inside another batch's dispatch has its own, and the outer
	     one's state is restored around it the way `sender` and `filling` are. ]]
	local full = false

	--[[
		How long a peer waits between resyncs that are acted on, in `tick` calls — frames, where the
		driver runs it. Half a second at 60 Hz, which is the trade written out: an honest client's
		*first* ask is always honoured immediately, so this is only ever the gap before a *second*
		one, and a second one inside half a second is either a peer with a very bad connection or a
		peer trying to make the server work. The first gets its state a frame or two later; the
		second gets a sixtieth of what it asked for.
	]]
	--[[ Read from `Config` at each use rather than once: the limit takes effect immediately, which
	     is what a game reaching for it under attack needs. ]]
	local function resyncWindow(): number
		return Settings.limitOf("resyncTicks")
	end

	--[[ Constant, so a peer asking every frame costs a report and no allocation: §9's "nothing on
	     the receive path is silent" — a deferred ask used to return without a word, so a peer
	     asking ninety times in ninety frames was invisible to `nw.observe` (M4-1). ]]
	local RESYNC_DEFERRED = "a resync arrived inside the window since the last one was acted on; it is "
		.. "remembered and honoured when the window closes. A peer asking every frame is either on a "
		.. "very bad connection or trying to make this server work; nw.configure({ limits = { resyncTicks "
		.. "= n } }) widens the window"

	local ticks = 0

	--[[ Per sender, the tick each channel's resync was last acted on; and per channel, the senders
	     who asked again too soon. Two shapes because they are walked from opposite ends: the first
	     by a packet that names a sender, the second by `tick`, which walks everything owed. ]]
	local resyncs: { [any]: { [any]: number } } = {}
	local owed: { [any]: { [any]: boolean } } = {}

	--[[
		Does: returns the record of what `channel` is owed, `unseen[channel]`, making it if there is
		      none. The caller is about to add something to it.
		Effects: when it makes one: `from` is the read-phase `sender`, `wait` one resync window as
		         `Config` has it now, `due` one window from the current tick, and nothing kept back,
		         lost or unread. An existing record that is owed something is returned as it is,
		         `wait` and `due` included. One that is owed nothing has its `due` moved out to one
		         window from the current tick if it was sooner, and keeps its `wait`. Either way
		         the record is marked `busy`.
		On error: none
		Requires: the read phase, because it reads `sender`. Reached over wire data, from
		          `sink.change` and `sink.refuse`, so it must stay unable to raise.

		The first thing a channel is owed opens the record and sets the first ask one window out,
		which is the soonest a server that has just answered this peer would act on another.

		A record that is owed nothing is one waiting out its gap to be dropped, and the first thing
		it is owed waits a window too, for the same reason and one more: what is most often lost is a
		patch in flight behind a give-up, and the answer to that give-up — deferred by the server for
		up to a window — is already on its way with the subject in it. Without this the wait is
		whatever the idle record had left: four frames from its gap, a subject lost into it was asked
		about four frames later (`tests/replication_runtime.luau`), which with any latency is before
		the answer lands, and the server answers that second ask with the channel again. A record
		that *is* owed something keeps the gap it has grown to, which is what stops a subject refused
		on every resend from being asked about every window.
	]]
	local function owing(channel: any): Unseen
		local held = unseen[channel]

		if held then
			if held.count == 0 and held.losses == 0 and not held.unread then
				held.due = math.max(held.due, ticks + resyncWindow())
			end

			held.busy = true
			return held
		end

		local wait = resyncWindow()
		local made: Unseen = {
			from = sender,
			subjects = {},
			count = 0,
			lost = {},
			losses = 0,
			unread = false,
			swept = 0,
			busy = true,
			wait = wait,
			due = ticks + wait,
		}

		unseen[channel] = made
		return made
	end

	--[[
		~~`settle`: the last thing owed takes the record with it, so the next one starts from a gap of
		one window rather than from wherever this one had grown to.~~ Removed (M6 audit TRANSPORT-7).
		That reset was the defect for a value that alternates: an NPC whose target moves between a
		part this client cannot see and one it can, for a frame, then back. Each frame it named one it
		could see released the subject, the record went, and the next miss started again at one
		window, so the gap never grew and the channel was asked for about once a window for as long as
		the game did that (32 asks in 320 frames at `resyncTicks = 8`, against 5 with the part hidden
		throughout). A record owed nothing now waits out its gap in `tick` like one a lost subject
		left (`found`), and a miss inside that gap finds the gap it had earned.
	]]

	--[[
		Does: gives up what this endpoint holds for one subject of `channel`, after refusing a change
		      to it: drops its baseline and any value kept back for it, and records the subject as
		      lost so that `tick` asks for the channel again.
		Effects: `baselines.drop(sender, channel, subject)`; `unseen[channel]` is made if absent
		         (`owing`), loses the subject's kept-back value and count, and gains the subject in
		         `lost`. Every other subject is untouched, no packet is written, and the listener is
		         told nothing: it keeps what it was last given for the subject.
		On error: none
		Requires: the read phase, with `sender` set, on a client; `store` is this endpoint's
		          baseline store; `subject` is a value a table can be keyed by — not nil and not
		          NaN, or the assignment into `lost` raises. Called from `sink.change`, which
		          checks that, over a change read off the wire that did not read or was not whole.

		**A refused change costs its subject, not its channel** (`PLAN-M6` D-18; M6 audit REPL-2).

		The sender moved its own record of this subject the moment it wrote the change, so it now
		believes this endpoint holds a value it does not, and every later change to the subject is
		written against that value. Giving the whole channel up was the answer until D-18, and what
		it cost was every *other* subject: one vector the reader refuses, on one of twenty, cleared
		the other nineteen on every client each time it was resent, and their listeners heard about
		once per `resyncTicks` for as long as the value stayed (290 of 300 frames behind, 19 asks a
		frame, measured).

		Dropping the one baseline is enough now, because a change against nothing is refused unless
		it is whole (`Delta`): the patches that follow for this subject are refused rather than folded
		into a value the sender has moved past, each landing back here and costing nothing more. What
		puts the subject right is the sender writing it whole, which only an ask produces — so it is
		recorded, and `tick` asks at the gap a kept-back subject uses, doubling, for as long as it
		stays lost. Not an ask per refusal: a value the reader refuses is still that value when it is
		resent, and one ask a frame was the loop.
	]]
	local function lose(store: Baseline.Baseline, channel: any, subject: any)
		store.drop(sender, channel, subject)

		local held = owing(channel)

		if held.subjects[subject] ~= nil then
			held.subjects[subject] = nil
			held.count -= 1
		end

		if not held.lost[subject] then
			held.lost[subject] = true
			held.losses += 1
		end
	end

	--[[
		Does: records that a change to `subject` was read: if the subject was lost, it is not any
		      more.
		Effects: may clear the subject from `held.lost` and lower `held.losses`. Never removes the
		         record.
		On error: none
		Requires: `held` is `unseen[channel]`. Called from `sink.change` once `Delta.apply` has
		          answered without a failure — and with no baseline under it that is only ever a
		          whole value or a removal, which is what a lost subject was waiting for.

		The record is left for `tick` to drop when its gap passes, and not settled here, because
		the changes that clear lost subjects are the answer to an ask: the subjects in that answer
		arrive one packet at a time, and a record removed by the first of them would hand the one
		that is refused again, three packets later, a fresh gap of one window — the asks back to one
		a window, which is the loop the gap exists to end.
	]]
	local function found(held: Unseen, subject: any)
		if held.lost[subject] then
			held.lost[subject] = nil
			held.losses -= 1
		end
	end

	--[[
		Does: keeps `value` back under `subject` in `unseen[channel]`, replacing whatever was kept
		      for that subject before.
		Effects: on the first thing the channel is owed, creates `unseen[channel]` (`owing`). Counts
		         the subject if it was not kept before. Holds `value` — unfrozen, with
		         `Buffer.UNSEEN` inside it — until `release`, `lose` or `desync`. An existing record's
		         `wait` and `due` are left as they are.
		On error: none
		Requires: the read phase, because `owing` reads `sender`; `value` is not nil. Called only
		          from `sink.change`, over a change read off the wire.

		Keeps a change back, under the subject it is about.
	]]
	local function holdBack(channel: any, subject: any, value: any)
		local held = owing(channel)

		if held.subjects[subject] == nil then
			held.count += 1
		end

		held.subjects[subject] = value
	end

	--[[
		Does: stops keeping `subject` back on `channel`.
		Effects: removes the subject from `held.subjects` and takes one off `held.count`. ~~When that
		         reaches 0, removes `unseen[channel]` itself~~ ~~The record itself is the caller's to
		         `settle`, since D-18 gave it two more things to hold.~~ The record stays, owed
		         nothing or not, for `tick` to drop once its gap passes with nothing owed.
		On error: none
		Requires: `held` is `unseen[channel]`, and `held.subjects[subject]` is not nil. Called for a
		          subject that is not kept, the count goes one below the truth.

		A subject that is no longer kept back: its value stopped naming the Instance, or it is gone.
	]]
	local function release(held: Unseen, subject: any)
		held.subjects[subject] = nil
		held.count -= 1
	end

	--[[ How many batches this endpoint has begun to read. Nothing is done with the number but to
	     tell one batch from the next: `sweep` runs once a batch for a channel, and what an endpoint
	     can see does not change while it reads one. ]]
	local batches = 0

	--[[ The channel `forgetDeparted` is walking for. An upvalue rather than a closure per sweep,
	     because a sweep is something a sender can make happen every frame. ]]
	local sweeping: any = nil

	--[[
		Does: `Baseline.each`'s visitor for `sweep`: drops the baseline held for `subject` on the
		      channel being swept, if `departed` says the subject is an Instance this endpoint no
		      longer has, and tells the channel's listener the subject is gone — `nil`, as a
		      removal — in this batch's dispatch.
		Effects: `baselines.drop(sender, sweeping, subject)`, which clears an entry of the table
		         being walked — an assignment of nil to an existing key, which a Luau traversal
		         allows. When the channel has a handler, appends `(subject, nil)` to `filling`. No
		         pending ceiling is applied: a sweep runs only on a client, which has none
		         (`refreshCeiling`).
		On error: raises what `departed` raises; the default raises nothing.
		Requires: `baselines` is set, `sweeping` is the channel, and the read phase, for `sender`
		          and `filling`.

		**The listener is told, because nothing else ever will** (the owner's choice; found in M6
		phase 1). When a game destroys an Instance that is a subject, the removal the server writes
		names it — and by the time it reaches a client that Instance is gone there too, so the
		subject arrives as nil and the removal is stepped over like any unread change. Before this
		the baseline went and the listener was told nothing: 400 frames on, the game's mirror still
		held every destroyed subject. The removal cannot name its subject any other way, because an
		Instance has no other name on the wire.

		What it costs: a subject that streams out and **changes** while it is out is told nil the
		same way, and comes back whole at the next ask once it has streamed in — nil, then the
		value. That is what this endpoint holds for it in between (the baseline is gone), and a
		listener attached late (`drain`) was already shown the same.
	]]
	local function forgetDeparted(subject: any)
		if departed(subject) then
			local channel = sweeping
			local store = baselines :: Baseline.Baseline

			store.drop(sender, channel, subject)

			if channel.handler then
				local count = filling.count + 1

				filling.count = count
				filling.channels[count] = channel
				filling.senders[count] = sender
				filling.values[count] = nil
				filling.subjects[count] = subject
				filling.sizes[count] = 0
				filling.calls[count] = 0
				filling.statuses[count] = -1
			end
		end
	end

	--[[
		Does: gives up what this endpoint holds on `channel` for every subject that is an Instance
		      it can no longer see: the baseline, and the kept-back value if there is one.
		Effects: `baselines.drop` for each such subject, and `release` for each one kept back;
		         `departed` is asked once per subject held and once per subject kept back. No packet
		         is written and nothing is reported. ~~The listener is told nothing.~~ For each
		         baseline dropped, the listener is told the subject is gone (`forgetDeparted`); a
		         subject kept back and never delivered is released without a word, because the
		         listener was never told it existed.
		On error: raises what `departed` raises; the default raises nothing.
		Requires: the read phase, on a client; `held` is `unseen[channel]`. Called from
		          `sink.refuse` for a change whose subject did not arrive, once per batch per
		          channel.

		**What makes stepping over an unread subject sound** (`PLAN-M6` D-18).

		A change whose subject is an Instance this endpoint cannot see says nothing about *which*
		subject it was. If the endpoint never had that Instance it holds nothing for it, and the
		change can be stepped over at no cost. If it had it — a part streamed in, replicated, and
		streamed out again — it holds a baseline under that very Instance, the change it has just
		missed moved the sender's copy on, and the baseline is now a value the sender no longer
		believes it holds. Left there, the first patch after the part streams back in is folded into
		it: fields that moved while it was away keep their old values, the listener is told a value
		the server never held, and nothing is refused. Measured on the rig with the baseline left
		alone: `n` moved 1 to 9 while hidden, `tag` moved on return, and the listener was told
		`n = 1` beside the new `tag` until the next ask.

		There is no telling which baseline it is from the change. There is from the DataModel: the
		Instance behind an unread subject is one this endpoint does not have *now*, so every subject
		it holds whose Instance it does not have now is a candidate, and those are the ones dropped.
		Too many is safe — the next change to one of them is refused as not whole and it comes back
		with the next ask, which the unread change has already put on the schedule — and too few is
		the defect, so this errs towards dropping.

		Once per batch per channel, not once per unread change: what is visible does not move while
		a batch is read, and a channel with fifty parts out of range would otherwise walk its
		subjects fifty times a frame.
	]]
	local function sweep(channel: any, held: Unseen)
		local store = baselines

		if store then
			sweeping = channel
			store.each(sender, channel, forgetDeparted)
			sweeping = nil
		end

		if held.count > 0 then
			for subject in held.subjects do
				if departed(subject) then
					release(held, subject)
				end
			end
		end
	end

	--[[ What the game configured, and what this endpoint enforces — the same number on a server and
	     no ceiling at all on a client. `refreshCeiling` below says why. Both are kept because the
	     reason strings quote the configured one, and a client that reports nothing still has to be
	     able to say what the limit was if it ever does. ]]
	local configuredCeiling = Settings.limitOf("pendingPerBatch")
	local pendingCeiling = if isServer then configuredCeiling else math.huge

	--[[
		The two reasons whose only variable is the ceiling, built when it moves rather than per
		refusal.

		An external review measured a 12,000-packet flood producing 11,744 distinct reason strings,
		against an `Observer` and a `Budget` whose comments both promise a refused packet allocates
		nothing (M3 phase 9). The promise was true of them and false here, which is the worst place
		for it to be false: the flood is the case the limit exists for, so the limit was paying
		garbage in proportion to the attack it was refusing.

		The ceiling changes only when the game reconfigures, so this is one interpolation per
		`nw.configure` rather than one per dropped packet.
	]]
	local ceilingReason = ""
	local ceilingReplyReason = ""

	--[[
		Does: brings the pending ceiling and its two reason strings in step with the
		      `pendingPerBatch` limit in `Config`. Returns at once when the limit has not moved
		      since the last call.
		Effects: when the limit moved, or on the first call: writes `configuredCeiling`;
		         `pendingCeiling`, which is the limit on a server and `math.huge` on a client;
		         `ceilingReason` and `ceilingReplyReason`, one string each.
		On error: none
		Requires: none. Run once when the endpoint is built and again at the start of every
		          `receive`, so a `nw.configure` takes effect on the next batch.

		**The ceiling is the server's, and applying it on a client is what broke replication at scale.**

		The bound exists because the batch's size is chosen by an *untrusted* peer (`PLAN-M3` D-6). On
		a client the peer is the server: the batch is what this game chose to send, already bounded at
		the other end by this very limit, and refusing its tail saves no memory an attacker could have
		claimed — it drops traffic the game asked for, and reports it against a peer that cannot be
		asked to send less.

		On a replicated channel it costs more than the tail. Past the ceiling the client refuses, a
		refused change gives up the channel, and giving up clears the baselines it applied earlier in
		the same batch; the resync then makes the server clear what it believed, and the next tick
		sends the same oversized batch again. Measured with the real tick at the default limits before
		this line existed:

		  | subjects visible to one client | every frame |
		  |---|---|
		  | 256 | frame 1 converges, then 0 bytes |
		  | 257 | 1,543 B down, 5 B up, mirror stuck at 256, **both sides holding nothing** |
		  | 300 | 1,801 B down, 177 B up, 44 refusals and 44 resyncs, forever |

		One subject over the limit was a channel that never worked, and the suite could not see it
		because `tests/replication_runtime.luau` restored the limit after a single frame.

		This is the same asymmetry `Driver` already writes down for `Baseline` — bounded on the
		server, unbounded on the client — and for the same reason.
	]]
	local function refreshCeiling()
		local limit = Settings.limitOf("pendingPerBatch")

		if limit == configuredCeiling and ceilingReason ~= "" then
			return
		end

		configuredCeiling = limit
		pendingCeiling = if isServer then limit else math.huge
		ceilingReason = `batch holds more than {limit} packets; the rest were dropped`
		ceilingReplyReason = `the answer arrived in a batch holding more than {limit} packets and `
			.. `was dropped`
	end

	refreshCeiling()

	--[[
		Does: answers a refused query request with `status` and no payload. Does nothing unless this
		      endpoint is a server with `queries` configured, `id` is not nil, and `channel` is a
		      query channel.
		Effects: `queries.refuse` writes a status-only reply into `who`'s outgoing batch, which
		         under `Driver` makes that batch the loaded outgoing buffer. No call slot is taken
		         or given back. ~~No game code runs~~ No game code runs but the observers behind a failed write's
		         report, which cannot yield this read (`report`).
		On error: none. `Query` writes the reply under `pcall`, and a write that fails is a report at
		          `send`.
		Requires: `who` is still connected — it is the sender of the batch being read. Reached by a
		          hostile peer's bytes: one status reply for each request refused, which the block
		          above `Outbound`'s `reply` measures as no more bytes out than came in.

		A query request that was refused before it ever reached a handler. The caller is already
		parked on a deadline, so the refusal goes back as a code rather than being left for the
		timeout to discover — the difference between a call that fails in a frame and one that
		fails in five seconds.

		Writing during the read phase is safe: `src/codec/Buffer.luau` keeps the incoming cursor and
		the outgoing buffer in separate state, and ~~nothing here calls game code~~ nothing here can
		yield: the one piece of game code it can reach is an observer, on `Observer`'s own thread.
	]]
	local function decline(channel: any, who: any?, id: number?, status: number)
		local serving = queries

		if serving and id and isServer and channel and channel.class == "query" then
			serving.refuse(channel, who, id, status)
		end
	end

	--[[
		Does: appends a query reply — its channel, call id, status and value — to the pending list
		      being filled, to be handed to `queries.answered` at dispatch. Past the pending ceiling
		      it instead sets `full`, reports at `budget`, and has `queries.abandon` end the waiting
		      call on the next `Query.tick` with the reason. It is also `sink.reply`.
		Effects: writes `filling`, and `full` in the ceiling case; reads the read-phase `sender`. No
		         thread is resumed here.
		On error: none
		Requires: the read phase, with `filling` and `sender` set by `receive`. Replies are read only
		          where `sink.answers` is false, which is a client, and there the ceiling is
		          `math.huge` — so as `Inbound` is wired the ceiling branch does not run.

		An answer, on the side that asked, held until dispatch.

		Resuming the parked thread here would run game code inside the read phase, and the thread it
		resumes is free to yield — which is the corruption the read-then-dispatch split exists to
		prevent, arriving through the one path that did not go through a handler.
	]]
	local function holdReply(channel: any, id: number, status: number, value: any?, bytes: number)
		local count = filling.count + 1

		if count > pendingCeiling then
			full = true
			report(channel, sender, "budget", ceilingReason, bytes)

			--[[
				A dropped *reply* is not like a dropped packet, because somebody is waiting for it.

				Reaching here needs `callsInFlight` above `pendingPerBatch`, which is a
				misconfiguration rather than a hostile peer — but what it produced before M3 phase 4's
				audit was a five second stall ending in "no answer within 5s", said about an answer
				that had arrived, decoded, and been thrown away one frame earlier. The caller is told
				what happened instead, on the next tick, which is later in this same frame.
			]]
			local waiting = queries

			if waiting and channel.class == "query" then
				waiting.abandon(channel, id, ceilingReplyReason)
			end

			return
		end

		filling.count = count
		filling.channels[count] = channel
		filling.senders[count] = sender
		filling.values[count] = value
		filling.subjects[count] = nil
		filling.sizes[count] = bytes
		filling.calls[count] = id
		filling.statuses[count] = status
	end

	local sink: Batch.Sink = {
		resolve = resolve,

		--[[ The endpoint's side of a query, not the packet's. A server reads requests, a client
		     reads replies, and neither ever reads the other (`src/transport/Batch.luau`). ]]
		answers = isServer,

		--[[
			Does: decides, before a byte of the payload is decoded, whether a data packet is read.
			      Returns nil and `budget` to read it, or a reason and the stage to refuse it at.
			      Asked in this order: the batch's pending set is already full (`budget`); the
			      sender's declarations disagree with this endpoint's (`protocol`); the channel is
			      one this side sends on, not receives (`direction`); then the injected `admit`,
			      which is the rate budget (`budget`).
			Effects: the injected `admit` charges the sender's token bucket and byte tally for this
			         channel, but only when the three checks before it passed. The first refusal for
			         a class at `direction` builds its reason (`directionReason`).
			On error: none. Every refusal is the returned reason; `Batch.read` hands it to
			          `sink.refuse`.
			Requires: the read phase, with `sender` and `full` set by `receive`; `channel` is the
			          resolved channel, never nil. Reached by every data packet a hostile peer
			          sends, so each branch is a table read or a compare.
		]]
		admit = function(channel: any, bytes: number): (string?, Observer.Stage?)
			--[[ Once the pending set is full the rest of the batch is refused here, before decode,
			     rather than decoded and then dropped. Refusing has to stay cheaper than accepting or
			     the limit becomes the amplifier. ]]
			if full then
				return ceilingReason, "budget"
			end

			--[[
				A peer whose declarations disagree with this one's is refused **before decode**, and
				that ordering is the point rather than an optimisation.

				Their ids map to different channels, so their bytes would not fail to decode — they
				would decode into whatever channel this peer has at that number, and be delivered to
				its handler as a well-formed payload. A wrong payload arriving successfully is worse
				than no payload, and it is the failure `PLAN-M3` D-7 is written against.

				Checked per packet rather than per batch because ~~the hello is *in* the first batch~~
				a hello can share a batch with the packets behind it — netweave's own did until the M6
				audit (TRANSPORT-4) sent it alone, and a peer is not obliged to: the packets behind it
				in that same batch are the first ones that must not land.
			]]
			if agreement then
				local disagreement = agreement.verdict(sender)

				if disagreement then
					return disagreement, "protocol"
				end
			end

			--[[
				Direction, on the wire rather than only in the views.

				A packet arriving on a channel this peer is the *sender* of is one nobody can
				legitimately send: `nw.state` and `nw.event` go server to client, and a client's
				packet on that id is a confused build or a hostile one. It was decoded and queued
				until M3 phase 9, and it could not be budgeted because those classes declare no rate —
				which is the argument for forbidding `rate` on them, resting on a check that was not
				there.

				Refused here, before decode, so a flood of them costs an id read and a seek. That is
				the same place and the same reason as the byte ceiling below.
			]]
			if not (if isServer then channel.fromClient else channel.fromServer) then
				return directionReason(channel.class), "direction"
			end

			--[[ The injected `admit` is the rate budget, which has one stage; naming it here rather
			     than defaulting keeps the two callers of `sink.refuse` symmetrical. ]]
			return admit(channel, sender, bytes), "budget"
		end,

		--[[
			Does: takes a peer's protocol hash off a HELLO control packet and gives it to
			      `agreement.greet`. Does nothing when the endpoint was built without an agreement.
			Effects: the agreement records the sender as refused when the hash differs from this
			         endpoint's, and clears a refusal when it agrees; from the next packet of this
			         same batch `sink.admit` answers by it. On a server the first mismatch of a peer
			         is answered: this endpoint's own hello and digest are written into that peer's
			         outgoing batch. That first mismatch is reported at `protocol`. Every later
			         hello that disagrees — from a peer still refused, or from one that agreed in
			         between — refuses it under the reason it already has, and writes, builds and
			         reports nothing.
			On error: none
			Requires: the read phase, with `sender` set. Reached by a hostile peer's bytes, and not
			          charged to any budget: control packets are read before `sink.admit`. What
			          bounds it is the agreement: one answer and one report per peer, however its
			          hellos alternate (`Protocol.new`).

			A peer announcing its own declarations. Handled here rather than routed onward, because
			what it decides is whether the rest of this batch is admitted at all.
		]]
		hello = function(hash: number, bytes: number)
			if not agreement then
				return
			end

			--[[ `greet` answers a reason only the first time a peer is found to be wrong, so this is
			     one report per mismatched peer rather than one per hello — ~~per run of wrong
			     hellos, as it turned out: an agreeing one between two wrong ones made the second a
			     first~~ per peer for as long as it is connected (M6 audit TRANSPORT-2). Before M3
			     phase 9 the mismatch was recorded and nothing was said until a data packet followed
			     it. ]]
			local disagreement = agreement.greet(sender, hash)

			if disagreement then
				report(nil, sender, "protocol", disagreement, bytes)
			end
		end,

		--[[
			A peer's per-namespace digest, beside its hello.

			Decoded only when it changes something: the peer is refused and ~~its reason does not yet
			name a namespace~~ no digest of its has been decoded before. Every other digest — from a
			peer that agrees, from one already named, from a peer that never said hello — is stepped
			over at the cost of one table read, which is what bounds a flood of them (`PLAN-M5`
			D-7). The one that is decoded rewrites the reason and is reported once more at
			`protocol`, so the console that printed two hashes now prints the namespace.

			The struck wording was the bound as it was built, and it was two packets wide: a hello
			that agrees cleared the name with the refusal, and a body that did not parse never set
			it. Each bought another decode — a hundred digests decoded for a hundred pairs of hellos,
			and one per malformed body for as long as a refused peer cared to send them. It is one
			decode per peer now, parsed or not, until the peer leaves (M6 audit TRACK-1, API-1).
		]]
		--[[
			Does: when the sender is refused at `protocol` and no digest of its has been looked at
			      (`agreement.wants`), decodes the digest body with `Batch.readDigest` and has
			      `agreement.digest` rewrite the reason to name the namespace the two builds differ
			      in. For any other sender it returns without reading a byte. The field is nil on an
			      endpoint built without an agreement.
			Effects: in the decoded case only — the read cursor moves through the body, one table
			         per namespace is allocated, the agreement marks the peer so no later digest of
			         theirs is decoded, whether this one parsed or not, and the new reason is
			         reported once at `protocol`. A body that does not parse may leave the `Buffer`
			         reject slot set; `Batch.read` clears it and seeks past the body either way.
			On error: none. A malformed body is a report at `parse`, once per peer.
			Requires: called by `Batch.read`, with the cursor at the digest body and the limit at
			          its end; the read phase, with `sender` set. Reached by a hostile peer's bytes,
			          unbudgeted, which is why all but one digest per peer costs one lookup.

			Absent, not silent, on an endpoint with no agreement: `Batch` then reports the kind as one
			this build does not read, which is what it is here, rather than stepping over it without
			a word — the fuzzer's client rig has no agreement and found the silence.
		]]
		digest = if agreement == nil
			then nil
			else function(bytes: number)
				if not agreement.wants(sender) then
					return
				end

				local entries = Batch.readDigest()

				if not entries then
					--[[ Handed over as nil before it is reported, so it is spent: this was the one
					     digest the peer gets, and the next is stepped over like any other. ]]
					agreement.digest(sender, nil)
					report(nil, sender, "parse", MALFORMED_DIGEST, bytes)
					return
				end

				local named = agreement.digest(sender, entries)

				if named then
					report(nil, sender, "protocol", named, bytes)
				end
			end,

		--[[
			Does: acts on a peer's RESYNC for wire id `id`, or defers it. On a client every one is
			      refused at `direction`, with no channel named. On a server: an id that names no
			      channel, or one that is not replicated, is refused at `replicate` with no channel
			      named; a sender whose declarations disagree is refused at `protocol`, against the
			      channel the id names; and so is any ask on an endpoint built without `baselines`,
			      at `replicate`. Otherwise, if this sender's last ask for the
			      channel was acted on less than `resyncTicks` ticks ago, the ask is remembered in
			      `owed` for `tick` to honour and reported at `replicate`; if not, it is acted on
			      now.
			Effects: acting on it marks every baseline held for (sender, channel) stale
			         (`baselines.stale`), so the next replication tick writes each subject whole,
			         and records the tick in `resyncs[sender][channel]`. `resyncs[sender]` is
			         created on a sender's first valid ask and removed by `forget`. Deferring it
			         sets `owed[channel][sender]`.
			On error: none. Every refusal is a report with a constant reason, or the reason the
			          agreement already holds for that peer.
			Requires: the read phase, with `sender` set. ~~— a server endpoint. With a nil sender,
			          which is a client, an ask that passes the checks writes `resyncs[nil]`, and Luau
			          raises on a nil table key.~~ A client refuses before anything is keyed by its
			          nil sender. Reached by a hostile
			          peer's bytes, five bytes an ask, charged to no budget: the window is the bound.

			A peer asking for a replicated channel in full.

			~~Clearing what this endpoint believes that peer has is the whole answer: the next tick
			finds no baseline and writes a change against nothing, which is every field.~~ Marking
			what this endpoint believes that peer has as stale is the whole answer: the next tick
			finds nothing to write a change against and writes every field. There is no
			separate snapshot path to invoke because there is no separate snapshot.

			Marked rather than cleared (`Baseline.stale`), because the peer giving up its baselines
			did not make its listener forget the subjects. The tick has to know which ones the peer
			was told of in order to take away the ones that are gone by the time it answers, and a
			cleared record said none.

			Refused rather than assumed when the id names nothing, or names something that is not
			replicated — a peer that can ask about an id it made up could otherwise make the server
			walk its channel table on demand.
		]]
		resync = function(id: number, bytes: number)
			--[[ Only a client asks to be resynchronised, so one arriving at a client is from a server
			     that is not netweave's or not this build. It used to reach `resyncs[sender]` with a
			     nil sender, raise "table index is nil" inside the read phase and cost the rest of the
			     batch (M6 audit TRANSPORT-10, DOC-9). Refused and stepped over, like a packet on a
			     channel this side only sends on. ]]
			if not isServer then
				report(nil, sender, "direction", RESYNC_AT_CLIENT, bytes)
				return
			end

			local channel = resolve(id)

			--[[ Before the verdict, so that the refusal a disagreeing peer's ask earns is counted
			     against the channel it names. Reported at "?" it spent the one console allowance
			     every peer shares for the line that names a deploy skew: one client, a wrong hello
			     and three asks, twenty bytes, and the next stale player's mismatch printed nothing
			     (M6 audit TRANSPORT-3). Resolving an id is a table read and refusing it does no work,
			     so nothing here lets a refused peer make this endpoint do any. ]]
			if not channel or channel.class ~= "replicate" then
				report(nil, sender, "replicate", NOT_REPLICATED, bytes)
				return
			end

			--[[
				**A peer whose declarations disagree does not get to make this endpoint work.**

				Control packets are read before `sink.admit` because resolving id 0 would fail, and
				until M4 the verdict was consulted for `HELLO` and for data packets and not here — so
				a peer already refused at `protocol`, whose every data packet costs an id read and a
				seek, could still spend five bytes and buy a full state re-encode. `HELLO` stays
				exempt because it is how a disagreement is discovered and how it is cleared; nothing
				else is.
			]]
			if agreement then
				local disagreement = agreement.verdict(sender)

				if disagreement then
					report(channel, sender, "protocol", disagreement, bytes)
					return
				end
			end

			local store = baselines

			--[[ Reported, the way `change` reports it: an endpoint with no baselines cannot honour
			     the ask, and returning without a word was the one silent exit on this path — found
			     by the fuzzer the moment its corpus learned to write a resync (PLAN-M4-BUG phase 6). ]]
			if not store then
				report(channel, sender, "replicate", NO_BASELINES, bytes)
				return
			end

			--[[
				**Coalesced, not refused**, and the difference is the whole design.

				What a resync costs is not ~~the clear — that is a table drop~~ the marking — one
				assignment per subject the peer holds, and only for an ask that is acted on — it is
				the tick after it, which writes every subject that peer can see. One five-byte
				packet a frame therefore bought a full state re-encode a frame, measured at 601 bytes
				a frame downstream for a hundred subjects against a steady state of zero, outside
				every budget netweave has: a replicated channel declares no `rate`, so `Budget.admit`
				has nothing to charge (M4 report).

				Refusing the extra ones would be worse than it sounds. A client asks once, at the
				moment it gave up on the channel, and **nothing retries** — it has already cleared its
				own baselines, so a refused resync leaves it holding nothing while the server believes
				it holds everything, wrong for the rest of the session. A bound that can strand an
				honest client is not a bound, it is a second defect.

				So the ask is never dropped: it is honoured now if the window is open, and remembered
				and honoured by `tick` if it is not. An attacker gets one full resend per window
				however fast they send; a client that lost a change gets its resend on the next frame,
				because the window starts open.
			]]
			local seen = resyncs[sender]

			if not seen then
				seen = {}
				resyncs[sender] = seen
			end

			local honoured = seen[channel]

			if honoured and ticks - honoured < resyncWindow() then
				seen[channel] = honoured
				owed[channel] = owed[channel] or {}
				owed[channel][sender] = true
				report(channel, sender, "replicate", RESYNC_DEFERRED, bytes)
				return
			end

			seen[channel] = ticks
			store.stale(sender, channel)
		end,

		--[[
			Does: routes one decoded, admitted packet. With no handler attached: a query request on
			      a server is reported at `queue` and answered UNHANDLED; anything else is kept by
			      `enqueue`. With a handler: an `intent` replaces this sender's waiting value for
			      the channel, to be delivered by `tick`; everything else is appended to the pending
			      list being filled, for dispatch after the read. Past the pending ceiling the
			      packet is dropped instead: `full` is set, it is reported at `budget`, and a query
			      request is answered REFUSED.
			Effects: one of — `queues[channel]`; `coalescedValue` and `coalescedBytes`, whose
			         per-channel tables are created on the first intent and whose per-sender entry
			         lasts until `tick` or `forget`; `filling` and `full`. A superseded intent is
			         dropped without a report. ~~No game code runs.~~ The only game code reached is the
			         observers behind a report, which cannot yield this read (`report`).
			On error: none
			Requires: the read phase, with `sender` and `filling` set by `receive`; `sink.admit`
			          allowed the packet and `value` decoded against the channel's schema. `id` is
			          the call id for a query request and nil otherwise. Reached by a hostile peer's
			          bytes, for packets that pass every check.
		]]
		deliver = function(channel: any, value: any, bytes: number, id: number?)
			--[[
				A packet with no handler is queued and does **not** count against `pendingPerBatch`,
				which an external review read as the ceiling being bypassed. Examined in M3 phase 9
				and left alone, because the two limits answer different questions and moving this one
				would break the thing the queue is for.

				What the queue holds is bounded by `queueCapacity`, per channel, and it drops the
				*oldest* — which is the right policy for its case, a `:listen` that attached a frame
				late. The batch ceiling drops the newest, so applying it here would lose exactly the
				traffic the queue exists to keep.

				What is left is decode *work*, and on an inbound class that is what `rate` licenses:
				the packets would have been decoded anyway had a handler been attached. The genuinely
				unbounded case the finding pointed at was an outbound-class id, which declares no rate
				and is now refused above, before decode.
			]]
			if not channel.handler then
				--[[
					A query nobody is answering is refused, not queued.

					The queue exists so a handler attached one frame late does not lose the traffic
					that arrived first, and for a fire-and-forget class late is better than never. A
					request is the opposite: the caller is holding a thread against a deadline, so
					keeping the request until a handler appears converts an immediate, legible
					"nothing is listening" into a timeout that says nothing at all.

					Reported here as well as answered. The code tells the caller, and the caller is
					a client: until issue #6 the one machine that could attach the handler was the
					one that heard nothing about it.
				]]
				if isServer and id and channel.class == "query" then
					report(channel, sender, "queue", QUERY_UNHANDLED, bytes)
					decline(channel, sender, id, Batch.UNHANDLED)
					return
				end

				enqueue(channel, sender, value, bytes)
				return
			end

			if channel.class == "intent" then
				local byPlayer = coalescedValue[channel]

				if not byPlayer then
					byPlayer = {}
					coalescedValue[channel] = byPlayer
					coalescedBytes[channel] = {}
				end

				--[[ Latest wins. The superseded value is not reported: it was not refused, it was
				     replaced, and reporting it would make an intent channel look like it is
				     failing. A nil replaces like anything else — the size is what says one is
				     waiting. ]]
				byPlayer[sender] = value
				coalescedBytes[channel][sender] = bytes
				return
			end

			--[[
				The pending set is bounded, and the bound is the price of reading a batch to completion
				before dispatching any of it.

				That order is not negotiable — a yielding handler plus a global decode cursor attributes
				one player's bytes to another (`PLAN-M2` phase 3) — but it means every decoded value in
				a batch is live at once. The benchmark measured what that costs: `ArrayHeavy` decode
				allocation went 1184.8 B to 9309.2 B on the same payload, because two hundred decoded
				values were alive where one had been. The batch's size is chosen by an untrusted client,
				which makes it a resource limit rather than a performance note (`PLAN-M3` D-6).

				Past the bound the batch stops. Dispatching early to make room is the one thing that
				cannot be done here, because it is the order the bound exists to protect.
			]]
			local count = filling.count + 1

			if count > pendingCeiling then
				full = true
				report(channel, sender, "budget", ceilingReason, bytes)
				decline(channel, sender, id, Batch.REFUSED)
				return
			end

			filling.count = count
			filling.channels[count] = channel
			filling.senders[count] = sender
			filling.values[count] = value
			filling.subjects[count] = nil
			filling.sizes[count] = bytes
			filling.calls[count] = id or 0
			filling.statuses[count] = -1
		end,

		--[[
			Does: reads one replicated change at the cursor and folds it into what this endpoint
			      holds for `subject`: the kept-back value if the subject is being kept back,
			      otherwise the baseline. A change that read whole but took fewer Instances than
			      `instanceEnd` allows: returns false at once, having folded and reported nothing,
			      for `Batch.read` to stop the batch. Otherwise it returns true, after one of four
			      things. A change that does not read, that leaves bytes inside its length
			      (`Batch.UNCONSUMED`), or
			      that is not whole where this endpoint holds nothing for the subject: reported at
			      `parse`, and that one subject is given up (`lose`) ~~the channel is given up
			      (`desync`)~~ — its baseline and kept-back value dropped, the other subjects left
			      alone, and the channel asked for again by `tick`; only where the subject is nil
			      or NaN, which nothing can be held under, is the channel given up. A removal: the
			      baseline is dropped. A value that names an Instance this endpoint cannot see:
			      kept back (`holdBack`), reported at `parse`, and no listener is told. Any other
			      value: frozen (`harden`) and kept as the baseline. For a removal or a kept
			      baseline, if a handler is attached, the subject and value are appended to the
			      pending list for dispatch; past the pending ceiling that is a report at `budget`
			      and a `desync` instead.
			Effects: the read cursor and the sidecar cursor move through the change. Where the
			         channel can carry Instances, `Buffer.allowUnseen` is turned on for the read and
			         off again after it. Writes the baseline store for (sender, channel, subject),
			         the `unseen` record for the channel, `filling` and `full`. With no handler
			         attached the baseline is still updated and nothing is queued: `drain` delivers
			         from the baseline later. ~~No game code runs~~ The only game code reached is the
			         observers behind a report, which cannot yield this read (`report`); no packet
			         is written except by the `desync` past the ceiling.
			On error: none. `channel.delta.apply` returns a failure as a value. On an endpoint built
			          without `baselines` the packet is reported at `replicate` and not read, and
			          true is returned.
			Requires: called by `Batch.read`, after the subject was read, with the cursor at the
			          change, the limit at the packet's end and the sidecar bounded at
			          `instanceEnd`; the read phase, with `sender` set.
			          Runs on a client, over the server's bytes: on a server `sink.admit` refuses
			          every packet on a replicated id at `direction` before this can be reached.

			A replicated subject's change, folded into what this endpoint has.

			The fold happens **here, during the read**, because the bytes are here and nowhere else;
			the handler runs in the dispatch phase like every other class, so a handler that yields
			cannot let the next packet decode against a half-applied value. That is D-6's
			read-then-dispatch applied to a payload that mutates state rather than replacing it.
		]]
		change = function(channel: any, subject: any, bytes: number, instanceEnd: number): boolean
			local store = baselines

			if not store then
				report(channel, sender, "replicate", NO_BASELINES, bytes)
				return true
			end

			replicating[channel] = true

			--[[
				**A change that names an Instance this endpoint cannot see is kept back, not given
				up on** — the one refusal on this path that does not cost the channel (`PLAN-M6`,
				found while fixing #5).

				Every other failure leaves this endpoint not knowing what the sender now believes it
				holds, which is why the channel goes. This one does not. The Instance travels beside
				the buffer, so the bytes of the change all arrive and all decode; what is missing is
				one reference, at a position the schema names. So the change is read to its end with
				a stand-in there (`Buffer.allowUnseen`), and the result *is* the sender's belief,
				exactly, short of an Instance this endpoint was never going to have. It is kept under
				the subject, the listener is not told — the sender wrote "this one", and neither nil
				nor the Instance it named last frame is that (`PLAN-M6` D-8) — and the next change to
				the subject is folded into it, because it is the value that change was written against.

				Giving the channel up instead was correct and did not end. The server answers a
				resync by writing every subject against nothing, the value still names the Instance,
				it is refused again, and the client asks again: one full channel resend per
				`resyncTicks` per client, for as long as the Instance stays unseen, with every other
				subject on the channel cleared and re-delivered each round. With streaming on, an
				honest game reaches it by naming a part across the map.

				What was weighed against it:

				  * *Mark the subject and refuse its later changes*, without the stand-in. Needs no
				    codec change, and cannot recover when the value stops naming the Instance: that
				    change carries one field, against a value this endpoint was never able to read.
				  * *Backoff alone* — still give the channel up, ask less often. The client then
				    holds nothing between asks, so the subjects that were never in doubt go stale
				    for as long as the gap is wide.
				  * *Tell the listener nil, or hand it the value with nil there.* A behaviour games
				    observe, and D-8 already says why nil is the wrong word.
				  * *Ask for the one subject.* `RESYNC` names a channel and nothing else; a subject
				    in its body is a change to a frozen format, and the owner's to make.

				One thing is still not known here: that the Instance has since arrived. Nothing on
				the wire will say so — the server believes this endpoint has the value — so `tick`
				asks for the channel again, at a gap that doubles (`UNSEEN_WINDOWS`). That ask is the
				same packet a client could always send, under the same window on the server, so the
				server does no work it did not already agree to.
			]]
			local held = unseen[channel]
			local kept = if held then held.subjects[subject] else nil
			local base = if kept ~= nil then kept else store.of(sender, channel, subject)

			--[[ Only where the schema can carry one, which for most replicated state is nowhere. ]]
			local carries = channel.changeInstances

			if carries then
				allowUnseen(true)
			end

			local value, failure = channel.delta.apply(base)
			local missed = 0

			if carries then
				missed = unseenRead()
				allowUnseen(false)
			end

			--[[
				Read whole is not the same as read to the end, and both halves are checked before
				anything is folded — the checks every other class gets in `Batch.read`, made here
				because only this sink reads a change (M6 audit TRANSPORT-11, TRACK-2, CODEC-7,
				REPL-10).

				Fewer Instances than the packet counted is the lie that stops the batch (`PLAN-M6`
				D-8): the packet behind this one would read its Instance from the wrong entry. Told to
				`Batch.read` by returning false, which reports it; nothing here is kept or reported,
				and the refusal gives the channel up. Bytes left inside the length are a refusal of
				this packet alone — the failure path below, so only the subject is lost — where they
				used to be folded in with nothing said.
			]]
			if not failure then
				if Buffer.instanceCursor() < instanceEnd then
					return false
				end

				if Buffer.cursor() ~= Buffer.limit() then
					failure = Batch.UNCONSUMED
				end
			end

			--[[ A change that could not be read is not a removal, and treating it as one would drop
			     a subject because a peer sent a short packet. ~~The baseline is left exactly as it was
			     and the channel is given up on~~ The subject is given up on, and only the subject
			     (`lose`, D-18): this endpoint cannot know how much of that change it took before it
			     ran out, so every change after it *to this subject* is against a value that may or
			     may not be what the sender thinks — and with the baseline gone, each of those is
			     refused as not whole, here, rather than folded in. The same branch takes that
			     refusal: a subject with nothing under it is a subject already lost, or one whose
			     channel was given up a moment ago with changes still in flight, and neither is a
			     reason to clear the others. An unseen Instance beside any other failure is this
			     case and not the one above — the stand-in is only worth keeping when everything
			     around it was read. ]]
			if failure then
				report(channel, sender, "parse", failure, bytes)

				--[[ A subject no table can be keyed by — nil, or the NaN a float subject can
				     decode to — is one nothing is held under and nothing can be marked for, and
				     marking it would raise in the read phase over a peer's bytes. There is no
				     subject to pin the refusal on, so it costs the channel, as it did. ]]
				if subject == nil or subject ~= subject then
					desync(channel, sender)
				else
					lose(store, channel, subject)
				end

				return true
			end

			--[[ Read, so whatever the sender believes this endpoint holds for the subject, it does:
			     with nothing under it only a whole value or a removal gets this far. ]]
			if held then
				found(held, subject)
			end

			if value == nil then
				--[[ Gone. Dropped here rather than left for the handler, so that a handler which
				     raises cannot leave this endpoint believing it still has the subject. ]]
				store.drop(sender, channel, subject)

				if held and kept ~= nil then
					release(held, subject)
				end
			elseif missed > 0 or (kept ~= nil and holdsUnseen(value)) then
				--[[ Not hardened and not recorded: the store holds what a listener was given, which
				     for this subject is still whatever it was given last, and that is what a
				     `:listen` attached late is handed. ]]
				holdBack(channel, subject, value)
				report(channel, sender, "parse", if missed > 0 then HELD_BACK else STILL_HELD_BACK, bytes)
				return true
			else
				--[[ Every Instance it names arrived, so it is a value like any other again — with
				     the fields that changed while it was kept back already in it. ]]
				if held and kept ~= nil then
					release(held, subject)
				end

				--[[ Before it is recorded and before the handler sees it, because those are the same
				     table. See `harden`. ]]
				harden(value)
				store.keep(sender, channel, subject, value)
			end

			--[[
				Nobody is listening yet, and this class does not use the queue the others do: the
				baseline *is* the queue (PLAN-M4-BUG D-3), and `drain` walks it when `:listen`
				attaches. Queued here instead, the entry reached `call` with a nil handler — reported
				as the game's own handler raising, with a traceback — and was never delivered,
				because the baseline already said this client had the subject and the server sends
				a snapshot once. A static subject in the first batch was invisible for the session,
				on the join path, in exactly the module order the queue exists for (M4-1, 중대).
			]]
			if not channel.handler then
				return true
			end

			local count = filling.count + 1

			if count > pendingCeiling then
				full = true
				report(channel, sender, "budget", ceilingReason, bytes)

				--[[ The change was applied and is being dropped before the handler sees it, which
				     leaves the game's own mirror behind this endpoint's baseline. Everything on this
				     channel has to be asked for again. ]]
				desync(channel, sender)
				return true
			end

			filling.count = count
			filling.channels[count] = channel
			filling.senders[count] = sender
			filling.values[count] = value
			filling.subjects[count] = subject
			filling.sizes[count] = bytes
			filling.calls[count] = 0
			filling.statuses[count] = -1
			return true
		end,

		reply = holdReply,

		--[[
			Does: records that a packet, or the rest of a batch, was refused: reports it at `stage`
			      with `reason`, then does what the channel's class needs. A replicated channel is
			      given up (`desync`) — except, on a client, for a change whose subject is an
			      Instance that did not arrive: that one is reported as `SUBJECT_UNSEEN`, stepped
			      over and marked in `unseen[channel]` for `tick` to ask about, and the only
			      things given up are what this endpoint holds on the channel under an Instance it
			      can no longer see (`sweep`, once per batch). A query with a call id is answered: on a server the caller
			      is sent REFUSED (`decline`); on a client the reply that could not be read is held
			      as a FAILED answer (`holdReply`), so the thread parked in `:invoke` resumes at
			      dispatch rather than at its timeout.
			Effects: the report; then whatever `desync`, `decline` or `holdReply` do. `channel` is
			         nil when the refusal has no channel to name — a bad version byte, an unknown
			         id, a control packet — and then the report is all that happens.
			On error: none
			Requires: the read phase, with `sender` set by `receive`. `bytes` is the span being
			          refused. This is where nearly every hostile packet ends.
		]]
		refuse = function(channel: any?, stage: Observer.Stage, reason: string, bytes: number, id: number?)
			--[[
				**A change whose subject is an Instance this endpoint cannot see is stepped over, and
				costs nothing this endpoint holds** (`PLAN-M6` D-18; M6 audit REPL-3).

				It used to cost the channel, like every refusal below. With streaming on that is an
				honest game: ten parts replicated by Instance, one of them across the map. Each frame
				that part's change was refused, the channel given up and asked for, and the patches for
				the nine parts this client *can* see were refused for having no baseline — measured
				at 290 of 300 frames behind on them, 9.7 asks a frame, wherever in the batch the
				unseen one fell.

				There is no key to keep such a change under, and none is needed to leave the others
				alone: the frame is intact, so the loss is one packet's. What this endpoint cannot do
				is know that the Instance has since arrived, so it is marked and `tick` asks for the
				channel at the gap a kept-back subject uses. And what it cannot do is name the subject
				it missed, so everything it holds under an Instance it no longer has is dropped
				(`sweep`): one of those may be it.

				Told apart by what the subject's reader said, because that is all this is handed. A
				subject that failed to read any other way — short, out of range — is a subject this
				endpoint may well hold, with nothing to say which, and stays below.
			]]
			if
				channel
				and not isServer
				and stage == "parse"
				and channel.class == "replicate"
				and reason == MISSING_INSTANCE
			then
				report(channel, sender, stage, SUBJECT_UNSEEN, bytes)

				local held = owing(channel)

				held.unread = true

				--[[ And whatever this endpoint holds under an Instance it can no longer see goes,
				     because one of those may be the subject this change was for. See `sweep`. ]]
				if held.swept ~= batches then
					held.swept = batches
					sweep(channel, held)
				end

				return
			end

			report(channel, sender, stage, reason, bytes)

			--[[ ~~Any refusal of a replicated packet~~ A refusal of a replicated packet that reaches
			     here is a change this endpoint will never see, to a subject it cannot name, and
			     every change after it to that subject is relative to one it does not have. The
			     stage does not matter — parse, budget or protocol, the consequence is the same. ]]
			if channel and channel.class == "replicate" then
				desync(channel, sender)
			end

			--[[
				A refused query is answered rather than left hanging, in both directions.

				On the server the caller is told its request was thrown away; on the client a reply
				that would not decode resolves the parked thread as a failure instead of costing it
				the whole timeout. The rule is the same from either end: a call that cannot be
				answered gets an answer saying so.
			]]
			if not id or not channel or channel.class ~= "query" then
				return
			end

			if isServer then
				decline(channel, sender, id, Batch.REFUSED)
			else
				holdReply(channel, id, Batch.FAILED, nil, bytes)
			end
		end,
	}

	return {
		--[[
			Does: takes one arriving batch from start to finish. Reads all of it first
			      (`Batch.read`, with the `sink` above) into a pending list, then dispatches that
			      list to the game's handlers.
			Effects: the read phase points the one global decoder at `packed` (`Buffer.beginRead`),
			         so whatever was being read before is lost. `sender`, `filling` and `full` are
			         set for the read and put back to what they were before the dispatch, on both
			         the success and the failure path. `refreshCeiling` runs. The dispatch runs game
			         code, which may yield, so this may yield and another `receive` may run to
			         completion inside it.
			On error: none raised. A raise in the read phase is caught and reported at `parse` as
			          "the read phase raised", charged the whole buffer; what was already pending is
			          still dispatched and the rest of the batch is lost. A raise in the dispatch is
			          caught by `dispatch`. On a client with `baselines`, a batch the read abandoned
			          part-way — stopped by `Batch.read`, or raised out of — gives up every
			          replicated channel a change has arrived on (`abandon`), one ask each, because
			          the changes behind the stop are on channels nobody read.
			Requires: `packed` is a buffer and `instances` a table or nil — `Link` checks both,
			          because a client chooses them. `from` is the sending player on a server and
			          nil on a client. Not called from inside a read phase; from a handler, which
			          is the dispatch phase, it is safe. Every byte here is a peer's.
		]]
		receive = function(packed: buffer, instances: { unknown }?, from: any?)
			local list = claim()

			--[[ Both of these belong to the read phase only. Restored rather than cleared, so a
			     batch that arrived inside another batch's dispatch leaves the outer one as it
			     found it. ]]
			local outerSender = sender
			local outerFilling = filling
			local outerFull = full

			sender = from
			filling = list
			full = false
			batches += 1
			period += 1
			refreshCeiling()

			--[[ The same reason as `dispatch`: the read phase ~~calls no game code and~~ should not
			     be able to raise, and "should not" is what the sidecar was. Restoring the three
			     upvalues on both paths is what keeps a raise from costing every batch after it. ]]
			local ok, whole = pcall(read, packed, instances, sink)

			if not ok then
				report(nil, from, "parse", `the read phase raised: {tostring(whole)}`, buffer.len(packed))
			end

			--[[
				A batch abandoned part-way, on a client, costs every replicated channel it holds
				(phase-1 finding, measured with M6's audit fixes). The packets behind the stop were
				never read, so nobody knows which channels they were on — and the one whose packet
				stopped the batch is the only one `sink.refuse` gives up. A change for any other
				channel behind it was lost while the server went on believing it arrived, and the
				next patch for that subject folded into the value before it: measured, a listener
				left holding `{ n = 3, m = 1 }` where the server held `{ n = 3, m = 2 }`, with
				nothing reported and nothing asked. Inside the read phase, because `desync` is a
				read-phase act (`sender` is the batch's).

				Never on a server, which reads no changes. An honest server never sends a batch that
				stops; what does is a build that disagrees, whose packets are refused anyway, or a
				hostile one, and one ask per channel per such batch is what that costs.
			]]
			if not (ok and whole) and not isServer and baselines then
				local gaveUp, raised = pcall(abandon)

				if not gaveUp then
					report(nil, from, "parse", `the read phase raised: {tostring(raised)}`, 0)
				end
			end

			sender = outerSender
			filling = outerFilling
			full = outerFull

			dispatch(list)
		end,

		--[[
			Does: delivers to a newly attached handler what arrived before it. For a replicated
			      channel on a client: every subject the baseline store holds for the server, as
			      `handler(subject, value)`, in no particular order. For any other class: every
			      packet in the channel's queue, in arrival order. Returns at once when the channel
			      has no handler; for a replicated channel on a server or without `baselines`; and
			      when there is no queue.
			Effects: removes `queues[channel]`, every sender's lane with it; a channel whose handler
			         is detached later builds a new queue, with the `queueCapacity` limit as it
			         is then. A replicated channel's
			         baselines are read, not changed. Takes a pending list and dispatches it, so
			         game code runs and may yield. The kept-back subjects in `unseen` are not
			         delivered.
			On error: none raised; `dispatch` catches and reports.
			Requires: `channel.handler` is set before the call — `View` attaches it, then asks.
			          Outside the read phase.

			A handler has just been attached. Whatever arrived before it did is delivered now, in
			arrival order.
		]]
		drain = function(channel: any)
			if not channel.handler then
				return
			end

			--[[
				A replicated channel keeps nothing in a queue: every subject that arrived before the
				handler is in the baseline, and delivering the baseline is delivering the queue —
				one copy, not two. The closure is one allocation per `:listen`, not per packet. A
				handler attached, detached and attached again is handed everything a second time,
				which is the same thing `:listen` on any class does with its queue.
			]]
			if channel.class == "replicate" then
				local store = baselines

				if isServer or not store then
					return
				end

				local list = claim()

				store.each(nil, channel, function(subject: any, value: any)
					local count = list.count + 1

					list.count = count
					list.channels[count] = channel
					list.senders[count] = nil
					list.values[count] = value
					list.subjects[count] = subject
					list.sizes[count] = 0
					list.calls[count] = 0
					list.statuses[count] = -1
				end)

				dispatch(list)
				return
			end

			local queue = queues[channel]

			if not queue then
				return
			end

			local list = claim()

			--[[ Arrival order, across every sender: the one list all of them are threaded on. ]]
			local slot = queue.oldest

			while slot ~= 0 do
				local count = list.count + 1
				local owner = queue.owners[slot]

				list.count = count
				list.channels[count] = channel
				list.senders[count] = if owner == THE_SERVER then nil else owner
				list.values[count] = queue.values[slot]
				list.sizes[count] = 0
				--[[ Never a query: a request with no handler is refused rather than queued, so
				     nothing in a queue was ever waiting on an answer. ]]
				list.calls[count] = 0
				list.statuses[count] = -1

				slot = queue.newer[slot]
			end

			--[[ Dropped whole, before any handler runs: a channel that has its listener has no
			     use for a queue, and the record held six arrays the size of the most it ever
			     kept. One that loses its handler again builds another on its next packet. ]]
			queues[channel] = nil

			dispatch(list)
		end,

		--[[
			Does: the once-a-frame step, three things in order. Acts on every resync in `owed` whose
			      window has closed, marking that peer's baselines for the channel stale. For every
			      record in `unseen` that is due: drops it if it is owed nothing — no subject kept
			      back or lost, no change unread — otherwise
			      doubles its gap, up to `UNSEEN_WINDOWS` resync windows, and gives the channel up
			      (`desync`), which asks the server for it again. Then delivers every intent that
			      arrived since the last tick, one per player per channel.
			Effects: adds one to `ticks`, the clock every resync window is measured on. Writes
			         `owed`, `resyncs`, `unseen` and the baseline store as above; empties
			         `coalescedValue` and `coalescedBytes`. Takes a pending list and dispatches it,
			         so game code runs and may yield.
			On error: none raised by the dispatch. The two loops before it are not guarded: a raise
			          from the `desynced` callback leaves this function before any intent is
			          delivered.
			Requires: called once a frame and from one place — `Driver` calls it first in
			          `PostSimulation`, before `Query.tick` and the flush. Outside the read phase.

			Once a frame. Every intent that arrived since the last one is delivered, at most one
			per player per channel.
		]]
		tick = function()
			ticks += 1

			local previous = tickedAt

			period += 1
			tickedAt = period

			--[[ The resyncs that arrived inside a window, honoured now that one has passed. Walked
			     rather than scheduled: the table holds only peers who asked twice in half a second,
			     which in a healthy server is nobody and the loop is one `next` that finds nothing. ]]
			local store = baselines

			if store then
				for channel, senders in owed do
					for who in senders do
						local seen = resyncs[who]
						local honoured = seen and seen[channel]

						if not honoured or ticks - honoured >= resyncWindow() then
							senders[who] = nil

							if seen then
								seen[channel] = ticks
							end

							store.stale(who, channel)
						end
					end
				end
			end

			--[[
				The channels keeping a subject back, asked for again when their gap has passed.

				This is the only way an Instance that arrived *after* its mention is ever noticed:
				the server believes this endpoint has the value and will not write it again unasked.
				So the ask is the old one, the whole channel, and what changed is how often — the gap
				doubles to `UNSEEN_WINDOWS` windows, where giving the channel up on every refusal
				asked once a window for ever.

				A record whose gap passes with nothing kept back is dropped without asking: the last
				resend put everything right. One `next` on an empty table for every endpoint that is
				not in this state, which is every server and nearly every client.

				The same ask, on the same gap, is what a lost subject and an unread change wait for
				(`PLAN-M6` D-18): each is put right by the sender writing the subject whole, and
				nothing but an ask makes it. One schedule for all three, so a channel owed two kinds
				of thing is still asked for once.

				**And it gives nothing up** (M6 audit REPL-5). It used to be `desync`: every baseline
				on the channel dropped to ask, so every patch for a healthy subject still on its way —
				a round trip's worth under latency, more when the server deferred the ask — was
				refused for want of one, and the listener fell behind on subjects nothing was wrong
				with until the answer landed (20 frames in 600 at three frames of latency, 28 with a
				client ticking four times a server frame). Nothing needs dropping. Since D-14 the
				answer is every subject written whole, which a reader takes over whatever it holds,
				and until it lands the patches in flight were written against exactly what this
				endpoint holds — for a kept-back subject, the value kept back. What is cleared is what
				the answer settles and nothing else would: the lost subjects and the unread flag. A
				lost subject the answer does not put right is refused again and comes back.
			]]
			for channel, held in unseen do
				if ticks >= held.due then
					if held.count == 0 and held.losses == 0 and not held.unread then
						--[[
							Owed nothing now. A gap with something owed during it is waited again at
							the same width; a gap owed nothing throughout gives back half of what was
							earned; and the record goes only once that is one window again.

							Dropped at once, a due tick that fell on the one frame an alternating
							value named something this client could see started the next miss at one
							window, and the gap never grew: 171 asks in 640 windows at `resyncTicks =
							8`, where the same value held still costs 15 (M6 audit TRANSPORT-7).
							Halving on any quiet tick still kept it between two widths, because that
							tick lands on the visible frame every time the period divides the gap.
						]]
						local window = resyncWindow()

						if held.busy then
							held.busy = false
							held.due = ticks + held.wait
						elseif held.wait > window then
							held.wait = math.max(held.wait // 2, window)
							held.due = ticks + held.wait
						else
							unseen[channel] = nil
						end
					else
						held.wait = math.min(held.wait * 2, resyncWindow() * UNSEEN_WINDOWS)
						held.due = ticks + held.wait

						table.clear(held.lost)
						held.losses = 0
						held.unread = false
						held.busy = false

						--[[ Skipped when a give-up since the last tick already asked: one answer is
						     enough for both. ]]
						if (asked[channel] or 0) <= previous then
							ask(channel)
						end
					end
				end
			end

			local list = claim()

			--[[ Walked by the sizes, which is where "a value is waiting" is kept: a waiting nil has
			     an entry there and none among the values. ]]
			for channel, sizes in coalescedBytes do
				local byPlayer = coalescedValue[channel]

				for who, bytes in sizes do
					sizes[who] = nil

					local count = list.count + 1
					list.count = count
					list.channels[count] = channel
					list.senders[count] = who
					list.values[count] = byPlayer[who]
					list.sizes[count] = bytes
					--[[ Intents only, and an intent is not a query. ]]
					list.calls[count] = 0
					list.statuses[count] = -1

					byPlayer[who] = nil
				end
			end

			dispatch(list)
		end,

		--[[
			Does: drops what this endpoint holds for a player who left.
			Effects: removes `resyncs[who]`, their entries in `owed`, their waiting intents in
			         `coalescedValue` and `coalescedBytes`, and every packet of theirs still in a
			         queue, with their lane — the rest of each queue keeps its order, and a queue
			         that lost any reports the count at `queue`. Every entry of theirs that a
			         walk parked on a yielding handler has not reached yet is cleared, so the walk
			         skips it, and reported at `queue`. Then `Context.forget(who)`.
			         Not touched: ~~a pending list a dispatch is still walking,~~ the `unseen` records,
			         and the baselines, budget and call slots, which `Driver` forgets one by one.
			On error: none
			Requires: `who` is not nil. Called on the server, from `PlayerRemoving`.

			A player who left. Their pending intent is input nobody is waiting for, and their
			context record would otherwise outlive them.
		]]
		forget = function(who: any)
			--[[ A departed peer's resync bookkeeping, which would otherwise hold their record for
			     the life of the server — the same leak `PLAN-M3` D-6 is about, one table over. ]]
			resyncs[who] = nil

			for _, senders in owed do
				senders[who] = nil
			end

			for _, byPlayer in coalescedValue do
				byPlayer[who] = nil
			end

			for _, bytes in coalescedBytes do
				bytes[who] = nil
			end

			--[[
				And whatever they left in a queue, which an external review found still there (M3
				phase 9).

				A queue holds packets for a channel nobody is listening to yet. Attaching the
				`:listen` afterwards used to dispatch them all, including the ones sent by a player
				who has since left — so a command ran for somebody who is gone, with
				`ctx.character == nil`, and `Context.acquire` built a fresh record for the departed
				`Player` to run it against, which nothing would ever forget again.

				~~Compacted in place rather than rebuilt: the ring is walked in arrival order and the
				survivors are written back from `read`.~~ Their packets are a list of their own
				since the M6 audit (`Queue`), so each is unlinked where it sits and nobody else's
				moves: the order the queue exists to preserve is the arrival list, which an unlink
				closes up.
			]]
			for channel, queue in queues do
				local lane = queue.lanes[who]

				if not lane then
					continue
				end

				local dropped = lane.count
				local slot = lane.head

				while slot ~= 0 do
					--[[ Read first: `unlink` threads the slot onto the free list through `after`. ]]
					local following = queue.after[slot]

					unlink(queue, slot)
					slot = following
				end

				queue.lanes[who] = nil

				if dropped > 0 then
					queue.senders -= 1
					report(channel, who, "queue", `dropped {dropped} queued packets; the sender left`, 0)
				end
			end

			--[[
				And whatever of theirs a parked walk has not reached yet (M6 audit DOC-10).

				A handler that yields parks the walk it was called from, and the packets behind it in
				that batch wait there — the queue's case one stage later. When the player left in the
				gap, the walk resumed and ran the rest of their handlers for somebody who was gone, and
				`Context.acquire` rebuilt the record the line below drops, which nothing forgot again:
				measured, `Context.generation` back at 2 after the walk. Each entry is reported where
				it is dropped, once: a handler yielding is the game's choice, but who leaves when is
				not, and nothing on this path is silent.
			]]
			for _, list in walks do
				local channels = list.channels
				local senders = list.senders

				for index = 1, list.walking do
					local channel = channels[index]

					if channel ~= nil and senders[index] == who then
						report(channel, who, "queue", LEFT_DURING_DISPATCH, list.sizes[index])

						channels[index] = nil
						senders[index] = nil
						list.values[index] = nil
						list.subjects[index] = nil
					end
				end
			end

			Context.forget(who)
		end,

		pooled = function(): number
			return #free
		end,
	}
end

return Inbound
