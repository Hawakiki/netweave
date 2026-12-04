--!strict
--!optimize 2

--[=[
	@class Observer

	Where rejections go. Nothing in netweave is thrown at the game: a packet that fails to parse,
	exceeds its budget or fails authorization is delivered here as a value.

	```lua
	nw.observe(function(rejection)
		Analytics:report(rejection.channel, rejection.stage, rejection.reason)
	end)
	```

	This is also what makes rejection rates *measurable*. `RESEARCH §3-G6` records that no surveyed
	library reports them, and `§3.7-K` records what that costs: Warp blackholes a player whose
	packet fails and nothing anywhere says so.
]=]

--[[
	Guarantee G4 lives here. Wire data must never reach `error()`, so every receive-path failure
	has to have somewhere to go that is not the call stack — otherwise one hostile packet aborts
	the batch, which is the failure Blink and Zap both have (`RESEARCH §3.8-R`).
]]

local Config = require("./Config")

local Observer = {}

--[=[
	@type Stage "parse" | "budget" | "authorize" | "handler" | "queue" | "send" | "protocol" | "query" | "direction" | "replicate"
	@within Observer

	How far a packet got before it was refused.

	| Stage | Meaning |
	|---|---|
	| `parse` | the bytes did not decode against the channel's schema |
	| `budget` | the sender is over the channel's declared `rate` |
	| `authorize` | the payload decoded and was in budget, and a policy said no |
	| `handler` | the packet was delivered and the game's own handler threw — or an observer yielded, which has no packet |
	| `queue` | nothing is listening on that channel yet, and the backlog is full — or it is a query, which keeps none |
	| `send` | netweave refused to put a packet on the wire |
	| `protocol` | the peer is on a different set of channel definitions |
	| `query` | a `nw.query` call came back without an answer — or, on a server, its call accounting refused one |

	The first three are worth separating because they mean different things about the sender.
	`parse` is a stale client or an attacker; `budget` is a flood; `authorize` is a player asking
	for something they are not entitled to.

	`handler` and `queue` are about this game rather than the sender: one says a handler threw, the
	other that no handler is attached and the backlog has started dropping. Both are the kind of
	thing that is otherwise noticed as "some packets do not seem to arrive".

	A query is the one class with no backlog. Its caller is waiting on a deadline, so a request that
	arrives before `:handle` is attached is declined at once rather than kept, and each one is
	reported at `queue` on the server with the player who asked. That is where a missing handler has
	to show: the caller's own report (below) is on a client, which cannot attach one.

	`send` points the other way entirely — netweave refusing *this* game's own outgoing packet. The
	only case in M2 is an unreliable packet over Roblox's size limit, which Roblox enforces by
	dropping silently, so without a signal here it is invisible from both ends (`RESEARCH §3.7-F`).

	`protocol` is the odd one: it fires once when a peer joins on a hash that does not match, not per
	packet. No surveyed library checks this at all, so the failure it replaces is a stale client that
	connects successfully and is then refused on every packet forever, with nothing saying why.

	`query` is the caller's side of a request that produced no answer — a timeout, or a refusal the
	server sent back as a code. The refusal itself was already reported on the server at whichever
	stage made it, so this is not a duplicate: it is the same event seen from the end that was
	waiting, which is the end that has to decide what to do about it.

	| The caller's reason | Where the server reported it |
	|---|---|
	| `the server refused it` | `parse`, `budget`, `protocol` or `authorize`, whichever said no — or `query`, for a call id that is already in flight |
	| `the handler failed` | `handler` |
	| `no handler is attached on the server` | `queue` |
	| `the server is already holding this player's call limit` | `query`, with the player set |

	So `query` is reported on a server as well, for the two refusals the call accounting makes
	itself; `player` tells the two ends apart. A timeout has no row because nothing refused it.

	`direction` is guarantee G6 arriving on the wire. The declaration makes a direction violation an
	analysis error in the game's own code, which is where it belongs and where it stops nothing a
	*peer* does — a client can put any id in a packet it writes. Until M3 phase 9 the server decoded
	and queued those, and could not budget them either, because the classes they name declare no
	rate.
]=]
--[[ Defined in `Config` and re-exported here, where a game reads it: the modules that produce a
     stage sit below the observer, and `Config` is the leaf both halves can reach (finding 48). ]]
