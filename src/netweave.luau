--!strict
--!optimize 2

--[=[
	@class netweave

	A Roblox networking library whose first-order goals are security and structure.

	```lua
	local nw = require(Packages.netweave)
	local t = nw.types

	return nw.namespace("combat", {
		fireWeapon = nw.command({
			data = t.struct({ origin = t.vector3, direction = t.unitVector3, seq = t.u16 }),
			rate = 20,
			authorize = nw.all(policy.alive, policy.originNearCharacter),
		}),

		playerState = nw.state({
			data = t.struct({ entityId = t.u16, position = t.vector3 }),
			audience = nw.audience.nearby(120),
		}),
	})
	```

	What makes this different from the libraries surveyed in `docs/RESEARCH-AND-PLAN.md` is not
	how a packet is sent — every one of them answers that about the same way. It is **what the API
	refuses to let you write**:

	| | Guarantee | Violating code |
	|---|---|---|
	| G1 | An inbound channel that changes authoritative state has no listener until a policy is attached | type error |
	| G2 | Every inbound channel declares a rate budget. There is no unlimited | type error |
	| G3 | Every server-to-client channel declares its audience. `broadcast` exists only where the audience is everyone | type error |
	| G4 | Wire data never reaches `error()`. Rejections are values, routed to an observer. The sidecar is wire data, and the read and dispatch phases are guarded rather than trusted | not expressible |
	| G5 | Length-prefixed framing: one malformed packet cannot stop the rest of its batch | not expressible |
	| G6 | Direction is a class, not a string field | type error |

	:::caution
	netweave **requires Luau's new type solver** (`LuauSolverV2`). Half the guarantees above are
	type errors or they are nothing, and on the stock solver ~~you would see analysis errors inside
	code you did not write~~ the errors you see are all inside netweave's own source: a declaration
	that breaks G1, G2, G3 or G6 gets **no diagnostic in your file**, and the editor shows about a
	hundred and thirty in files you did not write instead (measured, M6 audit `M6-49`). So the row
	"type error" above means under the new solver; without it the same mistakes are refused at
	load where load can see them, and not at all where only a type can. See `docs/DESIGN-API.md` §7.
	:::
]=]

--[[
	The public surface is assembled here and nowhere else. Each module below owns one idea and is
	independently testable; this file exists so a game writes `nw.command` rather than requiring
	six paths, and so there is exactly one place to look for what netweave exposes.
]]

local Audience = require("./api/Audience")
local Driver = require("./transport/Driver")
local Channel = require("./api/Channel")
local Config = require("./api/Config")
local Context = require("./api/Context")
local Namespace = require("./api/Namespace")
local Protocol = require("./api/Protocol")
local Observer = require("./api/Observer")
local Policy = require("./api/Policy")
local Store = require("./replication/Store")
local Transport = require("./api/Transport")
local Trust = require("./api/Trust")
local Types = require("./types")
local View = require("./api/View")

--[[
	Does: answers whether this require is inside a running game that has an endpoint to be: `game`
	      is an Instance, `RunService:IsRunning()` is true, and this is a server or a client with a
	      `LocalPlayer`. False under lune, in Studio's Edit mode, and while a playtest is paused.
	Effects: none of its own. Its answer decides the one side effect of requiring this module: when
	         true, the line below calls `Driver.install`, which builds the transport, connects it to
	         the remotes and to `PostSimulation`, and on a client waits for the server's remotes.
	On error: none.
	Requires: none. It runs once, when the module loads.

	Requiring netweave inside a running game installs the transport. There is nothing to configure
	and no step to remember: a game that declared its channels correctly has already said
	everything the transport needs, and an install call in every game would be a step to forget.

	The guard is a check rather than a `pcall`, so that a genuine failure inside `install` is loud.
	Under lune there is no `game`, and the whole transport is testable there because Roblox lives
	behind `Link` and `Recipients` (`tests/transport_runtime.luau`).

	~~`typeof(game) == "Instance"` was the whole guard.~~ Studio's Edit DataModel is an Instance too,
	and it answers `IsClient` with no server behind it: the install took `Link`'s client branch,
	yielded thirty seconds on `WaitForChild("NETWEAVE")` and then asserted, so a test runner working
	in Edit mode could not require anything that imports netweave (issue #15; measured there as
	`IsEdit=true IsRunning=false IsServer=false IsClient=true`).

	Two questions, because each one alone gets a case wrong:

	  - **Is the game running?** False in Edit mode, which is the measured case. Alone it lets
	    through a plugin's `RunService:Run()`, which makes the Edit DataModel run while it is still
	    a client with no server, and that is the same thirty-second wait.
	  - **Is there an endpoint to be?** A server, or a client that has a `LocalPlayer` — which a real
	    client has before its first script runs. Alone it would not need the first question on a
	    solo Edit session, but a Team Create Edit session is recalled to have a `LocalPlayer`
	    (inferred, not measured), and the first question is the one with a measurement behind it.

	What `IsRunning` costs: it is also false while a playtest is paused, so a *first* require made at
	that moment — from the command bar or a plugin, since the game's own scripts are not running —
	installs nothing, and a later `send` raises the "none is installed" message instead of sending.
	Accepted, because the alternative is the hang, and that message names what happened.

	Declaring, validating and attaching handlers all work with no transport, which is what a unit
	test wants from Edit mode and what lune already gets (`tests/editmode_runtime.luau`).

	**A second copy of this module on one side does not get past the install** (`PLAN-M6` D-19): it
	raises, and since the install is this module's own top level, the raise is the `require`'s. The
	copy is told by a marker under the reliable remote, not by anything in this file — a second copy
	has its own locals (`src/transport/Link.luau` says what the marker is and what was weighed
	against it). Edit mode and lune never reach it, because `live` answers false first.
]]
local function live(): boolean
	if typeof(game) ~= "Instance" then
		return false
	end

	local RunService = game:GetService("RunService")

	if not RunService:IsRunning() then
		return false
	end

	return RunService:IsServer() or game:GetService("Players").LocalPlayer ~= nil
