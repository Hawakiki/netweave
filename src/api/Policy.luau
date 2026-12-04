--!strict
--!optimize 2

--[=[
	@class Policy

	What a channel is allowed to do, written once and attached to the declaration.

	```lua
	-- shared/Policies.luau
	local policy = {}

	policy.alive = nw.policy(function()
		return function(ctx)
			if not ctx.humanoid or ctx.humanoid.Health <= 0 then
				return nw.deny("dead")
			end
			return nw.allow()
		end
	end)

	policy.originNearCharacter = nw.policy(function(config)
		local maxStuds = config.maxStuds or 8

		return function(ctx, shot)
			local root = ctx.character and ctx.character.PrimaryPart
			if not root then
				return nw.deny("no character")
			end
			if (shot.origin - root.Position).Magnitude > maxStuds then
				return nw.deny("origin detached")
			end
			return nw.allow(shot)
		end
	end)

	return policy
	```

	Two stages: the outer function runs once at load, the inner runs per request. The structural
	idea comes from Flamework (`RESEARCH §3.5-S3`); what differs is the attachment point. Flamework
	declares the guard as middleware in `createServer({ middleware })`, so answering "what is enforced
	here" means reading the server setup rather than the handler. netweave attaches it to the channel
	declaration, so the answer is one line.
]=]

--[[
	R-3 is the risk this module is written against: an authorization callback per packet, plus
	context setup, could erase the codec's advantage entirely and hand the argument to "just use a
	RemoteEvent" — which M0 already showed is faster for small payloads.

	So nothing here allocates per request. The verdict is a single shared record (see `allow`),
	`all` resolves its members at declaration time into a flat array, and the context is the
	reused per-player one from `Context`.
]]

local Context = require("./Context")

local Policy = {}

--[=[
	@interface Verdict
	@within Policy
	.ok boolean
	.value any -- what the handler receives, when a policy narrowed or replaced the payload
	.reason string? -- why, when refused. Reaches `nw.observe` as `Rejection.reason`

	:::caution
	The verdict is a **shared record**, refilled by every `allow` and `deny`. It is read
	immediately by whatever called the policy and is invalid once the next policy runs. Never
	retain it, and never yield inside a policy.
	:::
]=]
export type Verdict = {
	ok: boolean,
	value: any,
	reason: string?,
}

--[=[
	@type Check<T> (ctx: Ctx, payload: T) -> Verdict
	@within Policy

	The per-request half of a policy: the function the outer stage returns.
]=]
export type Check<T> = (ctx: Context.Ctx, payload: T) -> Verdict

--[=[
	@type Stage () -> ()
	@within Policy

	The server-only half a factory may return second. Runs once, on the server, when the protocol
	is sealed — before any packet decodes, and never on a client — so it is where a policy reaches
	the module that exists on one side only (`PLAN-M5` D-5).
]=]
export type Stage = () -> ()

--[=[
	@type Factory<T> (config: any) -> (Check<T>, Stage?)
	@within Policy

	The load-time half. Receives whatever the policy was configured with, or an empty table when
	it was used bare, and returns the per-request check — and, optionally, the server stage.
]=]
--[[ A variadic tail rather than `(Check<T>, Stage?)`: a return pack of one value is not a subtype
     of a pack of two, so the fixed spelling refused every factory that returns the check alone —
     measured as 35 diagnostics across `api_ok` and `api_reject` the moment it was written. ]]
export type Factory<T> = (config: any) -> (Check<T>, ...Stage?)