export type Stage = Config.Stage

--[=[
	@interface Rejection
	@within Observer
	.channel string -- the qualified name, `"combat.fireWeapon"`
	.player Player? -- nil for a rejection on the client, or before the sender is known
	.stage Stage
	.reason string
	.bytes number -- the refused packet's size on the wire, id and frame included — not its payload alone — for attributing bandwidth to traffic that was thrown away

	`bytes` counts the **packet**: from its channel id to the end of its payload, which is 1 to 6
	bytes more than the payload the schema wrote, and up to 9 on a query (`docs/WIRE-FORMAT.md` §2,
	"What a packet adds to its payload"). All of it crossed the wire, so all of it is counted. Three
	cases are not one packet: a refusal that ends the batch reports everything from that packet to
	the batch's end, because that is what was discarded; a `send` refusal of an oversized unreliable
	packet or a failed batch reports the whole buffer, version byte included; and a refusal that is
	not about bytes — a query's timeout, an audience that returned a non-player — reports 0.

	:::caution
	The record is **reused**. Read what you need inside the observer; do not retain it. Under a
	flood the rejection path is the hot path, and allocating one table per refused packet would
	hand an attacker a way to make refusing cost more than accepting.

	That is also why an observer has to copy before it waits on anything: once it has yielded, the
	record is the next rejection's, and then the one after that.
	:::
]=]
export type Rejection = {
	channel: string,
	player: Player?,
	stage: Stage,
	reason: string,
	bytes: number,
}

export type Observer = (rejection: Rejection) -> ()

local observers: { Observer } = {}
local count = 0

--[[
	Removal is a tombstone, because `emit` may be walking the list when it happens.

	An observer that stops observing from inside its own call is ordinary code — "warn once, then
	detach" — and `table.remove` used to shift the observer behind it into the index the loop had
	already passed, so that one was skipped and the last index read `nil`. `xpcall(nil, ...)` does
	not raise, so the miss was silent (M3 phase 9).

	The slot is overwritten with `NOOP` instead and the list is compacted the next time nothing is
	iterating it, which is a bounded amount of work with no allocation and no ordering to get wrong.
]]
local function NOOP() end

local emitting = 0
local tombstones = false

--[[
	Does: removes the `NOOP` tombstones from the observer list, keeping the others in registration
	      order. Does nothing when there are none, or while `emit` is walking the list.
	Effects: rewrites the module-level `observers` list in place, lowers `count` and clears the
	         `tombstones` flag.
	On error: none.
	Requires: none. It checks the module-level `emitting` depth itself.
]]
local function compact()
	if not tombstones or emitting > 0 then
		return
	end

	local kept = 0

	for index = 1, count do
		local observer = observers[index]

		if observer ~= NOOP then
			kept += 1
			observers[kept] = observer
		end
	end

	for index = kept + 1, count do
		observers[index] = nil
	end

	count = kept
	tombstones = false
end

--[[ One record, refilled per rejection. See the caution on `Rejection`. ]]
local record: Rejection = {
	channel = "",
	player = nil,
	stage = "parse",
	reason = "",
	bytes = 0,
}

--[[ What the last observer to raise raised, left by `report` for `run` to read: `xpcall`'s own
     second result cannot be named under the analyzer, because an observer returns nothing. ]]
local raisedMessage: any = nil

--[[
	An observer is game code and can therefore throw. If it did so straight into the receive loop
	it would abort the batch — the exact failure G4 exists to prevent, reintroduced by the
	mechanism meant to report it. `xpcall` with a shared handler allocates no closure per call.
]]
local function report(message: any): any
	raisedMessage = message
	return message
end