end

if live() then
	Driver.install()
end

local nw = {}

--[=[
	@prop milestone string
	@within netweave

	Which milestone this build is. `"M6"`.

	It moves when the **plan** for the next milestone appears, not when that milestone's code lands,
	because the question this answers is "what was the tree doing when it produced that number" and
	a tree with `PLAN-M4.md` in it is doing M4. `master` ~~still says M3, because that is where M3
	is~~ says the last milestone that closed, because that is where it is.

	~~netweave has no release versions yet, so this is the coarsest true thing it can say about
	itself~~ Releases are git tags since `v1.0.0-beta.1` (`PLAN-M6` D-20), and a build between two
	tags is neither of them, so this is still the coarsest true thing a build can say about itself,
	and it exists because something else needed it to be true: the benchmark writes the
	subject of every run into the run document, and it wrote `"M2"` for the whole of M3, because the
	string was typed into the harness rather than read from the library. A results file that
	misattributes its own subject is worse than one with no attribution — it is evidence for the
	wrong thing (`CLAUDE.md` §5). Read this instead of typing it.

	:::note
	The wire format has its own version, which is not this one and moves for different reasons. See
	`docs/WIRE-FORMAT.md` and `nw.protocol()`.
	:::
]=]
nw.milestone = "M6"

--[=[
	@prop types Types
	@within netweave

	The type vocabulary. One declaration yields the payload type, the validation and the
	serialisation.
]=]
nw.types = Types

--[=[
	@prop audience Audience
	@within netweave

	Who a `state` or `event` reaches. Guarantee G3.
]=]
nw.audience = Audience

-- Channel classes -------------------------------------------------------------------------------

nw.command = Channel.command
nw.intent = Channel.intent
nw.signal = Channel.signal
nw.query = Channel.query
nw.state = Channel.state
nw.event = Channel.event

--[=[
	@prop replicate (spec) -> Channel
	@within netweave

	Server-to-client state, sent as **changes** against what each client already has. The seventh
	class, and the one the server never calls: its `store` is the only way in.

	:::caution
	The value a handler receives is **frozen**: it is this client's baseline, and the next change is
	applied to it. `table.clone` it if you need one to write to.
	:::

	See `docs/DESIGN-API.md` §3, "Replication is a seventh class, not `state` growing up".
]=]
nw.replicate = Channel.replicate

--[=[
	@prop store Store
	@within netweave

	Where the game keeps what `nw.replicate` replicates. `nw.store.of` for a plain table,
	`nw.store.charm` for a Charm atom, `nw.store.replica` for ReplicaService.

	netweave never requires either library, and asks nothing of them either: a store is a shape
	rather than a dependency, and anything with `subjects()` and `read(subject)` is one.
]=]
nw.store = Store

-- Policies --------------------------------------------------------------------------------------

nw.policy = Policy.policy
nw.all = Policy.all
nw.allow = Policy.allow
nw.deny = Policy.deny

-- Trust -----------------------------------------------------------------------------------------

nw.validate = Trust.validate

-- Rejections ------------------------------------------------------------------------------------

