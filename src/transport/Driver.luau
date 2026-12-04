--!strict
--!optimize 2

--[=[
	@class Driver

	Assembles the transport and fills the hole M1 left.

	`src/api/Transport.luau` is the seam: every `send`, `publish`, `broadcast` and `invoke` in the
	library ends there, and until this installs itself they all raise with a message naming this
	milestone. Requiring `netweave` inside a running game is what installs it.

	Internal.
]=]

--[[
	Nothing here is exposed on `nw`. A game that declared its channels correctly does not have a
	transport to configure — the rate is on the channel, the audience is on the channel, and the
	batching is not a decision anyone should be making per game. Adding knobs here would move the
	security model out of the declaration file, which is the whole thing this design is built to
	prevent (`DESIGN-API.md` §1).
]]

local Baseline = require("../replication/Baseline")
local Budget = require("./Budget")
local Inbound = require("./Inbound")
local Link = require("./Link")
local Namespace = require("../api/Namespace")
local Outbound = require("./Outbound")
local Pacer = require("./Pacer")
local Protocol = require("../api/Protocol")
local Query = require("./Query")
local Recipients = require("./Recipients")
local Tick = require("../replication/Tick")
local Transport = require("../api/Transport")

local Driver = {}

--[[ Whether this copy's `Driver.install` has taken its side's endpoint on the remotes. Never reset,
     as the claim is not (`src/transport/Link.luau`): it is what tells a second install by this copy
     from an install by a second copy, which the claim itself cannot — both find the marker there. ]]
local endpointHeld = false

--[=[
	@within Driver
	@function opening
	@param isServer boolean
	@param outbound Outbound -- what a client's hello is sent through
	@return () -> () -- run before every send and every receive
	@private
	@error "(none from a policy's server stage)" -- ~~"the server stage of a policy on ... raised" and "... yielded", from the returned step the first time it runs~~ since the M6 audit's API-3 (M6-31) a stage that raises or yields does not raise out of the seal, so nothing of it leaves this step

	Builds the step that opens the wire: it fixes the numbering, then on the server runs every
	policy's server stage, and on a client says hello — once for each protocol, whoever sealed it.

	Separate from [Driver.install] because that one needs real remotes and this needs none, which is
	what lets the handshake's first step be tested without Studio.

	:::caution
	The returned step is not free of side effects. Its first run seals the numbering, after which no
	namespace can be declared. On the server that run also calls game code — every policy's server
	stage, through [Namespace.runStages] — ~~and a stage that raises does so out of whichever send
	or receive came first; on the receive path that batch is then not read, and nothing reports it
	through the observer~~ and since the M6 audit's API-3 (M6-31) a stage that raises or yields
	does not raise out of this step: the channels whose policy carries it are closed with a deny,
	and each closed channel is reported once, under its own name, at `handler`. So the send or receive that came first goes on,
	and the batch behind it is read. On a client it ~~writes a hello and a digest into the batch
	for the server, which makes that batch the loaded outgoing buffer~~ sends a hello and a digest
	to the server, at once and as a reliable batch of their own — one remote call, made inside the
	step — once for each protocol it sees.
	:::
]=]
function Driver.opening(isServer: boolean, outbound: Outbound.Outbound): () -> ()
	--[[
		Ids cannot be assigned until every namespace has been declared, because an id depends on
		every other channel in the program (`docs/WIRE-FORMAT.md` §3). The first send is the latest
		moment that can be deferred to, and one call per send is what deferring costs.

		The receive path seals through `Namespace.channelById` for the same reason.
	]]
	if isServer then
		--[[
			After the seal, and on the server only: every policy's server stage, once. Asked on
			every send and receive because `Namespace.protocol()` seals too, from a game that prints
			its hash before its first packet, and a seal that ran there must not leave the stages
			unrun; the second and every later call is one boolean (`PLAN-M5` D-5).

			The server does not announce unprompted, because at install there is nobody to announce
			to. It answers on a mismatch instead (`src/api/Protocol.luau`).
		]]
		return function()
			Namespace.seal()
			Namespace.runStages()
		end
	end

	--[[
		The protocol this client has said hello for. A hello is owed whenever that is not the
		current one, and it is asked of the protocol itself rather than of who sealed it.

		~~The hello went out in the branch that found the numbering unsealed and sealed it.~~ That
		tied it to the seal, and this function is not the only thing that seals: `nw.protocol()` and
		`nw.signature()` do, so a client that printed its hash before its first packet was found
		sealed here and never said hello. The server then had nothing to compare, refused nothing,
		and read a stale client's payloads as its own schemas said — with one field `t.u8` on the
		server and `t.i8` on the client, every packet of the first batch refused at `protocol` when
		the client was left alone, and after a single `nw.protocol()` none refused and -1, -2, -3
		delivered as 127, 126, 125 (issue #10; `tests/protocol_runtime.luau` runs both).

		The table and not a flag, compared by identity: `Namespace.reset()` drops the protocol and
		the next seal builds another, so what is remembered here cannot outlive what it was true of.
		A flag of this driver's own did exactly that once — a "sealed" that stayed true across a
		reset left every namespace declared after it unnumbered, found writing the Studio half of
		the suite (`PLAN-M4-BUG` phase 6). Not the hash either: the same declarations after a reset
		are a new protocol to a peer that was told nothing about the old one going away.
	]]
	local greeted: Namespace.Protocol? = nil

	return function()
		local protocol = Namespace.seal()

		if greeted == protocol then
			return
		end

		greeted = protocol

		--[[
			Here, before anything else this peer will send for this protocol.

			~~Being first in the buffer is what makes the hash the first packet of the first batch
			— so a server that disagrees can refuse the rest of that same batch.~~ First in the
			reliable batch was not first on the wire: an `unreliable` packet is a batch of its own
			and leaves at the send, so a stale client whose first sends were unreliable had them
			read under the server's schema before the batch holding the hello had left (M6 audit
			TRANSPORT-4). `outbound.hello` sends it now, as a batch of its own, so the remote call
			that carries it is made before any other this peer makes for this protocol.
		]]
		outbound.hello(Outbound.SERVER, protocol.hash, protocol.namespaces)
	end