--[[
	And when one does raise, that is said once, per observer (M6 audit DOC-12, M6-41).

	The `xpcall` above kept the batch safe and dropped the error on the floor, so a game whose
	monitoring failed on every refusal heard nothing — no line, no report, no count. Said the way a
	yield is (D-16): a report of its own at stage `handler`, channel "?", after the walk. Unlike a
	yield, a raise does not detach the observer — it hurt nothing but itself — so it is called again,
	and only its first raise is reported: the next refusal's raise is the same bug, at a rate a peer
	chooses. Keyed weakly by the function, so an observer that is removed is not kept alive by
	having raised once.
]]
local raisedBefore: { [Observer]: boolean } = setmetatable({}, { __mode = "k" }) :: any

--[[ The message of an observer's first raise, handed from the runner to `deliver`, which takes it
     after each resume. At most one is ever waiting: a runner runs one observer per resume. ]]
local pendingRaise: string? = nil

--[[ The front of that report's reason, constant, naming the fix; the raise's own message follows. ]]
local OBSERVER_RAISED = "an nw.observe callback raised, and it is still attached; this is said once "
	.. "for each callback. netweave caught it, so the batch and the other callbacks were not "
	.. "affected, but the callback did not finish its work for this or any rejection where it raises "
	.. "again. Fix the callback, or guard the part that can fail with pcall. It raised: "

--[[
	An observer is game code and can therefore **yield**, and that was the worse half (`PLAN-M6`
	D-16; M6 audit TRANSPORT-1, CODEC-1).

	A refusal is reported from inside the read phase, and the decoder's cursor is module state. An
	observer called on the reader's own thread, and yielding there — a datastore write, an HTTP post,
	`task.wait` — parked the remote callback half-way through a batch. The next batch took the
	cursor, and the first resumed into the second's bytes under its own sender: one player's packet
	dispatched as another player's command, through the wrong player's policy.

	So no observer runs on the thread that reports. Each is called on a runner, a coroutine that
	takes one observer per resume and parks again when it returns. An observer that yields parks the
	runner instead of the caller: `emit` gets control back at once, gives that runner up, detaches the
	observer and reports it. The runner finishes whenever whatever it waited for resumes it, and then
	ends rather than parking.

	**One runner per depth of `emit`, each made once and reused.** Depth is 1 unless an observer
	itself provokes a report, and a report made from inside an observer cannot use the runner that
	observer is running on. Nothing is allocated while nothing yields: a resume and a yield pass
	their values on the stack. A new thread is made only for a depth reached for the first time, or
	to replace a runner lost to a yield — once per observer that yields, since it is not called again.

	Weighed and lost (`PLAN-M6` D-16): holding the reports until the read phase ends, which is a
	record per refusal at a rate a peer chooses; and a `task.spawn` per report, which is the same
	cost and hands the order of reports to the scheduler.
]]
local runners: { thread } = {}

--[[ What a runner hands back when it parks. A frozen table of this module's own, so nothing an
     observer yields — a value, or nothing at all — can be taken for it. ]]
local PARKED = table.freeze({})

--[[ One string for every report of its kind (`CLAUDE.md` §9, "count it"), and it names the fix. ]]
local OBSERVER_YIELDED = "an nw.observe callback yielded, so it was detached and will not be called "
	.. "again. A refusal is reported while a batch is still being read, and a callback that waits "
	.. "there would hold the read open while the next player's batch arrives. Do not yield in the "
	.. "callback: copy the fields you need out of the rejection and start the waiting work on a "
	.. "thread of its own — task.spawn(save, rejection.channel, rejection.reason)"