nw.observe = Observer.observe

--[=[
	@within netweave
	@function diagnostics
	@return Observer.Diagnostics

	Every refusal since the counters were last reset, by channel and stage.

	```lua
	for channel, stages in nw.diagnostics().channels do
		for stage, tally in stages do
			print(channel, stage, tally.count, tally.bytes)
		end
	end
	```

	The console goes quiet after a few reports per channel and stage so a flood does not become the
	outage, which makes this the only way to answer "is this channel refusing more than it was" —
	the question that separates a bug from an attack.
]=]
nw.diagnostics = Observer.diagnostics

-- Settings --------------------------------------------------------------------------------------

--[=[
	@within netweave
	@function configure
	@param settings Config.Settings

	Global settings, in the shape ESLint made familiar.

	```lua
	nw.configure({
		rules = {
			budget = "warn",     -- a sender over its declared rate
			authorize = "error", -- with a traceback, and suppressed like any other
			handler = "warn",
		},
		limits = { queueCapacity = 512 },
	})
	```

	Call it before declaring channels: limits are read when the transport builds the thing they
	limit, and a queue that already exists keeps the capacity it was created with.

	:::caution `"off"` is discouraged, and it is not an off switch
	No severity turns enforcement off. A packet refused at `budget` is refused whatever `budget` is
	set to — `"off"` silences netweave's console output for that stage and nothing else, and
	callbacks attached with [netweave.observe] keep receiving it.

	Reach for `"off"` when a stage is *expected* to fire in normal play and the log is drowning
	something else out — a `signal` channel that refuses under load by design, say. Reaching for it
	because a warning is annoying removes the only notice a game gets that it is dropping traffic,
	which is the failure `RESEARCH §3.7-K` documents in Warp and the reason these defaults are on.
	:::

	:::caution
	It writes state the whole library reads afterwards, and one thing [Config.configure] does not: a
	`contextGuard` that is set is pushed into `Context`, switching the expired-`ctx` check on or off
	from the next packet. It returns the settings now in force, frozen. A call that raises has
	applied nothing.
	:::

	@error "nw.configure ..." -- every refusal [Config.configure] lists: an unknown setting, rule or limit, a value of the wrong kind, a limit outside its range
]=]
--[[ `S` alone, not `S & Config.Settings`. The intersection reads correctly and rejects every call:
     Luau binds `S` to the argument's own type and then wants the intersection to be exactly that,
     so a settings table that omits any optional field — which is all of them — fails. The names and
     the value types are both checked by `CheckedSettings`, which says what is wrong in one line
     rather than eight. ]]
nw.configure = function<S>(settings: S): Config.CheckedSettings<S, Config.Snapshot>
	Config.configure(settings :: any)

	--[[
		`contextGuard` is applied here rather than read inside `Context` because the guard is
		checked once per packet and `Config` would be a second table index on that path. Pushing it
		at configure time keeps the read side a single upvalue, which is what `CLAUDE.md` §4 asks
		of anything the receive loop touches.
	]]
	local guard = Config.contextGuard()

	if guard ~= nil then
		Context.setGuarded(guard)
	end

	--[[ The declared return is a type function the analyzer cannot reduce while `S` is free, so the
	     cast is the only way to say "this is that". The type function is in the signature for its
	     `error()`, which is what rejects a misspelled rule at the call site; the value handed back
	     is a plain snapshot either way. ]]
	return Config.snapshot() :: any
end

--[=[
	@within netweave
	@prop config { snapshot: () -> Snapshot, describe: () -> { Described } }
	@within netweave

	The settings themselves: `nw.config.snapshot()` for what is in force, `nw.config.describe()`
	for every rule with its default and one line on what it reports. [netweave.configure] is how
	they change.

	:::note
	~~`nw.config` is the `Config` module.~~ Since `PLAN-M6` phase 2 it is a frozen table of those two
	functions and nothing else. It was the module itself, unfrozen, so one assignment through the
	public, typed table — `nw.config.severityOf = function() return "off" end` — silenced every rule
	with no cast, and `nw.config.reset()` threw a game's configuration away (M4 report finding 9; M6
	audit API-8, M6-47).
	:::
]=]
nw.config = table.freeze({
	snapshot = Config.snapshot,
	describe = Config.describe,
})

