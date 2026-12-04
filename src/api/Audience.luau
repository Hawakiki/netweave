--!strict
--!optimize 2

--[=[
	@class Audience

	Who a server-to-client channel reaches. Guarantee G3: every `state` and `event` declares this,
	and `broadcast` exists only where the audience is everyone.

	```lua
	playerState = nw.state({
		data = t.struct({ position = t.vector3 }),
		audience = nw.audience.nearby(120),
	}),
	```

	Making the recipient set a *declaration* rather than a call site is the point. Positional data
	leaking to players who cannot see it is how wallhacks are fed, and a call site that sends to
	everyone is invisible in review — a declaration is one reviewable line per channel.
]=]

--[[
	Evaluation belongs to the transport (`src/transport/Recipients.luau`), which resolves an audience
	per publish and, on a replicated channel, per subject per tick; caching a recipient set per tick
	is still open (`DESIGN-API.md` §11, `PLAN-M5`). What this module fixes is the *shape*: an audience
	carries a `scope` singleton
	that the directional views branch on, which is what makes G3 a type error rather than a
	runtime check nobody runs.
]]

local Audience = {}

--[[
	Every audience this module has built, and nothing else. Weak keys, so a `nearby` or a `select`
	made for a channel that was never declared is collected with nothing holding it here.

	`Channel` asks through `isAudience` rather than reading the shape, because the shape is two
	fields read by two different parts — `scope` by the views, `kind` by the transport — and a
	table written by hand can make them disagree (M6 audit, `M6-36`). A frozen table from one of
	the four constructors cannot.
]]
local built: { [any]: true } = setmetatable({}, { __mode = "k" }) :: any

--[[
	Does: records `audience` as one this module built, and returns it
	Effects: adds a weak entry to `built`
	On error: none
	Requires: called only by this module's own constructors, on the frozen table each returns
]]
local function made<S>(audience: S): S
	built[audience] = true
	return audience
end

--[=[
	@type Scope "everyone" | "subset"
	@within Audience

	Whether the audience is provably every player. Only `everyone` gets `broadcast`.
]=]
export type Scope = "everyone" | "subset"

--[=[
	@interface Audience
	@within Audience
	.scope Scope
	.kind "everyone" | "owner" | "nearby" | "select"
	.radius number? -- `nearby`
	.select ((subject: any) -> { Player })? -- `select`

	:::caution
	`select` runs per publish, and on a replicated channel per subject per tick. An expensive
	selector is charged to every one of those; nothing caches it yet (`PLAN-M5`).
	:::

	:::caution
	**A type for a value this module built, not a shape to fill in.** A channel takes
	[Audience.everyone], [Audience.owner], or what [Audience.nearby] or [Audience.select] returned,
	and refuses any other table at load — one with these same fields included — because `scope`
	and `kind` are read by different parts and a table written by hand can make them disagree.
	:::
]=]
export type Audience<S> = {
	scope: S,
	kind: "everyone" | "owner" | "nearby" | "select",
	radius: number?,
	select: ((subject: any) -> { Player })?,
}

--[=[
	@prop everyone Audience<"everyone">
	@within Audience

	Every connected player. The only audience that permits `broadcast`.
]=]
Audience.everyone = made(table.freeze({
	scope = "everyone" :: "everyone",
	kind = "everyone" :: "everyone",
}) :: Audience<"everyone">)

--[=[
	@prop owner Audience<"subset">
	@within Audience

	The player the published subject belongs to, and nobody else. The right default for anything
	that is per-player state — inventory, cooldowns, currency.
]=]
Audience.owner = made(table.freeze({
	scope = "subset" :: "subset",
	kind = "owner" :: "owner",
}) :: Audience<"subset">)

--[=[
	@within Audience
	@function nearby
	@param studs number -- must be positive and finite
	@return Audience<"subset">

	Players within `studs` of the subject.

	```lua
	audience = nw.audience.nearby(120),
	```

	:::note
	A radius is a *replication* decision, not a security one on its own: a player who is inside
	the radius still receives the data. It narrows what an attacker can see to what they could
	plausibly see anyway.
	:::

	@error "nw.audience.nearby takes a radius in studs, got ..." -- `studs` is not a number, or is NaN, zero, negative or infinite
]=]
function Audience.nearby(studs: number): Audience<"subset">
	if type(studs) ~= "number" or studs ~= studs or studs <= 0 or studs == math.huge then
		error(
			`nw.audience.nearby takes a radius in studs, got {tostring(studs)}. Write the number the `
				.. `game actually needs — nw.audience.nearby(120) — because it is also the answer to `
				.. `"how far away can a wallhack read this from".`,
			2
		)
	end

	return made(table.freeze({
		scope = "subset" :: "subset",
		kind = "nearby" :: "nearby",
		radius = studs,
	}) :: Audience<"subset">)
end

--[=[
	@within Audience
	@function select
	@param chooser (subject: any) -> { Player }
	@return Audience<"subset">

	An explicit recipient list, computed per publish. The escape hatch for an audience the built-in
	kinds do not describe — a team, a party, a spectator list.

	```lua
	audience = nw.audience.select(function(match)
		return match.spectators
	end),
	```

	:::caution
	Returning every player here is not the same as `everyone`: it does not unlock `broadcast`, and
	it should not, because the type system cannot check that the list is complete.
	:::

	:::caution
	`chooser` is game code that the transport calls later, on the send path: once per publish, and
	on a replicated channel once per subject per tick. What it returns is not checked here.
	:::

	@error "nw.audience.select takes a function from the subject to a list of players, got ..." -- `chooser` is not a function
]=]
function Audience.select(chooser: (subject: any) -> { Player }): Audience<"subset">
	if type(chooser) ~= "function" then
		error(
			"nw.audience.select takes a function from the subject to a list of players, got "
				.. typeof(chooser)
				.. ". Write it as: nw.audience.select(function(subject) return { subject } end).",
			2
		)
	end

	return made(table.freeze({
		scope = "subset" :: "subset",
		kind = "select" :: "select",
		select = chooser,
	}) :: Audience<"subset">)
end

--[=[
	@within Audience
	@function isAudience
	@param value any
	@return boolean
	@private

	Whether this module built `value`: one of the two constants, or what [Audience.nearby] or
	[Audience.select] returned. Not a shape test — a table with the same fields is not one.
	`Channel` asks it of every `audience` a declaration names.
]=]
function Audience.isAudience(value: any): boolean
	return built[value] == true
end

return table.freeze(Audience)
