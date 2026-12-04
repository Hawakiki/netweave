--!strict
--!optimize 2

--[=[
	@class Outbound

	The send half. Accumulates a frame's packets per recipient and flushes them as one call each.

	Internal.
]=]

--[[
	Three decisions here are the M2 roadmap's, and each is a competitor's behaviour adopted or
	refused on purpose.

	**Serialize once, memcpy N times** (`RESEARCH §3.7-E`). Blink's `RELIABLE_BODY` and Zap's
	`push_return_fire_all` both save the buffer, serialise once into a scratch, then per player
	load, allocate and copy. It is the universal idiom and netweave takes it. The M1 benchmark's
	stand-in re-encoded per recipient, so its fan-out numbers are a floor rather than a forecast.

	**One `FireAllClients` where the audience is everyone** (`RESEARCH §3.7-E`). This is the single
	axis where ByteNet beats both code generators: Blink and Zap issue 100 memcpys and 100 remote
	calls for 100 players; ByteNet issues one. netweave already knows which channels qualify,
	because `nw.audience.everyone` is a singleton in the type and the same tag decides whether
	`broadcast` exists at all.

	**Unreliable is not batched** (`RESEARCH §3.7-E`). Batching unreliable traffic is a semantic
	error rather than an optimisation: one lost datagram becomes N lost events instead of one.
	Blink not batching unreliable looks like a choice, not an omission, and netweave makes the same
	one — an unreliable packet is its own batch and goes out immediately.
]]

local Batch = require("./Batch")
local Buffer = require("../codec/Buffer")
local Link = require("./Link")
local Config = require("../api/Config")
local Observer = require("../api/Observer")
local Recipients = require("./Recipients")

--[[
	`pcall` of a function whose return pack is empty is typed as returning `boolean` alone, so the
	error cannot be destructured out of it. The alias widens the pack without changing what runs.
]]
local attempt: (...any) -> ...any = Batch.writeBody
local attemptPacket: (...any) -> ...any = Batch.writePacket
local attemptRequest: (...any) -> ...any = Batch.writeRequest
local attemptReply: (...any) -> ...any = Batch.writeReply
local attemptChange: (...any) -> ...any = Batch.writeChange
local attemptResync: (...any) -> ...any = Batch.writeResync

local Outbound = {}