--[[
	Does: the body of a runner thread. Calls `observer` with the shared record, under `xpcall`,
	      then parks until it is resumed with the next observer, for as long as it is still the
	      runner of its depth.
	Effects: game code runs (the observer). Parking is `coroutine.yield(PARKED)`, which is how
	         `deliver` tells an observer that returned from one that yielded. When the observer
	         did yield, `deliver` has taken this thread out of `runners` by the time it is resumed,
	         and the function then returns instead of parking: a thread nothing will resume again
	         ends, rather than waiting for ever.
	On error: none. An observer that raises is caught; the first time a given observer does, its
	          message is left in `pendingRaise` for `deliver` to report, and later raises are
	          discarded.
	Requires: started by `deliver` with `coroutine.resume(thread, observer, depth)`, and stored at
	          `runners[depth]` before that first resume.
]]
local function run(observer: Observer, depth: number)
	local me = coroutine.running()

	while true do
		local ok = xpcall(observer, report, record)

		if not ok and not raisedBefore[observer] then
			raisedBefore[observer] = true
			pendingRaise = tostring(raisedMessage)
		end

		raisedMessage = nil

		if runners[depth] ~= me then
			return
		end

		observer = coroutine.yield(PARKED)
	end
end

--[[
	The default sink, and the reason `nw.observe` is no longer the only way to find out.

	M2 shipped every one of these stages and then returned early when nothing was observing, so a
	game that attached no observer got silent drops at all six. That is precisely what
	`RESEARCH §3.7-K` faults Warp for — a player blackholed with nothing anywhere saying so — and
	building the signal and not raising it reproduces the fault with extra steps.

	It goes quiet on its own. One channel and stage prints `repeatsPerDiagnostic` times and then
	says it is done, because the failure mode of a default-on log is that a refusal storm becomes
	the outage. `"error"` is the opt-in to every occurrence, and even there nothing raises: these
	are rejections carrying wire data, and G4 has no exceptions.
]]
local seen: { [string]: number } = {}

--[[ Injected for the same reason `Budget` injects its clock: `warn` writes somewhere a test cannot
     read, so a sink that is only ever eyeballed is a sink nobody has asserted. Defaults to `warn`
     and is private. ]]
local sink: (string) -> () = warn

--[[
	Counters, kept because the sink deliberately goes quiet.

	A default sink that reported every refusal would become the outage under a flood, so it prints
	three times per channel and stage and then stops. That is right for a console and useless for a
	question like "is this channel refusing more than it did an hour ago" — which is the question
	that distinguishes a bug from an attack, and the one `RESEARCH §3-G6` says nobody can answer.

	Two integers per channel and stage. The table for a channel is allocated on its first refusal
	and refilled after that, so a sustained flood allocates nothing: under load the rejection path
	is the hot path, and making refusal cost more than acceptance is how a limiter becomes an
	amplifier.
]]
type Counter = { count: number, bytes: number }

local tallies: { [string]: { [string]: Counter } } = {}
local total = 0
local since = os.clock()

--[[ One integer per channel that has ever been paced, incremented in place: a client that sends an
     intent every frame against its rate pays a table read here, not an allocation. ]]
local paced: { [string]: number } = {}

--[=[
	@within Observer
	@function pace
	@param channel string -- the qualified name of the intent channel
	@private

	Counts an intent send the client held to its declared rate. Called by the transport's pacer;
	read back through [Observer.diagnostics] as `paced`.
]=]
function Observer.pace(channel: string)
	paced[channel] = (paced[channel] or 0) + 1
end

--[[
	Does: counts one refusal and its bytes against a channel and stage, for `Observer.diagnostics`.
	Effects: writes the module-level `tallies` and adds one to `total`. Allocates a table the first
	         time a channel is seen and another the first time a stage is seen on it, and nothing
	         after that.
	On error: none.
	Requires: none.
]]
local function tally(channel: string, stage: Stage, bytes: number)
	local byStage = tallies[channel]

	if not byStage then
		byStage = {}
		tallies[channel] = byStage
	end

	local entry = byStage[stage]

	if not entry then
		byStage[stage] = { count = 1, bytes = bytes }
		total += 1
		return
	end

	entry.count += 1
	entry.bytes += bytes
	total += 1
end