--[=[
	@within netweave
	@function namespace
	@param name string
	@param channels D -- a table of channels
	@return Views<D> -- `.server` and `.client`, typed per channel class

	Declares a namespace and returns its two directional views.

	```lua
	local combat = nw.namespace("combat", {
		fireWeapon = nw.command({ ... }),
	})

	combat.server.fireWeapon:listen(function(ctx, shot) end)
	combat.client.fireWeapon:send(shot)
	```

	The views are typed per channel class: a `command` has `listen` on the server and `send` on the
	client, and neither has the other. `combat.server.fireWeapon:send(...)` is an analysis error,
	not a runtime check — guarantee G6.

	:::caution
	It writes onto the channel records passed in — each one's `key` and `qualified` name — and
	registers the namespace until the process ends. It reads the calling module's name with
	`debug.info`, to refuse a declaration under `ServerScriptService` or `ServerStorage`. It has to
	run before the protocol is sealed; [Namespace.declare] says what seals it.
	:::

	@error "nw.namespace ..." -- every refusal [Namespace.declare] lists: a name that is not a usable string, a second namespace of the same name, a server-only module, a declaration after the seal, a field that is not a channel, a channel already in a namespace, no channels at all
]=]
function nw.namespace<D>(name: string, channels: D): View.Views<D>
	--[[ Level 2 is the module calling `nw.namespace`: its full name on Roblox, a path under lune.
	     `Namespace.declare` refuses the two prefixes a client can never require (`PLAN-M5` D-7). ]]
	local source = debug.info(2, "s")

	return (Namespace.declare(name, channels :: any, source) :: any) :: View.Views<D>
end

--[=[
	@within netweave
	@function protocol
	@return Protocol

	The agreed protocol: an FNV-1a hash over every channel's name, class and **lowered schema**, plus
	the names themselves in id order.

	Both peers compute this independently and the client sends its hash as the first packet it ever
	sends. A peer whose hash differs is refused at stage `"protocol"` from that point on — every
	packet between them would otherwise decode as a different channel, successfully, and be handed
	to a handler as a well-formed payload (`docs/WIRE-FORMAT.md` §4).

	:::note
	The hash deliberately ignores `rate`, `burst`, `maxBytes`, `authorize`, `audience` and
	`unreliable`. Those are one side's policy, and a hash that moved when a server tuned a rate limit
	would force a client redeploy for a server-side edit.
	:::

	:::caution
	The first call seals the protocol if nothing has yet: every channel gets its id, and `nw.namespace`
	raises from then on. The table returned is frozen, and it is the same one on every call.
	:::
]=]
nw.protocol = Namespace.protocol

--[=[
	@within netweave
	@function signature
	@return string

	The text the protocol hash is taken over: every channel, in id order, with its class and the
	shape its schema lowered to.

	```lua
	print(nw.signature())
	--> combat.fireWeapon|command
	--> data=static/14/14/0:struct(origin:vector3(...)seq:number(storage=u16;...))
	```

	A hash that differs tells you *that* two builds disagree and nothing about where. Print this on
	both sides and diff it: the line that differs is the declaration that differs. That is the whole
	affordance, and without it "the hashes do not match" is a dead end.

	:::caution
	It seals the protocol if nothing has yet, as [netweave.protocol] does, so `nw.namespace` raises
	after it. The text is rebuilt on every call, with a search per channel, so it is for a console
	and not for a loop.
	:::
]=]
nw.signature = function(): string
	local protocol = Namespace.protocol()
	local byName: { [string]: any } = {}

	for _, qualified in protocol.names do
		byName[qualified] = Namespace.channelByName(qualified)
	end

	return Protocol.signature(protocol.names, byName)
end

--[=[
	@type Trusted<T> T
	@within netweave

	A value that has passed the checks its channel declares.
]=]
export type Trusted<T> = Trust.Trusted<T>

--[=[
	@type Untrusted<T> T
	@within netweave

	A value that arrived from a client and conforms to its schema, and nothing more.

	:::caution
	A `signal` handler gets this type through its **named** parameters. One written with an
	unannotated `...` — `function(...) onMenu(...) end` — is handed an untyped pack, and client data
	then reaches a function asking for [netweave.Trusted] with no diagnostic. The analyzer does not
	type the pack and netweave cannot make it; see [Trust.Untrusted] and `docs/DESIGN-API.md` §6.
	:::
]=]
export type Untrusted<T> = Trust.Untrusted<T>

export type Ctx = Context.Ctx
export type Verdict = Policy.Verdict
export type Rejection = Observer.Rejection
export type Stage = Observer.Stage
export type Diagnostics = Observer.Diagnostics
export type Tally = Observer.Tally
export type Protocol = Namespace.Protocol
export type Views<D> = View.Views<D>
export type Severity = Config.Severity
export type Settings = Config.Settings