end

--[[
	What a raise inside a frame step is re-raised as: the message and where it was raised, so the
	line the engine prints is the one that failed and not the re-raise below it.
]]
local function trace(message: any): string
	return debug.traceback(tostring(message), 2)
end

--[=[
	@within Driver
	@function frame
	@param steps { () -> () } -- everything the frame does before the flush, in order
	@param flush () -> () -- what sends the frame's batches
	@return () -> () -- run once a frame
	@private
	@error "(what a step raised, with its traceback)" -- from the returned function, after every step has been run and the flush has been made

	Builds the once-a-frame function: each step in order, then the flush — whatever the steps did.

	Separate from [Driver.install] for the reason [Driver.opening] is: this needs no `RunService`,
	so the one property it exists for can be tested under lune.

	:::caution
	A step that raises does not stop the frame. The steps behind it still run, the flush is still
	made, and only then is the error raised again, with the traceback of where it happened; when
	more than one step raised, the tracebacks are joined, first one first. A step may yield, and
	then the steps behind it and the flush wait for it.
	:::
]=]
function Driver.frame(steps: { () -> () }, flush: () -> ()): () -> ()
	--[[
		The flush is the step everybody else's traffic leaves by, and it used to be the last line
		of one unguarded function: a raise in any step before it ended the callback there, so a
		frame's commands, replies and query requests waited a frame for a mistake that was not
		theirs. Measured with a held intent the schema refused — `yaw = 999` against `t.u8`, over
		the rate — a `fire` parked in that frame left a frame late (M6 audit TRANSPORT-12). That
		raise is gone, the value being checked at the send now (`Pacer`); this is for the next one,
		which will not announce itself either.

		Re-raised, not reported: a raise here is game code's — an `audience.select` on the
		replication tick, a caller resumed with its answer — or a defect of netweave's own, and
		either should reach the console as an error with its line, which is what the engine does
		with a raise out of a connection. `xpcall` with a function of its own and no closure, so
		a frame in which nothing raises allocates nothing for the guard.
	]]
	return function()
		local failure: string? = nil

		for _, step in steps do
			--[[ Widened, because `xpcall` of a function that returns nothing is typed as returning
			     the boolean alone, and the error could not be taken out of it. ]]
			local ok, raised = xpcall(step :: (...any) -> ...any, trace)

			if not ok then
				failure = if failure then `{failure}\n{raised}` else raised
			end
		end

		flush()

		if failure then
			error(failure, 0)
		end
	end