--[=[
	@type Policy<T> Check<T>
	@within Policy

	A policy is usable in two forms, and both appear in real declarations:

	```lua
	authorize = policy.alive,                                  -- bare, default configuration
	authorize = policy.originNearCharacter({ maxStuds = 12 }), -- reconfigured
	```

	Bare, it already is the per-request check. Called, it produces a differently configured one.
]=]
--[[
	Two aliases rather than one recursive intersection.

	`Policy<T>` used to be a `typeof(setmetatable(…))` alias, which enforces the argument *count* of a
	reconfiguration and nothing about variance — so `nw.all(alive, ownsSlot)`, one payload-agnostic
	policy composed with one that names its request, was refused in every spelling (M4 report finding
	43; `PLAN-M5` phase 3). An intersection fixes that, because a function type is contravariant in
	its parameters and `Check<any>` is then usable where `Check<Equip>` is wanted.

	Written recursively — `Record<T> & ((config: any) -> Policy<T>)` — it takes `Channel`'s type
	functions down with `type functions do not currently support types of the form '*error-type*'`,
	measured. So the call returns the record: a *reconfigured* policy is a `Configured<T>`, which is
	what everything here accepts, and `Policy<T>` is that record plus the one call that produces one.
	Calling a configured policy again was never a shape anyone wrote.

	`nw.all` returns the record as well, not `Policy<T>` (issue #8). A composition has no factory to
	hand a configuration to, so its call raises every time; typed `Policy<T>`, `nw.all(alive)({})`
	passed analysis and failed at load. The value still carries the metatable — `callable` builds
	both — because the runtime message is what a game without the analyzer reads.
]]

--[=[
	@interface Configured<T>
	@within Policy
	.__nwCheck Check<T> -- private: the function the transport calls
	.__nwStages { Stage } -- private: the server stages it carries

	A policy that is ready to attach and takes no further configuration: what calling a policy with
	its options returns, and what [Policy.all] returns. It goes wherever a policy goes — `authorize`,
	or another [Policy.all] — and has no call.

	Every [Policy] is one, so a parameter typed `Configured<T>` accepts a policy in either form.
]=]
export type Configured<T> = {
	__nwCheck: (ctx: Context.Ctx, payload: T) -> Verdict,
	__nwStages: { Stage },
}

export type Policy<T> = Configured<T> & ((config: any) -> Configured<T>)

--[=[
	@type Composed<A, B, C, D, E, F, G, H> T
	@within Policy

	@error "nw.all takes policies, and argument N is not one ..." -- an argument's type has no `__nwCheck` function: a bare function, a number, a schema, a policy that may be nil

	The request type a composition takes: what [Policy.all]'s first eight arguments each ask of the
	request, intersected. Applied for you by `nw.all`; a position that was not passed is `unknown`.

	```lua
	nw.all(policy.alive, policy.ownsSlot)   -- Configured<Equip>: only ownsSlot names its request
	nw.all(policy.alive, policy.alive)      -- Configured<any>: neither does
	```

	A member whose check takes no request, or takes it as `any` or `unknown`, asks nothing and adds
	nothing. Two members written for different payloads give the intersection of both, which no
	channel's `data` satisfies — so the mismatch is reported where the composition is attached, by
	`nw.command` or `nw.query`, and names the field.

	:::caution
	A `type function`: the analyzer evaluates it at each `nw.all(...)` call and nothing runs in the
	game. The error is a type error at that line, under Luau's new type solver only. A member typed
	`any` is passed over without one, and [Policy.all]'s own runtime check is what refuses a value
	that is not a policy there.
	:::
]=]
--[[
	Reads `__nwCheck` through the intersection a bare policy is, for the reason `carrierOf` gives in
	`src/types/init.luau`: to a type function `Policy<T>` is not a table. Written out here rather
	than shared because a type function body reaches nothing but the `types` library.

	`any` when no member names a request, not `unknown`: `Configured<T>` is invariant in `T`, so a
	`Configured<unknown>` could not be annotated `nw.Configured<Kit>`, which is what a composition
	of payload-agnostic policies has always been allowed to be.
]]
-- selene: allow(undefined_variable)
export type function Composed(a: type, b: type, c: type, d: type, e: type, f: type, g: type, h: type)
	local request: type? = nil
	local members: { type } = { a, b, c, d, e, f, g, h }

	for index, member in members do
		--[[ `unknown` is a position nothing was passed in; `any` is a policy built where the
		     analyzer could not follow, which the runtime check answers for. ]]
		if member:is("any") or member:is("unknown") then
			continue
		end

		local carrier = member

		if member:is("intersection") then
			for _, part in member:components() do
				if part:is("table") and part:readproperty(types.singleton("__nwCheck")) then
					carrier = part
				end
			end
		end

		local check = if carrier:is("table") then carrier:readproperty(types.singleton("__nwCheck")) else nil

		if not check or not check:is("function") then
			error(
				"nw.all takes policies, and argument "
					.. tostring(index)
					.. " is not one. Every argument has to come from nw.policy or from another nw.all "
					.. "— nw.all(policy.alive, policy.ownsSlot({ slots = 3 })) — because a policy "
					.. "carries the check netweave calls. A bare function is not one: wrap it as "
					.. "nw.policy(function() return theFunction end). A policy that may be nil is "
					.. "not one either: decide which it is before the declaration."
			)
		end

		local taken = ((check :: type):parameters().head or {}) :: { type }
		local each = taken[2]

		if each and not each:is("any") and not each:is("unknown") and each ~= request then
			request = if request then types.intersectionof(request, each) else each
		end
	end

	return request or types.any
end

--[[
	One record for every verdict in the process. A policy returns it, the caller reads `ok`,
	`value` and `reason` into locals before doing anything else, and the next policy overwrites it.

	The alternative — a fresh table per verdict — is one allocation per policy per packet, which on
	a `command` at 20 Hz across 50 players is a thousand tables a second doing nothing.
]]
local VERDICT: Verdict = {
	ok = true,
	value = nil,
	reason = nil,
}

--[=[
	@within Policy
	@function allow
	@param value any? -- the payload to hand onward, if this policy narrowed it
	@return Verdict

	Approves the request.

	```lua
	return nw.allow()          -- unchanged
	return nw.allow(clamped)   -- the handler receives `clamped`
	```

	Passing a value is how a policy becomes a *narrowing* step rather than only a gate: clamp a
	number, ~~resolve an id to the object it names,~~ drop a field the caller must not set.

	:::caution
	**The value has to be one the channel's own schema accepts**, and nothing checks that it is.
	The handler's parameter is typed from the channel's `data` — `Trusted<T>` — whatever was passed
	here, and what is passed here is what the handler is called with: `nw.allow("x")` on a channel
	of structs hands the handler a string typed as the struct, and `nw.allow({ slot = 99 })` on a
	`t.u8(0, 8)` field hands it a 99. So a policy narrows *within* the payload: the same fields,
	each still inside what its type declares. "Resolve an id to the object it names" used to be
	suggested here and is the one thing this cannot do — the object is not the payload's type —
	so do it in the handler. The brand says a value was decoded against the schema and passed the
	policy; what the policy then hands on is the policy's own word (M6 audit, `M6-33`).
	:::

	:::caution
	It returns the one shared [Policy.Verdict] record after overwriting it, so an earlier verdict
	still held is now this one.
	:::
]=]
--[[
	**Why the value is not checked against the schema again.** Measured for `M6-33`: a policy on
	`t.struct({ slot = t.u8(0, 8) })` returned `nw.allow({ slot = 1003, admin = true })` and the
	handler, typed `Trusted<{ slot: number }>`, was called with it. A second `check` before the
	handler would refuse that spelling and close nothing: the same policy can write
	`request.slot = 1003` and return `nw.allow()`, with no value to check and the same result. The
	policy is the game's own code holding the payload by reference, so the only honest statement is
	about what the brand means, and that is the caution above.

	The type cannot carry it either. `Verdict` is one shared record for every channel in the
	process, so it has no payload parameter to bind `value` to, and giving it one means a verdict
	type per channel through `Check<T>`, `Policy<T>` and every policy a game has written.
]]
function Policy.allow(value: any?): Verdict
	VERDICT.ok = true
	VERDICT.value = value
	VERDICT.reason = nil
	return VERDICT
end

--[=[
	@within Policy
	@function deny
	@param reason string -- reaches `nw.observe` verbatim, so make it greppable
	@return Verdict

	Refuses the request. The handler does not run, and a rejection is emitted at stage
	`"authorize"`.

	```lua
	return nw.deny("origin detached")
	```

	:::note
	The reason is developer-facing telemetry, not a message for the player. It is never sent back
	over the wire — telling a client *why* it was refused is how an attacker maps your checks.
	:::

	:::caution
	It returns the one shared [Policy.Verdict] record after overwriting it, so an earlier verdict
	still held is now this one. `reason` is not checked: what is passed is what is reported.
	:::
]=]
function Policy.deny(reason: string): Verdict
	VERDICT.ok = false
	VERDICT.value = nil
	VERDICT.reason = reason
	return VERDICT
end

--[[
	Does: calls a policy's factory with `config` and returns what it built: the per-request check,
	      and a list holding the server stage if the factory returned one, empty if it did not.
	Effects: runs the factory, which is game code. Nothing of netweave's is written.
	On error: raises at level 3 when the factory's first return is not a function, or its second is
	          neither nil nor a function. Whatever the factory itself raises goes through
	          unchanged. Game source, never wire data.
	Requires: `factory` is a function, and `config` a table: both callers check before calling.

	Runs a factory and checks the shape of what came back. Shared by the bare form and the
	configured one, so the two cannot drift on what a second return means.
]]
local function build<T>(factory: Factory<T>, config: any): (Check<T>, { Stage })
	local check, stage = factory(config)

	if type(check) ~= "function" then
		error(
			`a policy factory returns the per-request function, and this one returned {typeof(check)}. `
				.. `The two stages are the point: nw.policy(function(config) --[[ once ]] return `
				.. `function(ctx, value) --[[ per request ]] return nw.allow() end end).`,
			3
		)
	end

	if stage ~= nil and type(stage) ~= "function" then
		error(
			`a policy factory's second return is its server stage, a function run once on the server `
				.. `when the protocol is sealed, and this one returned {typeof(stage)}. Write it as `
				.. `return check, function() --[[ server only, once ]] end — or return the check alone.`,
			3
		)
	end

	return check, if stage then { stage } else {}
end

--[[
	Does: builds the value a game holds as a policy: a table carrying the check as `__nwCheck` and
	      the stages as `__nwStages`, with a metatable that makes it callable. Calling it with a
	      table of options runs `factory` again and returns a new policy configured with them.
	      `factory` nil is a composition from `Policy.all`, which cannot be configured.
	Effects: none at build beyond the two tables. The table returned is not frozen, and it keeps
	         `stages` by reference. A call runs the factory, which is game code.
	On error: none at build. The call raises at level 2, which is the line that called the policy:
	          when there is no factory, and when the argument is neither nil nor a table. It also
	          raises whatever `build` raises.
	Requires: `check` is a function, and `stages` a list of functions.
]]
local function callable<T>(check: Check<T>, factory: Factory<T>?, stages: { Stage }): Policy<T>
	local self = { __nwCheck = check, __nwStages = stages }

	return (
		setmetatable(self, {
			__call = function(_, config: any): Configured<T>
				if not factory then
					error(
						"this policy takes no configuration, so calling it with a table does nothing "
							.. "but build another one. Attach it directly — authorize = policy.alive — "
							.. "without the parentheses. A policy that should take options declares "
							.. "them in its factory: nw.policy(function(config) ... end).",
						2
					)
				end

				if config ~= nil and type(config) ~= "table" then
					error(
						"a policy is configured with a table of options, got "
							.. type(config)
							.. ". Write it as policy.originNearCharacter({ maxStuds = 12 }) — the "
							.. "table reaches the factory's `config` parameter.",
						2
					)
				end

				local configured, built = build(factory, config or {})
				return callable(configured, factory, built)
			end,

			__metatable = "netweave.Policy",
		}) :: any
	) :: Policy<T>
end

--[=[
	@within Policy
	@function policy
	@param factory (config: any) -> (ctx: Ctx, payload: T) -> Verdict
	@return Policy<T>

	Declares a policy. The outer function runs once, now; the one it returns runs per request.

	```lua
	policy.ownsSlot = nw.policy(function(config)
		local slots = config.slots or 3           -- once
		return function(ctx, slot)                -- per request
			return slot < slots and nw.allow() or nw.deny("no such slot")
		end
	end)
	```

	Do the expensive part in the outer function: read configuration, build lookup tables. Whatever
	the inner function closes over is paid for once.

	**The outer function runs on both sides**, because the declaration file is required by both, so
	it is not where a server-only module is reached. That is the third piece, the **server stage**:
	a second function the factory may return, run once on the server when the protocol is sealed,
	before any packet decodes, and discarded on the client.

	```lua
	policy.canAfford = nw.policy(function()
		local wallet: Wallet? = nil                               -- filled by the stage, server only

		return function(ctx, offer)                               -- per request, server only
			local held = (wallet :: Wallet).goldOf(ctx.player)
			return held >= offer.gold and nw.allow() or nw.deny(`holds {held}`)
		end, function()                                            -- once, at seal, server only
			wallet = require(game:GetService("ServerStorage").Wallet)
		end
	end)
	```

	A policy attached to two channels runs its stage once. ~~A stage that raises or yields fails the
	seal with the policy's channel in the message.~~ A stage that raises or yields **closes the
	channels this policy is attached to**: every request on them is refused, with a reason naming the
	channel and the failure, and the failure is reported once at `handler` — because a check that runs
	before its stage did would be a policy deciding on nothing. The other channels are served, and no
	batch is lost to it (`PLAN-M6` phase 2, M6-31).

	:::caution
	The inner function must not yield. It runs inside the receive loop, holding a `ctx` that is
	recycled the moment it returns; since `PLAN-M5` a yield across another packet of the same player
	is reported at `authorize`.
	:::

	:::caution
	`factory` is called here, once, with an empty table, before this returns — and once more for each
	reconfiguration. What it raises is raised from this call.
	:::

	@error "nw.policy takes a factory that returns the per-request check, got ..." -- `factory` is not a function
	@error "a policy factory returns the per-request function, and this one returned ..." -- the factory's first return is not a function
	@error "a policy factory's second return is its server stage ..." -- the factory's second return is neither nil nor a function
]=]
function Policy.policy<T>(factory: Factory<T>): Policy<T>
	if type(factory) ~= "function" then
		error(
			`nw.policy takes a factory that returns the per-request check, got {typeof(factory)}. `
				.. `Write it as: nw.policy(function(config) return function(ctx, value) return `
				.. `nw.allow() end end). The outer function runs once at load; the inner one runs per `
				.. `request.`,
			2
		)
	end

	local check, stages = build(factory, {})

	return callable(check, factory, stages)
end

--[[ The reason a composition gives for a member that returned something other than a verdict.
     Constant, because the check runs per request, and it says what to write instead. ]]
local NOT_A_VERDICT = "a policy in nw.all returned something other than a verdict; return nw.allow() "
	.. "or nw.deny(reason) from every check"

--[=[
	@within Policy
	@function all
	@param ... Configured<T> -- a policy, bare or reconfigured; evaluated left to right
	@return Configured<Composed<...>> -- attachable as `authorize` or to another `nw.all`; it cannot be called

	Every policy must allow. The first denial wins and the rest do not run.

	```lua
	authorize = nw.all(policy.alive, policy.originNearCharacter({ maxStuds = 12 })),
	```

	A value passed to [Policy.allow] is threaded onward, so policies compose as a narrowing
	pipeline: the second sees what the first approved, not what arrived.

	A member allows only with a verdict whose `ok` is exactly `true` — what [Policy.allow] returns —
	the same rule a bare policy is held to. Anything else a member returns, `{ ok = "yes" }` or
	nothing at all, is a denial. ~~A member's `ok` was read as truthy~~, so until `PLAN-M6` phase 2 a
	verdict refused bare was admitted once wrapped (M6-30).

	:::caution
	The composition takes no configuration: configure the members, not the result.
	`nw.all(policy.alive)({ ... })` is a type error, and raises at load where nothing checks types.
	:::

	:::note
	Order is the cheap check first. `policy.alive` reads one property; a distance check reads a
	character, then a part, then subtracts two vectors. Under a flood that difference is the whole
	cost of the channel.
	:::

	:::caution
	**Eight members are typed; any number run.** The request type of the composition — what
	`nw.command` holds against its `data` — is worked out from the first eight arguments
	([Policy.Composed]). A ninth and later member is composed and runs like the rest, and its
	request type is not asked: a policy written for another payload is not noticed there. Nest
	the compositions — `nw.all(nw.all(a, b), c)` — to keep every member in view.
	:::

	@error "nw.all composes policies and was given none ..." -- called with no arguments
	@error "nw.all takes policies; argument ... is a ..." -- an argument that did not come from `nw.policy` or `nw.all`
	@error "this policy takes no configuration ..." -- the result was called; raised by that call, not by `nw.all`
]=]
--[[
	Does: the runtime half of `nw.all`. Reads every argument, flattens the members' checks into one
	      array and their server stages into one list, and returns a policy whose check runs the
	      members in order. Its type is given to it below, as `Policy.all`
	Effects: none at build beyond the tables it returns; the composition keeps each member's check
	         by reference and copies each member's stages
	On error: raises at level 2, which is the game's `nw.all(...)` line: for no arguments, and for
	          an argument that is not a policy — a nil among them, which is why this takes `...`
	          and counts with `select("#")` rather than naming eight parameters. Game source, never
	          wire data
	Requires: none
]]
local function all(...: any): any
	local count = select("#", ...)

	if count == 0 then
		error(
			"nw.all composes policies and was given none. Pass the ones this channel needs — "
				.. "nw.all(policy.alive, policy.ownsSlot) — or attach the single policy directly "
				.. "rather than wrapping it.",
			2
		)
	end

	--[[ Flattened once, at declaration time: the per-request path walks an array, never a varargs
	     pack and never a nested composition. ]]
	--[[ `table.create` yields `{unknown}` and Luau arrays are invariant, so the cast is the only
	     way to pre-size this rather than growing it element by element. ]]
	local checks: { Check<any> } = (table.create(count) :: any) :: { Check<any> }

	--[[ Every member's stages, in member order, so a composed policy's stages are the members'
	     and `Namespace.runStages` sees the same function for a member attached elsewhere too. ]]
	local stages: { Stage } = {}

	for index = 1, count do
		local member = select(index, ...) :: any

		if type(member) ~= "table" or type(member.__nwCheck) ~= "function" then
			error(
				`nw.all takes policies; argument {index} is a {type(member)}. Every argument has to come `
					.. `from nw.policy — a bare function is not one, because a policy carries the check `
					.. `netweave calls and the shape nw.all composes.`,
				2
			)
		end

		checks[index] = member.__nwCheck

		for _, stage in member.__nwStages do
			table.insert(stages, stage)
		end
	end

	--[[
		Does: the per-request check of the composition. Runs the members' checks in order, handing
		      each the value the one before it allowed, and stops at the first denial. Returns a
		      denial with that member's reason ("denied" if it gave none), or an allow carrying the
		      last value.
		Effects: runs every member up to the first denial, each of which is game code, and overwrites
		         the shared verdict record through `Policy.allow` or `Policy.deny`. Allocates nothing.
		On error: a denial is the verdict returned, and so is a member's verdict that is not one —
		          not a table, or a table whose `ok` is not `true`. What a member raises goes
		          through unchanged, to the transport that called the check.
		Requires: none of the members' verdicts. Each is read before the next member runs, because
		          that member overwrites the shared record.

		`ok == true`, not truthy, and only off a table: the rule `Inbound.decide` applies to the
		verdict this function returns (`PLAN-M3` D-2). The member's verdict was read here with `not
		verdict.ok`, so a member returning `{ ok = "false" }` — refused when attached bare — was
		rewritten into `nw.allow` and admitted once wrapped, and a member returning nothing raised
		in the VM's words (M6 audit API-2, M6-30).
	]]
	local function composed(ctx: Context.Ctx, payload: any): Verdict
		local current: any = payload

		for index = 1, count do
			local verdict: any = checks[index](ctx, current)

			if type(verdict) ~= "table" then
				return Policy.deny(NOT_A_VERDICT)
			end

			--[[ Read out of the shared record before the next policy overwrites it. ]]
			if verdict.ok ~= true then
				return Policy.deny(verdict.reason or "denied")
			end

			if verdict.value ~= nil then
				current = verdict.value
			end
		end

		return Policy.allow(current)
	end

	return callable(composed, nil, stages)
end

--[[
	**Eight generics and a type function, rather than `<T>(...: Configured<T>) -> Configured<T>`.**

	The one-parameter spelling asks the solver to find a single `T` for every member, and it has no
	answer for the shape the documents themselves teach. A check written `function()` or
	`function(ctx)` has no request parameter, so `nw.policy` infers `Policy<any>` for it; unified
	with a policy that names its request, `T` came out as `*error-type* | Menu`, and a spec holding
	an error type cannot be handed to a type function at all — `nw.command({ authorize =
	nw.all(alive, ownsSlot) })` was `Type functions do not currently support types of the form
	'*error-type*'`, on a declaration the runtime accepts and serves (M6 audit, `M6-38`; the same
	limit `tests/tutorial_ok.luau` used to record as "avoid `any` inside `nw.all`").

	So nothing is unified. Each argument is its own generic, and [Composed] reads the request type
	out of each and intersects them. Measured before this was chosen, on luau-lsp 1.70.1:

	  * a generic pack handed to the type function as `(A...) -> ()` works until the last argument
	    is itself a call — `nw.all(alive, ownsSlot({ slots = 3 }))` — and then fails as `unsupported
	    type pack type`, which is the commonest way a composition is written;
	  * mapping an inferred `any` to `unknown` in `nw.policy`'s return turns the error type into `No
	    valid instantiation could be inferred for generic type parameter T`, because `Configured<T>`
	    is invariant in `T`; making its fields `read` clears that and then infers
	    `Configured<unknown>` for a composition that names its request, and stops refusing
	    `local p: nw.Configured<{ y: string }> = nw.all(onlyX)`;
	  * overloads on `nw.policy` are `ambiguous` for the bare shapes.

	Eight, because a type function takes types and not a pack. The ninth argument onward is typed
	`Configured<any>` — still required to be a policy, not folded into the request. The optional
	marks are what let a call pass fewer than eight; an argument left out arrives at [Composed] as
	`unknown`.

	The cast is the price of the body above taking `...`: a nil among the arguments has to be
	counted and refused, and eight named parameters cannot tell a nil from an argument left out.
]]
Policy.all = all :: <A, B, C, D, E, F, G, H>(
	a: A,
	b: B?,
	c: C?,
	d: D?,
	e: E?,
	f: F?,
	g: G?,
	h: H?,
	...Configured<any>
) -> Configured<Composed<A, B, C, D, E, F, G, H>>

--[=[
	@within Policy
	@function stagesOf
	@param policy Configured<T>
	@return { Stage }
	@private

	The server stages a policy carries — its own, or for a composed one its members'. Read by the
	channel at declaration and run by `Namespace.runStages`, once per distinct function.
]=]
function Policy.stagesOf<T>(policy: Configured<T>): { Stage }
	return (policy :: any).__nwStages
end

--[=[
	@within Policy
	@function checkOf
	@param policy Configured<T>
	@return Check<T>
	@private

	Unwraps a policy to the function the transport calls. Deliberately not public: a game that
	reaches for this is running authorization somewhere other than the declaration, which is the
	thing this design exists to prevent.
]=]
function Policy.checkOf<T>(policy: Configured<T>): Check<T>
	return (policy :: any).__nwCheck
end

--[=[
	@within Policy
	@function isPolicy
	@param value any
	@return boolean
	@private
]=]
function Policy.isPolicy(value: any): boolean
	return type(value) == "table" and type((value :: any).__nwCheck) == "function"
end

return Policy