--[[
	A public value gets a public type (`PLAN-M5` D-3). Until this milestone `nw.policy`'s return,
	`nw.audience.nearby`'s return, `nw.configure`'s snapshot and `nw.store.of`'s result had no name a
	game could write through `nw` — M4-1 found the first three, and `tools/exports` now demands one
	per value family so the list cannot regrow. Every alias below is a name for something a game
	already holds, and none of them widens what it can do with it.
]]

--[=[
	@type Policy<T> Policy<T>
	@within netweave

	What `nw.policy` returns: a policy over a payload `T`, attachable as it is or called with a table
	of options to produce a [Configured].
]=]
export type Policy<T> = Policy.Policy<T>

--[=[
	@type Configured<T> Configured<T>
	@within netweave

	What `nw.all` returns, what a policy called with its options returns, and what `authorize` takes:
	a policy over a payload `T` that attaches and cannot be configured further. Every `nw.Policy<T>`
	is one, so this is the type for a parameter or a field that holds "some policy".
]=]
export type Configured<T> = Policy.Configured<T>

--[=[
	@type Check<T> (ctx: Ctx, payload: T) -> Verdict
	@within netweave

	The per-request half of a policy, for a game that keeps checks as values before wrapping them.
]=]
export type Check<T> = Policy.Check<T>

--[=[
	@type Factory<T> (config: any) -> (Check<T>, ...(() -> ())?)
	@within netweave

	What `nw.policy` takes: the load-time half, returning the check and optionally the server stage.
]=]
export type Factory<T> = Policy.Factory<T>

--[=[
	@type Audience<S> Audience<S>
	@within netweave

	What `nw.audience.*` are and what `audience` takes. `S` is `"everyone"` or `"subset"`, and it is
	what gives a channel `broadcast` or withholds it.

	:::caution
	The name for a value `nw.audience` built — to annotate a local or a parameter that holds one —
	and not a shape to fill in: a table written with these fields is refused by `nw.state`,
	`nw.event` and `nw.replicate`, at analysis and at load.
	:::
]=]
export type Audience<S> = Audience.Audience<S>

--[=[
	@type Store Store
	@within netweave

	What `nw.store.of`, `nw.store.charm` and `nw.store.replica` return, and what `replicate` takes.
]=]
export type Store = Store.Store

--[=[
	@type Observer (rejection: Rejection) -> ()
	@within netweave

	What `nw.observe` takes.
]=]
export type Observer = Observer.Observer

--[=[
	@type Snapshot Snapshot
	@within netweave

	What `nw.configure` and `nw.config.snapshot()` return: the settings in force, frozen.
]=]
export type Snapshot = Config.Snapshot

--[=[
	@type Described Described
	@within netweave

	One row of `nw.config.describe()`.
]=]
export type Described = Config.Described

--[=[
	@type Rules Rules
	@within netweave

	The `rules` section of a settings table: a severity per rule.
]=]
export type Rules = Config.Rules

--[=[
	@type Limits Limits
	@within netweave

	The `limits` section of a settings table: a number per limit.
]=]
export type Limits = Config.Limits

--[[
	The modules behind `nw.internal` are frozen here, where the package is assembled, so that a
	reach into them can call and cannot replace: until `PLAN-M6` phase 2 `nw.internal.config` was
	the live `Config` table, and `nw.internal.observer.setSink`'s neighbours could be overwritten as
	easily as called (M4 report finding 9; M6 audit API-8, M6-47). Here and not at each module's
	return, because a module required on its own by a test is the same table either way, and this is
	the one place that knows which modules the package exposes. No module writes its own fields
	after load — measured by grep, and by the suite running against frozen tables.
]]
for _, module: any in { Config, Transport, Context, Observer, Namespace, View } do
	if not table.isfrozen(module) then
		table.freeze(module)
	end
end

--[=[
	@prop internal unknown
	@within netweave
	@private

	The seams M2 attaches to, and the resets the test suite needs. Not part of the public surface:
	everything here either belongs to a milestone that has not landed or exists to undo state that
	a game has no reason to undo.

	:::note
	Typed `unknown`, so reaching in takes a cast — `(nw.internal :: any).observer` — and the cast is
	the line a reviewer sees. It was typed in full and needed none, so a game could switch off its own
	library with no mark in its source but a name that says internal (M6 audit API-8, M6-47). The
	modules behind it are frozen: they can be called, not changed.
	:::
]=]
nw.internal = (
	table.freeze({
		config = Config,
		transport = Transport,
		context = Context,
		observer = Observer,
		namespaces = Namespace,
		view = View,
	}) :: any
) :: unknown

return table.freeze(nw)
