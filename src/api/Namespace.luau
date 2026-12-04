--!strict
--!optimize 2

--[=[
	@class Namespace

	A group of channels declared together, and the two directional views over it.

	```lua
	-- shared/Combat.luau
	return nw.namespace("combat", {
		fireWeapon = nw.command({ data = ShotSchema, rate = 20, authorize = policy.canFire }),
		playerState = nw.state({ data = StateSchema, audience = nw.audience.nearby(120) }),
	})
	```

	```lua
	local combat = require(Shared.Combat)

	combat.server.fireWeapon:listen(function(ctx, shot) end)  -- server.luau
	combat.client.fireWeapon:send(shot)                       -- client.luau
	```

	One file per namespace, required by both sides. That is what makes the security model
	reviewable: the declaration is the only place a channel's budget, audience and policy are
	written, and it is a file a reviewer can open.
]=]

--[[
	Ids are not assigned here, and cannot be.

	`WIRE-FORMAT.md` §3 assigns them by sorting *every* qualified name in the program and numbering
	from 1, so an id depends on namespaces this one has never heard of. Declaring one more channel
	anywhere renumbers everything, which is fine — both peers recompute the same list — but it
	means a namespace can only register its channels and wait.

	The alternative, per-namespace numbering with a namespace prefix on the wire, costs a byte per
	packet forever to save one sort at startup.
]]

local Blame = require("./Blame")
local Channel = require("./Channel")
local Observer = require("./Observer")
local Policy = require("./Policy")
local Protocol = require("./Protocol")
local View = require("./View")

local Namespace = {}

--[=[
	@interface Namespace
	@within Namespace
	.name string
	.server { [string]: any } -- `ServerView<D>` once the declaration's type is known
	.client { [string]: any } -- `ClientView<D>`
	.channels { [string]: Channel }
]=]
export type Namespace = {
	name: string,
	server: { [string]: any },
	client: { [string]: any },
	channels: { [string]: any },
}

local namespaces: { [string]: Namespace } = {}
local order: { string } = {}
local sealed = false

--[[
	What a digest can carry, and so what a declaration may be.

	A namespace's name and hash travel in the digest beside every hello, so a refusal at `protocol`
	can name the namespace two builds disagree in (`PLAN-M5` D-7). The reader bounds what a peer's
	digest may claim — `DIGEST_MAX_NAME` and `DIGEST_MAX_NAMESPACES` in `src/transport/Batch.luau` —
	and a declaration past either was accepted here, so an honest digest was refused as malformed
	and the mismatch was reported as two hashes and never named: measured, one report naming the
	namespace at 255 bytes and none at 256 (M6 audit API-7, M6-46). The two sets are made one by
	refusing here, at the same numbers, rather than by widening the reader: its bound caps what a
	*peer* can make the server allocate, and no game needs a longer name.
]]
local MAX_NAME_BYTES = 255
local MAX_NAMESPACES = 1024

--[[
	Does: refuses a namespace name that cannot be one: not a string, empty, holding a dot, longer
	      than a digest carries, already declared, or one namespace past what a digest carries.
	      Returns nothing when the name is usable.
	Effects: none. Reads the module-level `namespaces` table.
	On error: raises with the fix in the message, naming the game's line (`Blame.level`). The name is
	          the game's own argument to `nw.namespace`, never wire data.
	Requires: called directly from `Namespace.declare`, which the fallback level 3 is counted from.
]]
local function checkName(name: string)
	if type(name) ~= "string" or name == "" then
		error(
			`nw.namespace takes the name first and the channels second, got {typeof(name)}. Write it `
				.. `as nw.namespace("combat", \{ fireWeapon = nw.command(\{ ... }) }) — the name is half `
				.. `of every channel id on the wire, so it cannot be left out.`,
			Blame.level(3)
		)
	end

	--[[ The name is half of every qualified id, and a dot in it would make `combat.fire.weapon`
	     ambiguous about where the namespace ends. ]]
	if string.find(name, ".", 1, true) then
		error(
			`the namespace name "{name}" contains a dot, and a channel id is namespace .. "." .. key. `
				.. `Rename it without one — nw.namespace("combatRanged", ...) rather than `
				.. `"combat.ranged" — or "combat.ranged.fire" would be ambiguous about where the `
				.. `namespace ends.`,
			Blame.level(3)
		)
	end

	if #name > MAX_NAME_BYTES then
		error(
			`the namespace name "{string.sub(name, 1, 40)}…" is {#name} bytes, and a name travels in the `
				.. `protocol digest, which carries at most {MAX_NAME_BYTES}. Shorten it to {MAX_NAME_BYTES} `
				.. `bytes or fewer — nw.namespace("combat", ...) — or a mismatch in it could never be `
				.. `named.`,
			Blame.level(3)
		)
	end

	if namespaces[name] then
		error(
			`the namespace {name} is already declared. Two namespaces with one name would collide `
				.. `on the wire, because a channel id is derived from namespace .. "." .. key. Give `
				.. `this one a different name, or require the existing module instead of declaring a `
				.. `second copy — nw.namespace is called once per namespace, at load.`,
			Blame.level(3)
		)
	end

	if #order >= MAX_NAMESPACES then
		error(
			`the namespace {name} would be number {#order + 1}, and the protocol digest carries at most `
				.. `{MAX_NAMESPACES}. Merge related namespaces into one — nw.namespace("{name}", \{ ... }) `
				.. `holds as many channels as a game needs.`,
			Blame.level(3)
		)
	end