--[[
	Does: writes one refusal to the console sink, unless the stage's severity is "off" or this
	      channel and stage have already printed `repeatsPerDiagnostic` times. The last line allowed
	      says that the rest are suppressed; at "error" the line carries a traceback.
	Effects: adds one to the module-level `seen` count for this channel and stage, and calls the
	         module-level `sink` (`warn` unless a test replaced it). Builds the suppression key on
	         every call that is not "off", and the line only when it prints. Reads two values from
	         `Config` on every call — the stage's severity and the `repeatsPerDiagnostic` limit — so
	         `nw.configure` takes effect on the next refusal.
	On error: never raises on its own, at any severity: "error" changes the output and nothing else.
	          A replaced `sink` that raises is not caught.
	Requires: `stage` is a rule name in `Config`; an unknown one reads as "off" and prints nothing.
	          `parked`, when given, is a suspended thread: at "error" the traceback is that
	          thread's, not the caller's.
]]
local function announce(channel: string, stage: Stage, reason: string, player: Player?, parked: thread?)
	local level = Config.severityOf(stage)

	if level == "off" then
		return
	end

	--[[
		Counted **before** the severity is looked at, and that ordering is the whole point.

		`error` used to print and return above this, because two stages declare that default and
		both argued the same way: nobody sends on a channel they receive on by accident, and a
		protocol mismatch means that client cannot play at all, so the fiftieth is worth as much as
		the first. The argument holds for the diagnostic and not for the cost. Both are **wire**
		stages, which is to say stages whose rate a peer chooses — and an `error` carries a
		`debug.traceback`, so a client sending anything at all on a `state` id bought a stack walk
		and a console line per packet. Found by running the Studio suite, where 2,000 refusals from
		one test filled the output window (M3 phase 9).

		Every level counts and every level suppresses now. What `error` keeps is the traceback and
		the louder sink; what it loses is the ability to be asked for fifty thousand of them. The
		"fourth player is as stuck as the first" case the `protocol` comment worried about is
		answered by `nw.observe`, which receives every one, and by `nw.diagnostics()`, which counts
		them — both of which the suppression line says out loud.

		**A limit, recorded rather than closed** (M6 audit TRANSPORT-3). The key has no player in
		it, so a refusal that names no channel — `"?"` — shares one allowance across every peer,
		and at `protocol` that allowance is the console line naming a deploy skew. Three stale
		players spend it with no attacker, which is the trade above. One client alone can spend
		two of the three: its wrong hello and the digest that names the namespace, each once per
		peer for as long as it is connected (`Protocol`, `judged`). It could spend all three with a
		`RESYNC` until the transport moved a refused peer's ask onto the channel it names. Keying
		by player would close the rest at a `seen` entry per player that nothing clears, and
		`nw.observe` and `nw.diagnostics()` already hear every one.
	]]
	local key = `{channel}\0{stage}`
	local times = (seen[key] or 0) + 1
	local ceiling = Config.limitOf("repeatsPerDiagnostic")

	if times > ceiling then
		return
	end

	seen[key] = times

	local who = if player then ` from {player.Name}` else ""
	local suffix = if times == ceiling
		then ` (further "{stage}" reports for {channel} are suppressed; nw.observe still receives them)`
		else ""

	if level == "error" then
		--[[ For an observer that yielded, the stack worth printing is the one parked on the yield:
		     it names the callback and the line it waited on, where the caller's is netweave's own
		     receive path and names neither. Otherwise from `emit` up, as it always was: level 3
		     now that `deliver` sits between `emit` and here. ]]
		local trace = if parked then debug.traceback(parked, "", 0) else debug.traceback("", 3)

		sink(`[netweave] {channel} refused at {stage}{who}: {reason}{suffix}\n{trace}`)
		return
	end

	sink(`[netweave] {channel} refused at {stage}{who}: {reason}{suffix}`)
end