--[[
	Roblox drops an unreliable payload past this size **silently** — no error, no warning, nothing
	on either side. `grep` for `900|908|buffer.len` across `blink/src` and `zap/src/output/luau`
	returns nothing, so all four surveyed libraries are exposed to it (`RESEARCH §3.7-F`).

	908 is the documented limit for an `UnreliableRemoteEvent`'s payload. The instance sidecar adds
	overhead this number does not model, so the check is a floor rather than an exact boundary; a
	packet that passes it can still be dropped if it carries many instances, and that is stated
	rather than papered over.

	"Payload" in this comment is Roblox's word for the buffer the remote is fired with. In netweave's
	own vocabulary that buffer is a batch of one packet — version byte, id, frame, then the schema's
	payload — and it is the whole buffer that is compared with the ceiling (issue #2).
]]
--[[ Roblox refuses an unreliable payload over 908 bytes, so this is a ceiling rather than a
     preference: `nw.configure` can only lower it. `RESEARCH §3.7-F` records that none of the four
     surveyed libraries checks it at all. ]]
local UNRELIABLE_CEILING = 908

--[=[
	@prop EVERYONE any
	@within Outbound

	The destination a broadcast is parked under.
]=]
--[[
	Two sentinels, and they have to be values a `Player` can never be — `false` and `0` are both
	safe as table keys and neither can collide with a real recipient.

	`nil` would not do for either. A destination of `nil` is indistinguishable from "no destination
	loaded", so the swap would think it was already there and write the packet into whichever
	buffer happened to be current — a client's traffic landing in another player's batch, silently.
]]
local EVERYONE = false

--[=[
	@prop SERVER any
	@within Outbound

	The destination a client sends to. There is only one, and it is not addressable by name.
]=]
local SERVER = 0

Outbound.EVERYONE = EVERYONE
Outbound.SERVER = SERVER

export type Outbound = {
	push: (channel: any, destination: any, value: any) -> (),
	publish: (channel: any, subject: any, value: any) -> (),
	--[[ One replicated subject's change, for one recipient. Answers whether anything was written,
	     because a recipient that is already up to date costs nothing and has to be distinguishable
	     from one that was sent something. ]]
	change: (channel: any, destination: any, subject: any, old: any, new: any) -> (boolean, string?),
	resync: (channel: any) -> (),
	broadcast: (channel: any, value: any) -> (),
	request: (channel: any, call: number, value: any) -> (),
	reply: (channel: any, destination: any, call: number, status: number, value: any?) -> (),
	hello: (destination: any, hash: number, namespaces: { Batch.NamespaceDigest }?) -> (),
	--[[ An intent the pacer is holding: `hold` encodes it now, so a value the schema refuses raises
	     at the send that supplied it, and `pushHeld` puts those bytes on the wire later without
	     running the encoder again. ]]
	hold: (channel: any, value: any) -> (),
	pushHeld: (channel: any, destination: any) -> (),
	flush: () -> (),
	forget: (destination: any) -> (),
}

--[=[
	@within Outbound
	@function new
	@param link Link
	@param roster Roster
	@return Outbound

	:::caution
	It multiplexes the **one** global outgoing buffer in `Buffer` and remembers which destination it
	loaded there. Anything else that calls `Buffer.load` or `Buffer.take` behind its back — a second
	`Outbound` included — leaves it writing a destination's packets into another buffer. One per
	process, and write through its members only.
	:::
]=]
function Outbound.new(link: Link.Link, roster: Recipients.Roster): Outbound
	--[[
		One parked buffer per destination, swapped rather than reallocated (`PLAN-M1` D-4). The
		outgoing buffer is global and the swap is how per-player multiplexing works; a second buffer
		implementation here would be measuring something netweave does not do.

		The records are owned here and refilled with `Buffer.saveInto`, never rebuilt. One table per
		destination for the life of the connection, rather than one per packet — M1's benchmark
		measured what the other way costs and it was the largest single number in the run.
	]]
	local parked: { [any]: Buffer.Save } = {}

	--[[
		Which destination is currently loaded, and its record.

		Consecutive sends to one destination are the common case — a fan-out loop, a player's own
		batch — so tracking this removes the swap from the path entirely rather than paying for one
		per packet.
	]]
	local loaded: any = nil
	local loadedRecord: Buffer.Save? = nil

	--[[ Filled per publish by `Recipients.of` and reused, so an audience costs no allocation. ]]
	local recipients: { any } = {}

	--[[ Where a fan-out serialises once before copying. Owned here for the same reason as the
	     parked records: it is touched once per publish. ]]
	local scratch: Buffer.Save = Buffer.emptySave()

	--[[ Where an unreliable packet is written, a batch of one. Its own record rather than
	     `Buffer.load(nil)`, which was a fresh 64-byte buffer per packet and a regrowth for any
	     packet larger — on the path a `nearby` marker takes thousands of times a second
	     (`live/`, two clients: 23,000 a second each). Same finding as the parked records
	     (SECURITY-REPORT-M4 76; `bench/residue` rung 76). ]]
	local unreliable: Buffer.Save = Buffer.emptySave()

	--[[
		Per intent channel, the packet the pacer is holding for it, already encoded: the id, the
		frame and the payload, without a version byte, as `scratch` holds a fan-out's.

		Bytes and not the value, because of when a value can be refused. The pacer used to keep the
		value and encode it on the frame it had a token for, so a value the schema forbids raised a
		frame or more after the `:send` that supplied it — out of `Driver`'s frame step, with no
		line of the game's in the traceback and past any `pcall` the game had put around its send —
		and took that frame's flush with it (M6 audit TRANSPORT-12, DOC-7). Encoded at the send,
		the raise is the send's, and what is left for the frame is a copy, which cannot refuse
		anything. It is also what the game sent: a table the game goes on changing after `:send`
		used to go out as it stood a frame later.

		One record per channel that has ever been held, refilled in place. `spare` is the record an
		encode is tried in, so that one which raises leaves the value held before it untouched; a
		successful one trades places with the channel's.
	]]
	local kept: { [any]: Buffer.Save } = {}
	local spare: Buffer.Save = Buffer.emptySave()

	--[[
		Whether a batch for a named destination — a player, or on a client the server — may hold
		bytes this frame. Set by `switchTo`, cleared by `flush`. True is "may": a write that was
		rolled back leaves it set, and all that costs is a flush made earlier than it had to be.

		It is what keeps one recipient's packets in the order they were sent across two
		destinations (M6 audit TRANSPORT-8). A broadcast is parked under `EVERYONE` and a publish
		under its player, so one player's traffic for a frame is two batches, and `flush` walked
		`parked` in table order — a player's key hashes by address, so which batch left first was
		decided by nothing, and changed between two runs of one probe: `owned 8` to a player and
		then `spawned 8` to everyone arrived as `spawned 8`, `owned 8`.

		Two rules restore it, and neither adds a table. `flush` sends `EVERYONE` first, so every
		broadcast precedes every per-player packet of the same flush. And a broadcast written while
		this is set flushes first, so the per-player packets sent *before* it leave before it does.
		Between them a frame's batches leave in an order that agrees with the order of the sends,
		for each recipient.

		What it costs is remote calls, and only in a frame that interleaves: a broadcast, a
		publish, a broadcast and a publish again is four calls where it was two — which is what
		four raw remote calls would have been, and never more than that. A frame of broadcasts, a
		frame of publishes, and a frame that broadcasts and then publishes are what they were.
	]]
	local named = false

	--[[
		Does: puts the loaded destination's batch back in its parked record, and records that no
		      destination is loaded. Does nothing when none is.
		Effects: `Buffer.saveInto` overwrites the loaded record with the outgoing buffer's current
		         state; `loaded` and `loadedRecord` become nil. The global outgoing buffer itself is
		         left pointing at that destination's bytes.
		On error: none
		Requires: none before the call. After it, the caller must `Buffer.load` something before it
		          writes: a write straight after a park lands in the parked destination's buffer
		          and is not recorded in its `used`.
	]]
	local function park()
		if loadedRecord then
			Buffer.saveInto(loadedRecord)
			loaded = nil
			loadedRecord = nil
		end
	end

	--[[
		Does: makes `destination`'s batch the outgoing buffer every `Buffer` write goes to. Returns
		      at once when it already is.
		Effects: parks the batch that was loaded, then loads the destination's parked record. A
		         destination seen for the first time gets a new record in `parked`, which stays —
		         with the buffer behind it — until `forget(destination)`. Sets `loaded` and
		         `loadedRecord`, and `named` for any destination but `EVERYONE`.
		On error: raises "table index is nil" for a nil destination while another one is loaded.
		          With nothing loaded a nil destination returns without loading anything, and the
		          next write lands in whatever buffer was last current. Neither is wire data: a
		          destination comes from the game or from `Recipients.of`.
		Requires: `destination` is a connected player, `EVERYONE` or `SERVER`, never nil. A value
		          that will never leave through `forget` is a record held for the life of the
		          process, which is why `Recipients.of` checks what an audience hands back.
	]]
	local function switchTo(destination: any)
		if loaded == destination then
			return
		end

		park()

		local record = parked[destination]

		if record then
			Buffer.load(record)
		else
			Buffer.load(nil)

			record = Buffer.emptySave()
			Buffer.saveInto(record)
			parked[destination] = record
		end

		loaded = destination
		loadedRecord = record

		if destination ~= EVERYONE then
			named = true
		end
	end

	--[[
		Does: runs `writer(...)`, one of the `Batch.write*` functions, against the loaded batch. If
		      it raises, rewinds the batch to where it was before the call and raises the same error
		      again.
		Effects: on success, the packet the writer appended. On a raise, `Buffer.rollback` to the
		         mark taken first: the bytes and sidecar entries of the half-written packet are gone
		         and any block left open is discarded.
		On error: re-raises the writer's error unchanged (level 0). It is caused by a value game
		          code supplied — a payload, or a handler's answer — never by wire data. Of the
		          callers that run on the receive path's behalf, `Query` catches it around a reply,
		          and the resync is written from a number, not from a value a schema can refuse.
		Requires: the destination's batch is loaded (`switchTo`) before the call.

		A packet whose value the schema forbids raises, and that is the encode-side posture. What it
		must not do is leave the half-written packet in the batch: the bytes behind it are another
		player's real traffic, and a partial packet in front of them makes the whole batch
		undecodable — the framing after it would be read from the wrong offsets.

		The rewind is two numbers rather than a saved record, so the guard costs no allocation.
	]]
	local function guarded(writer: (...any) -> ...any, ...: any)
		local used, instances = Buffer.mark()
		local ok, failure = pcall(writer, ...)

		if not ok then
			Buffer.rollback(used, instances)

			--[[ Re-raised rather than swallowed: this is game code passing a value game code
			     produced, and dropping it silently would hide the bug that produced it. The batch
			     is intact by the time this leaves. ]]
			error(failure, 0)
		end
	end

	local function isUnreliable(channel: any): boolean
		return channel.unreliable == true
	end

	--[[
		Does: fires the reliable remote once with a finished batch: `link.sendAll` for `EVERYONE`,
		      `link.send` with no destination for `SERVER`, `link.send` to the player otherwise.
		Effects: one remote call. No state here changes.
		On error: raises whatever the link raises — a destination that is not a `Player`, for one.
		          Both callers, `sendParked` and `hello`, run it under `pcall`.
		Requires: none

		The three destinations behind one call, so `flush` can put a `pcall` around the send without
		one per branch.
	]]
	local function deliver(destination: any, packed: buffer, instances: { Instance })
		if destination == EVERYONE then
			link.sendAll(true, packed, instances)
		elseif destination == SERVER then
			link.send(true, nil, packed, instances)
		else
			link.send(true, destination, packed, instances)
		end
	end

	--[[
		Does: fires the batch of one that the `unreliable` scratch record holds on the unreliable
		      remote, now: to every client when `all` is true, to the server when `destination` is
		      `SERVER`, to that player otherwise. A batch over the ceiling — the `unreliableBytes`
		      limit, never more than 908 — is not sent: it is reported at `send`.
		Effects: takes an exact-size copy of the scratch and leaves the record empty. One remote
		         call, or one report.
		On error: a raise from the link is not caught. Not wire data.
		Requires: the `unreliable` record is the loaded outgoing buffer and holds one whole batch;
		          when `all` is false, `destination` is `SERVER` or a connected player.
	]]
	local function fireUnreliable(channel: any, destination: any, all: boolean)
		local packed, instances = Buffer.take()
		Buffer.saveInto(unreliable)
		local size = buffer.len(packed)

		local ceiling = math.min(Config.limitOf("unreliableBytes") or UNRELIABLE_CEILING, UNRELIABLE_CEILING)

		if size > ceiling then
			--[[ Refused here rather than dropped by Roblox there. A buffer over the limit
			     disappears silently on the wire, and none of the three surveyed libraries checks
			     for it (`RESEARCH §3.7-F`).

			     `size` is the whole buffer handed to the remote — the version byte, the id and the
			     frame as well as the payload — because that is what Roblox measures. The message
			     said "payload" until issue #2, over a number 2 to 7 bytes larger than the payload
			     the game wrote (`WIRE-FORMAT.md` §2, "What a packet adds to its payload"). ]]
			Observer.emit(
				channel.qualified,
				if all or destination == SERVER then nil else destination,
				"send",
				`unreliable packet is {size} bytes on the wire, envelope included, over the {ceiling} byte limit`,
				size
			)
			return
		end

		if all then
			link.sendAll(false, packed, instances)
		elseif destination == SERVER then
			link.send(false, nil, packed, instances)
		else
			link.send(false, destination, packed, instances)
		end
	end

	--[[
		Does: writes `value` as a batch of one packet and fires it on the unreliable remote now,
		      without waiting for `flush` (`fireUnreliable`).
		Effects: parks the loaded reliable batch, so `loaded` is nil afterwards and the next reliable
		         write reloads its destination. Writes into the `unreliable` scratch record and
		         leaves it empty. One remote call, or one report.
		On error: re-raises the encoder's error for a value the schema forbids, with the scratch
		          emptied first. A raise from the link is not caught and reaches the game's call.
		          Neither is wire data.
		Requires: when `all` is false, `destination` is `SERVER` or a connected player.

		An unreliable packet is a batch of one, written into a buffer nobody else is using so that
		taking it cannot disturb a reliable batch mid-accumulation.
	]]
	local function pushUnreliable(channel: any, destination: any, value: any, all: boolean)
		park()
		Buffer.load(unreliable)

		local ok, failure = pcall(attemptPacket, channel, value)

		if not ok then
			--[[ Taken and saved so the record is empty again, then re-raised for the reason
			     `guarded` gives. ]]
			Buffer.take()
			Buffer.saveInto(unreliable)
			error(failure, 0)
		end

		fireUnreliable(channel, destination, all)
	end

	--[[
		Does: sends one parked batch: an exact-size copy of the record's bytes and instances goes
		      out in one reliable remote call, and the record is left empty.
		Effects: parks whatever batch is loaded first. Loads the record, takes its bytes and saves
		         the now-empty record back — before the send, so a send that raises cannot leave
		         the bytes to be sent again. A send that raises is reported at `send` under the
		         channel name "?", which runs the game's observers.
		On error: none raised. A failed send is a report.
		Requires: `record` is `parked[destination]` and holds something.
	]]
	local function sendParked(destination: any, record: Buffer.Save)
		--[[
			Parked here, and not once before the walk, because the walk calls game code: a send
			that raises is reported, and an observer may send. What it writes becomes the loaded
			batch, and loading the next record over it lost that packet and left `loaded` naming
			a destination whose bytes were no longer the outgoing buffer — so that destination's
			next packet was written into another destination's buffer, and at the next park the
			two shared one. One nil test for every batch that is not that.
		]]
		park()
		Buffer.load(record)

		local packed, instances = Buffer.take()

		--[[
			`take` left the buffer empty at the size it had grown to; the record keeps it so the
			destination does not regrow it next frame — and it happens **before** the send, not
			after.

			After the send it happened only when the send returned. A `link.send` that raised left
			the record holding the same bytes and the same `used`, so the next frame loaded them,
			sent them, raised again, and the loop never reached the destinations iterated after
			it: one bad recipient stopped delivery to a subset of players permanently, with an
			error every frame. `nw.audience.select` hands back whatever the game returned, so a
			single non-Player entry was enough (`PLAN-M3` phase 9).
		]]
		Buffer.saveInto(record)

		local ok, failure = pcall(deliver, destination, packed, instances)

		if not ok then
			--[[ Reported rather than raised: this is one frame's traffic to one destination, and
			     taking the flush down with it would cost every other player theirs. There is no
			     channel to name — a batch is many. ]]
			Observer.emit(
				"?",
				if destination == EVERYONE or destination == SERVER then nil else destination,
				"send",
				`the batch did not go out: {tostring(failure)}`,
				buffer.len(packed)
			)
		end
	end

	local self: Outbound

	self = {
		--[[
			Does: writes one packet for one named destination. An unreliable channel's goes out at
			      once (`pushUnreliable`); any other is appended to that destination's batch, to
			      leave at the next `flush`.
			Effects: the destination's batch becomes the loaded one and grows by a packet; a
			         destination seen for the first time gets a parked record.
			On error: raises the encoder's "[netweave]" error for a value the schema forbids, with
			          the batch as it was before the call. The value is the game's, on the game's
			          own call stack.
			Requires: `destination` is `SERVER` on a client, a connected player on a server, never
			          nil.

			One recipient, named. A client's `send` and a single-recipient `publish` both land
			here.
		]]
		push = function(channel: any, destination: any, value: any)
			if isUnreliable(channel) then
				pushUnreliable(channel, destination, value, false)
				return
			end

			switchTo(destination)
			guarded(attemptPacket, channel, value)
		end,

		--[[
			Does: writes the change that takes `subject` from `old` to `new` into `destination`'s
			      batch (`Batch.writeChange`). Returns `true, nil` when a packet was written;
			      `false, nil` when there was nothing to say; `false, reason` when the encoder
			      raised.
			Effects: the destination's batch becomes the loaded one; a destination seen for the
			         first time gets a parked record. In both `false` cases the batch is exactly as
			         it was. An encoder raise is reported at `replicate` under the channel's name.
			On error: none raised. The encoder's raise is caught, rolled back, reported and
			          returned as the second value.
			Requires: `destination` is a connected player — `Tick` passes what `Recipients.of`
			          answered. `old` is what that player's baseline holds, or nil.

			One replicated subject's change, for one recipient.

			**A raise here is reported rather than re-raised**, which is the opposite of `push`, and
			the difference is whose call stack it is on. `push` runs inside the game's own
			`:send` or `:publish`, so a value the schema forbids belongs back at that call site.
			This runs on netweave's tick, over a store the game filled at some other time, and
			re-raising would take down every other channel in that tick to report one bad subject.

			The subject is skipped and the recipient keeps the baseline it had, so the next tick
			tries again — which is right, because the store may have been mid-update.
		]]
		change = function(
			channel: any,
			destination: any,
			subject: any,
			old: any,
			new: any
		): (boolean, string?)
			switchTo(destination)

			local used, instances = Buffer.mark()
			local ok, result = pcall(attemptChange, channel, subject, old, new)

			--[[ The reason travels back as well as being reported, because "wrote nothing" means
			     two things: the recipient is up to date, or the change cannot be written at all —
			     an encoder raise, on a value the schema refuses. The tick treats the second as a
			     subject to leave alone until it moves (M4 report, finding 24; that finding's own
			     case, a change past two length bytes, is written now — issue #4). ]]
			if not ok then
				Buffer.rollback(used, instances)
				Observer.emit(channel.qualified, destination, "replicate", tostring(result), 0)
				return false, tostring(result)
			end

			return result, nil
		end,

		--[[
			Does: appends a RESYNC control packet naming `channel.id` to the batch for the server.
			Effects: the server's batch becomes the loaded one and grows by a few bytes; it leaves
			         at the next `flush`. Safe during a read phase: only outgoing state moves.
			On error: none expected — the packet is two varints and two bytes. A raise would be
			          re-raised by `guarded`.
			Requires: on a client; `channel` has its wire id, which any channel a packet arrived on
			          does.

			This endpoint has lost track of a replicated channel and is asking for all of it again.
			Rides the outgoing batch like anything else, on the reserved control id, so it costs a
			packet rather than a round trip of its own.
		]]
		resync = function(channel: any)
			switchTo(SERVER)
			guarded(attemptResync, channel.id)
		end,

		--[[
			Does: sends `value` to the channel's audience for `subject`. `Recipients.of` resolves
			      it: everyone goes to `broadcast`; nobody writes nothing; one recipient goes to
			      `push`; several on an unreliable channel get one unreliable send each; several on
			      a reliable channel get the packet serialised once into `scratch` and its bytes
			      and instances copied into each recipient's batch.
			Effects: refills the `recipients` scratch array. Resolving the audience may run the
			         game's `audience.select` and may report at `send`. Each recipient's batch
			         grows and gets its version byte if it was empty; a recipient seen for the
			         first time gets a parked record. After a reliable fan-out the last recipient's
			         batch is the loaded one.
			On error: raises the encoder's "[netweave]" error for a value the schema forbids. On the
			          reliable fan-out that is before any recipient's batch is touched; on the
			          unreliable one the recipients before the raise have already been sent to.
			          Also raises whatever `audience.select` raises. None of it is wire data.
			Requires: on a server.

			A publish resolves its audience and fans out. `everyone` takes the one-call path;
			everything else is serialised once and copied per recipient.
		]]
		publish = function(channel: any, subject: any, value: any)
			local count = Recipients.of(channel.audience, subject, roster, recipients, channel)

			if count == -1 then
				self.broadcast(channel, value)
				return
			end

			if count == 0 then
				return
			end

			if count == 1 then
				--[[ Serialising and copying to reach one buffer is strictly more work than writing
				     into it. ]]
				self.push(channel, recipients[1], value)
				return
			end

			if isUnreliable(channel) then
				for index = 1, count do
					pushUnreliable(channel, recipients[index], value, false)
				end

				return
			end

			--[[
				Serialise once into a buffer of its own, then copy the bytes into each recipient's
				batch (`RESEARCH §3.7-E`). `writeBody`, not `writePacket`: the version byte belongs
				to the recipient's buffer, which may already have one, and a scratch carrying its own
				would have to be copied from an offset — an offset to get wrong on every broadcast.
			]]
			park()
			Buffer.load(scratch)
			Buffer.rollback(0, 0)

			local ok, failure = pcall(attempt, channel, value)

			Buffer.saveInto(scratch)

			if not ok then
				error(failure, 0)
			end

			local source = scratch.buffer
			local body = scratch.used
			local carried = scratch.instances
			local instanceCount = scratch.instanceCount

			for index = 1, count do
				switchTo(recipients[index])
				Batch.begin()
				Buffer.writeBuffer(source, body)

				for entry = 1, instanceCount do
					Buffer.writeInstance(carried[entry])
				end
			end
		end,

		--[[
			Does: writes one packet for every connected player. An unreliable channel's goes out at
			      once on the unreliable remote; any other is appended to the batch parked under
			      `EVERYONE`, which `flush` sends with one `link.sendAll`.
			Effects: the `EVERYONE` batch becomes the loaded one and grows by a packet. When a batch
			         for a player may hold bytes (`named`), a reliable broadcast runs `flush` first:
			         everything parked leaves now, in remote calls made inside this call.
			On error: raises the encoder's "[netweave]" error for a value the schema forbids, with
			          the batch as it was before the call — after the early flush, if there was one.
			Requires: on a server.

			Every player, in one call. Parked like any other destination so it batches with the
			rest of the frame rather than going out alone.
		]]
		broadcast = function(channel: any, value: any)
			if isUnreliable(channel) then
				pushUnreliable(channel, nil, value, true)
				return
			end

			--[[ What was sent to a player before this has to reach that player before this does,
			     and `flush` sends `EVERYONE` first — so those batches go now (`named`). ]]
			if named then
				self.flush()
			end

			switchTo(EVERYONE)
			guarded(attemptPacket, channel, value)
		end,

		--[[
			Does: appends a query request — the channel id, the call id `call`, then the arguments —
			      to the batch for the server, to leave at the next `flush`.
			Effects: the server's batch becomes the loaded one and grows by a packet.
			On error: raises the encoder's "[netweave]" error when `value` does not satisfy the
			          `args` schema, with the batch as it was before the call. `Query.invoke` relies
			          on that raise leaving nothing behind.
			Requires: on a client. `call` is an id no outstanding call holds; `Query.invoke` picks
			          it.

			A query going out from the client. There is one destination and it is not addressable, so
			this is `push` with a call id — batched with the frame's other traffic rather than sent
			alone, because a request that leaves early still waits a frame for the answer.
		]]
		request = function(channel: any, call: number, value: any)
			switchTo(SERVER)
			guarded(attemptRequest, channel, call, value)
		end,

		--[[
			Does: appends a query reply to `destination`'s batch: the channel id, the call id, the
			      status, and for `Batch.OK` the answer.
			Effects: the destination's batch becomes the loaded one and grows by a packet; a
			         destination with no parked record gets one.
			On error: raises the encoder's "[netweave]" error when the status is `Batch.OK` and
			          `value` does not satisfy the `returns` schema, with the batch as it was. The
			          value is the handler's, not wire data, and `Query` catches the raise and
			          answers FAILED instead.
			Requires: `destination` is still connected. For a player `forget` has already dropped,
			          this builds a new record that nothing will forget again; `Query.answer` checks
			          before it calls.

			The answer, back to the one player who asked.

			It is not budgeted, and that is an argument rather than an omission: a reply is
			one-for-one with a request, and the request already spent that player's rate budget on
			the way in. A second budget here would police the server's own answers to questions it
			had already agreed to answer, and the only way to overrun it would be to have accepted
			too many requests — which is what `rate` is for.

			**A request the server *refused* is answered too**, and that half the argument above does
			not cover was found by an external review (M3 phase 9). It is deliberate and it is
			measured. Three hundred requests a rate budget refused, in one batch:

			  * refused: 1,074 bytes in, **1,074 bytes out**, 0.71 ms
			  * the same batch admitted and answered: 1,074 in, **2,274 out**, 1.60 ms

			So `Batch.read`'s premise — refusing has to stay cheaper than accepting — holds for this
			class as well, by a factor of two in both bytes and time, and the outbound never exceeds
			what the peer spent to provoke it. What the alternative buys is worse than what it costs:
			dropping the refusal turns a client one packet over its burst into a caller parked for
			the full `timeout`, which is the failure `D-12` and `Query.abandon` exist to prevent.
		]]
		reply = function(channel: any, destination: any, call: number, status: number, value: any?)
			switchTo(destination)
			guarded(attemptReply, channel, call, status, value)
		end,

		--[[
			Does: sends a HELLO control packet carrying `hash` to `destination`, and behind it a
			      DIGEST of `namespaces` when that is given — now, as a reliable batch of their own,
			      not parked for `flush`.
			Effects: parks the loaded batch, so `loaded` is nil afterwards. Writes into the `scratch`
			         record and leaves it empty. One reliable remote call; a call that raises is
			         reported at `send` under the channel name "?". No parked batch is touched, so
			         what was already waiting for `destination` leaves behind the hello.
			On error: none raised. Nothing a schema can refuse is written — a hash and a list of
			          names and hashes — and a link that raises is a report.
			Requires: `destination` is `SERVER` on a client, or a connected player on a server. Not
			          inside `publish`'s fan-out, which is using `scratch`; the callers are the
			          opening step and the read phase, and neither is.

			The handshake, on reserved id 0.

			~~Parked like any other packet rather than sent alone, so it rides out in front of
			whatever provoked it — which is what makes the peer's *first* batch carry the hash.~~
			First in the batch is first on the reliable remote and no more than that. An
			`unreliable` packet is a batch of its own and leaves at the send, while the batch that
			held the hello waited for the frame's flush: a stale client whose first sends were
			unreliable had them read under the server's schema, with nothing yet to refuse them by
			— `lean x = -1, -2, -3` handed to the server's handler as 127, 126, 125 (M6 audit
			TRANSPORT-4). And a server's answer to a mismatch, parked under its player, left in
			table order with that frame's broadcast, so the client could be handed one more batch
			to misread after the server knew (API-6).

			So it goes at once, in front of everything this endpoint has yet to send that peer on
			either remote. That is an order of remote calls. Whether a real connection can deliver
			an unreliable packet ahead of a reliable one fired before it is not something this
			code decides, and is not measured (`WIRE-FORMAT.md` §4).
		]]
		hello = function(destination: any, hash: number, namespaces: { Batch.NamespaceDigest }?)
			park()
			Buffer.load(scratch)
			Buffer.rollback(0, 0)

			Batch.writeHello(hash)

			--[[ Beside the hello, never alone: the digest is what lets the peer name a mismatch, and
			     a mismatch is decided by the hello. Optional so a rig that hands in no namespaces
			     keeps its hello the size it was. ]]
			if namespaces then
				Batch.writeDigest(namespaces)
			end

			local packed, instances = Buffer.take()
			Buffer.saveInto(scratch)

			local ok, failure = pcall(deliver, destination, packed, instances)

			if not ok then
				Observer.emit(
					"?",
					if destination == SERVER then nil else destination,
					"send",
					`the hello did not go out: {tostring(failure)}`,
					buffer.len(packed)
				)
			end
		end,

		--[[
			Does: encodes `value` as the packet the pacer holds for intent `channel`, replacing the
			      one held before. Nothing is sent.
			Effects: parks the loaded batch, so `loaded` is nil afterwards. Encodes into `spare`; on
			         success that record becomes `kept[channel]` and the one it replaces becomes
			         the spare. A channel held for the first time adds one record, kept for the
			         life of this `Outbound`.
			On error: raises the encoder's "[netweave]" error for a value the schema forbids, on the
			          game's own `:send`. `kept[channel]` is then what it was: the value held
			          before stays the one that goes out.
			Requires: on a client, from the pacer, for a value that is over the channel's rate. Not
			          wire data.
		]]
		hold = function(channel: any, value: any)
			park()
			Buffer.load(spare)
			Buffer.rollback(0, 0)

			local ok, failure = pcall(attempt, channel, value)

			Buffer.saveInto(spare)

			if not ok then
				error(failure, 0)
			end

			local filled = spare

			spare = kept[channel] or Buffer.emptySave()
			kept[channel] = filled
		end,

		--[[
			Does: puts the packet `hold` encoded for `channel` on the wire: appended to
			      `destination`'s batch for a reliable channel, fired at once as a batch of one for
			      an unreliable one. Does nothing for a channel nothing was held for.
			Effects: as `push`, without running the encoder: the bytes and instances are copied out
			         of `kept[channel]`, which keeps them. An unreliable packet over the ceiling is
			         reported at `send`, and so is a link that raises.
			On error: none raised. It runs on the frame step, where a raise would name no line of
			          the game's.
			Requires: `hold(channel, ...)` returned since the value was last superseded;
			          `destination` is `SERVER`. The pacer calls it once per held value.
		]]
		pushHeld = function(channel: any, destination: any)
			local record = kept[channel]

			if not record then
				return
			end

			local source = record.buffer
			local body = record.used
			local carried = record.instances
			local instanceCount = record.instanceCount

			if isUnreliable(channel) then
				park()
				Buffer.load(unreliable)
			else
				switchTo(destination)
			end

			Batch.begin()
			Buffer.writeBuffer(source, body)

			for entry = 1, instanceCount do
				Buffer.writeInstance(carried[entry])
			end

			if isUnreliable(channel) then
				local ok, failure = pcall(fireUnreliable, channel, destination, false)

				--[[ The scratch is empty either way: `fireUnreliable` takes the bytes and saves the
				     record before it calls the link. ]]
				if not ok then
					Observer.emit(
						channel.qualified,
						nil,
						"send",
						`the packet did not go out: {tostring(failure)}`,
						body
					)
				end
			end
		end,

		--[[
			Does: sends every parked batch that holds anything, one reliable remote call per
			      destination, and leaves each batch empty: the batch for `EVERYONE` first, then
			      each named destination's, in no particular order among themselves.
			Effects: parks the loaded batch, so `loaded` is nil afterwards, and clears `named`. Each
			         non-empty record goes through `sendParked`. Empty records are kept, with the
			         buffers they grew to.
			On error: none raised. One destination's failed send is a report, and the rest still go.
			Requires: called once a frame, after everything that writes — `Driver` calls it last in
			          `PostSimulation`. `broadcast` calls it too, in the middle of a frame, when a
			          player's batch is waiting. Unreliable packets never wait for it.

			Once a frame. Everything accumulated goes out as one call per destination, which is the
			difference between a batching library's ~126 remote invocations a second and raw's
			~6,400 (`bench/RESULTS.md`).

			`EVERYONE` first is half of what keeps one recipient's packets in order; `named` is
			the other half and says why.
		]]
		flush = function()
			park()

			--[[ Before the walk and not after: a report from inside it runs observers, and one that
			     sends to a player sets it again for the flush after this. ]]
			named = false

			local everyone = parked[EVERYONE]

			if everyone and everyone.used > 0 then
				sendParked(EVERYONE, everyone)
			end

			for destination, record in parked do
				if destination ~= EVERYONE and record.used > 0 then
					sendParked(destination, record)
				end
			end
		end,

		--[[
			Does: drops the parked batch of a destination that is gone, unsent bytes included.
			Effects: removes `parked[destination]`. If that destination's batch was the loaded one,
			         `loaded` and `loadedRecord` become nil and the global outgoing buffer is
			         replaced with a fresh empty one (`Buffer.load(nil)`).
			On error: none
			Requires: `destination` is not nil. Called on the server, from `PlayerRemoving`; a later
			          write to the same destination builds its record again.

			A player who left. Their parked batch is bytes nobody will receive, and holding it
			holds the buffer behind it.
		]]
		forget = function(destination: any)
			if loaded == destination then
				loaded = nil
				loadedRecord = nil
				Buffer.load(nil)
			end

			parked[destination] = nil
		end,
	}

	return self
end

return Outbound