end

--[=[
	@within Namespace
	@function declare
	@param name string -- qualifies every channel id: `"combat.fireWeapon"`
	@param channels { [string]: Channel }
	@return Namespace

	Declares a namespace. Channel ids come from the string keys, never from table iteration order.

	:::caution
	Declare every namespace before the first packet moves. Adding one afterwards renumbers the
	channel ids, and the two peers would disagree — which is silent, and decodes every packet as
	the wrong type. `nw.protocol()` is what both sides compare to catch that.
	:::

	:::caution
	**On a client, "the first packet" is one that *arrives*.** Requiring netweave connects the
	receive side, and the first batch the server sends seals the numbering — so a client that yields
	between `require(netweave)` and its namespace modules (a `WaitForChild`, a deferred require) can
	be sealed by traffic it did not ask for, and the next declaration raises. Require every namespace
	in one unbroken run, before anything yields.

	This cannot be fixed by deferring the seal: decoding an inbound packet needs the id numbering,
	and the numbering needs every declaration. See `docs/WIRE-FORMAT.md` §3.
	:::

	:::caution
	**On a server it is the first frame**, with no packet sent or received. The replication tick
	asks for the `replicate` channels once a frame ([Namespace.replicated]), which seals, so the
	first `PostSimulation` after `require(netweave)` fixes the numbering — whether or not the game
	declares a replicated channel. A yield between requiring netweave and the last namespace module
	makes the next declaration raise. The same fix: require every namespace in one unbroken run (M6
	audit DOC-11, M6-40). Deferring it to the first client would make the failure depend on when a
	player joins rather than happen on every start.
	:::

	:::caution
	It writes onto the channel records it is given: each one's `key` and `qualified` name, which is
	what makes a record belong to one namespace for good. It keeps a frozen copy of `channels`, not
	the caller's table, and registers the namespace in this module's tables until [Namespace.reset].
	~~A call that raises on one channel has already named the channels walked before it, and has
	registered nothing.~~ A call that raises has claimed no channel and registered nothing: every
	entry is checked before any record is written (M6-48).
	:::

	@error "nw.namespace takes the name first and the channels second, got ..." -- `name` is not a string, or is empty
	@error "the namespace name ... contains a dot ..." -- `name` holds a `.`
	@error "the namespace name ... is ... bytes ..." -- `name` is longer than 255 bytes, which the protocol digest cannot carry
	@error "the namespace ... would be number ..." -- a 1025th namespace, which the protocol digest cannot carry
	@error "the namespace ... is already declared ..." -- a second namespace with the same name
	@error "nw.namespace needs a table of channels, got ..." -- `channels` is not a table
	@error "the namespace ... is declared in ..., which the client cannot require ..." -- `source` starts with `ServerScriptService.` or `ServerStorage.`
	@error "the namespace ... was declared after the protocol was sealed ..." -- [Namespace.seal] has already run, by a call or by the first packet
	@error "... has a non-string channel key ..." -- `channels` was written as an array
	@error "... is not a channel ..." -- a field that was not made by one of the channel constructors
	@error "... is already declared as ..." -- a channel record that already belongs to a namespace
	@error "... are the same channel record ..." -- one record under two keys of `channels`
	@error "the namespace ... declares no channels ..." -- `channels` is empty
]=]
function Namespace.declare(name: string, channels: { [string]: any }, source: string?): Namespace
	checkName(name)

	if type(channels) ~= "table" then
		error(`nw.namespace needs a table of channels, got {typeof(channels)}`, Blame.level(2))
	end

	--[[
		The declaration that cannot work, refused where it is written (`PLAN-M5` D-7).

		A namespace the client cannot require can never agree: the protocol hash covers every
		declaration on each side, so one declared under `ServerScriptService` or `ServerStorage` puts
		a channel in the server's hash that no client's can contain, and every client is refused at
		`protocol` from its first batch — "nothing works", with the cause one word in a console line.
		The first mistake on `docs/tutorial/mistakes.md`, and not a matter of degree.

		`source` is what `nw.namespace` read off `debug.info(2, "s")`: on Roblox the declaring
		module's full name, under lune a path, so the two prefixes match only where they mean
		something and a source of any other shape does nothing. Two prefixes and no more: a bundler or
		a `loadstring` wrapper gives a source that matches neither, and the worst case is today's
		behaviour.
	]]
	if
		source ~= nil
		and (
			string.find(source, "ServerScriptService.", 1, true) == 1
			or string.find(source, "ServerStorage.", 1, true) == 1
		)
	then
		error(
			`the namespace {name} is declared in {source}, which the client cannot require, so no client `
				.. `could ever agree on the protocol and every one would be refused at "protocol" from its `
				.. `first batch. Declare it in a module under ReplicatedStorage, required by both sides; `
				.. `what is server-only is a policy's dependency, reached from inside the check, not the `
				.. `declaration (docs/tutorial/step3-policies.md).`,
			Blame.level(3)
		)
	end

	if sealed then
		--[[ The causes this names last are the ones that are hardest to find: on a client, a
		     *received* packet seals, so a `WaitForChild` between requiring netweave and requiring
		     this module is enough. Found by an external review (M3 phase 9); it cannot be fixed by
		     sealing later, because decoding the packet that sealed it needs the numbering. On a
		     server, the first frame seals — the replication tick asks for the channel list — and the
		     message named only the client's cause until M6 audit DOC-11 (M6-40). ]]
		error(
			`the namespace {name} was declared after the protocol was sealed. Every channel id `
				.. `depends on every other, so a late declaration renumbers ids the other peer has `
				.. `already agreed to. Require all namespaces at startup, in one run — on a server `
				.. `the first frame after netweave is required seals the protocol, and on a client `
				.. `the first packet to arrive does, so a yield before this line is enough to lose `
				.. `the race.`,
			Blame.level(2)
		)
	end

	--[[
		Every entry is checked before any is claimed. The walk used to write each record's `key` and
		`qualified` as it went, so a declaration that failed on a later entry left the earlier ones
		belonging to a namespace that was never registered: declaring the corrected table again
		answered "first.good is already declared as first.good" (M4 report finding 16; M6 audit
		API-10, M6-48). A test or a hot reload in one VM is where that is met.
	]]
	local count = 0
	local keyOf: { [any]: string } = {}

	for key, channel in channels do
		if type(key) ~= "string" then
			error(
				`{name} has a non-string channel key, and ids come from the keys. Write the channels `
					.. `as named fields — \{ fireWeapon = nw.command(\{ ... }) } — rather than as an `
					.. `array, because a positional list would renumber the wire every time one is `
					.. `inserted.`,
				Blame.level(2)
			)
		end

		if not Channel.isChannel(channel) then
			error(
				`{name}.{key} is not a channel. Declare it with nw.command, nw.intent, nw.signal, `
					.. `nw.query, nw.state or nw.event.`,
				Blame.level(2)
			)
		end

		if channel.qualified ~= "" then
			error(
				`{name}.{key} is already declared as {channel.qualified}. A channel belongs to one `
					.. `namespace; sharing the record would give it two ids and two budgets. Declare a `
					.. `second one with its own nw.command(\{...}), or move the shared *schema* into `
					.. `a local and build both from it — a schema is reusable, a channel is not.`,
				Blame.level(2)
			)
		end

		--[[ One record under two keys would be claimed twice by the writes below, and only the
		     last key would keep it. ]]
		local other = keyOf[channel]

		if other then
			error(
				`{name}.{key} and {name}.{other} are the same channel record. A channel belongs to one `
					.. `key, because each key is an id and a budget of its own. Build a second one with `
					.. `its own nw.command(\{...}), sharing the schema through a local if they carry the `
					.. `same data.`,
				Blame.level(2)
			)
		end

		keyOf[channel] = key
		count += 1
	end

	if count == 0 then
		error(
			`the namespace {name} declares no channels, so nothing about it can reach the wire. Add `
				.. `the ones it is for — nw.namespace("{name}", \{ fireWeapon = nw.command(\{ ... }) }) `
				.. `— or delete the declaration.`,
			Blame.level(2)
		)
	end

	for channel, key in keyOf do
		channel.key = key
		channel.qualified = `{name}.{key}`
	end

	--[[
		A copy, frozen. The caller's table was kept by reference, so a key declared *after*
		`nw.namespace` and before the seal was numbered too — a channel whose `qualified` is `""`,
		refused later with a message about something else (M4 report finding 6). Frozen rather than
		only copied, because the views are built from this table and a key added to it afterwards
		would have a view and no id.

		The records inside are not frozen, and `Channel.Channel` says at length why: `handler` is
		written after declaration by `:listen`, sealing is triggered by the first packet, and the
		typed route is closed by every field of that type being `read`.
	]]
	local declared = table.freeze(table.clone(channels))

	local namespace: Namespace = {
		name = name,
		channels = declared,
		server = View.build(declared, "server"),
		client = View.build(declared, "client"),
	}

	namespaces[name] = namespace
	table.insert(order, name)

	return namespace
end

--[[
	~~FNV-1a over the sorted qualified names.~~ **Moved to `src/api/Protocol.luau` in M3 phase 5, and
	widened to cover the lowered IR.**

	The old note here said a field whose type changed under an unchanged name was left to the
	per-field validation, "which is the right place because it is per packet rather than per
	session". That was wrong twice over: the per-field validation refuses *every* packet for the rest
	of the session, and it never says why. `PLAN-M3` D-7.
]]

--[=[
	@interface Protocol
	@within Namespace
	.hash number -- FNV-1a over the lowered IR of every channel
	.count number -- how many channels were numbered
	.names { string } -- sorted, so `names[id]` is the channel with that id

	Re-exported from [Protocol], which is where it is computed.
]=]
export type Protocol = Protocol.Protocol

local protocol: Protocol? = nil

--[[ Wire id to channel, built when the protocol is sealed. The receive path resolves through this
     once per packet, so it is a flat array-like table rather than a search. ]]
local byId: { [number]: any } = {}

--[[ The `replicate` channels in id order, frozen at seal; before it, and after a reset, an empty
     frozen list rather than nil, so the tick never has to ask. ]]
local NONE: { any } = table.freeze({} :: { any })
local replicated: { any } = NONE

--[=[
	@within Namespace
	@function seal
	@return Protocol

	Assigns every channel its wire id and freezes the set. Called automatically on the first
	`nw.protocol()`; call it yourself once every namespace has been required, if you want the
	failure for a late declaration to point at the late one.

	Ids are `1..n` over all qualified names in the program, sorted. **Id 0 is reserved** for
	control traffic — the schema handshake, and whatever v2 needs.

	:::caution
	The first call writes `id` onto every declared channel record, fills the id table the receive
	path resolves through and the frozen list of `replicate` channels, and from then on
	[Namespace.declare] raises. Every later call returns the same frozen [Protocol] and changes
	nothing. It does not run the policies' server stages; [Namespace.runStages] does.
	:::
]=]
function Namespace.seal(): Protocol
	local existing = protocol

	if existing then
		return existing
	end

	local names: { string } = {}
	local byName: { [string]: any } = {}

	for _, name in order do
		for _, channel in namespaces[name].channels do
			table.insert(names, channel.qualified)
			byName[channel.qualified] = channel
		end
	end

	--[[ Sorted, never iterated. ByteNet assigns ids by walking its declaration table and this
	     project hit the resulting silent mis-decode during M0 phase 3: every packet decodes as the
	     wrong type, and nothing reports it. ]]
	table.sort(names)

	table.clear(byId)

	--[[ Built here and kept, rather than on each ask: the tick asked once a frame and got a fresh
	     array each time, for a list that cannot change once the ids are assigned
	     (SECURITY-REPORT-M4 77; `bench/residue` rung 77). ]]
	local mirrored: { any } = {}

	for id, qualified in names do
		local channel = byName[qualified]
		channel.id = id
		byId[id] = channel

		if channel.class == "replicate" then
			table.insert(mirrored, channel)
		end
	end

	replicated = table.freeze(mirrored)

	--[[ After the ids are assigned, not before: the signature is taken in id order, and a channel
	     without an id has nothing to be in order by. ]]
	local computed = Protocol.digest(names, byName)

	protocol = computed
	sealed = true

	return computed
end

--[=[
	@within Namespace
	@function protocol
	@return Protocol

	The agreed channel numbering, sealing it if that has not happened yet.

	Both peers compute this from their own copy of the declarations. If the two hashes differ — a
	stale client, a partial deploy — every packet would decode as the wrong channel, so the
	mismatch is refused at startup rather than producing corrupt payloads for the session.
]=]
function Namespace.protocol(): Protocol
	return Namespace.seal()
end

--[=[
	@within Namespace
	@function channelById
	@param id number
	@return Channel?
	@private

	The channel a wire id names, sealing the protocol if that has not happened yet.

	Sealing here rather than at load is what lets a game declare its namespaces in any order and in
	any file: an id depends on every other channel in the program (`docs/WIRE-FORMAT.md` §3), so the
	numbering cannot be fixed until the last declaration has run. The first packet in either
	direction is the latest that can be.
]=]
--[=[
	@within Namespace
	@function replicated
	@return { Channel }
	@private

	Every declared `replicate` channel, in id order, sealing the protocol if that has not happened
	yet. The same frozen list every time: nothing can be declared after the seal, so it is built
	there once.
]=]
function Namespace.replicated(): { any }
	if not protocol then
		Namespace.seal()
	end

	return replicated
end

function Namespace.channelById(id: number): any?
	if not protocol then
		Namespace.seal()
	end

	return byId[id]
end

--[=[
	@within Namespace
	@function channelByName
	@param qualified string -- `"combat.fireWeapon"`
	@return Channel?
	@private

	The channel behind a qualified name, sealing the protocol if that has not happened yet.

	Exists for `nw.signature()`, which walks the protocol's own name list and needs the declaration
	behind each one. A search rather than a table, because it runs once when a human asks why two
	builds disagree.
]=]
function Namespace.channelByName(qualified: string): any?
	if not protocol then
		Namespace.seal()
	end

	for _, channel in byId do
		if channel.qualified == qualified then
			return channel
		end
	end

	return nil
end

--[=[
	@within Namespace
	@function get
	@param name string
	@return Namespace?
	@private
]=]
function Namespace.get(name: string): Namespace?
	return namespaces[name]
end

local stagesRan = false

--[[
	Does: runs one server stage on a coroutine of its own and says how it went.
	Effects: game code runs (the stage). A stage that yields is left suspended, never resumed.
	On error: none raised. Returns false when the stage finished, or a sentence saying what went
	          wrong — "raised: <its error>" or "yielded" — for the channel's reason to carry.
	Requires: none.

	On a thread of its own so a yield is seen rather than parked on: a stage that does not finish
	synchronously has not filled what the check will read.
]]
local function runStage(stage: () -> ()): string | false
	local thread = coroutine.create(stage)
	local ok, failure = coroutine.resume(thread)

	if not ok then
		return `raised: {tostring(failure)}`
	end

	if coroutine.status(thread) ~= "dead" then
		return "yielded, and a stage has to finish before the first packet decodes. Remove the yield — "
			.. "read what is already loaded, or require the module rather than waiting for it"
	end

	return false
end

--[[
	Does: closes one channel whose policy's stage failed: every request on it is refused from now
	      on, with one reason naming the channel and the failure, and the failure is reported now.
	Effects: replaces `channel.authorize` with a check that returns `nw.deny(reason)`, so the
	         transport refuses each request at `authorize` and reports it there; allocates that
	         check and the reason once. Emits one report through `Observer`: this channel, stage
	         `handler`, zero bytes — game code failed, which is what that stage says.
	On error: none.
	Requires: `channel` carries a policy, which every channel with stages does; on the server.
]]
local function close(channel: any, failure: string)
	local reason = `the server stage of a policy on {channel.qualified} {failure}. Its check is not `
		.. `run and every request on the channel is refused, because a check that runs before its `
		.. `stage did decides on nothing. Fix the stage — it runs once, when the server's protocol `
		.. `is sealed — and restart.`

	channel.authorize = function()
		return Policy.deny(reason)
	end

	Observer.emit(channel.qualified, nil, "handler", reason, 0)
end

--[=[
	@within Namespace
	@function runStages
	@private

	Runs every policy's server stage once — once per distinct function, so a policy attached to two
	channels, or a member of two compositions, runs its stage a single time. Called by the transport
	on the server after the seal and before the first packet decodes, never on a client, and a
	second call is one boolean.

	~~A stage that raises or yields is a startup error and is raised as one, with the channel named.~~
	A stage that raises or yields **closes every channel whose policy carries it**: each request on
	such a channel is refused at `authorize`, with a reason naming the channel and the failure, and
	the failure is reported once at `handler` for each of them. A check that ran before its stage did
	would be a policy deciding on nothing, and a seal parked on a yield would be a server that never
	opens (`PLAN-M5` D-5).

	It raised until `PLAN-M6` phase 2, and the raise cost more than the startup error it was for (M6
	audit API-3, M6-31): it left the transport's opening step on whichever send or receive came
	first, so that client's batch was never read and nothing reported it; the stages behind the one
	that raised never ran; and since the call was already marked done, from the second batch on the
	server served every channel — the one whose stage failed and the ones never attempted. Measured
	before the fix: "batch 2: handlers run a=1 b=1 c=1", "stage calls: a=1 b=1 c=0". Now nothing
	leaves this call, the batch in hand is read, and the channels whose stages finished are served.

	:::caution
	Each stage is game code, run on a coroutine of its own. A stage that yields is left suspended
	and never resumed, and its channels stay closed even if it later finishes. A failed stage is not
	retried: its channels are closed until [Namespace.reset].
	:::
]=]
function Namespace.runStages()
	if stagesRan then
		return
	end

	--[[ Marked before running, so each stage runs once whatever it does — a stage is game code
	     with effects of its own, and the next batch must not run it again. ]]
	stagesRan = true

	--[[ What each distinct stage came to: false for finished, the failure otherwise. A channel is
	     closed if any of its stages failed, here or on a channel walked earlier. ]]
	local outcome: { [() -> ()]: string | false } = {}

	for _, name in order do
		for _, channel in namespaces[name].channels do
			local stages: { () -> () }? = channel.stages

			if not stages then
				continue
			end

			local failed: string | false = false

			for _, stage in stages do
				local result = outcome[stage]

				if result == nil then
					result = runStage(stage)
					outcome[stage] = result
				end

				if result and not failed then
					failed = result
				end
			end

			if failed then
				close(channel, failed)
			end
		end
	end
end

--[=[
	@within Namespace
	@function sealed
	@return boolean
	@private

	Whether the numbering is fixed.

	~~The transport asks this rather than keeping its own flag, because [Namespace.reset] would
	otherwise leave the driver believing a protocol that no longer exists is still agreed.~~ The
	transport no longer asks. "Sealed" could not tell it *who* sealed, and a client sealed by its own
	`nw.protocol()` was taken for one that had already said hello (issue #10), so `Driver.opening`
	compares the protocol [Namespace.seal] returns instead — which a reset replaces, for the reason
	the old sentence gives. Kept for the suite, which asserts on it.
]=]
function Namespace.sealed(): boolean
	return sealed
end

--[=[
	@within Namespace
	@function reset
	@private

	Forgets every namespace. Exists so one test file can declare a namespace and the next can too;
	a game that calls this has renumbered every channel out from under its peer.

	:::caution
	It clears this module's tables and nothing on the channel records: a record declared before the
	reset keeps its `qualified` name, `key` and `id`, so it cannot be declared again and a new one
	has to be built. It also lets [Namespace.runStages] run again.
	:::
]=]
function Namespace.reset()
	table.clear(namespaces)
	table.clear(order)
	table.clear(byId)
	replicated = NONE
	protocol = nil
	sealed = false
	stagesRan = false
end

return Namespace