end

--[=[
	@within Driver
	@function install

	Builds the transport and installs it. Called once, from `src/netweave.luau`, and only inside a
	running game — the link needs real remotes, and on a client it waits for a server to have made
	them. Studio's Edit mode has neither, which is why the caller asks before calling (issue #15).

	@error "netweave remotes never replicated to the client" -- on a client, from [Link.roblox], when the remotes do not arrive within its timeout
	@error "a transport is already installed" -- ~~on a second call, from `Transport.install` — raised last, after this call has already connected its own handlers~~ since `PLAN-M6` D-19 raised **first**, from [Transport.repeated], before this call has found the remotes: this copy has a transport installed — a second call, or a test that installed its own before this ran. The `Transport.install` on the last line can still raise it, with this call's handlers connected, only if something installs a transport while a client's call is waiting for the remotes
	@error "this copy of netweave already built its transport ..." -- a second call after [Transport.uninstall] detached the first transport. From [Transport.repeated], raised first
	@error "netweave is already running on this ..." -- this side of the remotes already has an endpoint and it is not this copy's: a second copy of netweave. From [Transport.duplicate], raised before this call has built or connected anything

	:::caution
	On a client it **yields** until the remotes replicate. It takes this side's endpoint on the
	remotes (the claim [Link.roblox] returns) and never gives it back; it connects to both remotes, to
	`RunService.PostSimulation` and, on the server, to `Players.PlayerRemoving`, and none of those
	is ever disconnected. The frame step is ~~one function with no guard of its own~~ built by
	[Driver.frame], in the order `inbound.tick`, `query.tick`, the replication tick, `pacer.tick`,
	`outbound.flush`: ~~a raise that leaves one step skips the steps after it for that frame, and the
	flush is last~~ a raise that leaves one step is held until the steps after it and the flush have
	run, and is raised again then.
	:::
]=]
function Driver.install()
	local RunService = game:GetService("RunService")
	local Players = game:GetService("Players")

	local isServer = RunService:IsServer()

	--[[
		The copy's own guard, before the shared one. A second install by this copy and an install by
		a second copy both find the marker under the remote, and they are different mistakes with
		different fixes; only this copy knows which it is, so it says so before the claim is asked.
	]]
	if endpointHeld or Transport.installed() then
		Transport.repeated()
	end

	--[[
		Then, before anything is connected: one endpoint per side of the remotes (`PLAN-M6` D-19).
		Building the link finds the remotes, or on a server makes them, and connects nothing.

		The order is the fix. `Transport.install` is the last line of this function, so a guard
		there — module-local or shared — raises after `link.receive` and `PostSimulation` are
		connected, and a copy whose `require` failed would still be listening on the remotes and
		answering hellos. Asked here, the second copy leaves with nothing built: no `Outbound`, no
		`Protocol`, no connection.
	]]
	local link, claim = Link.roblox()

	if not claim() then
		Transport.duplicate(if isServer then "server" else "client")
	end

	endpointHeld = true

	local roster = Recipients.roblox()
	local outbound = Outbound.new(link, roster)
	local budget = Budget.new()

	--[[ A client's intent sends, held to the declared rate (`PLAN-M5` D-6). Built on the server too,
	     where nothing ever calls `send`, because one code path is cheaper to be right about than
	     two; an empty pacer's tick is one `#` on an empty array. ]]
	local pacer = Pacer.new(
		function(channel: any, value: any)
			outbound.push(channel, Outbound.SERVER, value)
		end,
		nil,
		outbound.hold,
		function(channel: any)
			outbound.pushHeld(channel, Outbound.SERVER)
		end
	)

	--[[
		`task.spawn` is passed in rather than reached for inside `Query`, which keeps that module
		loadable under lune where `task` does not exist — the same shape as `Budget`'s injectable
		clock. It is the right primitive for both jobs it does here: it starts a handler on a fresh
		thread, and it resumes a parked caller *propagating* whatever that thread raises, where
		`coroutine.resume` would swallow the game's own error into a boolean nobody reads.
	]]
	local query = Query.new({
		request = function(channel: any, call: number, value: any)
			outbound.request(channel, call, value)
		end,

		reply = function(channel: any, who: any, call: number, status: number, value: any?)
			outbound.reply(channel, who, call, status, value)
		end,

		spawn = task.spawn,
	})

	--[[ Read late, and through a function, because the protocol does not exist until every
	     namespace has been declared — see `ensure` below. ]]
	local agreement = Protocol.new({
		hash = function(): number
			return Namespace.protocol().hash
		end,

		announce = function(who: any?)
			local protocol = Namespace.protocol()
			outbound.hello(if who == nil then Outbound.SERVER else who, protocol.hash, protocol.namespaces)
		end,

		--[[ Read late like `hash`, and for the same reason. ]]
		namespaces = function()
			return Namespace.protocol().namespaces
		end,

		isServer = isServer,
	})

	--[[
		What the other end has, per replicated subject.

		**Bounded on the server and not on the client**, and the asymmetry is the point. On the
		server this is memory sized by how many people join, which is `PLAN-M3` D-6 territory and
		what `baselinesPerClient` exists for. On the client it is what the server chose to send —
		already bounded, by that limit, at the other end — and refusing to remember one here would
		make the next change unreadable rather than saving anything.
	]]
	local baselines = Baseline.new(isServer)

	local inbound = Inbound.new({
		resolve = Namespace.channelById,
		admit = budget.admit,
		isServer = isServer,
		queries = query,
		agreement = agreement,
		baselines = baselines,

		--[[ A change this endpoint could not read means every change after it is unreadable, so it
		     asks for the channel again. Only a client can: the server is the sender, and a server
		     that lost track of what a client has simply sends everything next tick. ]]
		desynced = if isServer
			then nil
			else function(channel: any)
				outbound.resync(channel)
			end,
	})

	--[[ Server-side only. A replicated channel is driven from the store, and the store is the
	     server's. ]]
	local replicate = if isServer
		then Tick.new({
			outbound = outbound,
			baselines = baselines,
			roster = roster,
			channels = Namespace.replicated,
		})
		else nil

	--[[ Built by a function of its own so that the one decision in it, when a client says hello,
	     runs under lune, where `install` cannot (`tests/protocol_runtime.luau`). ]]
	local ensure = Driver.opening(isServer, outbound)

	--[[ Sealing on the way in as well as on the way out. A client that only listens never sends, so
	     `ensure` would never run and its hello would never leave — and a listen-only client on a
	     stale build is exactly the one whose mis-decodes are hardest to explain. ]]
	link.receive(function(packed: buffer, instances: { unknown }, sender: any?)
		ensure()
		inbound.receive(packed, instances, sender)
	end)

	--[[
		Once a frame, in this order.

		Intents are delivered before the flush so that a handler's reply goes out in the same frame
		it was provoked by, rather than waiting for the next one. Reversing them would add a frame
		of latency to every response, invisibly.
	]]
	local steps: { () -> () } = {
		inbound.tick,

		--[[ Between the dispatch and the flush, so that a call giving up this frame can retry in it
		     rather than waiting a frame to be sent. A caller resumed with a failure is game code
		     like any other and often does exactly that. ]]
		query.tick,
	}

	--[[ After the handlers have run, so a change provoked by this frame's traffic goes out in
	     this frame's batch rather than the next one — and before the flush, for the same
	     reason. ]]
	if replicate then
		steps[#steps + 1] = replicate
	end

	--[[ Held intent values whose channel has a token again go out in this frame's batch. ]]
	steps[#steps + 1] = pacer.tick

	local frame = Driver.frame(steps, outbound.flush)

	--[[ A function of its own rather than `frame` itself: the signal hands its listener the frame's
	     length, and a listener typed as taking nothing is not what `Connect` is typed to accept. ]]
	RunService.PostSimulation:Connect(function()
		frame()
	end)

	if isServer then
		Players.PlayerRemoving:Connect(function(player)
			--[[ Six places hold something per player: an unsent batch, a pending intent, a context
			     record, a rate window, the call slots of any query still running for them, and
			     the replication baselines. None of them mean anything once the player is gone, and
			     every one would
			     otherwise grow with every join.

			     `query.forget` releases the accounting and nothing else — a handler already parked
			     inside a yield cannot be cancelled, because a yielded Luau coroutine cannot be. It
			     returns when it returns, finds its slot gone, and writes no reply. ]]
			outbound.forget(player)
			inbound.forget(player)
			baselines.forget(player)
			budget.forget(player)
			query.forget(player)
			agreement.forget(player)
		end)
	end

	Transport.install({
		--[[
			Does: what a client view's `:send` ends in. Runs the opening step, then hands an `intent`
			      to the pacer, which sends it now or holds it to the declared rate, and writes any
			      other class into the batch for the server.
			Effects: the first call seals the numbering and sends this client's hello, ahead of the
			         packet and in a remote call of its own. Then a packet appended to the server's
			         batch, or a value held by the pacer.
			On error: raises the encoder's "[netweave]" error for a value the schema forbids, with
			          the batch as it was — ~~except for an intent that is held, which is not checked
			          until the pacer pushes it on a later frame~~ an intent that is held included:
			          it is encoded when it is held (`Pacer`, `Outbound.hold`).
			Requires: on a client; the value is the game's, never wire data.
		]]
		send = function(channel: any, value: any)
			ensure()

			--[[ An intent is the newest value at the declared rate, and nothing else is: a signal
			     or a command sent past its rate is the server's refusal to make. ]]
			if channel.class == "intent" then
				pacer.send(channel, value)
			else
				outbound.push(channel, Outbound.SERVER, value)
			end
		end,

		--[[
			Does: what a server view's `:publish` ends in: the opening step, then
			      `outbound.publish`, which resolves the channel's audience for `subject` and
			      writes the packet for each recipient.
			Effects: the first call seals the numbering and runs every policy's server stage. Then
			         everything `outbound.publish` does.
			On error: raises the encoder's "[netweave]" error for a value the schema forbids, and
			          what the game's `audience.select` raises. ~~And, on the first call only,
			          what a policy's server stage raises~~: since M6-31 a stage that raises
			          closes its channels and is reported, and does not raise here.
			Requires: on the server.
		]]
		publish = function(channel: any, subject: any, value: any)
			ensure()
			outbound.publish(channel, subject, value)
		end,

		--[[
			Does: what a server view's `:broadcast` ends in: the opening step, then one packet for
			      every player (`outbound.broadcast`).
			Effects: as `publish`, with no audience to resolve.
			On error: raises the encoder's "[netweave]" error for a value the schema forbids.
			          ~~And on the first call only, what a policy's server stage raises~~: not
			          since M6-31, as `publish`.
			Requires: on the server.
		]]
		broadcast = function(channel: any, value: any)
			ensure()
			outbound.broadcast(channel, value)
		end,

		--[[
			Does: what a client view's `:invoke` ends in: the opening step, then `query.invoke`,
			      which writes the request and parks the calling thread until the answer, a
			      refusal or the channel's timeout. Returns the answer, or nil and a reason.
			Effects: the first call seals the numbering and sends this client's hello. Yields the
			         calling thread.
			On error: raises when the calling thread cannot yield, and the encoder's "[netweave]"
			          error when `args` does not satisfy the schema; in both cases nothing is left
			          waiting. A refusal, a failure on the server and a timeout are returned, not
			          raised.
			Requires: on a client, from a thread that may yield.

			The timeout is the part that matters. Blink and Zap have none, so a peer that never
			answers parks the caller's thread for the session (`RESEARCH §3.7-G`); `timeout` is a
			required field on `nw.query` and there is no value of it meaning "wait forever".
		]]
		invoke = function(channel: any, args: any): (any?, string?)
			ensure()
			return query.invoke(channel, args)
		end,

		--[[
			Does: what `:listen` and `:handle` end in, after the handler is on the channel: delivers
			      to it what arrived before it was attached (`inbound.drain`).
			Effects: the game's handler runs, now, inside the call that attached it, once for each
			         queued packet or held replicated subject — and may yield.
			On error: none raised; a handler that raises is reported at `handler`.
			Requires: `channel.handler` is already set. The opening step is not run here: a drain
			          sends nothing and reads nothing off the wire.

			A handler has just been attached, so anything that arrived before it did is delivered
			now rather than lost to the order the game happened to require its modules in.
		]]
		dispatch = function(channel: any)
			inbound.drain(channel)
		end,
	})
end

return Driver