--[[
	Does: one report, start to finish. Counts it, hands the shared record to every observer in
	      registration order — each on the runner of this depth, never on the calling thread —
	      then writes the console line. An observer that yields is detached, and once every other
	      observer has been called, reported in turn: channel "?", stage `handler`, zero bytes,
	      the one constant reason. An observer that raises for the first time is reported the same
	      way after those, its message behind a constant front; it stays attached.
	Effects: `tally` and `announce`, as they say. Fills the record, and when the report was made
	         from inside an observer puts back what the record held, so that observer and the ones
	         behind it go on reading their own rejection. Raises `emitting` for the walk, so a
	         removal made meanwhile is a tombstone. Game code runs (the observers). On a yield: the
	         runner is taken out of `runners`, the observer's slot becomes a tombstone, and one
	         table is allocated to remember the parked thread until it is reported. On an
	         observer's first raise: it is marked in `raisedBefore`, and one table and one string
	         are allocated to carry the report.
	On error: none, and it does not yield. An observer that raises is caught on the runner, and
	          reported on its first raise only; a runner
	          that could not be resumed, or ended, is dropped and replaced on the next call.
	Requires: none. Reached for every packet a hostile peer has refused, from inside the read phase,
	          which is why it may not yield and why it allocates nothing unless an observer yields.
	          `parked` is nil except for the report of a yield, where it is the thread that yielded.
]]
local function deliver(
	channel: string,
	player: Player?,
	stage: Stage,
	reason: string,
	bytes: number,
	parked: thread?
)
	--[[
		What the record holds now, for putting back.

		An observer that does something netweave refuses — a send over a limit, a publish to
		somebody who is not a player — reports from inside its own call, and there is one record.
		The inner report refilled it and nothing put the outer one back, so the observers behind
		were handed the inner rejection twice and the outer one never (M4 report finding 13; M6
		audit TRANSPORT-9, API-11). Five locals rather than a second record: a report nested in a
		report nested in a report is a stack, and this one is the VM's.
	]]
	local outerChannel, outerPlayer, outerStage, outerReason, outerBytes =
		record.channel, record.player, record.stage, record.reason, record.bytes

	tally(channel, stage, bytes)

	compact()

	record.channel = channel
	record.player = player
	record.stage = stage
	record.reason = reason
	record.bytes = bytes

	emitting += 1

	--[[ This call's depth: 1, or one more than the report whose observer provoked this one. Read
	     once, because it is also the index of the runner this walk uses throughout. ]]
	local depth = emitting
	local lost: { thread }? = nil
	local raises: { string }? = nil

	for index = 1, count do
		local observer = observers[index]

		if observer ~= NOOP then
			local runner = runners[depth]

			if not runner then
				runner = coroutine.create(run)
				runners[depth] = runner
			end

			--[[ The depth rides along on every resume and is read on the first: it is the second
			     parameter of `run`, and a parked runner takes the observer and drops the rest. ]]
			local resumed, signal = coroutine.resume(runner, observer, depth)

			--[[ Taken at once, before the next observer can run and leave one of its own. Allocates
			     only on an observer's first raise. ]]
			local raised = pendingRaise

			if raised ~= nil then
				pendingRaise = nil

				local messages = raises or {}

				raises = messages
				table.insert(messages, OBSERVER_RAISED .. raised)
			end

			if signal ~= PARKED then
				--[[ Not parked, so not reusable — whether it yielded, ended, or could not be
				     resumed at all, which is what a report nested past the VM's limit comes back
				     as. Given up before anything else, so the walk's next observer gets a runner
				     that is not somebody's suspended call. ]]
				if runners[depth] == runner then
					runners[depth] = nil
				end

				if resumed and coroutine.status(runner) == "suspended" then
					--[[ It yielded. Detached here rather than left to be called again: the next
					     refusal would park another runner on the same wait, one per report, at a
					     rate a peer chooses. A tombstone, for the reason every removal is. ]]
					if observers[index] == observer then
						observers[index] = NOOP
						tombstones = true
					end

					local threads = lost or {}

					lost = threads
					table.insert(threads, runner)
				end
			end
		end
	end

	emitting -= 1

	announce(channel, stage, reason, player, parked)

	--[[ After the walk and not inside it. Inside, it would be a report made one level down, which
	     wants a runner of its own, and the observers behind the one that yielded would hear of the
	     yield before the refusal that was being reported when it happened. From here the yield is a
	     refusal like any other — counted, shown to the observers that are left, printed — so it is
	     not silent and takes no path of its own. An observer that yields on *this* report is
	     detached and reported the same way, which ends because each can do it once. ]]
	if lost then
		for _, thread in lost do
			deliver("?", nil, "handler", OBSERVER_YIELDED, 0, thread)
		end
	end

	--[[ The same, for a first raise. It ends for the same reason: an observer that raises again on
	     this report has raised before, and is not reported twice. ]]
	if raises then
		for _, raised in raises do
			deliver("?", nil, "handler", raised, 0, nil)
		end
	end

	--[[ Still inside somebody's walk, so this was a report from an observer: it gets its record
	     back. Last, after the yield reports above, which are reports made from here too. ]]
	if emitting > 0 then
		record.channel = outerChannel
		record.player = outerPlayer
		record.stage = outerStage
		record.reason = outerReason
		record.bytes = outerBytes
	end
end

--[=[
	@within Observer
	@function observe
	@param observer (rejection: Rejection) -> ()
	@return () -> () -- call to stop observing

	Registers a rejection observer. Several may be registered; each is called in registration
	order, and one that throws does not stop the others or the batch.

	An observer that throws stays attached, and its **first** throw is reported once as a rejection
	of its own — channel `"?"`, stage `handler`, zero bytes, a reason that ends with the error — so a
	game's monitoring failing on every refusal is not silent. Later throws by the same function are
	not reported again.

	```lua
	local stop = nw.observe(function(rejection)
		if rejection.stage == "authorize" then
			warn(`{rejection.player} was refused {rejection.channel}: {rejection.reason}`)
		end
	end)
	```

	:::caution An observer must not yield
	No `task.wait`, no datastore or HTTP call, no `:invoke`, nothing that waits. A refusal is
	reported while its batch is still being read, so the observer is called on a thread of
	netweave's own rather than on the one doing the reading, and one that yields is **detached**:
	it is never called again. The other observers still receive that rejection, and the detachment
	is itself reported once — channel `"?"`, stage `handler`, zero bytes — with the line it yielded
	on in the console at severity `"error"`. The work it was waiting for still finishes; the
	`rejection` it holds by then describes some later refusal.

	To record a refusal somewhere slow, copy the fields and start the work on its own thread:

	```lua
	nw.observe(function(rejection)
		task.spawn(save, rejection.channel, rejection.stage, rejection.reason)
	end)
	```
	:::

	:::note
	Because it runs on that thread, `debug.traceback()` inside an observer shows the observer and
	nothing above it. The console line netweave prints for the same rejection is where the caller's
	stack is, at severity `"error"`.
	:::
]=]
function Observer.observe(observer: Observer): () -> ()
	count += 1
	observers[count] = observer

	local removed = false

	return function()
		if removed then
			return
		end

		removed = true

		for index = 1, count do
			if observers[index] == observer then
				observers[index] = NOOP
				tombstones = true
				break
			end
		end

		compact()
	end
end

--[=[
	@within Observer
	@function emit
	@param channel string
	@param player Player?
	@param stage Stage
	@param reason string
	@param bytes number
	@private

	Fills the shared record and hands it to every observer. Called by the transport, not by games.

	:::caution
	It never raises on wire data, **and it never yields**, whatever an observer does: the transport
	calls it in the middle of reading a batch. It is not free of effects: it overwrites the one
	shared [Observer.Rejection] record, counts the refusal for [Observer.diagnostics], runs every
	observer — game code, each on a thread that is not the caller's — and then writes to the console
	sink, subject to the stage's severity and the `repeatsPerDiagnostic` limit, both read from
	`Config` on each call. An observer that raises is caught; its first raise is reported as a
	rejection of its own — channel `"?"`, stage `handler`, zero bytes — and later ones are not. An
	observer that yields is detached, and that is reported as a rejection of its own:
	channel `"?"`, stage `handler`, zero bytes.
	:::
]=]
function Observer.emit(channel: string, player: Player?, stage: Stage, reason: string, bytes: number)
	deliver(channel, player, stage, reason, bytes, nil)
end

--[=[
	@interface Tally
	@within Observer
	.count number -- refusals at this channel and stage
	.bytes number -- their [Rejection] `bytes`, added up: whole packets, id and frame included, not payloads. Three refused one-byte payloads on a one-byte id are 6

	Bytes are counted whether or not the packet was ever decoded, because a refused packet still
	crossed the wire and a figure that only counted what was accepted would understate exactly the
	traffic worth looking at.
]=]
export type Tally = { read count: number, read bytes: number }

--[=[
	@interface Diagnostics
	@within Observer
	.since number -- `os.clock` when counting last started
	.total number -- refusals at every channel and stage
	.channels { [string]: { [string]: Tally } } -- qualified name, then stage

	What [Observer.diagnostics] returns. Frozen at every level.
]=]
export type Diagnostics = {
	read since: number,
	read total: number,
	read channels: { read [string]: { read [string]: Tally } },
	--[[ Intent sends the client held back to the declared rate, per channel. Not refusals — a held
	     value is superseded, never lost — so they are beside the counters rather than in them
	     (`PLAN-M5` D-6). ]]
	read paced: { read [string]: number },
}

--[=[
	@within Observer
	@function diagnostics
	@return Diagnostics

	Every refusal since the counters were last reset, by channel and stage.

	```lua
	local seen = nw.diagnostics()

	for channel, stages in seen.channels do
		for stage, tally in stages do
			print(channel, stage, tally.count, tally.bytes)
		end
	end
	```

	The console sink goes quiet after a few reports so a flood does not become the outage, which
	makes this the only way to answer "is this channel refusing more than it was" — the question
	that separates a bug from an attack. `RESEARCH §3-G6` records that no surveyed library can
	answer it.

	:::note Built on read, not on the rejection path
	The snapshot is assembled here rather than kept assembled, so counting a refusal stays two
	increments. Call it on a timer or when a diagnostic screen opens, not per packet.
	:::

	:::caution
	Frozen at every level, so it cannot be mutated back into the live counters — a diagnostic
	screen must not become a way to reset them by accident. [Observer.reset] is how they are
	cleared, and it drops observers too.
	:::
]=]
function Observer.diagnostics(): Diagnostics
	local channels: { [string]: { [string]: Tally } } = {}

	for channel, byStage in tallies do
		local copied: { [string]: Tally } = {}

		for stage, entry in byStage do
			copied[stage] = table.freeze({ count = entry.count, bytes = entry.bytes })
		end

		channels[channel] = table.freeze(copied)
	end

	local taken = {
		since = since,
		total = total,
		channels = table.freeze(channels),
		paced = table.freeze(table.clone(paced)),
	}

	table.freeze(taken)

	--[[ Frozen, so the value is read-only where the constructor is not; the cast says that and
	     nothing more. ]]
	return taken :: any
end

--[=[
	@within Observer
	@function setSink
	@param replacement ((line: string) -> ())?
	@private

	Replaces where the default sink writes. `nil` puts `warn` back, and so does [Observer.reset].
	Exists so the severities and the repeat suppression can be asserted rather than eyeballed.
]=]
function Observer.setSink(replacement: ((string) -> ())?)
	sink = replacement or warn
end

--[=[
	@within Observer
	@function reset
	@private

	Drops every observer. Exists for tests; a game has no reason to call it.

	:::caution
	It clears more than the observers: the refusal counters and their `since`, the paced counts, the
	repeat suppression (so every channel and stage prints again), a sink set with
	[Observer.setSink], the threads observers are called on — the next report makes a new one — and
	which observers have already had a raise reported.
	:::
]=]
function Observer.reset()
	table.clear(observers)
	table.clear(seen)
	table.clear(tallies)
	table.clear(paced)
	table.clear(runners)
	table.clear(raisedBefore)
	pendingRaise = nil
	count = 0
	emitting = 0
	tombstones = false
	total = 0
	since = os.clock()
	sink = warn
end

return Observer
