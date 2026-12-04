--!strict
--!optimize 2

--[=[
	@class View

	The two halves of a namespace. `.server` and `.client` expose the *same* declaration through
	different types: the side that may listen has `listen`, the side that may send has `send`, and
	neither has the other.

	```lua
	-- server.luau
	combat.server.fireWeapon:listen(function(ctx, shot) end)
	combat.server.playerState:publish(subject, state)

	-- client.luau
	combat.client.fireWeapon:send(shot)
	combat.client.playerState:listen(function(state) end)
	```

	Guarantee G6 — direction is a class, not a string field — is a **compile-time** guarantee
	because of this. `combat.server.fireWeapon:send(...)` is not a runtime check that fires in
	production; it is an analysis error that never ships.
]=]

--[[
	`DESIGN-API.md` §7 originally assumed this needed a fallback, because mapping each key of a
	declaration to a *different* type is a mapped type and Luau has none. `spike/inference/` and
	then `spike/declare/views.luau` showed a `type function` can both map a table and branch on a
	singleton tag, so no fallback is needed and G6 survives.

	Three things in here are the result of measurement rather than taste, and each would look
	arbitrary without the note:

	  1. `types.copy` on the incoming type. Calling one type function from another leaves the
	     parameter generic, and `types.intersectionof` on a generic fails to check — the analyser
	     reports it inside netweave's own source, where a user cannot act on it.
	  2. The brand is applied only to tables. `number & { tag }` normalises to `never`, which
	     satisfies every parameter rather than none (`src/api/Trust.luau`).
	  3. Methods take `self` as `unknown`, so they are called with `:`. The view object cannot
	     refer to its own type while it is being built, and `unknown` accepts it without needing to.
]]

local Channel = require("./Channel")
local Context = require("./Context")
local Transport = require("./Transport")

local View = {}

--[[
	The brand is constructed here and in `src/api/Trust.luau`, because a type function body cannot
	call across modules — it has only the `types` library. The two must agree, and
	`tests/api_ok.luau` asserts they do by assigning one to the other.
]]
--[[
	Does: returns the payload type with the brand `name` on it: a table type intersected with
	      `{ [name]: true }`, a union with each of its table components branded, and any other type
	      unchanged. It runs inside the analyzer, not in the game.
	Effects: none. It works on a copy of `payload`.
	On error: none.
	Requires: `name` is `"__nwTrusted"` or `"__nwUntrusted"`, the two names `Trust.luau` uses.

	The same rule as `Trust.luau`'s `branded`, and a copy rather than a call: a type function's body
	cannot reach a value from another module, so `Trust.Trusted` is not callable from in here. The
	two are held together by `tests/api_ok.luau`, which asserts a handler's parameter is assignable
	to `nw.Untrusted<Req?>` — if either copy drifts, that stops compiling.

	Why it handles a union: `T?` is one, and testing `value:is("table")` alone left an optional
	payload unbranded, so a `signal` handed its handler a value that satisfied a `Trusted<Req?>`
	parameter (M4 report). Each table component is branded and the union rebuilt, which keeps the
	brand across the `if r then` a game has to write anyway.
]]
-- selene: allow(undefined_variable)
type function brandedAs(payload: type, name: string): type
	local value = types.copy(payload)

	local function tagged(inner)
		local tag = types.newtable()
		tag:setproperty(types.singleton(name), types.singleton(true))
		return types.intersectionof(inner, tag)
	end

	if value:is("table") then
		return tagged(value)
	end

	if value:is("union") then
		local rebuilt = nil
		local marked = false

		for _, component in value:components() do
			local part = component

			if component:is("table") then
				part = tagged(component)
				marked = true
			end

			rebuilt = if rebuilt then types.unionof(rebuilt, part) else part
		end

		if marked and rebuilt then
			return rebuilt
		end
	end

	return value
end

