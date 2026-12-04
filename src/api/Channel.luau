--!strict
--!optimize 2

--[=[
	@class Channel

	The seven channel classes. A class is a **security obligation**, not a transport mode: a reader
	who sees `nw.intent` knows the server does not approve each packet, and a reader who sees
	`nw.command` knows it does.

	| Class | Direction | Required | Forbidden | The handler receives |
	|---|---|---|---|---|
	| `command` | C→S | `data`, `rate`, `authorize` | `audience`, `args`, `returns`, `timeout` | `Trusted<T>` |
	| `intent` | C→S | `data`, `rate` | `authorize`, `audience`, `returns`, `timeout` | `T` |
	| `signal` | C→S | `data`, `rate` | `authorize`, `audience`, `returns`, `timeout` | `Untrusted<T>` |
	| `query` | C→S→C | `args`, `returns`, `rate`, `authorize`, `timeout` | `data`, `audience` | `Trusted<T>` |
	| `state` | S→C | `data`, `audience` | `rate`, `authorize`, `args`, `returns`, `timeout` | `T` |
	| `event` | S→C | `data`, `audience` | `rate`, `authorize`, `args`, `returns`, `timeout` | `T` |

	Omitting a required field is a type error. So is supplying a forbidden one — which is the part
	that keeps the taxonomy honest, because `signal` exists precisely as the class that may not
	authorize, and a `signal` carrying an `authorize` would have been a `command` all along.
]=]

--[[
	Two layers check a declaration, and they are not redundant.

	The type functions below are the guarantee: they run at analysis time, and a declaration that
	does not satisfy them never ships. The plain Lua checks further down run at load, and exist for
	the declaration that reached here anyway — through an `any`, through a table built at runtime,
	or in a build where `LuauSolverV2` is off and none of the type layer applies (`PLAN-M1` D-7).

	Neither is decoration. The type layer catches what a reviewer would miss; the runtime layer
	catches what the type layer was bypassed for.
]]

local Audience = require("./Audience")
local Blame = require("./Blame")
local Config = require("./Config")
local Delta = require("../replication/Delta")
local Ir = require("../codec/Ir")
local Policy = require("./Policy")
local Serdes = require("../codec/Serdes")
local Types = require("../types")

local Channel = {}

--[=[
	@type Class "command" | "intent" | "signal" | "query" | "state" | "event" | "replicate"
	@within Channel
]=]
export type Class = "command" | "intent" | "signal" | "query" | "state" | "event" | "replicate"

--[=[
	@type Primitive "AuthorizedInbound" | "UntrustedInbound" | "Outbound"
	@within Channel

	Six public classes, three inbound-or-outbound implementations — `query` is an
	`AuthorizedInbound` that also owns a paired `Outbound` for its response.

	The public surface is where meaning lives; the implementation stays small
	(`DESIGN-API.md` §3).
]=]
export type Primitive = "AuthorizedInbound" | "UntrustedInbound" | "Outbound"

--[=[
	@interface Channel
	@within Channel
	.__class Class -- a singleton, so the directional views can branch on it
	.__audience "everyone" | "subset" -- a singleton, so `broadcast` exists only where G3 allows it
	.__payload T -- phantom
	.__response R -- phantom
	.class Class
	.primitive Primitive
	.rate number? -- packets per second the sender may send. nil on outbound classes
	.burst number? -- bucket depth; nil means one second at `rate`
	.maxBytes number -- the most bytes a payload may claim; derived from the schema, tightened by declaration
	.timeout number? -- `query` only, seconds
	.authorize Check<T>? -- resolved from the declared policy at load
	.audience Audience? -- outbound classes only
	.data Descriptor
	.returns Descriptor? -- `query` only
	.key string -- assigned by `nw.namespace`
	.qualified string -- `"namespace.key"`, assigned by `nw.namespace`
	.id number -- wire id, assigned when the protocol is sealed

	A declared channel. Everything except the last three is fixed the moment it is declared; the
	last three are filled in by the namespace and the registry, because an id depends on every
	other channel in the program (`WIRE-FORMAT.md` §3).
]=]
--[[
	**Every field is `read`**, because the transport reads each of them per packet and a game that
	writes one has switched a guarantee off.

	`ns.channels.equip.authorize = nil`, `.rate = 1e9` and `.maxBytes = 1e9` all type-checked with no
	cast, and `Inbound` treats a nil `authorize` as allow — so G1 and G2 came off in one typed line
	that a reviewer grepping for `:: any` would not find (M4 report finding 6). They need the cast
	now, which is the whole point: *a forgery you have to write is one a reviewer sees*.

	~~And the record is frozen at seal.~~ **Deliberately not, and here is the cost that decided it.**
	`handler` is written *after* declaration by `:listen`, and sealing is triggered by the first
	packet or by `nw.protocol()` — so a game that prints its signature early and attaches a handler
	afterwards would be raising on a legal sequence. Moving the handler to a side table removes that,
	and costs a lookup on the per-packet dispatch path plus 94 assignments across six test rigs that
	own their own channel tables. The typed route is the one the finding is about, and it is closed;
	`Namespace.declare` freezes the `channels` *table* so a late key cannot be added either.
]]
export type Channel<C, A, T, R, U> = {
	read __class: C,
	read __audience: A,
	read __payload: T,
	read __response: R,
	--[[ What a `replicate` channel names its subjects with, and `nil` for every other class — the
	     only one that puts a subject on the wire is the only one whose listener is handed one. ]]
	read __subject: U,

	read class: Class,
	read primitive: Primitive,
	read rate: number?,
	read burst: number?,
	read maxBytes: number?,
	read timeout: number?,
	read authorize: Policy.Check<T>?,
	read audience: Audience.Audience<A>?,
	read data: Types.Descriptor,
	read returns: Types.Descriptor?,
	read codec: Serdes.Codec,
	read responseCodec: Serdes.Codec?,

	read key: string,
	read qualified: string,
	read id: number,
	read handler: any,
}

--[[
	Every constructor takes its spec as a free generic and lets a type function do the checking.
	That is not the obvious shape, and three measurements forced it (`spike/declare/`):

	  1. `command<T>(spec: { data: Types.Type<T>, ... })` **does not bind `T`.** The solver resolves
	     it to `unknown`, so every channel's payload is lost and the directional views map nothing.
	     A minimal `{ __payload: T }` in `data`'s place does not help either. Reading `__payload`
	     out of an inferred spec is the only form that yields `{ origin: Vector3, seq: number }`.
	  2. Where `T` appeared in two positions — `data` and `authorize` — an unannotated policy
	     widened it to `any`, which silently disabled inference for the *whole channel*. Projecting
	     from `data` alone cannot be clobbered.
	  3. **Width subtyping accepts extra properties**, so a spec type listing only the allowed
	     fields forbids nothing: `intent({ data = ..., rate = 60, authorize = f })` type-checks
	     against a type with no `authorize`. A type function reading `readproperty` sees the field
	     and can refuse it.

	The third is why the messages here are worth writing carefully. A type function's `error()` is
	reported at the call site verbatim, so a bad declaration can say what to write instead of
	printing two structural table types and leaving the reader to diff them.

	A type function body sees only the `types` library — not this module's locals — so the reasons
	live inside `permit` rather than in a constant table beside it.
]]
--[[
	Does: returns the table part of a schema's type that carries `__payload`. A type that is not an
	      intersection comes back as it is, and so does an intersection with no such part. It runs
	      inside the analyzer, not in the game.
	Effects: none.
	On error: none. `payloadOf` decides what a type without `__payload` means.
	Requires: none.

	A callable constructor's table half.

	`t.u8`, `t.string`, `t.vector3` and `t.instance` are `Type<T> & ((…) -> Type<T>)` since
	`PLAN-M5` phase 1 — an intersection, because that is the only spelling that checks the argument
	*types* rather than only their count. To a `type function` an intersection is not a table, so
	anything reading `__payload` off a schema has to take the table half out first.

	`src/types/init.luau` carries the same walk. A `type function` cannot reference an outer local
	and calling one across a `require` needs it exported, so the copy is the cheaper of the two
	costs — and the two are tested by the same `_ok` files, which annotate a payload projected
	through both.
]]
-- selene: allow(undefined_variable)
type function carrierOf(ty: type): type
	if not ty:is("intersection") then
		return ty
	end

	for _, part in ty:components() do
		if part:is("table") and part:readproperty(types.singleton("__payload")) then
			return part
		end
	end

	return ty
end