--[[
	Does: builds the type of one channel as one side sees it. It runs inside the analyzer. It reads
	      the channel type's phantom fields (`__class`, `__audience`, `__payload`, `__response`,
	      `__subject`) and returns a table type holding only the methods that side may call:
	      `listen` or `handle` on the receiving side, `send` or `invoke` on the sending side,
	      `publish` (and `broadcast`, when the audience is everyone) for a server's `state` or
	      `event`, and nothing at all for the server side of a `replicate`. `ctx` is the context
	      type a handler's first parameter gets.
	Effects: none.
	On error: raises when the field is not a channel type, which the analyzer prints as a type
	          error on the line that wrote the namespace.
	Requires: `side` is the singleton `"server"` or `"client"`.
]]
-- selene: allow(undefined_variable)
type function channelView(channel: type, side: type, ctx: type): type
	--[[
		Does: reads one phantom field off the channel type and returns its type.
		Effects: none.
		On error: raises "a namespace holds channels, and this field is not one" when `channel` is
		          not a table type or has no such property; a type error at the declaration.
		Requires: inside this type function.

		Every `Channel` carries all five of these, `nil` where a class has no response or subject,
		so a property that is absent means the field is not a channel. A schema is a table too, and
		it used to get past the shape test and raise `attempt to index nil` on `__class` — the
		analyzer's message, not netweave's, which luau-lsp 1.70 started pointing out by typing the
		reads `type?`.
	]]
	local function field(name: string): type
		local value = if channel:is("table") then channel:readproperty(types.singleton(name)) else nil

		if not value then
			error(
				"a namespace holds channels, and this field is not one. Declare it with nw.command, "
					.. "nw.intent, nw.signal, nw.query, nw.state or nw.event — a schema on its own is "
					.. "not a channel, and neither is a function."
			)
		end

		return value
	end

	--[[ Read as singletons only when they are. `:value()` on anything else raises the analyzer's
	     own words — `type.value: expected self to be a singleton, but got union instead` — on the
	     namespace and on every view call of every channel in it, the honest ones included (M6
	     audit, `M6-38`). `Channel.OutboundScope` always answers a singleton now, so this is for a
	     channel type written by hand: a class that is not one of the seven builds no methods, and
	     an audience that is not provably everyone gets no `broadcast`. ]]
	local classType = field("__class")
	local audienceType = field("__audience")
	local class = if classType:is("singleton") then classType:value() else nil
	local audience = if audienceType:is("singleton") then audienceType:value() else nil
	local payload = field("__payload")
	local response = field("__response")
	local subject = field("__subject")

	local view = types.newtable()
	local server = side:value() == "server"

	--[[
		Every argument to `types.newfunction` is written inline. Hoisting one into a local seals it,
		and a sealed `{ head = ... }` is then compared exactly against `{ head: {type}?, tail: type? }`
		and rejected for having no `tail` — a diagnostic inside netweave's own source, which is the
		one place a user cannot do anything about (`PLAN-M1` D-7).
	]]
	local function returns(parameters)
		return types.newfunction({ head = parameters }, { head = {} })
	end

	--[[
		The context, handed in rather than built here.

		It was `types.unknown`, and that made `ctx` **unreadable**: a handler could not annotate it —
		`Ctx` is not a supertype of `unknown`, so `function(ctx: nw.Ctx, shot)` was rejected — and it
		could not read through it either. Every handler in the suite was written `function(_ctx, ...)`
		and nobody noticed, because none of them wanted the context. Writing the worked example was
		what noticed: `ctx.player` is the first thing a real handler reaches for.

		~~The three Roblox-typed fields stay `unknown`, because a type function body has no way to
		reach `Player`, `Model` or `Humanoid`.~~ **It has one: they can be handed in.** A type
		function's *arguments* are types, so `Views<D>` instantiates the two mappers with
		`Context.Ctx` and the shape arrives with its real classes — the same route `nw.policy`'s own
		signature already took to get `{ player: Player, character: Model? }` into `Channel`'s type
		functions. So `ctx.player.UserId` type-checks in a handler, `ctx.playr` is a typo the analyser
		catches, and the casts the worked example used are gone (`PLAN-M5` phase 1).

		The cast to `type` is for the analyser reading *this* file: a type function's parameters are
		`unknown` to it, and `types.newfunction` takes a `type`.
	]]
	local function context(): type
		return ctx :: type
	end

	--[[
		Does: gives the view its `listen` method: a function taking the view and a handler, where the
		      handler takes `seen` and, when `withContext` is set, the context before it.
		Effects: sets the `listen` property on the `view` type being built.
		On error: none.
		Requires: inside this type function, after `view` exists.

		**What this type cannot do: reach a handler whose parameters are an unannotated `...`.**
		`menu:listen(function(...) onMenu(...) end)` is accepted on a `signal` with `onMenu` asking
		for `Trusted<T>` (M6 audit TYPES-2). The handler type built here is not the gap — the same
		function attached directly is refused, and so is `function(...: Trusted<T>)`. The solver
		gives an unannotated pack `any` whatever the lambda is checked against, and `(...any) -> ()`
		is a subtype of every function type this could build. Tried and measured on luau-lsp 1.70.1,
		each as the expected type of the handler: `(Ctx, U) -> ()`, `(...U) -> ()`,
		`(Ctx, ...U) -> ()`, a generic pack `<A...>(A...) -> ()`, and the overload
		`((Ctx, U) -> ()) & ((...(Ctx | U)) -> ())` — no diagnostic for a misused pack in any of
		them at `LuauSolverV2=true`, and one in each of the first four at `=false`, where this type
		function is a syntax error. A type function in `listen`'s own return, which could read the handler's
		type and refuse a pack, is not available either: what this returns is a finished type, and
		`types.newfunction` has no way to leave a type function unevaluated inside it.

		So it is a stated limit (`DESIGN-API.md` §6) with a canary at the end of
		`tests/api_reject.luau`, not a guarantee.
	]]
	local function listener(seen, withContext)
		local handler = if withContext
			then types.newfunction({ head = { context(), seen } }, { head = {} })
			else types.newfunction({ head = { seen } }, { head = {} })

		view:setproperty(types.singleton("listen"), returns({ types.unknown, handler }))
	end

	if class == "command" or class == "intent" or class == "signal" then
		if server then
			local seen = payload

			if class == "command" then
				seen = brandedAs(payload, "__nwTrusted")
			elseif class == "signal" then
				seen = brandedAs(payload, "__nwUntrusted")
			end

			listener(seen, true)
		else
			view:setproperty(types.singleton("send"), returns({ types.unknown, payload }))
		end
	elseif class == "query" then
		if server then
			local handler = types.newfunction(
				{ head = { context(), brandedAs(payload, "__nwTrusted") } },
				{ head = { response } }
			)

			view:setproperty(types.singleton("handle"), returns({ types.unknown, handler }))
		else
			--[[
				Two returns, both optional: a query that timed out has no answer, and one that was
				refused has a reason. The failure is a value rather than something thrown because a
				refused query is an ordinary outcome, and it cannot be ignored because `R?` is not
				usable without a nil check under the solver netweave requires.

				`nil` is unambiguous here only because `nw.query` refuses a top-level `t.optional`
				`returns`, which is the one shape that would make "no answer" and "the answer is
				nothing" the same value (`DESIGN-API.md` §7, `src/api/Channel.luau`).
			]]
			view:setproperty(
				types.singleton("invoke"),
				types.newfunction(
					{ head = { types.unknown, payload } },
					{ head = { types.optional(response), types.optional(types.string) } }
				)
			)
		end
	elseif class == "replicate" then
		--[[
			The server view has **nothing on it**, and that absence is the class's argument made
			mechanical rather than documented. A replicated channel is fed by its `store`; if
			`publish` existed here there would be two ways in, and the one that skipped the baseline
			would leave clients wrong in a way nothing could detect.

			The client half is `listen`, the same as `state`, because a client that has to know
			whether it was sent a change or a whole value is a client the library has failed.
		]]
		if not server then
			--[[ Two arguments, and the subject first. A replicated client keeps one value per
			     subject, so a listener that could not tell them apart would be useless — and typing
			     it here is what stops the signature from taking one argument at analysis and two at
			     runtime, which is worse than either. ]]
			--[[ The value is optional because the runtime hands `nil` for a subject going away
			     (`src/transport/Inbound.luau`, `call`). Typed as the bare payload, a listener that
			     read `value.hp` analysed clean and raised `attempt to index nil` on the first
			     removal, on a thread whose error is only a report (issue #12). The other listeners
			     stay as they are: a `state` or an `event` is handed what was decoded, and that is
			     `nil` only where the schema itself says `t.optional`. ]]
			view:setproperty(
				types.singleton("listen"),
				returns({
					types.unknown,
					types.newfunction({ head = { subject, types.optional(payload) } }, { head = {} }),
				})
			)
		end
	elseif class == "state" or class == "event" then
		if server then
			view:setproperty(types.singleton("publish"), returns({ types.unknown, types.unknown, payload }))

			--[[ G3. `broadcast` is absent unless the declared audience is provably everyone, which
			     is why an audience is a value with a singleton scope and not a string. ]]
			if audience == "everyone" then
				view:setproperty(types.singleton("broadcast"), returns({ types.unknown, payload }))
			end
		else
			listener(payload, false)
		end
	end

	return view
end

--[=[
	@type ServerView<D> D
	@within View

	Maps a declaration table to what the server may do with each channel.

	:::caution
	A type function: it runs in the analyzer and has no runtime half. A field that is not a channel,
	one with no readable type, or a table literal with no channels in it raises there, and the
	message is printed as a type error where the namespace is written.
	:::
]=]
-- selene: allow(undefined_variable)
export type function ServerView(declaration, ctx)
	local result = types.newtable()
	local count = 0

	for key, property in declaration:properties() do
		count += 1

		local channel = property.read

		if not channel then
			error(
				"a channel in this namespace has no readable type, which means it was declared "
					.. "write-only. Write the namespace as a plain table literal: "
					.. 'nw.namespace("combat", { fireWeapon = nw.command({ ... }) }), with no '
					.. "`write` or `read` modifiers on the fields."
			)
		end

		result:setproperty(key, channelView(channel, types.singleton("server"), ctx))
	end

	--[[ `Namespace.declare`'s refusal, where the type can see it (M6 audit, `M6-37`): a table
	     literal with nothing in it. Asked here and not in `ClientView`, so the line gets one
	     diagnostic rather than two. A table typed with an indexer is channels the analyzer cannot
	     name, and is load's to count. ]]
	if count == 0 and declaration:is("table") and not declaration:indexer() then
		error(
			"this namespace declares no channels, so nothing about it can reach the wire. Add at "
				.. "least one: nw.namespace(name, { fireWeapon = nw.command({ ... }) })."
		)
	end

	return result
end

--[=[
	@type ClientView<D> D
	@within View

	Maps a declaration table to what the client may do with each channel.

	:::caution
	A type function, as [View.ServerView] is: a field that is not a channel, or one with no readable
	type, is a type error where the namespace is written.
	:::
]=]
-- selene: allow(undefined_variable)
export type function ClientView(declaration, ctx)
	local result = types.newtable()

	for key, property in declaration:properties() do
		local channel = property.read

		if not channel then
			error(
				"a channel in this namespace has no readable type, which means it was declared "
					.. "write-only. Write the namespace as a plain table literal: "
					.. 'nw.namespace("combat", { fireWeapon = nw.command({ ... }) }), with no '
					.. "`write` or `read` modifiers on the fields."
			)
		end

		result:setproperty(key, channelView(channel, types.singleton("client"), ctx))
	end

	return result
end

--[=[
	@type Views<D> { name: string, channels: D, server: ServerView<D>, client: ClientView<D> }
	@within View

	What `nw.namespace` returns: the declaration itself, and it seen from both sides.
]=]
--[[
	This alias is load-bearing beyond naming the pair, and deleting it breaks G6 silently.

	Measured in `spike/declare/mod/`: an `export type function` that its own module never references
	does **not** reduce for a module that requires it. It becomes `any`, with no diagnostic — so
	`combat.server.fireWeapon:send(...)` would compile, and every direction violation in
	`tests/api_reject.luau` would stop erroring while the file still claimed to test them.

	**And there is one way to write it down that does the same thing.** `local ns: Views<D> = <a
	namespace>` — an annotated local with a value assigned into it — makes the file stop reporting
	anything about `ns`, retroactively and to the end of the file. Measured at
	`--flag:LuauSolverV2=true` against the same declarations, counting the two diagnostics a
	direction violation and a wrong-typed handler produce:

	  | written as | diagnostics |
	  |---|---|
	  | no annotation | 2 |
	  | `type V = Views<D>`, never assigned through | 2 |
	  | `local v = ns :: Views<D>` | 2 |
	  | `local v: Views<D>` with no value | 2 |
	  | `local v: typeof(ns) = ns` | 2 |
	  | a parameter typed `Views<D>`, called with `ns` | 2 |
	  | **`local v: Views<D> = ns`** | **0** |

	Six spellings keep the guarantees and one removes them, so the answer is to write one of the six
	— a parameter, a cast, or `typeof` — and `tests/api_ok.luau` pins all three. The seventh is
	pinned as a canary at the end of `tests/api_reject.luau`: it holds two statements that should
	error, the header count says they do not, and if the count ever moves to 25 this caution can come
	off. Found by M4's security report, which also found the reason nothing had caught it: no file in
	`tests/` had ever written `Views<` at all.

	**The parameter row above counted the wrong thing**, and `tests/tutorial_ok.luau` measured what it
	missed (2026-09-10): the two direction diagnostics survive, and the *payloads* of every handler
	written on `ns` before the call do not — `wire(ns)` against `namespace: Views<D>`, or against
	`typeof(ns)`, makes `chosen.slot` in a `:listen` forty lines earlier read as `unknown`. A namespace
	used nowhere else, which is what the row and `api_ok`'s `attach(shots)` both use, does not show it.
	Casting at the call, `wire(ns :: Views<D>)`, keeps every handler typed, and is what the tutorial
	tells a game to write. `PLAN-M5` phase 1 owns finding the instantiation that loses it.
]]
export type Views<D> = {
	name: string,
	channels: D,
	server: ServerView<D, Context.Ctx>,
	client: ClientView<D, Context.Ctx>,
}

--[[
	Does: attaches the one handler a channel has. `what` is the method the game called, "listen"
	      or "handle", and is used in the messages.
	Effects: writes `channel.handler`. That field is on the channel record, which the server view
	         and the client view of a namespace share, so there is one handler per channel in a
	         process, not one per view. If a transport is installed, calls its `dispatch`, which
	         delivers what arrived before the handler existed — so the handler can be called before
	         `:listen` returns. With no transport installed the handler is only recorded.
	On error: raises at level 3, which is the game's `:listen` line: for a handler that is not a
	          function, and for a channel that already has one. Game source, never wire data.
	Requires: called directly from a view's method, which is what level 3 is counted from.

	The runtime objects the types above describe.

	One table per channel per side, built once at declaration. The methods close over the channel
	record, so dispatch reads the rate, policy, audience and codec straight off the declaration —
	there is no per-packet lookup and nothing to keep in sync.
]]
local function attach(channel: any, handler: any, what: string)
	if type(handler) ~= "function" then
		error(
			`:{what}() takes the function that runs per packet, got {typeof(handler)}. Write it `
				.. `inline — combat.server.fireWeapon:{what}(function(ctx, shot) ... end) — with the `
				.. `colon, so the channel is the receiver.`,
			3
		)
	end

	if channel.handler ~= nil then
		error(
			`{channel.qualified} already has a handler. A channel has exactly one: two would `
				.. `split the authorization decision across two places, which is what this library `
				.. `exists to prevent. Fan out inside the handler instead.`,
			3
		)
	end

	channel.handler = handler

	if Transport.installed() then
		Transport.driver(what).dispatch(channel, handler)
	end
end

--[[
	Does: builds the table a game reaches as `namespace.server.<key>`. It holds the channel record
	      as `channel`, and the methods the class has on a server: `listen` for a command, intent
	      or signal, `handle` for a query, nothing for a replicate, and `publish` (plus `broadcast`
	      when the audience's scope is "everyone") for a state or event.
	Effects: none at build; the table returned is new and is not frozen. When called: `listen` and
	         `handle` go through `attach`; `publish` and `broadcast` hand the value to the installed
	         driver, which writes a packet into the outgoing batch.
	On error: none at build. `publish` and `broadcast` raise when no transport is installed
	          (`Transport.driver`, level 3: the game's line), and re-raise what the encoder raises
	          for a value the schema refuses. Game data, never wire data.
	Requires: `channel` is a channel record (`View.build` checks). Nothing here checks which side
	          the process is on: direction is enforced by the types, and by the receive path.
]]
local function serverView(channel: any): any
	local class = channel.class

	if class == "command" or class == "intent" or class == "signal" then
		return {
			channel = channel,

			listen = function(_self: any, handler: any)
				attach(channel, handler, "listen")
			end,
		}
	end

	if class == "query" then
		return {
			channel = channel,

			handle = function(_self: any, handler: any)
				attach(channel, handler, "handle")
			end,
		}
	end

	--[[ Nothing to call. See the type function above: the store is the only way into a replicated
	     channel, so a second one would be a way to be wrong. ]]
	if class == "replicate" then
		return { channel = channel }
	end

	local view: any = {
		channel = channel,

		publish = function(_self: any, subject: any, value: any)
			Transport.driver("publish").publish(channel, subject, value)
		end,
	}

	if channel.audience.scope == "everyone" then
		view.broadcast = function(_self: any, value: any)
			Transport.driver("broadcast").broadcast(channel, value)
		end
	end

	return view
end

--[[
	Does: builds the table a game reaches as `namespace.client.<key>`. It holds the channel record
	      as `channel`, and the one method the class has on a client: `send` for a command, intent
	      or signal, `invoke` for a query, and `listen` for a state, event or replicate.
	Effects: none at build; the table returned is new and is not frozen. When called: `send` hands
	         the value to the installed driver, which writes a packet into the outgoing batch — or,
	         for an intent, gives it to the pacer, which sends it now or keeps the newest value
	         until the declared rate allows; `invoke` sends a request and yields the calling thread
	         until the answer, a refusal or the timeout; `listen` goes through `attach`.
	On error: none at build. `send` and `invoke` raise when no transport is installed
	          (`Transport.driver`, level 3: the game's line), and re-raise what the encoder raises
	          for a value the schema refuses; `invoke` also raises from a thread that cannot yield.
	          An intent the pacer held is encoded later, on the frame's tick, so a value the schema
	          refuses raises there and not at `:send`. A query that is refused or times out is not
	          a raise: `invoke` returns nil and a reason.
	Requires: `channel` is a channel record (`View.build` checks). Nothing here checks which side
	          the process is on.
]]
local function clientView(channel: any): any
	local class = channel.class

	if class == "command" or class == "intent" or class == "signal" then
		return {
			channel = channel,

			send = function(_self: any, value: any)
				Transport.driver("send").send(channel, value)
			end,
		}
	end

	if class == "query" then
		return {
			channel = channel,

			invoke = function(_self: any, args: any): (any?, string?)
				return Transport.driver("invoke").invoke(channel, args)
			end,
		}
	end

	return {
		channel = channel,

		listen = function(_self: any, handler: any)
			attach(channel, handler, "listen")
		end,
	}
end

--[=[
	@within View
	@function build
	@param channels { [string]: Channel }
	@param side "server" | "client"
	@return { [string]: any }
	@private

	Builds one side of a namespace. Called by `nw.namespace`.

	@error "... is not a channel; declare it with ..." -- a value in `channels` was not made by a channel constructor
]=]
function View.build(channels: { [string]: any }, side: "server" | "client"): { [string]: any }
	local built: { [string]: any } = {}

	for key, channel in channels do
		if not Channel.isChannel(channel) then
			error(
				`{key} is not a channel; declare it with nw.command, nw.intent, nw.signal, `
					.. `nw.query, nw.state or nw.event`,
				3
			)
		end

		built[key] = if side == "server" then serverView(channel) else clientView(channel)
	end

	return table.freeze(built)
end

return View