--[[
	Does: returns the payload type a schema describes: the `__payload` of the netweave type written
	      in a declaration's field. `field` is the field's name as a singleton, used in the message.
	      It runs inside the analyzer.
	Effects: none.
	On error: raises "`<field>` must be a netweave type" when `descriptor` is not a table type or has
	          no `__payload`. The analyzer prints it as a type error on the declaration.
	Requires: none.
]]
-- selene: allow(undefined_variable)
type function payloadOf(descriptor: type, field: type): type
	local schema = carrierOf(types.copy(descriptor))
	local name = field:value()

	--[[ The same sentence twice, because the two failures are the same mistake seen from either
	     side: something that is not a netweave type, and something that is a table but not one. A
	     reader who hits either has written the same wrong thing. ]]
	--[[ Concatenated rather than interpolated: the advice has to show `t.struct({ ... })`, and a
	     brace inside an interpolated string is an interpolation. ]]
	--[[ `:value()` on a type object is `unknown` to the analyser, and concatenating an unknown is an
	     error inside netweave's own source — the one place a user cannot act on it. ]]
	local advice = "`"
		.. tostring(name)
		.. "` must be a netweave type. Build one with the type library: local t = nw.types, then "
		.. "t.struct({ ... }), t.u8, t.string(0, 32) or t.array(t.u16). A plain Luau table is not a "
		.. "schema — there is nothing in it to serialise from."

	if not schema:is("table") then
		error(advice)
	end

	local payload = schema:readproperty(types.singleton("__payload"))

	if not payload then
		error(advice)
	end

	return payload
end

--[[
	Does: returns the type of one field of a declaration, or nil when the declaration does not have
	      it. `field` is the name as a singleton. It runs inside the analyzer.
	Effects: none. It reads a copy of `spec`.
	On error: raises "a channel is declared with a table of fields, written inline" when `spec` is
	          not a table type; a type error on the declaration.
	Requires: none.
]]
-- selene: allow(undefined_variable)
type function propertyOf(spec: type, field: type): type?
	local declaration = types.copy(spec)

	if not declaration:is("table") then
		error(
			"a channel is declared with a table of fields, written inline. Use "
				.. "nw.signal({ data = ..., rate = 20 }) rather than a value built elsewhere and "
				.. "passed in: the fields have to be visible here for the analyzer to read them."
		)
	end

	return declaration:readproperty(types.singleton(field:value()))
end

--[[
	Does: checks that a declaration has a `rate` and that it is a number, and returns its type.
	      `class` is the class name as a singleton, used in the message. It runs inside the
	      analyzer; the value of the rate is checked at load, by `checkedRate`.
	Effects: none.
	On error: raises "nw.<class> needs `rate`" when it is missing and "`rate` is a number of packets
	          per second" when it is not a number, and whatever `propertyOf` raises. Each is a type
	          error on the declaration.
	Requires: none.
]]
-- selene: allow(undefined_variable)
type function requireRate(spec: type, class: type): type
	local rate = propertyOf(spec, types.singleton("rate"))

	if not rate then
		error(
			`nw.{class:value()} needs \`rate\`, in packets per second per player. There is no `
				.. `unlimited: netweave guarantee G2.`
		)
	end

	if not rate:is("number") then
		error(
			"`rate` is a number of packets per second per player, written as a literal: "
				.. "nw.signal({ data = ..., rate = 20 }). There is no unlimited and no default — "
				.. "netweave guarantee G2."
		)
	end

	return rate
end

--[[
	Does: checks every key written in a declaration against the keys its class takes. `allowed` is
	      those keys as one comma-separated singleton string. It also checks that `burst`,
	      `maxBytes` and `timeout` are numbers and `unreliable` a boolean. Returns the singleton
	      `true`. It runs inside the analyzer.
	Effects: none.
	On error: raises "nw.<class> forbids `<key>`" with the reason, for a key that belongs to another
	          class; "nw.<class> has no `<key>`" with the list of keys, for a misspelling;
	          "nw.<class> takes `<key>` as a number" or "as a boolean" for a value of the wrong kind;
	          and the "written inline" message when `spec` is not a table type. Each is a type
	          error on the declaration.
	Requires: none. It does not check that a required key is present; the callers do.

	**Every key a class takes, and nothing else.**

	~~`forbid` names the keys that belong to *another* class~~ — one call per forbidden key per class,
	a hand-picked list, and it could not see a misspelling: `maxbytes = 4`, `bursts = 50`, `authorise`, `Rate`,
	`timeOut`, `rate_` all compiled, the runtime ignored the key, and the author believed a ceiling or
	a depth was set — one diagnostic in a probe file of twenty-two declarations (M4 report
	finding 45). This is what `CheckedSettings` already did for `nw.configure`, on the surface the
	design calls the security documentation.

	So each class passes the keys it takes and this walks the declaration. A key that belongs to
	another class gets that class's reason; anything else is a misspelling, and the message lists what
	the class does take, because the fix is a spelling and the list is the shortest way to find it.

	The value types come with it: `rate = "20"` was the one diagnostic the probe did produce, but
	`burst`, `maxBytes`, `timeout` and `unreliable` took a string with no complaint, and `timeout` and
	`store` were presence-only — `store = {}` compiled.

	The list arrives as one comma-separated singleton because a type function takes types, and a
	string is the cheapest type that carries a list.
]]
-- selene: allow(undefined_variable)
type function permit(spec: type, class: type, allowed: type): type
	local declaration = types.copy(spec)

	if not declaration:is("table") then
		error(
			"a channel is declared with a table of fields, written inline. Use "
				.. "nw.signal({ data = ..., rate = 20 }) rather than a value built elsewhere and "
				.. "passed in: the fields have to be visible here for the analyzer to read them."
		)
	end

	local names = {}
	local list = {}

	for name in string.gmatch(tostring(allowed:value()), "[^,]+") do
		names[name] = true
		table.insert(list, name)
	end

	--[[ A key that belongs to another class keeps its own sentence, because that mistake and a
	     misspelling are not the same mistake: one is a class chosen wrongly and the other is a letter.
	     `forbid` is gone — this is where its reasons live now. ]]
	local elsewhere = {
		authorize = "A channel that authorizes is a command or a query; an intent and a signal "
			.. "carry no authority by definition, and letting them approve requests would make "
			.. "the class name a lie. If you need to approve it, it is a command.",
		rate = "The server is the sender on this class, so there is nobody to budget.",
		burst = "Burst is the depth of the rate budget, and this class has no rate to be the depth of.",
		maxBytes = "This class is sent by the server, which is not a peer whose payload size needs "
			.. "policing. The schema still gives it a ceiling.",
		audience = "Only state and event have an audience; an inbound channel has exactly one "
			.. "recipient, which is the server.",
		timeout = "Only a query waits for a reply.",
		returns = "Only a query replies.",
		args = "This class carries `data`, not `args`.",
		data = "A query carries `args` and `returns`, not `data`.",
		unreliable = "This class must arrive. A command changes authoritative state and a query is "
			.. "waiting for an answer; delivering either at best effort would make the class name a "
			.. "promise it does not keep. A replicated channel sends *changes*, and a change that "
			.. "does not arrive leaves that client permanently and silently wrong — which is why "
			.. "nw.state exists beside it for the cases where losing one is fine.",
		store = "Only a replicated channel reads from a store; every other class is handed its "
			.. "payload at the call site.",
		subject = "Only a replicated channel names its subjects on the wire. Everywhere else the "
			.. "audience decides who gets a value and nothing has to say which value it is.",
	}

	--[[ What a number key is for, so `maxBytes = "4"` is caught where `maxbytes = 4` is. `rate` is
	     checked by `requireRate`, which has its own sentence about G2. ]]
	local numbers = { burst = true, maxBytes = true, timeout = true }

	for key, property in declaration:properties() do
		local name = key:value()

		if not names[name] then
			local because = elsewhere[name]

			if because then
				error(`nw.{class:value()} forbids \`{name}\`. {because}`)
			end

			error(
				`nw.{class:value()} has no \`{name}\`. It takes {table.concat(list, ", ")} — check the `
					.. `spelling, because a key that is ignored looks exactly like one that worked.`
			)
		end

		local value = property.read

		if value then
			if numbers[name] and not value:is("number") then
				error(`nw.{class:value()} takes \`{name}\` as a number.`)
			end

			if name == "unreliable" and not value:is("boolean") then
				error(`nw.{class:value()} takes \`unreliable\` as a boolean: unreliable = true.`)
			end
		end
	end

	return types.singleton(true)
end

--[[
	Does: checks that a declaration has the schema field `field` and returns the payload type that
	      schema describes. `purpose` is a singleton string ending the message, saying what the
	      field is for. It runs inside the analyzer.
	Effects: none.
	On error: raises "nw.<class> needs `<field>`, a netweave type describing <purpose>" when the
	          field is missing, and whatever `propertyOf` and `payloadOf` raise. Each is a type
	          error on the declaration.
	Requires: none.
]]
-- selene: allow(undefined_variable)
type function requireData(spec: type, class: type, field: type, purpose: type): type
	local declared = propertyOf(spec, field)

	if not declared then
		error(`nw.{class:value()} needs \`{field:value()}\`, a netweave type describing {purpose:value()}`)
	end

	return payloadOf(declared, field)
end

--[[
	Does: checks a declaration's `authorize` against the payload its check will be handed.
	      `payload` is what the class's schema field decodes to and `field` that field's name as
	      a singleton, for the message. Two questions: is the value a policy at all, and can this
	      payload be handed to the request parameter its check declares. Returns the singleton
	      `true`. It runs inside the analyzer
	Effects: none
	On error: raises "nw.<class> needs `authorize` to be a policy" for a value whose type carries
	          no `__nwCheck` function — `true`, a bare function, a policy that may be nil — and
	          "nw.<class>'s `authorize` is a policy written for another payload", naming the field
	          that differs, when the check's request type is one the payload does not fit. Each is
	          a type error on the declaration
	Requires: none. An `authorize` that is missing is the caller's to refuse, in its own words, and
	          one typed `any` — or a table with a metatable, which may answer `__nwCheck` through
	          `__index` — is passed over: `Channel`'s load-time check is the guard there

	**A policy's request type was never held against the channel** (M6 audit, `M6-35`; M4 finding
	43, which `PLAN-M5` phase 3 recorded closed). `authorize` was asked to be *present*, so a check
	annotated `(ctx, request: { y: string })` attached to a channel of `{ screen: number }` with no
	diagnostic, and ran per request reading fields the payload does not have — failing closed with
	a VM error per packet. `nw.all` compared its members with each other and nothing with the
	channel. `Channel<…>`'s own `authorize: Check<T>` could not catch it either: the spec is a free
	generic, so nothing is ever assigned through that field's type.

	The comparison is `issubtypeof`, loosened where Luau's answer would refuse a policy that is
	right:

	  * a request of `any`, `unknown` or a generic asks nothing, and so does a payload of `any` —
	    a schema built at runtime, which has left the analyzer on purpose;
	  * a table is compared field by field, by what the check may *read*: `{ screen: number? }`
	    accepts a `{ screen: number }` payload, where the invariance of a writable field would not;
	  * a field the request names and the payload lacks is fine when the request takes nil there;
	  * the two brands are stepped over, so a check annotated `nw.Untrusted<Menu>` is one for
	    `Menu`;
	  * an intersection — what `nw.all` gives two members that each name a request — must be
	    satisfied in every part.

	What it does not see: a ninth member of a `nw.all` (`Policy.Composed`), and a request type
	that is a struct where the payload is a map or the other way about, which Luau would refuse and
	this lets through because a check reading `request[key]` works on both.
]]
-- selene: allow(undefined_variable)
type function bindPolicy(spec: type, class: type, payload: type, field: type): type
	local authorize = propertyOf(spec, types.singleton("authorize"))

	if not authorize or authorize:is("any") then
		return types.singleton(true)
	end

	local named = tostring(class:value())

	--[[ The request type one policy's check declares, `types.unknown` when it declares none, or
	     nil when the type is not a policy's. ]]
	local function requestOf(policy: type): type?
		local carrier = policy

		if policy:is("intersection") then
			for _, part in policy:components() do
				if part:is("table") and part:readproperty(types.singleton("__nwCheck")) then
					carrier = part
				end
			end
		end

		local check = if carrier:is("table") then carrier:readproperty(types.singleton("__nwCheck")) else nil

		if not check or not check:is("function") then
			--[[ A table with a metatable may answer `__nwCheck` through `__index`, which is all
			     `Policy.isPolicy` asks at load and which `readproperty` does not follow. Nothing
			     netweave builds is one; a game's own wrapper might be, and it is load's to judge. ]]
			if carrier:is("table") and carrier:metatable() then
				return types.unknown
			end

			return nil
		end

		local taken = ((check :: type):parameters().head or {}) :: { type }

		return taken[2] or types.unknown
	end

	local function describe(ty: type): string
		if ty:is("singleton") then
			local value = ty:value()

			return if type(value) == "string" then '"' .. value .. '"' else tostring(value)
		end

		if ty:is("table") then
			return if ty:indexer() then "a list or a map" else "a table of fields"
		end

		if ty:is("extern") then
			return "a Roblox " .. tostring(ty.tag) .. " type"
		end

		return "a " .. tostring(ty.tag)
	end

	local function branded(ty: type): boolean
		if not ty:is("table") then
			return false
		end

		local count = 0

		for key in ty:properties() do
			local name = key:value()

			if name ~= "__nwTrusted" and name ~= "__nwUntrusted" then
				return false
			end

			count += 1
		end

		return count > 0
	end

	--[[ `request` is the whole payload, and reads as a noun; a part of it reads as code. ]]
	local function spelt(path: string): string
		return if path == "request" then "the request" else "`" .. path .. "`"
	end

	--[[ Why `given`, a part of the payload, cannot be handed where the check asks for `wanted` —
	     as the words the message needs — or nil when it can. `path` names the part. ]]
	local function unfit(given: type, wanted: type, path: string): string?
		if wanted:is("any") or wanted:is("unknown") or wanted:is("generic") then
			return nil
		end

		if given:is("any") or given:is("unknown") or given:is("never") or given:is("generic") then
			return nil
		end

		if given:issubtypeof(wanted) then
			return nil
		end

		if wanted:is("intersection") then
			for _, part in wanted:components() do
				if not branded(part) then
					local why = unfit(given, part, path)

					if why then
						return why
					end
				end
			end

			return nil
		end

		if given:is("union") then
			for _, part in given:components() do
				local why = unfit(part, wanted, path)

				if why then
					return why
				end
			end

			return nil
		end

		if wanted:is("union") then
			for _, part in wanted:components() do
				if unfit(given, part, path) == nil then
					return nil
				end
			end

			return spelt(path) .. " is " .. describe(given) .. ", which is none of the shapes the check takes"
		end

		if given:is("table") and wanted:is("table") then
			for key, property in wanted:properties() do
				local need = property.read
				local name = tostring(key:value())

				if need and name ~= "__nwTrusted" and name ~= "__nwUntrusted" then
					local have = given:readproperty(key)

					if have then
						local why = unfit(have, need, path .. "." .. name)

						if why then
							return why
						end
					elseif not types.singleton(nil):issubtypeof(need) then
						return "the check reads `"
							.. path
							.. "."
							.. name
							.. "`, and this channel's `"
							.. tostring(field:value())
							.. "` has no field `"
							.. name
							.. "`"
					end
				end
			end

			local asked = wanted:indexer()
			local held = given:indexer()

			if asked and held then
				return unfit(held.readresult, asked.readresult, path .. "[…]")
			end

			return nil
		end

		--[[ An optional field read by a check that takes the value alone: the commonest way to
		     arrive here, and "is a nil" is not what to tell its author. ]]
		if given:is("nil") then
			return spelt(path)
				.. " is optional on this channel and may be nil, and the check takes "
				.. describe(wanted)
				.. " without allowing for that"
		end

		return spelt(path)
			.. " is "
			.. describe(given)
			.. " on this channel, and the check takes "
			.. describe(wanted)
	end

	local members = if authorize:is("union") then authorize:components() else { authorize }

	for _, member in members do
		local request = if member:is("any") then types.unknown else requestOf(member)

		if not request then
			error(
				"nw."
					.. named
					.. " needs `authorize` to be a policy, and this is "
					.. (if member:is("nil") then "one that may be nil" else describe(member))
					.. ". Build one with nw.policy(function() return function(ctx, request) return "
					.. "nw.allow() end end), or compose several with nw.all. A bare function is not "
					.. "a policy until nw.policy wraps it, and a policy that may be nil is a channel "
					.. "that may have none: decide before the declaration, not inside it."
			)
		end

		local why = unfit(payload, request :: type, "request")

		if why then
			error(
				"nw."
					.. named
					.. "'s `authorize` is a policy written for another payload: "
					.. why
					.. ". The check would run on every request reading what this channel does not "
					.. "carry. Type its second parameter as this channel's own payload — "
					.. "function(ctx: nw.Ctx, request: Payload), with Payload the type the schema in `"
					.. tostring(field:value())
					.. "` decodes to — or leave it unannotated or `unknown` in a policy that reads "
					.. "only ctx."
			)
		end
	end

	return types.singleton(true)
end

--[=[
	@type CommandPayload<S> S
	@within Channel

	Checks a `command` declaration and projects the payload out of its `data`.

	:::caution
	A type function: it runs in the analyzer and has no runtime half. A declaration with no `rate`,
	no `authorize`, no `data`, or a key the class does not take raises there, and so does an
	`authorize` that is not a policy or whose check is typed for another payload (`bindPolicy`).
	The message is printed as a type error on the `nw.command` line. `Channel.command` refuses most
	of the same mistakes again at load — not the last one, which only a type can see.
	:::
]=]
-- selene: allow(undefined_variable)
export type function CommandPayload(spec)
	local command = types.singleton("command")

	requireRate(spec, command)

	if not propertyOf(spec, types.singleton("authorize")) then
		error(
			"nw.command needs `authorize`. Build one with nw.policy, or compose several with "
				.. "nw.all. A command without authorization is the shape of every Roblox exploit "
				.. "writeup; if this channel genuinely carries no authority, declare it a signal."
		)
	end

	permit(spec, command, types.singleton("data,rate,burst,maxBytes,authorize"))

	local payload =
		requireData(spec, command, types.singleton("data"), types.singleton("what the client sends"))

	bindPolicy(spec, command, payload, types.singleton("data"))

	return payload
end

--[=[
	@type IntentPayload<S> S
	@within Channel
]=]
-- selene: allow(undefined_variable)
export type function IntentPayload(spec)
	local intent = types.singleton("intent")

	requireRate(spec, intent)

	permit(spec, intent, types.singleton("data,rate,burst,maxBytes,unreliable"))

	return requireData(spec, intent, types.singleton("data"), types.singleton("the input being observed"))
end

--[=[
	@type SignalPayload<S> S
	@within Channel
]=]
-- selene: allow(undefined_variable)
export type function SignalPayload(spec)
	local signal = types.singleton("signal")

	requireRate(spec, signal)

	permit(spec, signal, types.singleton("data,rate,burst,maxBytes,unreliable"))

	return requireData(spec, signal, types.singleton("data"), types.singleton("what the client sends"))
end

--[=[
	@type QueryArgs<S> S
	@within Channel

	:::caution
	A type function, run in the analyzer: a `nw.query` declaration with no `rate`, `authorize`,
	`timeout` or `args`, with a key the class does not take, or with an `authorize` that is not a
	policy or whose check is typed for another payload than `args`, is a type error on that line.
	:::
]=]
-- selene: allow(undefined_variable)
export type function QueryArgs(spec)
	local query = types.singleton("query")

	requireRate(spec, query)

	if not propertyOf(spec, types.singleton("authorize")) then
		error(
			"nw.query needs `authorize`. A query reads authoritative state, and a read is how an "
				.. "exploit finds what to write."
		)
	end

	if not propertyOf(spec, types.singleton("timeout")) then
		error("nw.query needs `timeout`, in seconds. A request that never resolves is a leak.")
	end

	permit(spec, query, types.singleton("args,returns,rate,burst,maxBytes,timeout,authorize"))

	local payload = requireData(spec, query, types.singleton("args"), types.singleton("the request"))

	bindPolicy(spec, query, payload, types.singleton("args"))

	return payload
end

--[=[
	@type QueryReturns<S> S
	@within Channel

	:::caution
	A type function, run in the analyzer: a `returns` whose payload may be nil — a `t.optional`
	with no default — is a type error on the `nw.query` line, as it is a raise at load. An optional
	*with* a default decodes to the inner type alone, so only the load-time check sees that one.
	:::
]=]
-- selene: allow(undefined_variable)
export type function QueryReturns(spec)
	local payload =
		requireData(spec, types.singleton("query"), types.singleton("returns"), types.singleton("the reply"))

	--[[ The load-time refusal's own sentence (`Channel.query`), so a game reads the same advice
	     from either layer. Only a union is asked: `nil` alone is not a payload any schema has. ]]
	if payload:is("union") then
		for _, part in payload:components() do
			if part:is("nil") then
				error(
					"nw.query cannot return an optional at the top level. invoke() reports failure by "
						.. "returning nil, so an answer that may itself be nil cannot be told apart from a "
						.. "call that never came back. Wrap it, and the absence becomes a field that says "
						.. "so: returns = t.struct({ found = t.boolean, value = t.optional(...) })."
				)
			end
		end
	end

	return payload
end

--[=[
	@type OutboundPayload<S> S
	@within Channel

	Shared by `state` and `event`: both are server-to-client, so both forbid a budget and a policy.
]=]
-- selene: allow(undefined_variable)
export type function OutboundPayload(spec, class)
	permit(spec, class, types.singleton("data,audience,unreliable"))

	return requireData(spec, class, types.singleton("data"), types.singleton("what the server sends"))
end

--[=[
	@type ReplicatePayload<S> S
	@within Channel

	Checks a `replicate` declaration and projects the payload out of its `data`.

	Everything [OutboundPayload] forbids, plus `unreliable` — which is the difference between this
	class and `state` made mechanical rather than documented. A delta is only meaningful against the
	baseline the receiver has, so one that does not arrive leaves that client wrong for the rest of
	the session (`PLAN-M4` D-2). And two things it requires that no other class has: a `store` to
	read from, and a `subject` type, because replication is the only class where the wire has to say
	*which* value this is.

	:::caution
	A type function, run in the analyzer: a `nw.replicate` declaration with no `subject`, `store` or
	`data`, or with a key the class does not take, is a type error on that line.
	:::
]=]
-- selene: allow(undefined_variable)
export type function ReplicatePayload(spec)
	local class = types.singleton("replicate")

	permit(spec, class, types.singleton("subject,data,audience,store"))

	if not propertyOf(spec, types.singleton("subject")) then
		error(
			"nw.replicate needs `subject`, a netweave type naming what each value belongs to — "
				.. "t.u16 for entity ids, t.string(0, 32) for names. It is the one class that puts "
				.. "the subject on the wire, because the client keeps a value per subject and has to "
				.. "know which one arrived."
		)
	end

	local store = propertyOf(spec, types.singleton("store"))

	if not store then
		error(
			"nw.replicate needs `store`, from nw.store: nw.store.of(table), "
				.. "nw.store.charm(atom) or nw.store.replica(replicas). netweave does "
				.. "not own the state it replicates — the game already has somewhere to keep it, and a "
				.. "library that demands that be torn out to get delta compression will not be used."
		)
	end

	--[[ The shape `requireStore` asks for at load, asked of the type: `store = {}` and
	     `store = { subjects = 1, read = 2 }` were both present, and present was all this checked
	     (M6 audit, `M6-37`). `any` passes, as everywhere else.

	     Only a plain table is asked. A store that is an object — `setmetatable({}, Class)` with
	     `subjects` and `read` on the class — answers both at run time through `__index`, and
	     `readproperty` does not follow one: measured, such a store was refused here on a
	     declaration that loads. Rather than walk a metatable chain in a type function, anything
	     with a metatable, and any intersection or union, is left to `requireStore`. ]]
	local plain = store:is("table") and store:metatable() == nil
	local shapeless = store:is("number")
		or store:is("string")
		or store:is("boolean")
		or store:is("nil")
		or store:is("function")
		or store:is("singleton")

	if plain or shapeless then
		local subjects = if plain then store:readproperty(types.singleton("subjects")) else nil
		local read = if plain then store:readproperty(types.singleton("read")) else nil

		if not subjects or not subjects:is("function") or not read or not read:is("function") then
			error(
				"nw.replicate needs `store` to be a store, and this has no `subjects()` and "
					.. "`read(subject)` functions. Build one with nw.store.of(table), "
					.. "nw.store.charm(atom) or nw.store.replica(replicas) — or pass a table of your "
					.. "own with those two functions, because a store is a shape and not a dependency."
			)
		end
	end

	return requireData(spec, class, types.singleton("data"), types.singleton("what is replicated"))
end

--[=[
	@type ReplicateSubject<S> S
	@within Channel

	Projects the payload out of a `replicate` declaration's `subject`.

	It reaches the client's listener as the first argument, so a handler that keeps a value per
	subject is typed on both — `function(id: number, value)` rather than `function(id, value)` with
	the id an `any` nobody can check. ~~That is the only reason the type exists~~: without it the
	listener would take one argument at analysis and two at runtime, which is worse than either.

	Since `PLAN-M6` D-17 it is also where a subject that cannot be a key is refused. `instance` is
	the `Instance` type, handed in by `Channel.replicate`'s signature.

	:::caution
	A type function, run in the analyzer: a `subject` whose payload is a table, a buffer, a Roblox
	datatype that is not an Instance, or an optional is a type error on the `nw.replicate` line. A
	payload of `any` or `unknown` is let through; `Channel.replicate` asks the same question of the
	schema itself at load.
	:::
]=]
--[[
	**The payload is asked, because the kind cannot be.** A schema's `kind` is typed as the whole
	`Kind` union, so a type function reading it learns nothing; what a schema decodes to is in
	`__payload`, and that is the thing the rule is about (`SUBJECT_KINDS` below has the rule and the
	measurement). A list of what may pass rather than of what may not, so a payload this function
	has never seen is refused and not waved through:

	  * `number`, `string`, `boolean` and singletons — the number, string, boolean, enum and literal
	    kinds — are kept, and so is a union of them, which is what an enum is.
	  * An extern type is kept when walking `readparent()` reaches `Instance`. A type function has
	    only the `types` library and cannot name `Instance`, so the type is handed in, the way
	    `View`'s mappers are handed `Ctx`. Measured on luau-lsp 1.70.1: `Instance` and `Player` reach
	    it; `Vector3`, `Vector2`, `CFrame`, `Color3` and `vector` are extern too, and do not.
	  * `nil` in a union is `t.optional`, and nil is no key at all.
	  * `any` and `unknown` pass: a schema built at runtime has bypassed the analyzer on purpose,
	    and the load-time check is the one that reads the kind.
]]
-- selene: allow(undefined_variable)
export type function ReplicateSubject(spec, instance)
	local declared = propertyOf(spec, types.singleton("subject"))

	--[[ Silent when it is missing, because [ReplicatePayload] refuses that with the message worth
	     reading and both type functions run on the same declaration. Two diagnostics for one
	     mistake is one diagnostic too many, and `tests/api_reject.luau` counts them. ]]
	if not declared then
		return types.unknown
	end

	local payload = payloadOf(declared, types.singleton("subject"))

	--[[ What stops this payload being a key, as the words the message needs, or nil when nothing
	     does. ]]
	local function fresh(ty: type): string?
		if ty:is("any") or ty:is("unknown") then
			return nil
		end

		if ty:is("number") or ty:is("string") or ty:is("boolean") or ty:is("singleton") then
			return nil
		end

		if ty:is("nil") then
			return "nil when it is absent, as a t.optional does, and nil cannot be a key at all"
		end

		if ty:is("union") then
			for _, component in ty:components() do
				local why = fresh(component)

				if why then
					return why
				end
			end

			return nil
		end

		if ty:is("extern") then
			local ancestor: type? = ty

			while ancestor do
				if ancestor == instance then
					return nil
				end

				ancestor = ancestor:readparent()
			end

			return "a Roblox datatype (a Vector3, Vector2, CFrame or Color3), built again on every read"
		end

		if ty:is("table") then
			return "a fresh table on every read, as a struct, an array, a map, a set and a union do"
		end

		if ty:is("buffer") then
			return "a fresh buffer on every read"
		end

		return "a value netweave cannot tell is the same one twice"
	end

	local why = fresh(payload)

	if why then
		error(
			"nw.replicate cannot key its values by this `subject`: it decodes to "
				.. why
				.. ". The client keeps one value per subject, under the subject it decoded, so a "
				.. "subject that is a new key on every packet never finds the value the last packet "
				.. "stored. Use t.u16 for ids, t.string(0, 32) for names, an enum, t.boolean or "
				.. "t.instance, and put the rest in `data`."
		)
	end

	return payload
end

--[=[
	@type OutboundScope<S> "everyone" | "subset"
	@within Channel

	Projects the declared audience's scope, which is what decides whether `broadcast` exists on the
	server view. Guarantee G3 is this type function and the branch it feeds in `src/api/View.luau`.

	:::caution
	A type function, run in the analyzer: a declaration with no `audience`, or with one that did not
	come from `nw.audience` — a table with no singleton `scope`, with no `kind`, or whose `scope`
	and `kind` disagree — is a type error on that line. An audience that is one of several, or
	whose scope the analyzer cannot see, is `"subset"`: the channel has no `broadcast`.
	:::
]=]
--[[
	**What this answers when the scope is not one singleton** (M6 audit, `M6-36` and `M6-38`).

	It used to return whatever `scope` was typed as, and `View`'s mapper then called `:value()` on
	it. So `audience = if hard then nw.audience.everyone else nw.audience.owner` — two real
	audiences, which the runtime takes — was `type.readproperty: expected self to be a table`
	here; `nw.Audience<"everyone" | "subset">` was `type.value: expected self to be a singleton, but
	got union instead` on the namespace and on every view of every channel in it; and a literal
	`{ scope = "nobody", kind = "everyone" }` passed, because `"nobody"` is a `string` and a string
	has a `scope`.

	The question G3 asks is whether the audience is *provably* everyone. So anything short of that
	is `"subset"`, the answer that leaves `broadcast` off the view: a union with one member that
	is not everyone, a scope typed as a union, a scope typed `any`. That is the safe direction —
	`publish(subject, value)` reaches whoever the audience really is at run time, and the type
	only ever withholds the method that names nobody.

	And a table whose scope is not a singleton at all, or which has no `kind`, or whose two fields
	disagree, is not something `nw.audience` built: the four values there are the only ones whose
	`scope` and `kind` are both singletons that agree. `Channel`'s load-time check asks the same by
	identity, which is the half that sees a table annotated `nw.Audience<S>` by hand.
]]
-- selene: allow(undefined_variable)
export type function OutboundScope(spec)
	local audience = propertyOf(spec, types.singleton("audience"))

	if not audience then
		error(
			"this channel needs `audience`. Use nw.audience.everyone, nw.audience.owner, "
				.. "nw.audience.nearby(studs) or nw.audience.select(fn). There is no default: "
				.. "broadcasting everything to everyone is how positional data reaches a wallhack, "
				.. "so the recipient set is a declaration rather than a call site. Guarantee G3."
		)
	end

	local advice = "`audience` must come from nw.audience: use nw.audience.everyone, "
		.. "nw.audience.owner, nw.audience.nearby(studs) or nw.audience.select(fn). A table written "
		.. "by hand will not do, because the scope has to be a singleton in the type for `broadcast` "
		.. "to exist only where it is safe (guarantee G3), and because who a channel reaches is "
		.. "decided by a second field the scope has to agree with."

	--[[ Whether one audience type is provably everyone. Raises for a type no `nw.audience` value
	     has. ]]
	local function everyone(one: type): boolean
		if one:is("any") then
			return false
		end

		if not one:is("table") then
			error(
				if one:is("nil")
					then "this channel's `audience` may be nil, and a channel that may have no "
						.. "audience has no recipients it can name. Decide which nw.audience value "
						.. "it is before the declaration (guarantee G3)."
					else advice
			)
		end

		local scope = one:readproperty(types.singleton("scope"))
		local kind = one:readproperty(types.singleton("kind"))

		if not scope or not kind then
			error(advice)
		end

		--[[ `nw.Audience<any>`, and `nw.Audience<"everyone" | "subset">`: real audiences, typed
		     more widely than the value. Not provably everyone. ]]
		if scope:is("any") then
			return false
		end

		if scope:is("union") then
			for _, part in scope:components() do
				if not part:is("singleton") or (part:value() ~= "everyone" and part:value() ~= "subset") then
					error(advice)
				end
			end

			return false
		end

		if not scope:is("singleton") or (scope:value() ~= "everyone" and scope:value() ~= "subset") then
			error(advice)
		end

		local wide = scope:value() == "everyone"

		--[[ `kind` is a singleton only on a table written out by hand with both fields cast; on
		     a `nw.Audience<S>` it is the union of all four, and says nothing. ]]
		if kind:is("singleton") and (kind:value() == "everyone") ~= wide then
			error(
				"this `audience` says scope "
					.. tostring(scope:value())
					.. " and kind "
					.. tostring(kind:value())
					.. ", and the two disagree: the scope decides whether `broadcast` exists and "
					.. "the kind decides who is sent to. Use the value nw.audience builds — "
					.. "nw.audience.everyone, nw.audience.owner, nw.audience.nearby(studs) or "
					.. "nw.audience.select(fn) — which cannot disagree with itself."
			)
		end

		return wide
	end

	local declared = types.copy(audience)
	local wide = true

	if declared:is("union") then
		for _, part in declared:components() do
			if not everyone(part) then
				wide = false
			end
		end
	else
		wide = everyone(declared)
	end

	return types.singleton(if wide then "everyone" else "subset")
end

--[[ Asked of the type library rather than repeated here: a table with a string `kind` used to pass
     both copies, so every invariant the constructors enforce was advisory (M4 report finding 7). ]]
local function isType(value: any): boolean
	return Types.isType(value)
end

--[[
	Does: returns the schema written in `spec[field]`, after checking that it is a netweave type.
	Effects: none.
	On error: raises "nw.<class> needs <field> to be a netweave type, got <type>", naming the game's
	          line (`Blame.level`). The declaration is the game's own source, never wire data.
	Requires: `spec` is a table, and the caller is a constructor called by the game, which the
	          fallback level 3 is counted from.
]]
local function requireType(spec: any, field: string, class: string): Types.Descriptor
	local value = spec[field]

	if not isType(value) then
		error(`nw.{class} needs {field} to be a netweave type, got {typeof(value)}`, Blame.level(3))
	end

	return value
end

--[[
	`rate` is checked at declaration rather than trusted, because G2 says there is no unlimited and
	a `rate` of `math.huge` would be exactly that with the type system none the wiser.
]]

--[[
	A rate above this is documentation, not a limit. One client at 60 fps sending 166 packets a
	frame is already an order of magnitude past any shipped game, so a declaration above it admits
	everything the platform can physically deliver — which is what G2 exists to stop being written
	by accident.

	It is a lint rather than a rejection because the number is legitimate in a benchmark, where the
	point is to measure the library and not the budget. `bench/src/shared/Modes/netweave.luau`
	declares 1e6 and turns this rule off, in that order, which is the intended shape: a considered
	exception, written down.

	The same number bounds `burst`, the depth of the bucket: a sender's bucket opens full, so a depth
	of 2^53 admits every packet a client can send for the session whatever `rate` says, and `rate = 1`
	is the line a reviewer reads. It had no bound and no lint, so G2's "there is no unlimited" was one
	field wide (M6 audit API-4, M6-45). Measured before the fix: `rate = 1, burst = 2^53` admitted
	1,000,000 packets of 1,000,000 in one instant, silently. Same rule, same severity knob — a depth
	that cannot bind is a rate that cannot bind, spelled with the other field.
]]
local BINDING_RATE = 10000

--[[
	Does: complains about a declared `rate` or `burst` above `BINDING_RATE`, which no client can
	      reach. Returns without doing anything for a value at or under it.
	Effects: writes one line with `warn`, unless it raises or the rule is "off". Reads the
	         `rateUnbounded` rule from `Config` twice at the call — its severity, then whether it
	         raises — so the answer is the configuration in force when the channel is declared,
	         and `nw.configure` has to come first to change it.
	On error: raises the same message, naming the game's line (`Blame.level`), when the rule is set
	          to "error". That is the one rule that may raise, because a declaration is the game's
	          own source and not wire data.
	Requires: `value` is a number. Called from `checkedRate` or `checkedBurst`, itself called from a
	          constructor, which the fallback level 4 is counted from.
]]
local function lintRate(field: "rate" | "burst", value: number, class: string)
	if value <= BINDING_RATE then
		return
	end

	local level = Config.severityOf("rateUnbounded")

	if level == "off" then
		return
	end

	local message = if field == "rate"
		then `nw.{class} declares rate = {value}, which no client can reach — the channel is `
			.. `effectively unlimited (netweave guarantee G2). Declare the rate the game actually needs, `
			.. `or set rules.rateUnbounded = "off" if this is deliberate.`
		else `nw.{class} declares burst = {value}, so a client may send {value} packets at once before `
			.. `the rate applies — the channel is effectively unlimited (netweave guarantee G2). Declare `
			.. `the burst the game actually needs, or set rules.rateUnbounded = "off" if this is deliberate.`

	--[[ This one fires on the game's own declaration rather than on wire data, which is why it is
	     allowed to raise at all. G4 covers the receive path; a declaration is programmer error and
	     `CLAUDE.md` §4 says that is what raising is for. ]]
	if Config.raises("rateUnbounded") then
		error(message, Blame.level(4))
	end

	warn(`[netweave] {message}`)
end
--[[
	Does: returns `spec.rate` after checking that it is a positive, finite number, then runs the
	      `rateUnbounded` lint on it.
	Effects: those of `lintRate`: possibly one `warn`, and a read of `Config`.
	On error: raises "nw.<class> needs a positive finite rate in packets per second, got <value>"
	          naming the game's line (`Blame.level`), and whatever `lintRate` raises. Game source,
	          never wire data.
	Requires: `spec` is a table. Called once per declaration, directly from a constructor: a second
	          call would warn twice.
]]
local function checkedRate(spec: any, class: string): number
	local rate = spec.rate

	if type(rate) ~= "number" or rate ~= rate or rate <= 0 or rate == math.huge then
		error(
			`nw.{class} needs a positive finite rate in packets per second, got {tostring(rate)}. `
				.. `There is no unlimited: netweave guarantee G2.`,
			Blame.level(3)
		)
	end

	lintRate("rate", rate, class)

	return rate
end

--[[
	Does: returns `spec.burst`, or nil when the declaration has none, after checking that it is a
	      whole, finite number and not below `rate`, then runs the `rateUnbounded` lint on it.
	Effects: those of `lintRate`: possibly one `warn`, and a read of `Config`.
	On error: raises, naming the game's line (`Blame.level`): "nw.<class> takes burst as a whole
	          number of packets" or "nw.<class> declares burst = <n> below rate = <n>"; and whatever
	          `lintRate` raises. Game source, never wire data.
	Requires: `spec` is a table and `rate` the value `checkedRate` returned for it. Called directly
	          from a constructor.

	The depth of the bucket, and optional: omitting it means one second.s worth, which is the safe
	reading of silence. Declaring it is how a game says "this channel is bursty" — an input the codec
	sends in a flurry on a key press and then not at all — without also raising the sustained rate,
	which is what a game would otherwise have to do and is the thing `rate` exists to bound.

	Below `rate` is refused rather than clamped. A depth under the rate cannot be honoured: tokens
	accrue at `rate` per second and the cap would throw the difference away every second, so the
	channel would run at the depth and the declared rate would be fiction.
]]
local function checkedBurst(spec: any, class: string, rate: number): number?
	local burst = spec.burst

	if burst == nil then
		return nil
	end

	if type(burst) ~= "number" or burst ~= burst or burst == math.huge or burst % 1 ~= 0 then
		error(`nw.{class} takes burst as a whole number of packets, got {tostring(burst)}`, Blame.level(3))
	end

	if burst < rate then
		error(
			`nw.{class} declares burst = {burst} below rate = {rate}. The bucket refills at the rate, `
				.. `so a depth under it would be discarded every second and the rate would never be `
				.. `reached. Raise the burst, or lower the rate.`,
			Blame.level(3)
		)
	end

	--[[ After the floor, so a burst that is both under the rate and over the bound — only possible
	     with a rate that was itself linted — is told about the one it can act on. ]]
	lintRate("burst", burst, class)

	return burst
end

--[[
	Does: returns `spec.maxBytes`, or nil when the declaration has none, after checking that it is a
	      whole number of at least 1. Whether it fits the schema is `make`'s check, not this one's.
	Effects: none.
	On error: raises "nw.<class> takes maxBytes as a whole number of bytes, at least 1, got <value>",
	          naming the game's line (`Blame.level`). Game source, never wire data.
	Requires: `spec` is a table. Called directly from a constructor.

	Optional, and only ever a tightening. The schema already gives every channel a ceiling, so this
	exists for the case the schema cannot express: a channel whose type allows a megabyte because an
	array is unbounded, but whose game never sends more than a few hundred bytes. Declaring the
	smaller number turns a theoretical bound into a real one.
]]
local function checkedMaxBytes(spec: any, class: string): number?
	local maxBytes = spec.maxBytes

	if maxBytes == nil then
		return nil
	end

	if type(maxBytes) ~= "number" or maxBytes ~= maxBytes or maxBytes < 1 or maxBytes % 1 ~= 0 then
		error(
			`nw.{class} takes maxBytes as a whole number of bytes, at least 1, got {tostring(maxBytes)}`,
			Blame.level(3)
		)
	end

	return maxBytes
end

--[[
	Does: returns the per-request check of the policy written in `spec.authorize`: the function the
	      transport will call, not the policy value the game holds.
	Effects: none.
	On error: raises "nw.<class> needs authorize", naming the game's line (`Blame.level`), when the
	          field is not a policy from `nw.policy` or `nw.all`. Game source, never wire data.
	Requires: `spec` is a table. Called directly from a constructor.
]]
local function requirePolicy(spec: any, class: string): any
	local authorize = spec.authorize

	if not Policy.isPolicy(authorize) then
		error(
			`nw.{class} needs authorize. Build one with nw.policy, or compose several with `
				.. `nw.all. A {class} without authorization is the shape of every Roblox exploit `
				.. `writeup; if this channel genuinely carries no authority, declare it a signal.`,
			Blame.level(3)
		)
	end

	return Policy.checkOf(authorize)
end

--[[
	The type system already refuses these, so reaching one of these messages means the declaration
	was written without the new solver (`PLAN-M1` D-7) or came through an `any`. The message has to
	say what to write instead, because at that point nothing else will.
]]
local FORBIDDEN_REASON: { [string]: string } = {
	authorize = "A channel that authorizes is a command or a query; a signal and an intent carry "
		.. "no authority by definition, and letting them approve requests would make the class "
		.. "name a lie.",
	rate = "The server is the sender on this class, so there is nobody to budget.",
	burst = "Burst is the depth of the rate budget, and this class has no rate to be the depth of.",
	maxBytes = "This class is sent by the server, which is not a peer whose payload size needs "
		.. "policing. The schema still gives it a ceiling.",
	audience = "Only state and event have an audience; an inbound channel has one recipient, "
		.. "which is the server.",
	timeout = "Only a query waits for a reply.",
	returns = "Only a query replies.",
	args = "This class carries `data`, not `args`.",
	data = "A query carries `args` and `returns`, not `data`.",
	unreliable = "A replicated channel sends *changes*, and every change is relative to what that "
		.. "client already has — so one delivered at best effort leaves them permanently and "
		.. "silently wrong rather than one tick stale. If losing a packet is acceptable for this "
		.. "data, declare it with nw.state instead, which sends the whole value and can be "
		.. "unreliable for exactly that reason.",
}

--[[
	Does: returns whether the declaration asks for unreliable delivery: true only for
	      `unreliable = true`, false for false and for a field left out.
	Effects: none.
	On error: raises "nw.<class> takes unreliable as a boolean, got <type>", naming the game's line
	          (`Blame.level`). Game source, never wire data.
	Requires: `spec` is a table. Called directly from a constructor.

	Optional, and false unless it is exactly `true`. An unreliable channel is delivered at best
	effort and is not batched — one lost datagram would otherwise cost N events instead of one
	(`RESEARCH §3.7-E`) — so it is a per-channel decision the author makes on purpose.
]]
local function checkedUnreliable(spec: any, class: string): boolean
	local value = spec.unreliable

	if value ~= nil and type(value) ~= "boolean" then
		error(`nw.{class} takes unreliable as a boolean, got {typeof(value)}`, Blame.level(3))
	end

	return value == true
end

--[[
	Does: returns `spec.audience` after checking that `nw.audience` built it: one of the two
	      constants, or what `nearby` or `select` returned.
	Effects: none.
	On error: raises, naming the game's line (`Blame.level`): "nw.<class> needs an audience" when
	          there is none, and "nw.<class> was given an audience that nw.audience did not build" for
	          any other value, a table of the right shape included. Game source, never wire data.
	Requires: `spec` is a table. Called directly from a constructor.

	~~A table with a string `scope`~~ was all this asked, and the two fields of an audience are
	read by two different parts: `scope` by the views, to decide whether `broadcast` exists, and
	`kind` by `Recipients`, to decide who is sent to. A table written by hand could make them
	disagree — `{ scope = "nobody", kind = "everyone" }` built a channel with no `broadcast` whose
	`publish(player, value)` went to every player (M6 audit, `M6-36`). Asking by identity rather
	than checking the pair, because `nw.audience` is four values that cannot disagree and a fifth
	spelling is one more thing to keep right — and the type layer already said so in words.
]]
local function requireAudience(spec: any, class: string): any
	local audience = spec.audience

	if audience == nil then
		error(
			`nw.{class} needs an audience. Use nw.audience.everyone, nw.audience.owner, `
				.. `nw.audience.nearby(studs) or nw.audience.select(fn). There is no default: `
				.. `netweave guarantee G3.`,
			Blame.level(3)
		)
	end

	if not Audience.isAudience(audience) then
		error(
			`nw.{class} was given an audience that nw.audience did not build, a {typeof(audience)}. `
				.. `Use nw.audience.everyone, nw.audience.owner, nw.audience.nearby(studs) or `
				.. `nw.audience.select(fn): a table written by hand can name one set of players to `
				.. `the type and another to the transport, and those four cannot (guarantee G3).`,
			Blame.level(3)
		)
	end

	return audience
end

--[[
	Does: refuses a declaration that carries any of `fields`, the keys this class may not have. It
	      is the load-time half of the type function `permit`, for a declaration the analyzer did
	      not see. A key that no class has, such as a misspelling, is not caught here.
	Effects: none.
	On error: raises "nw.<class> forbids <field>" with the reason from `FORBIDDEN_REASON` for the
	          first forbidden key that is present, and "nw.<class> takes one table, its declaration"
	          for a `spec` that is not a table — this is the first thing every constructor does with
	          it. Both name the game's line (`Blame.level`). Game source, never wire data.
	Requires: called directly from a constructor, which the fallback level 3 is counted from.

	The table check is here because this is where the VM's "attempt to index nil with 'audience'"
	came from: `nw.command(nil)` and every other constructor given a non-table raised in the VM's
	words, from inside `src/`, where `t.map` given the same mistake names the fix (M6 audit DOC-5,
	M6-53).
]]
local function rejectForbidden(spec: any, class: string, fields: { string })
	if type(spec) ~= "table" then
		local first = if class == "query" then "args" else "data"

		error(
			`nw.{class} takes one table, its declaration, and was given {typeof(spec)}. Write it as `
				.. `nw.{class}(\{ {first} = t.struct(\{ ... }), ... }); the class table in `
				.. `docs/DESIGN-API.md says which fields it needs.`,
			Blame.level(3)
		)
	end

	for _, field in fields do
		if spec[field] ~= nil then
			error(
				`nw.{class} forbids {field}. {FORBIDDEN_REASON[field] or "It has no meaning on this class."}`,
				Blame.level(3)
			)
		end
	end
end

--[=[
	@within Channel
	@function directionOf
	@param class string
	@return (boolean, boolean) -- may the client send on it, may the server
	@private

	Which side may send on a class, as the receive path asks it.

	Exported rather than inlined into [make] because `tests/transport_runtime.luau` builds channel
	records by hand to keep its cases about the envelope, and a second copy of this table in a test
	is a table that drifts from the one that matters — which `CLAUDE.md` §9 has already been bitten
	by twice.
]=]
function Channel.directionOf(class: string): (boolean, boolean)
	local inbound = class == "command" or class == "intent" or class == "signal" or class == "query"
	local outbound = class == "state" or class == "event" or class == "query" or class == "replicate"

	return inbound, outbound
end

--[[
	Does: builds the channel record every constructor returns: the class, its primitive, the schema
	      and the codec built from it, every entry of `fields` copied on, the two direction flags
	      from `Channel.directionOf`, and `maxBytes` — the declared ceiling if there is one, the
	      schema's own if not. `key` and `qualified` start empty and `id` at 0.
	Effects: builds a codec with `Serdes.fromSchema`. The record returned is new and is not frozen:
	         `nw.namespace` writes its `key` and `qualified`, the seal its `id`, and `:listen` its
	         `handler`. It is entered in the module's weak `made` set, which is what
	         `Channel.isChannel` asks.
	On error: raises, naming the game's line (`Blame.level`), for a `maxBytes` declared on a schema
	          whose size is fixed, and for one above what the schema can produce. Raises whatever `Serdes.fromSchema` raises for
	          a schema it cannot lower. Game source, never wire data.
	Requires: `data` passed `requireType`, and every value in `fields` was already checked by the
	          constructor. Called directly from a constructor.
]]
local made: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any

local function make(
	class: Class,
	primitive: Primitive,
	data: Types.Descriptor,
	fields: { [string]: any }
): any
	local channel: any = {
		class = class,
		primitive = primitive,
		data = data,
		codec = Serdes.fromSchema(data),

		--[[ Filled in by `nw.namespace`, and by the registry when the protocol is sealed. An id of
		     0 is reserved for control traffic, so it doubles as "not yet assigned"
		     (`WIRE-FORMAT.md` §3). ]]
		key = "",
		qualified = "",
		id = 0,
		handler = nil,
	}

	for field, value in fields do
		channel[field] = value
	end

	--[[
		Which side may **send** on this channel, as two booleans the receive path can read without a
		string compare.

		G6 says direction is a class rather than a field, and until M3 phase 9 it was enforced only
		on the views — at analysis time, on the game's own code. The wire had no opinion:
		`Namespace.channelById` resolved every id, `Budget.admit` returned nil for a class with no
		`rate` because there was nothing to charge, and a client's packet on a `nw.state` id was
		decoded and queued on the server. Six hundred of them measured `budget=0, queue=344`.

		Which also means the reason those classes may not declare a `rate` — "the server is the
		sender on this class, so there is nobody to budget" — rested on a check that did not exist.
		Now it does.

		`query` is on both lists and is the only class that is: a request goes one way and its reply
		comes back on the same id (`docs/WIRE-FORMAT.md` §2).
	]]
	channel.fromClient, channel.fromServer = Channel.directionOf(class)

	--[[
		The byte ceiling, derived from the schema and tightened by a declaration if there is one.

		Deriving it is what makes it universal: a game that declares nothing still gets a bound,
		because every netweave type is bounded and the layout can add them up. A declared `maxBytes`
		can only lower it — asking for more than the schema can produce is a number that could never
		be reached, and accepting it would let an author believe they had set a limit.

		The same disease has a second form, and it was live until an audit found it: a declaration on a
		**statically framed** channel is inert. A static payload carries no length prefix — the reader
		already knows where it ends — so there is no claim to check and the ceiling is never consulted.
		`maxBytes = 4` on a schema fixed at fourteen bytes was accepted, stored, and did nothing.
	]]
	local derived = channel.codec.maxSize
	local declared = channel.maxBytes

	if declared and channel.codec.framing == "static" then
		error(
			`nw.{class} declares maxBytes = {declared}, and this schema is a fixed {derived} bytes every `
				.. `time. A static payload carries no length to police — the size is guaranteed by the `
				.. `framing rather than by a check, so the declaration would do nothing. Remove it.`,
			Blame.level(3)
		)
	end

	if declared and declared > derived then
		error(
			`nw.{class} declares maxBytes = {declared}, but this schema can never produce more than `
				.. `{derived} bytes. A ceiling above what the schema can reach is not a limit — remove it, `
				.. `or lower it to the size this channel should actually accept.`,
			Blame.level(3)
		)
	end

	channel.maxBytes = declared or derived
	made[channel] = true

	return channel
end

--[=[
	@within Channel
	@function command
	@param spec S -- the declaration: `data`, `rate`, `authorize`
	@return Channel<"command", "none", T, nil, nil>

	A client-to-server channel that **changes authoritative state**. `authorize` is required.

	```lua
	fireWeapon = nw.command({
		data = ShotSchema,
		rate = 20,
		authorize = nw.all(policy.alive, policy.originNearCharacter),
	}),
	```

	The handler receives `Trusted<T>` — the payload decoded, in budget, and approved.

	:::caution
	The record returned belongs to no namespace yet and can send nothing: `nw.namespace` gives it its
	name, and the seal its id. The `rateUnbounded` rule is read from `Config` here, when the channel
	is declared, so `nw.configure` has to run first to change what a rate above 10,000 does; by
	default it is one `warn`. ~~`spec` is not checked for being a table: anything else raises the VM's
	own index error.~~ A `spec` that is not a table is refused, naming the fix (M6-53).
	:::

	@error "nw.command takes one table, its declaration ..." -- `spec` is not a table
	@error "nw.command forbids ..." -- `audience`, `args`, `returns`, `timeout` or `unreliable` is present
	@error "nw.command needs a positive finite rate ..." -- `rate` is missing, or is not a number above zero and below infinity
	@error "nw.command declares rate = ..., which no client can reach ..." -- a rate above 10,000 while `rules.rateUnbounded` is `"error"`
	@error "nw.command declares burst = ..., so a client may send ..." -- a burst above 10,000 while `rules.rateUnbounded` is `"error"`
	@error "nw.command takes burst as a whole number of packets ..." -- `burst` is not a whole, finite number
	@error "nw.command declares burst = ... below rate = ..." -- `burst` is under `rate`
	@error "nw.command takes maxBytes as a whole number of bytes ..." -- `maxBytes` is not a whole number of at least 1
	@error "nw.command declares maxBytes = ..." -- `maxBytes` on a schema of fixed size, or above what the schema can produce
	@error "nw.command needs authorize ..." -- `authorize` is not a policy from `nw.policy` or `nw.all`
	@error "nw.command needs data to be a netweave type, got ..." -- `data` is not a netweave type
]=]
function Channel.command<S>(spec: S): Channel<"command", "none", CommandPayload<S>, nil, nil>
	local raw: any = spec
	rejectForbidden(raw, "command", { "audience", "args", "returns", "timeout", "unreliable" })

	--[[ Once: `checkedRate` also runs the `rateUnbounded` lint, and a channel that warns twice for
	     one declaration is a channel whose warning gets ignored. ]]
	local rate = checkedRate(raw, "command")

	return make("command", "AuthorizedInbound", requireType(raw, "data", "command"), {
		rate = rate,
		burst = checkedBurst(raw, "command", rate),
		maxBytes = checkedMaxBytes(raw, "command"),
		authorize = requirePolicy(raw, "command"),
		stages = Policy.stagesOf(raw.authorize),
	})
end

--[=[
	@within Channel
	@function intent
	@param spec S -- data, rate
	@return Channel<"intent", "none", T, nil, nil>

	A continuous observed input: movement, aim, a held button.

	```lua
	aim = nw.intent({
		data = t.struct({ pitch = t.f32(-90, 90), yaw = t.f32(-180, 180) }),
		rate = 60,
	}),
	```

	:::note
	An intent **coalesces**: at most one value per player per tick is delivered. Stale input has no
	value, so an attacker who fills the rate budget cannot convert that into per-packet server
	work. This is the one place merging is semantically safe — `RESEARCH §3.7-E` argues batching
	unreliable traffic is a semantic error in general, and losing a superseded input is the
	exception that proves it. Coalescing itself lands with the transport in M2.
	:::

	:::caution
	As [Channel.command]: the record belongs to no namespace yet, the `rateUnbounded` rule is read
	from `Config` at the declaration, and a `spec` that is not a table raises the VM's index error.
	:::

	@error "nw.intent takes one table, its declaration ..." -- `spec` is not a table
	@error "nw.intent forbids ..." -- `authorize`, `audience`, `args`, `returns` or `timeout` is present
	@error "nw.intent needs a positive finite rate ..." -- `rate` is missing, or is not a number above zero and below infinity
	@error "nw.intent declares rate = ..., which no client can reach ..." -- a rate above 10,000 while `rules.rateUnbounded` is `"error"`
	@error "nw.intent declares burst = ..., so a client may send ..." -- a burst above 10,000 while `rules.rateUnbounded` is `"error"`
	@error "nw.intent takes burst as a whole number of packets ..." -- `burst` is not a whole, finite number
	@error "nw.intent declares burst = ... below rate = ..." -- `burst` is under `rate`
	@error "nw.intent takes maxBytes as a whole number of bytes ..." -- `maxBytes` is not a whole number of at least 1
	@error "nw.intent declares maxBytes = ..." -- `maxBytes` on a schema of fixed size, or above what the schema can produce
	@error "nw.intent takes unreliable as a boolean, got ..." -- `unreliable` is neither a boolean nor nil
	@error "nw.intent needs data to be a netweave type, got ..." -- `data` is not a netweave type
]=]
function Channel.intent<S>(spec: S): Channel<"intent", "none", IntentPayload<S>, nil, nil>
	local raw: any = spec
	rejectForbidden(raw, "intent", { "authorize", "audience", "args", "returns", "timeout" })

	--[[ Once: `checkedRate` also runs the `rateUnbounded` lint, and a channel that warns twice for
	     one declaration is a channel whose warning gets ignored. ]]
	local rate = checkedRate(raw, "intent")

	return make("intent", "AuthorizedInbound", requireType(raw, "data", "intent"), {
		rate = rate,
		burst = checkedBurst(raw, "intent", rate),
		maxBytes = checkedMaxBytes(raw, "intent"),
		unreliable = checkedUnreliable(raw, "intent"),
	})
end

--[=[
	@within Channel
	@function signal
	@param spec S -- data, rate
	@return Channel<"signal", "none", T, nil, nil>

	A client-to-server channel that carries **no authority**: a menu opened, an emote played, a
	tutorial step acknowledged.

	```lua
	openedMenu = nw.signal({
		data = t.struct({ screen = t.u8(0, 8) }),
		rate = 2,
	}),
	```

	The handler receives `Untrusted<T>`.

	:::caution
	This is the class an author reaches for to avoid writing a policy, because it is the shortest
	thing that compiles. `Untrusted<T>` closes that route for code annotated `Trusted<T>`, and only
	for that code — the limit is stated in `DESIGN-API.md` §0 and §10.5 rather than papered over.
	:::

	:::caution
	As [Channel.command]: the record belongs to no namespace yet, the `rateUnbounded` rule is read
	from `Config` at the declaration, and a `spec` that is not a table raises the VM's index error.
	:::

	@error "nw.signal takes one table, its declaration ..." -- `spec` is not a table
	@error "nw.signal forbids ..." -- `authorize`, `audience`, `args`, `returns` or `timeout` is present
	@error "nw.signal needs a positive finite rate ..." -- `rate` is missing, or is not a number above zero and below infinity
	@error "nw.signal declares rate = ..., which no client can reach ..." -- a rate above 10,000 while `rules.rateUnbounded` is `"error"`
	@error "nw.signal declares burst = ..., so a client may send ..." -- a burst above 10,000 while `rules.rateUnbounded` is `"error"`
	@error "nw.signal takes burst as a whole number of packets ..." -- `burst` is not a whole, finite number
	@error "nw.signal declares burst = ... below rate = ..." -- `burst` is under `rate`
	@error "nw.signal takes maxBytes as a whole number of bytes ..." -- `maxBytes` is not a whole number of at least 1
	@error "nw.signal declares maxBytes = ..." -- `maxBytes` on a schema of fixed size, or above what the schema can produce
	@error "nw.signal takes unreliable as a boolean, got ..." -- `unreliable` is neither a boolean nor nil
	@error "nw.signal needs data to be a netweave type, got ..." -- `data` is not a netweave type
]=]
function Channel.signal<S>(spec: S): Channel<"signal", "none", SignalPayload<S>, nil, nil>
	local raw: any = spec
	rejectForbidden(raw, "signal", { "authorize", "audience", "args", "returns", "timeout" })

	--[[ Once: `checkedRate` also runs the `rateUnbounded` lint, and a channel that warns twice for
	     one declaration is a channel whose warning gets ignored. ]]
	local rate = checkedRate(raw, "signal")

	return make("signal", "UntrustedInbound", requireType(raw, "data", "signal"), {
		rate = rate,
		burst = checkedBurst(raw, "signal", rate),
		maxBytes = checkedMaxBytes(raw, "signal"),
		unreliable = checkedUnreliable(raw, "signal"),
	})
end

--[=[
	@within Channel
	@function query
	@param spec S -- args, returns, rate, timeout, authorize
	@return Channel<"query", "none", T, R, nil>

	A request that expects an answer. Authorized like a command, because it reads authoritative
	state and a read is how an exploit finds what to write.

	```lua
	getLoadout = nw.query({
		args = t.u8(0, 2),
		returns = t.struct({ primary = t.u16, secondary = t.u16 }),
		rate = 2,
		timeout = 5,
		authorize = policy.ownsSlot,
	}),
	```

	:::caution
	As [Channel.command]: the record belongs to no namespace yet, the `rateUnbounded` rule is read
	from `Config` at the declaration, and a `spec` that is not a table raises the VM's index error.
	`maxBytes` bounds the request only; the reply's ceiling is derived from `returns` and cannot be
	declared.
	:::

	@error "nw.query takes one table, its declaration ..." -- `spec` is not a table
	@error "nw.query forbids ..." -- `data`, `audience` or `unreliable` is present
	@error "nw.query needs a positive finite rate ..." -- `rate` is missing, or is not a number above zero and below infinity
	@error "nw.query declares rate = ..., which no client can reach ..." -- a rate above 10,000 while `rules.rateUnbounded` is `"error"`
	@error "nw.query declares burst = ..., so a client may send ..." -- a burst above 10,000 while `rules.rateUnbounded` is `"error"`
	@error "nw.query needs a positive finite timeout in seconds, got ..." -- `timeout` is missing, or is not a number above zero and below infinity
	@error "nw.query needs returns to be a netweave type, got ..." -- `returns` is not a netweave type; the same for `args`
	@error "nw.query cannot return an optional at the top level ..." -- `returns` is a `t.optional`
	@error "nw.query takes burst as a whole number of packets ..." -- `burst` is not a whole, finite number
	@error "nw.query declares burst = ... below rate = ..." -- `burst` is under `rate`
	@error "nw.query takes maxBytes as a whole number of bytes ..." -- `maxBytes` is not a whole number of at least 1
	@error "nw.query declares maxBytes = ..." -- `maxBytes` on an `args` schema of fixed size, or above what it can produce
	@error "nw.query needs authorize ..." -- `authorize` is not a policy from `nw.policy` or `nw.all`
]=]
function Channel.query<S>(spec: S): Channel<"query", "none", QueryArgs<S>, QueryReturns<S>, nil>
	local raw: any = spec
	rejectForbidden(raw, "query", { "data", "audience", "unreliable" })

	--[[ Once: `checkedRate` also runs the `rateUnbounded` lint, and a channel that warns twice for
	     one declaration is a channel whose warning gets ignored. ]]
	local rate = checkedRate(raw, "query")

	local timeout = raw.timeout

	if type(timeout) ~= "number" or timeout ~= timeout or timeout <= 0 or timeout == math.huge then
		error(
			`nw.query needs a positive finite timeout in seconds, got {tostring(timeout)}. `
				.. `A request that never resolves is a leak.`,
			2
		)
	end

	local returns = requireType(raw, "returns", "query")

	--[[
		`invoke` reports failure as `nil`, so an answer that can legitimately *be* nil would make the
		two indistinguishable: a handler returning nothing and a server that never replied would
		reach the caller as the same value, and the caller's `if answer then` would be right about
		one of them by accident.

		Refused at the declaration rather than papered over at the call site, because the fix is a
		line the author writes once — wrap it in a struct, and "no loadout" becomes a field that says
		so (`DESIGN-API.md` §7).
	]]
	if returns.kind == "optional" then
		error(
			"nw.query cannot return an optional at the top level. invoke() reports failure by "
				.. "returning nil, so an answer that may itself be nil cannot be told apart from a "
				.. "call that never came back. Wrap it, and the absence becomes a field that says "
				.. "so: returns = t.struct({ found = t.boolean, value = t.optional(...) }).",
			2
		)
	end

	local channel = make("query", "AuthorizedInbound", requireType(raw, "args", "query"), {
		rate = rate,
		burst = checkedBurst(raw, "query", rate),
		maxBytes = checkedMaxBytes(raw, "query"),
		authorize = requirePolicy(raw, "query"),
		stages = Policy.stagesOf(raw.authorize),
		timeout = timeout,
		returns = returns,
		responseCodec = Serdes.fromSchema(returns),
	})

	--[[
		The reply gets a ceiling of its own, derived the same way `make` derives the request's.

		Not declarable, and that asymmetry is the point: `maxBytes` exists to police a *peer*, and
		the peer on a query is the client asking the question. The answer is this server's own bytes,
		so the number here is a check on netweave and on the game's handler rather than on anyone
		else — which is exactly what a derived bound is good at and what a declared one would only
		make configurable.
	]]
	channel.replyMaxBytes = channel.responseCodec.maxSize

	return channel
end

--[=[
	@within Channel
	@function state
	@param spec S -- data, audience
	@return Channel<"state", Scope, T, nil, nil>

	Server-to-client replicated state.

	```lua
	playerState = nw.state({
		data = t.struct({ entityId = t.u16, position = t.vector3 }),
		audience = nw.audience.nearby(120),
	}),
	```

	`broadcast` exists on this channel only if the audience is [Audience.everyone]. That is
	guarantee G3, and it is a type error rather than a runtime check — broadcasting positional
	data to everyone is how wallhacks are fed, and a call site that does it is invisible in review.

	:::caution
	The record returned belongs to no namespace yet and can send nothing until `nw.namespace` names
	it. The audience is kept by reference and is checked for its shape only, a table with a string
	`scope`. A `spec` that is not a table raises the VM's own index error.
	:::

	@error "nw.state takes one table, its declaration ..." -- `spec` is not a table
	@error "nw.state forbids ..." -- `rate`, `burst`, `maxBytes`, `authorize`, `args`, `returns` or `timeout` is present
	@error "nw.state needs data to be a netweave type, got ..." -- `data` is not a netweave type
	@error "nw.state needs an audience ..." -- `audience` is missing
	@error "nw.state was given an audience that nw.audience did not build ..." -- `audience` is anything but `nw.audience.everyone`, `nw.audience.owner`, or what `nw.audience.nearby` or `nw.audience.select` returned; a table with the same fields is not one
	@error "nw.state takes unreliable as a boolean, got ..." -- `unreliable` is neither a boolean nor nil
]=]
function Channel.state<S>(spec: S): Channel<"state", OutboundScope<S>, OutboundPayload<S, "state">, nil, nil>
	local raw: any = spec
	rejectForbidden(raw, "state", { "rate", "burst", "maxBytes", "authorize", "args", "returns", "timeout" })

	return make("state", "Outbound", requireType(raw, "data", "state"), {
		audience = requireAudience(raw, "state"),
		unreliable = checkedUnreliable(raw, "state"),
	})
end

--[[
	Does: returns `spec.store` after checking that it is a table with a `subjects` function and a
	      `read` function. Neither is called here, so what they return is not checked.
	Effects: none. The channel keeps the store by reference, and the tick calls it every frame.
	On error: raises "nw.replicate needs `store`, and got <type>", naming the game's line
	          (`Blame.level`). Game source, never wire data.
	Requires: `spec` is a table. Called directly from `Channel.replicate`.

	A store is a shape rather than a class, so this checks the shape. netweave never requires Charm
	or Replica — there is no package path for either (`CLAUDE.md` §8) — so anything answering
	`subjects` and `read` is one, which is also what makes a test's own table a legitimate store
	rather than a mock.
]]
local function requireStore(spec: any): any
	local store = spec.store

	if type(store) ~= "table" or type(store.subjects) ~= "function" or type(store.read) ~= "function" then
		error(
			`nw.replicate needs \`store\`, and got {typeof(store)}. Build one with nw.store.of(table), `
				.. `nw.store.charm(atom) or nw.store.replica(replicas) — or pass anything `
				.. `with \`subjects()\` and \`read(subject)\`, because a store is a shape and not a `
				.. `dependency.`,
			Blame.level(3)
		)
	end

	--[[ ~~And a `changed` that is present has to be callable.~~ **Removed with the field it
	     checked** (M4 phase 8). It was the whole of what netweave ever did with a change signal —
	     validate it at declaration and never call it — and its own message said a broken one "would
	     be silently never called", which was true of a working one too. `src/replication/Store.luau`
	     has the measurement that settled it. ]]
	return store
end

--[[
	**What can name a replicated subject, and the measurement that decided it** (`PLAN-M6` D-17).

	The client keeps a baseline per subject under the value its subject codec decoded
	(`Baseline.of`, reached from `Inbound`), and every later change looks that value up as a table
	key. So the rule is not about how a kind serialises: a kind is kept if decoding the same bytes
	twice gives two values that index the same entry. One that does not is a new key on every
	packet — no change ever finds the baseline the last one stored, the client asks for the channel
	again every window, and with any required field that did not move it is handed a value only on
	the whole resends (M6 audit TYPES-1 and REPL-6: 11 listener calls in 300 frames against 300, 289
	resyncs against 0). The declaration was accepted by the analyzer and at load.

	Measured under lune 0.10.5, through `Serdes.fromSchema` — write once, read the bytes twice,
	store under the first value and look up by the second:

	  | kind | decodes to | the same entry |
	  |---|---|---|
	  | number (`t.u16`, `t.f32`, `t.f64`) | number | yes |
	  | string | string | yes |
	  | boolean | boolean | yes |
	  | enum | string | yes |
	  | literal (a string, a number) | the literal | yes |
	  | instance | the reference the sidecar carried | yes |
	  | optional, absent | nil | cannot be a key at all |
	  | struct, array, map, set, union | a new table | no |
	  | buffer | a new buffer | no |
	  | vector2, vector3, color3, cframe | a new userdata, `==` to the last and still another key | no |

	**Two rows rest on a stand-in, and the Studio half has to confirm them.** Under lune an Instance
	is a table the sidecar hands back by reference, and the four datatypes are `@lune/roblox`'s
	userdata. In Roblox an Instance is likewise the reference the remote delivered, which is the
	identity a map keyed by Instance already relies on (`MAP_KEYS` in `src/types/init.luau`).
	`Vector3` is the one place the two runtimes are expected to differ: in Roblox it is the VM's
	native `vector`, and two equal native vectors do index one entry (measured here with
	`vector.create`, not through a codec). It is refused all the same, for the reason `t.map` gives
	for refusing it as a key — a schema is not allowed to depend on whether the runtime interns a
	datatype — and because a declaration that loads in Studio and is refused under lune would take
	every lune test of that game with it.

	An optional is refused even though a present one decodes to its inner value: absent it is nil,
	which no table takes as a key, so the reader would raise on a subject the wire is free to carry.

	Not asked here: whether two subjects the server tells apart stay apart on the wire. `t.f32`
	rounds, so two store keys that are one `f32` are one subject on the client (M6 audit REPL-9).
]]
local SUBJECT_KINDS: { [string]: boolean } = {
	number = true,
	string = true,
	boolean = true,
	enum = true,
	literal = true,
	instance = true,
}

--[[
	Does: returns the schema written in `spec.subject`, after checking that it is a netweave type
	      and that its kind is one of `SUBJECT_KINDS` — a kind whose decoded value finds the entry
	      an earlier decode of the same bytes stored. It is the load-time half of the type function
	      `ReplicateSubject`, for a declaration the analyzer did not see.
	Effects: none.
	On error: raises "nw.replicate needs subject to be a netweave type" (`requireType`) or
	          "nw.replicate cannot key its values by a <kind> subject", both naming the game's line
	          (`Blame.level`). Game source, never wire data.
	Requires: `spec` is a table. Called directly from `Channel.replicate`, which the fallback level 3
	          is counted from.
]]
local function requireSubject(spec: any): Types.Descriptor
	local subject = spec.subject

	if not isType(subject) then
		error(`nw.replicate needs subject to be a netweave type, got {typeof(subject)}`, Blame.level(3))
	end

	local kind = subject.kind

	if not SUBJECT_KINDS[kind] then
		local why = if kind == "optional"
			then "an optional is nil when it is absent, and nil is no key at all"
			else `a {kind} decodes to a fresh value on every packet, so no change would ever find `
				.. `the value the last one stored and the channel would ask for a resync every window`

		error(
			`nw.replicate cannot key its values by a {kind} subject. The client keeps one value per `
				.. `subject, under the subject it decoded, and {why}. Use t.u16 for ids, `
				.. `t.string(0, 32) for names, an enum, t.boolean or t.instance, and put the rest in `
				.. `\`data\`.`,
			Blame.level(3)
		)
	end

	return subject
end

--[=[
	@within Channel
	@function replicate
	@param spec S -- data, subject, audience, store
	@return Channel<"replicate", Scope, T, nil, Subject>

	Server-to-client replicated state, sent as **changes** against what each client already has.

	```lua
	inventory = nw.replicate({
		subject = t.u16,
		data = t.struct({ slot = t.u8, count = t.u16, item = t.string(0, 24) }),
		audience = nw.audience.owner,
		store = nw.store.of(byPlayer),
	}),
	```

	The server never calls this channel. `store` is the only way in — netweave reads it once a tick,
	works out what each client is missing, and sends that. A twelve-field subject where one field
	moved is three bytes.

	:::caution
	`unreliable` is **forbidden**, and that is the whole difference between this and [Channel.state].
	A dropped `state` packet costs one tick of staleness and the next corrects it. A dropped *change*
	leaves that client permanently and silently wrong, because every later change is relative to a
	baseline it does not have. If losing one is acceptable, the class you want is `state`.
	:::

	:::caution
	**The value a handler receives is frozen, and it is this client's baseline.** A change is folded
	into what the client already had, and every subtree the patch did not touch is shared with it —
	that sharing is why one field of twelve costs three bytes. Writing into the value would therefore
	rewrite the base the *next* patch is applied to, so `value.hp -= 1` for a prediction would leave
	that field wrong for ever with nothing to say so. Keep your own copy instead:
	`local mine = table.clone(value)`.
	:::

	:::caution
	**A value naming an Instance a client cannot see is kept back on that client.** Roblox delivers
	nil for one in `ServerStorage` or streamed out, and nil is not what the server said, so the
	listener is not called for that subject: it keeps the value it last had, until a change leaves it
	naming only Instances that arrived. If the Instance arrives later the client finds out by asking
	for the channel again, at a gap that doubles from one `resyncTicks` window to 64. Reported at
	`parse` as a missing instance. Replicate an id, or give the channel an audience that can see what
	its values name.
	:::

	:::caution
	**`subject` is a key, so it has to be a kind that can be one.** The client keeps one value per
	subject under the subject it decoded: a number, a string, a boolean, an enum, a literal or an
	Instance finds that value again on the next packet. A struct, an array, a map, a set, a union or
	a buffer decodes to a new table or buffer every time, a `t.vector3`, `t.vector2`, `t.cframe` or
	`t.color3` to a new datatype, and a `t.optional` to nil — each is refused here and by the
	analyzer, because a channel keyed by one would never deliver a change. Name the subject with an
	id or a name and put the rest in `data`.
	:::

	:::note
	There is only one packet shape. A client with no baseline is sent a change against **nothing**,
	which writes every field — the same bytes a snapshot would have cost, because the flags fit in
	the byte the schema's own flags were already using. So there is no snapshot/patch bit on the
	wire, and a join, a resync and an audience entry are the same code.
	:::

	:::caution
	The record keeps `store` by reference, and once the channel is in a namespace the server's tick
	calls `store.subjects()` and `store.read(subject)` every frame, and the audience's selector with
	them. Only the store's shape is checked here. The record belongs to no namespace until
	`nw.namespace` names it, and a `spec` that is not a table raises the VM's own index error.
	:::

	@error "nw.replicate takes one table, its declaration ..." -- `spec` is not a table
	@error "nw.replicate forbids ..." -- `rate`, `burst`, `maxBytes`, `authorize`, `args`, `returns`, `timeout` or `unreliable` is present
	@error "nw.replicate needs data to be a netweave type, got ..." -- `data` is not a netweave type; the same for `subject`
	@error "nw.replicate cannot key its values by a ... subject" -- `subject` is a struct, array, map, set, union, buffer, vector2, vector3, cframe, color3 or optional
	@error "nw.replicate needs an audience ..." -- `audience` is missing
	@error "nw.replicate was given an audience that nw.audience did not build ..." -- `audience` is anything but `nw.audience.everyone`, `nw.audience.owner`, or what `nw.audience.nearby` or `nw.audience.select` returned; a table with the same fields is not one
	@error "nw.replicate needs `store`, and got ..." -- `store` is not a table with `subjects` and `read` functions
]=]
function Channel.replicate<S>(spec: S): Channel<
	"replicate",
	OutboundScope<S>,
	ReplicatePayload<S>,
	nil,
	ReplicateSubject<S, Instance>
>
	local raw: any = spec
	rejectForbidden(
		raw,
		"replicate",
		{ "rate", "burst", "maxBytes", "authorize", "args", "returns", "timeout", "unreliable" }
	)

	local data = requireType(raw, "data", "replicate")
	local channel = make("replicate", "Outbound", data, {
		audience = requireAudience(raw, "replicate"),
		subject = requireSubject(raw),
		store = requireStore(raw),

		--[[ Not `checkedUnreliable`, because the field is forbidden above and this is the answer
		     rather than a default that could be overridden. ]]
		unreliable = false,
	})

	--[[ Two derived codecs beside the state one `make` built. `subjectCodec` names which value this
	     is — the only class that needs to, because the client keeps one per subject — and `delta`
	     is the change itself. ]]
	channel.subjectCodec = Serdes.fromSchema(channel.subject)
	channel.delta = Delta.build(Ir.lower(data))

	--[[
		The wire ceiling is the *patch's*, not the state's, and it is larger: a change carries one
		bit per field on top of the values. A client refuses against this before decoding, so
		leaving it at the state's ceiling would have a replicated channel refuse its own honest
		traffic — which is precisely the defect an external review found in `Ir.ceiling` and
		`PLAN-M3` phase 9 fixed. The subject's own bytes are on top of both.
	]]
	channel.maxBytes = channel.subjectCodec.maxSize + channel.delta.layout.maxSize

	--[[
		How a change is framed, which is neither codec's answer alone.

		**Always `counted`.** The same channel emits a removal — the flag bytes and nothing behind
		them — and a change carrying values, so a reader cannot know from the schema where a refused
		one ends, and stepping over a refused packet is guarantee G5. That is the length prefix
		earning its byte rather than spending one.

		The instance count is written only when something on this channel can carry an Instance,
		which for most replicated state is nothing at all.
	]]
	local carriesInstances = not (channel.subjectCodec.instances == 0 and channel.delta.layout.instances == 0)

	channel.changeInstances = carriesInstances
	channel.changeFraming = table.freeze({
		framing = "counted",
		instances = if carriesInstances then nil else 0,
		fixedSize = nil,
	})

	return channel
end

--[=[
	@within Channel
	@function event
	@param spec S -- data, audience
	@return Channel<"event", Scope, T, nil, nil>

	A server-to-client occurrence — something happened, once.

	```lua
	hitConfirmed = nw.event({
		data = t.struct({ victim = t.u16, damage = t.u8 }),
		audience = nw.audience.owner,
	}),
	```

	The difference from [Channel.state] is what M4 does with it: state is a value that can be
	delta-replicated and re-sent to a late joiner, an event is a moment that cannot.

	:::caution
	As [Channel.state]: the record belongs to no namespace yet, the audience is checked for its shape
	only, and a `spec` that is not a table raises the VM's own index error.
	:::

	@error "nw.event takes one table, its declaration ..." -- `spec` is not a table
	@error "nw.event forbids ..." -- `rate`, `burst`, `maxBytes`, `authorize`, `args`, `returns` or `timeout` is present
	@error "nw.event needs data to be a netweave type, got ..." -- `data` is not a netweave type
	@error "nw.event needs an audience ..." -- `audience` is missing
	@error "nw.event was given an audience that nw.audience did not build ..." -- `audience` is anything but `nw.audience.everyone`, `nw.audience.owner`, or what `nw.audience.nearby` or `nw.audience.select` returned; a table with the same fields is not one
	@error "nw.event takes unreliable as a boolean, got ..." -- `unreliable` is neither a boolean nor nil
]=]
function Channel.event<S>(spec: S): Channel<"event", OutboundScope<S>, OutboundPayload<S, "event">, nil, nil>
	local raw: any = spec
	rejectForbidden(raw, "event", { "rate", "burst", "maxBytes", "authorize", "args", "returns", "timeout" })

	return make("event", "Outbound", requireType(raw, "data", "event"), {
		audience = requireAudience(raw, "event"),
		unreliable = checkedUnreliable(raw, "event"),
	})
end

--[=[
	@within Channel
	@function isChannel
	@param value any
	@return boolean
	@private

	Whether `value` is a record one of the constructors built, in this copy of netweave.

	~~Any table with a string `primitive`.~~ Asked of the records [make] built, because a table that
	only looked like one passed: `{ primitive = "x", qualified = "" }` reached `View.build` and raised
	there in the VM's words, after the channels walked before it had been claimed (M4 report finding
	16 and M4-1's duck-typed non-channel; M6 audit API-10, M6-48). Weakly keyed, so a record nothing
	else holds is not kept for having been made.
]=]
function Channel.isChannel(value: any): boolean
	return made[value] == true
end

return Channel
