--!strict
-- netweave:expect 73

--[[
	The negative controls for the declaration surface. Every statement below **must** fail
	analysis, and `analyze.luau` fails the build if the count moves in either direction.

	This is the file that actually tests guarantees G1, G2, G3 and G6, because those guarantees
	are the absence of something: a declaration you cannot write, a method that is not there. A
	rejection file that stops erroring means a guarantee has silently stopped being enforced,
	which is worse than a build break — nothing announces it.

	One diagnostic per numbered case. Adding a case means raising the header count.
]]

local nw = require("../src/netweave")
local t = require("../src/types")
local View = require("../src/api/View")

local allow = nw.policy(function()
	return function()
		return nw.allow()
	end
end)

type Shot = { origin: Vector3, seq: number }

local ShotSchema = t.struct({ origin = t.vector3, seq = t.u16 })
local StateSchema = t.struct({ entityId = t.u16 })

-- ---------------------------------------------------------------------------------------------
-- G2 — every inbound channel declares a rate budget
-- ---------------------------------------------------------------------------------------------

--[[ 1. A command with no rate. ]]
local _noRate = nw.command({ -- netweave:reject nw.command needs `rate`
	data = ShotSchema,
	authorize = allow,
})

--[[ 2. A signal with no rate. The class carries no authority, which does not make it free. ]]
local _signalNoRate = nw.signal({ -- netweave:reject nw.signal needs `rate`
	data = ShotSchema,
})

-- ---------------------------------------------------------------------------------------------
-- G1 — a state-changing channel has no listener until a policy is attached
-- ---------------------------------------------------------------------------------------------

--[[ 3. A command with no authorize. ]]
local _noPolicy = nw.command({ -- netweave:reject nw.command needs `authorize`
	data = ShotSchema,
	rate = 20,
})

--[[ 4. A query with no authorize. A read is how an exploit finds what to write. ]]
local _queryNoPolicy = nw.query({ -- netweave:reject nw.query needs `authorize`
	args = t.u8(0, 2),
	returns = StateSchema,
	rate = 2,
	timeout = 5,
})

--[[ 5. An intent that authorizes. Forbidden, or the class name is a lie: per-packet approval is
     exactly what an intent says it does not do. ]]
local _intentAuthorizes = nw.intent({ -- netweave:reject nw.intent forbids `authorize`
	data = ShotSchema,
	rate = 60,
	authorize = allow,
})

--[[ 6. A signal that authorizes. If you need to approve it, it was a command. ]]
local _signalAuthorizes = nw.signal({ -- netweave:reject nw.signal forbids `authorize`
	data = ShotSchema,
	rate = 2,
	authorize = allow,
})

-- ---------------------------------------------------------------------------------------------
-- G3 — every server-to-client channel declares its audience
-- ---------------------------------------------------------------------------------------------

--[[ 7. A state with no audience. There is no default, because the default everyone reaches for
     is "everyone", and that is how positional data feeds a wallhack. ]]
local _noAudience = nw.state({ -- netweave:reject needs `audience`
	data = StateSchema,
})

--[[ 8. An event that budgets. The server is the sender; there is nobody to rate limit. ]]
local _outboundRate = nw.event({ -- netweave:reject nw.event forbids `rate`
	data = StateSchema,
	audience = nw.audience.owner,
	rate = 10,
})

-- ---------------------------------------------------------------------------------------------
-- G6 — direction is a class, not a string field
-- ---------------------------------------------------------------------------------------------

local combat = nw.namespace("rejects", {
	fireWeapon = nw.command({ data = ShotSchema, rate = 20, authorize = allow }),
	openedMenu = nw.signal({ data = t.struct({ screen = t.u8 }), rate = 2 }),
	playerState = nw.state({ data = StateSchema, audience = nw.audience.nearby(120) }),
	roundOver = nw.event({ data = StateSchema, audience = nw.audience.everyone }),
})

--[[ 9. The server does not send. ]]
combat.server.fireWeapon:send({ origin = Vector3.zero, seq = 1 }) -- netweave:reject Key 'send' not found

--[[ 10. The client does not listen to a command. ]]
combat.client.fireWeapon:listen(function() end) -- netweave:reject Key 'listen' not found

--[[ 11. The client does not publish. ]]
combat.client.playerState:publish(nil, { entityId = 1 }) -- netweave:reject Key 'publish' not found

--[[ 12. `broadcast` exists only where the audience is everyone. `playerState` is `nearby(120)`,
     so the method is absent rather than present and refusing at runtime — the difference between
     a leak that never ships and one that ships and is found later. ]]
combat.server.playerState:broadcast({ entityId = 1 }) -- netweave:reject Key 'broadcast' not found

-- ---------------------------------------------------------------------------------------------
-- Trust
-- ---------------------------------------------------------------------------------------------

local function giveItem(_request: nw.Trusted<{ screen: number }>) end

--[[ 13. A signal's payload is `Untrusted<T>` and must not reach a function that declared
     `Trusted<T>`. This is the whole of §6 in one line; if it stops erroring, the brand has become
     decoration. ]]
combat.server.openedMenu:listen(function(_ctx, opened)
	giveItem(opened) -- netweave:reject '{ __nwTrusted: true } & { screen: number }'
end)

--[[ 14. `maxBytes` on a class the server sends. The server is not a peer whose payload size needs
     policing, and the schema gives every channel a ceiling regardless — so the field would be
     configuring a check that does not apply to it. ]]
local _oversizedEvent = nw.event({ -- netweave:reject nw.event forbids `maxBytes`
	data = t.struct({ seq = t.u16 }),
	audience = nw.audience.everyone,
	maxBytes = 4,
})

--[[ 15. And `burst`, for the same reason `rate` is forbidden here: the depth of a budget that
     does not exist. ]]
local _burstyEvent = nw.event({ -- netweave:reject nw.event forbids `burst`
	data = t.struct({ seq = t.u16 }),
	audience = nw.audience.everyone,
	burst = 30,
})

--[[ 16. A bare table literal claiming to be trusted.

     This is the case that made §6's central claim false until M3 phase 3. The tag used to be
     `{ __nwTrusted: true? }` — *optional* — and a table literal checked against an optional
     property is inferred to satisfy it, so any literal of the right shape was `Trusted<T>` and
     "only three things produce it" was not true. The tag is required now. ]]
giveItem({ screen = 1 }) -- netweave:reject missing field '__nwTrusted'

--[[ 17. The same laundering one step less obvious, and the one a programmer actually writes:
     take an untrusted payload apart and put it back together. The brand is on the container, so
     a new container is a new brand — which is exactly why the container's tag has to be
     something a literal cannot supply by accident. ]]
combat.server.openedMenu:listen(function(_ctx, opened)
	giveItem({ screen = opened.screen }) -- netweave:reject missing field '__nwTrusted'
end)

--[[ 18. Pins the `Untrusted` brand specifically.

     Case 13 above would still fail if `Untrusted` became `any` tomorrow, because what it really
     tests is the *absence* of `__nwTrusted`. This one fails only because `__nwUntrusted` is
     present and required, so it is the case that notices if that half turns into decoration —
     the failure `spike/declare/README.md` Q5 documents and that dropped M1's count from 13 to 8
     without anything announcing it. ]]
local function sanitise(_wire: nw.Untrusted<{ screen: number }>) end

sanitise({ screen = 1 }) -- netweave:reject missing field '__nwUntrusted'

--[[ 19. `nw.validate` takes a schema, and a policy is not one. The shared M3 plan proposed
     `nw.validate(policy)`; the implemented shape is `nw.validate(schema, value)` and this is the
     case that keeps the other reading from compiling. ]]
local _validatedByPolicy = nw.validate(allow, { screen = 1 }) -- netweave:reject nw.validate takes a netweave type

--[[ 20. `nw.replicate` without a `store`. netweave does not own the state it replicates, so there
     is nothing to send without one — and the store being required at *declaration* rather than at
     a call site is what makes it the only way in. ]]
local _storeless = nw.replicate({ -- netweave:reject nw.replicate needs `store`
	subject = t.u16,
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
})

--[[ 21. And without a `subject`. It is the one class that names its subjects on the wire, because
     the client keeps a value per subject and has to know which one arrived. ]]
local _subjectless = nw.replicate({ -- netweave:reject nw.replicate needs `subject`
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
	store = nw.store.of({}),
})

--[[ 22. **`unreliable` on a replicated channel**, which is the whole reason this is a class rather
     than a flag on `nw.state` (`PLAN-M4` D-1). A dropped `state` packet costs one tick; a dropped
     *change* leaves that client wrong for the session, because every later change is relative to a
     baseline it does not have. A single class with a flag meaning "fine" or "silently wrong
     forever" depending on its value is the shape this design exists to make unwritable. ]]
local _lossy = nw.replicate({ -- netweave:reject nw.replicate forbids `unreliable`
	subject = t.u16,
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
	store = nw.store.of({}),
	unreliable = true,
})

--[[ 23. The server view of a replicated channel has **no `publish`**, and that absence is the
     class's argument made mechanical: the store is the only way in, so a second one would be a way
     to be wrong that nothing could detect. ]]
local world = nw.namespace("world", {
	inventory = nw.replicate({
		subject = t.u16,
		data = t.struct({ hp = t.u8 }),
		audience = nw.audience.everyone,
		store = nw.store.of({}),
	}),
})

world.server.inventory:publish(1, { hp = 1 }) -- netweave:reject Key 'publish' not found

--[[ 24. An **optional** payload carries the same brand a required one does, and until M4 it carried
     none: `T?` is a union, and the branding tested for a bare table. A `signal` handed its handler a
     plain `{ screen: number }?`, `nw.Trusted<Req?>` reduced to `Req?`, and the two coincided — so
     client data reached a function annotated for trusted data with nothing at the call site to see.
     `tests/api_ok.luau` holds the positive half; this is the one that must not compile. ]]
local function authoritativeOptional(_request: nw.Trusted<{ screen: number }?>) end

local menus = nw.namespace("menus", {
	open = nw.signal({ data = t.optional(t.struct({ screen = t.u8 })), rate = 10 }),
})

menus.server.open:listen(function(_ctx, request)
	authoritativeOptional(request) -- netweave:reject '({ __nwTrusted: true } & { screen: number })?'
end)

--[[
	25-35. **A subject that is a new key on every packet** (`PLAN-M6` D-17; M6 audit TYPES-1, REPL-6).

	The client keeps a replicated value under the subject it decoded. A struct, an array, a map, a
	set, a union and a buffer decode to a fresh table or buffer each time, the four datatypes to a
	fresh userdata, and an optional to nil, which is no key at all — so a channel keyed by any of them
	never finds the baseline its last packet stored. Both layers accepted all of it: analysis was
	clean, the declaration loaded, and a channel with one unmoved field delivered 11 values in 300
	frames while asking for a resync in 289 of them.

	One case per kind rather than per family, because the type function reads the *payload* and each
	of these reaches it by a different road: a struct is a table, a union a union of tables, an
	optional a union with nil, a datatype an extern type that is not an `Instance`. The kinds that
	stay legal are in `tests/api_ok.luau`, each with its listener annotated — two of them, `t.instance`
	and `t.player`, are extern types as well, so those lines are what notices this refusing too much.

	Declared bare and not inside a namespace: a namespace maps the channel through both views, and
	one mistake would be several diagnostics on several lines.
]]
local _structSubject = nw.replicate({ -- netweave:reject a fresh table on every read
	subject = t.struct({ zone = t.u8, id = t.u8 }),
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
	store = nw.store.of({}),
})

local _arraySubject = nw.replicate({ -- netweave:reject a fresh table on every read
	subject = t.array(t.u8, 1, 4),
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
	store = nw.store.of({}),
})

local _mapSubject = nw.replicate({ -- netweave:reject a fresh table on every read
	subject = t.map(t.u8, t.u8, 0, 4),
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
	store = nw.store.of({}),
})

local _setSubject = nw.replicate({ -- netweave:reject a fresh table on every read
	subject = t.set(t.u8, 0, 4),
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
	store = nw.store.of({}),
})

local _unionSubject = nw.replicate({ -- netweave:reject a fresh table on every read
	subject = t.union({ npc = t.u16, prop = t.u8 }),
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
	store = nw.store.of({}),
})

local _bufferSubject = nw.replicate({ -- netweave:reject a fresh buffer on every read
	subject = t.buffer(1, 4),
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
	store = nw.store.of({}),
})

local _vector3Subject = nw.replicate({ -- netweave:reject a Roblox datatype
	subject = t.vector3,
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
	store = nw.store.of({}),
})

local _vector2Subject = nw.replicate({ -- netweave:reject a Roblox datatype
	subject = t.vector2,
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
	store = nw.store.of({}),
})

local _cframeSubject = nw.replicate({ -- netweave:reject a Roblox datatype
	subject = t.cframe,
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
	store = nw.store.of({}),
})

local _color3Subject = nw.replicate({ -- netweave:reject a Roblox datatype
	subject = t.color3,
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
	store = nw.store.of({}),
})

local _optionalSubject = nw.replicate({ -- netweave:reject nil cannot be a key at all
	subject = t.optional(t.u16),
	data = t.struct({ hp = t.u8 }),
	audience = nw.audience.everyone,
	store = nw.store.of({}),
})

-- ---------------------------------------------------------------------------------------------
-- The canary: two diagnostics this file expects and does not get
-- ---------------------------------------------------------------------------------------------

--[[
	**Everything below this line should error and does not, and the header count says so by not
	counting it.**

	`local ns: nw.Views<D> = <a namespace>` — an annotated local with a value assigned into it —
	makes the whole file stop reporting anything about `ns`, retroactively. The two statements below
	are copies of cases 3 and 11 above; on their own they are two diagnostics, and after the
	annotation they are none.

	It is specifically that shape. Measured against the same declarations, at
	`--flag:LuauSolverV2=true`:

	  | written as | diagnostics |
	  |---|---|
	  | no annotation at all | 2 |
	  | `type V = nw.Views<D>`, never assigned through | 2 |
	  | `local v = ns :: nw.Views<D>` | 2 |
	  | `local v: nw.Views<D>` with no value | 2 |
	  | `local v: typeof(ns) = ns` | 2 |
	  | a parameter typed `nw.Views<D>`, called with `ns` | 2 |
	  | **`local v: nw.Views<D> = ns`** | **0** |

	So the working spellings outnumber the broken one and are the ones `tests/api_ok.luau` pins.
	What this section pins is the hazard itself: it is here because M4's security report found it,
	and because nothing in `tests/` had ever written `Views<` — the erasure removes diagnostics, so
	no rejection count could see it and no `_ok` file could either.

	**If the two statements below start erroring, the hazard is gone**: delete this section, lower the
	header by two, and take the caution off `View.Views` and `DESIGN-API.md` §7. That is the only way
	this file is allowed to hold code that does not error. ~~If the count moves to 25~~ — the count is
	the wrong instrument for it, because a case added anywhere else moves it too, which is what
	happened when the channel record's fields became `read`.
]]
--[[
	**The negative controls for the three types `PLAN-M5` phase 2 added** (acceptance 2). `api_ok`
	annotates `nw.Policy<Kit>`, `nw.Snapshot` and `nw.Observer` and uses each; these are the same
	three annotations given something that is not one, because a type that accepts everything is a
	name rather than a type.
]]
local _notAPolicy: nw.Policy<{ x: number }> = function() end -- netweave:reject Configured<{ x: number }>
local _notASnapshot: nw.Snapshot = { rules = "quiet", limits = {} } -- netweave:reject but got 'string'
local _notAnObserver: nw.Observer = function(_rejection: number) end -- netweave:reject '(Rejection) -> ()'

--[[
	**A composed policy takes no configuration, and the type says so** (issue #8).

	`nw.all` was typed to return `Policy<T>`, the shape that can be called with a table of options,
	while the value it builds has no factory to hand them to — so `nw.all(alive)({})` type-checked and
	raised on every run. It returns `nw.Configured<T>` now, which attaches wherever a policy goes and
	has no call.

	The second line is the control, and was refused before the first one was: a policy already given
	its options is the other value of that type, so the two lines have to carry the same diagnostic.
	If only the first stops erroring, `nw.all`'s return has widened again; if both do, `Configured`
	has become callable or `any`.
]]
local _reconfiguredComposition = nw.all(allow)({}) -- netweave:reject Cannot call a value of type Configured
local _configuredTwice = allow({})({}) -- netweave:reject Cannot call a value of type Configured

--[[ And the narrower type still carries its payload: a composition over one request is not a policy
     over another. This is the line that notices if `nw.all`'s return turns into `any`, which would
     also make the call above an error-free one — two lines, so the two causes read differently. ]]
local onlyX = nw.policy(function()
	return function(_ctx: nw.Ctx, _request: { x: number })
		return nw.allow()
	end
end)

local _wrongPayload: nw.Configured<{ y: string }> = nw.all(onlyX) -- netweave:reject Configured<{ y: string }>

--[[
	**A misspelt key is refused, and so is a key of the wrong type** (M4 report finding 45).

	Each class used to forbid a hand-picked list of keys belonging to *other* classes and check nothing
	else, so `maxbytes = 4`, `bursts = 50`, `authorise`, `Rate`, `timeOut` and `rate_` all compiled —
	the runtime ignored the key and the author believed a ceiling or a depth was set. Twenty-two such
	declarations produced one diagnostic in the M4 probe; they produce fifteen now. Each class passes
	the keys it takes and the walk reports the rest: a key of another class keeps that class's reason,
	anything else is a spelling and the message lists what the class does take.
]]
local _typoKey = nw.command({ data = t.struct({ x = t.u8 }), rate = 20, authorize = allow, maxbytes = 4 }) -- netweave:reject has no `maxbytes`
local _wrongClassKey =
	nw.command({ data = t.struct({ x = t.u8 }), rate = 20, authorize = allow, store = nw.store.of({}) }) -- netweave:reject forbids `store`
local _typoValue = nw.command({ data = t.struct({ x = t.u8 }), rate = 20, authorize = allow, maxBytes = "4" }) -- netweave:reject takes `maxBytes` as a number
local _typoBurst = nw.intent({ data = t.struct({ x = t.u8 }), rate = 60, burst = "60" }) -- netweave:reject takes `burst` as a number
local _typoUnreliable =
	nw.event({ data = t.struct({ x = t.u8 }), audience = nw.audience.everyone, unreliable = "yes" }) -- netweave:reject takes `unreliable` as a boolean
local _typoOnEvent =
	nw.event({ data = t.struct({ x = t.u8 }), audience = nw.audience.everyone, ratelimit = 5 }) -- netweave:reject has no `ratelimit`

--[[
	**A channel's fields are `read`, so switching a guarantee off takes a cast** (M4 report finding 6).

	`Inbound` reads `authorize`, `rate` and `maxBytes` per packet and treats a nil `authorize` as
	allow, so each of these was one typed line that took G1 or G2 off — and a reviewer grepping for
	`:: any` found nothing, because none was needed. The three below are the three the transport
	reads; `Channel.Channel` says why the record itself is not frozen at seal.
]]
local guarded = nw.namespace("guarded", {
	fire = nw.command({ data = t.struct({ x = t.u8 }), rate = 10, authorize = allow }),
})

guarded.channels.fire.authorize = nil -- netweave:reject Property authorize of table 'Channel<"command", "none", { x: number }, nil, nil>' is read-only
guarded.channels.fire.rate = 1000000000 -- netweave:reject Property rate of table 'Channel<"command", "none", { x: number }, nil, nil>' is read-only
guarded.channels.fire.maxBytes = 1000000000 -- netweave:reject Property maxBytes of table 'Channel<"command", "none", { x: number }, nil, nil>' is read-only

local canary = nw.namespace("canary", {
	fire = nw.command({ data = t.struct({ x = t.u8 }), rate = 10, authorize = allow }),
})

local _erased: nw.Views<typeof(canary.channels)> = canary

canary.server.fire:send({ x = 1 })

canary.server.fire:listen(function(_ctx, payload)
	local _mistyped: string = payload.x
end)

--[[
	**A schema in a namespace is not a channel, and the message says so.** `channelView` read
	`__class` without asking whether it was there, so a namespace holding `t.struct(...)` where a
	channel belongs was refused with the analyzer's own `attempt to index nil with 'value'`, which
	names neither netweave nor the fix. luau-lsp 1.70 typed those reads `type?` and pointed at it.
	`View.ServerView` directly, because a namespace or `nw.Views` evaluates both sides and would put
	two diagnostics on one line.
]]
type _SchemaAsChannel = View.ServerView<{ hp: typeof(StateSchema) }, nw.Ctx> -- netweave:reject a namespace holds channels

-- ---------------------------------------------------------------------------------------------
-- The second canary: a handler whose parameters are an unannotated pack (M6 audit TYPES-2)
-- ---------------------------------------------------------------------------------------------

--[[
	**The two `:listen` calls marked "should error" below do not, and the header count says so by not
	counting them.**

	A `signal` hands its handler `Untrusted<T>`, and case 13 is that payload refused by a function
	asking for `Trusted<T>`. Written as a forwarding wrapper — `function(...) onMenu(...) end` — the
	same client data reaches the same function with no diagnostic, no cast and no `__nwTrusted` to
	grep for. Nothing in netweave's types can refuse it: under the solver netweave requires, an
	unannotated `...` is `any` whatever the function is being checked against, `any` is assignable
	to everything, and `(...any) -> ()` is a subtype of every handler type there is. Measured on
	luau-lsp 1.70.1 with a plain expected type, a variadic one, a head with a typed tail, a generic
	pack and an overload: no diagnostic in any of the five at `--flag:LuauSolverV2=true`, and one in
	four of them at `=false` — the old solver does type the pack from what is expected, and cannot
	evaluate the views that would give it something to expect.

	So the limit is written down (`DESIGN-API.md` §6, "The limits, stated plainly") and pinned here.
	The first two statements are controls and are counted: the same function attached with no lambda
	between, and the pack *annotated* with what the wrapper passes on, are both refused, so what goes
	unchecked is exactly an unannotated pack. **If either of the last two starts erroring, a later
	Luau types `...` from the expected function**: mark them, raise the header by two, and take the
	limit out of `DESIGN-API.md` §6, `Trust.Untrusted` and `nw.Untrusted`.
]]
local forwarded = nw.namespace("forwarded", {
	direct = nw.signal({ data = t.struct({ screen = t.u8 }), rate = 2 }),
	annotated = nw.signal({ data = t.struct({ screen = t.u8 }), rate = 2 }),
	whole = nw.signal({ data = t.struct({ screen = t.u8 }), rate = 2 }),
	tail = nw.signal({ data = t.struct({ screen = t.u8 }), rate = 2 }),
})

local function onMenu(_ctx: nw.Ctx, _request: nw.Trusted<{ screen: number }>) end

--[[ Control. No lambda: the function's own parameter meets the channel's payload. ]]
forwarded.server.direct:listen(onMenu) -- netweave:reject Expected the 2nd parameter to be a supertype of `{ __nwUntrusted: true }`

--[[ Control. A pack that says what it carries is checked like a named parameter. ]]
forwarded.server.annotated:listen(
	function(...: nw.Trusted<{ screen: number }>) -- netweave:reject { __nwUntrusted: true } & { screen: number }
		giveItem(...)
	end
)

--[[
	The public surface is what the documents say it is (M6-47). `nw.internal` is typed `unknown`, so
	reaching into it takes a cast; `nw.config` is `snapshot` and `describe`, so the reset and the
	rule table the module carried are not on it. Each was reachable with no cast and no diagnostic.
]]
local _reached = nw.internal.observer -- netweave:reject unknown
nw.config.reset() -- netweave:reject reset

--[[ Should error, and does not: the whole parameter list as a pack. ]]
forwarded.server.whole:listen(function(...)
	onMenu(...)
end)

--[[ Should error, and does not: the context named and the payload left in the pack. ]]
forwarded.server.tail:listen(function(_ctx, ...)
	giveItem(...)
end)

-- ---------------------------------------------------------------------------------------------
-- M6 audit, phase 2
-- ---------------------------------------------------------------------------------------------

--[[
	**A policy written for another payload does not attach** (`M6-35`; M4 finding 43's other half).

	`authorize` was asked to be present and nothing else, so each declaration below type-checked,
	and the check then ran on every request reading fields the channel does not carry — failing
	closed with a VM error per packet, on a channel whose author had been told it was fine. Six
	spellings, because the comparison has six ways to be wrong: a field that is not there, a field
	of another type, a payload of another shape altogether, the same through `nw.all`, the same on a
	query's `args`, and a policy with its factory already applied.
]]
local MenuSchema = t.struct({ screen = t.u8 })

local forOther = nw.policy(function()
	return function(_ctx: nw.Ctx, _request: { y: string })
		return nw.allow()
	end
end)

local screenAsText = nw.policy(function()
	return function(_ctx: nw.Ctx, _request: { screen: string })
		return nw.allow()
	end
end)

local forText = nw.policy(function()
	return function(_ctx: nw.Ctx, _request: string)
		return nw.allow()
	end
end)

local _missingField = nw.command({ data = MenuSchema, rate = 5, authorize = forOther }) -- netweave:reject the check reads `request.y`, and this channel's `data` has no field `y`
local _otherFieldType = nw.command({ data = MenuSchema, rate = 5, authorize = screenAsText }) -- netweave:reject `request.screen` is a number on this channel, and the check takes a string
local _otherShape = nw.command({ data = MenuSchema, rate = 5, authorize = forText }) -- netweave:reject the request is a table of fields on this channel, and the check takes a string
local _throughAll = nw.command({ data = MenuSchema, rate = 5, authorize = nw.all(allow, forOther) }) -- netweave:reject nw.command's `authorize` is a policy written for another payload
local _onAQuery =
	nw.query({ -- netweave:reject nw.query's `authorize` is a policy written for another payload: the check reads `request.y`, and this channel's `args`
		args = MenuSchema,
		returns = MenuSchema,
		rate = 2,
		timeout = 5,
		authorize = forOther,
	})
local _configuredFirst = nw.command({ data = MenuSchema, rate = 5, authorize = forOther({}) }) -- netweave:reject is a policy written for another payload

--[[ An optional field read as though it were always there: the check would compare nil. ]]
local forMenu = nw.policy(function()
	return function(_ctx: nw.Ctx, request: { screen: number })
		return request.screen < 9 and nw.allow() or nw.deny("no such screen")
	end
end)

local _optionalReadPlain =
	nw.command({ -- netweave:reject `request.screen` is optional on this channel and may be nil, and the check takes a number
		data = t.struct({ screen = t.optional(t.u8) }),
		rate = 5,
		authorize = forMenu,
	})

--[[ And `authorize` has to be a policy at all. All three loaded-and-raised; none was a type error,
     because the field was only asked to exist. ]]
local sometimes: nw.Policy<any>? = nil

local _notAPolicy = nw.command({ data = MenuSchema, rate = 5, authorize = true }) -- netweave:reject needs `authorize` to be a policy, and this is a boolean
local _bareFunction = nw.command({ -- netweave:reject needs `authorize` to be a policy, and this is a function
	data = MenuSchema,
	rate = 5,
	authorize = function()
		return nw.allow()
	end,
})
local _maybePolicy = nw.command({ data = MenuSchema, rate = 5, authorize = sometimes }) -- netweave:reject needs `authorize` to be a policy, and this is one that may be nil

--[[
	**`nw.all` takes policies** (`M6-38`). Its members are free generics now, which is what lets a
	payload-agnostic one sit beside a typed one, so the refusal is `Policy.Composed`'s and says
	which argument. Before, a number was "Expected this to be Configured<T>" and a bare function was
	the same, and neither said what to write.
]]
local _numberMember = nw.all(allow, 5) -- netweave:reject nw.all takes policies, and argument 2 is not one
local _functionMember = nw.all(function() -- netweave:reject nw.all takes policies, and argument 1 is not one
	return nw.allow()
end, allow)
local _noMembers = nw.all() -- netweave:reject Function expects at least 1 argument

--[[
	**An audience is one `nw.audience` built** (`M6-36`). A table written by hand was accepted by
	both layers as long as it had a string `scope`, and delivery follows the *other* field: the
	first below had no `broadcast` and published to every player. A literal's fields are `string`
	to the analyzer, so it is refused for not having a singleton scope; with both fields cast the
	disagreement itself is what is reported.
]]
local _forgedScope = nw.state({ data = MenuSchema, audience = { scope = "nobody", kind = "everyone" } }) -- netweave:reject `audience` must come from nw.audience
local _scopeAlone = nw.state({ data = MenuSchema, audience = { scope = "everyone" :: "everyone" } }) -- netweave:reject `audience` must come from nw.audience
local _disagrees =
	nw.event({ -- netweave:reject this `audience` says scope everyone and kind owner, and the two disagree
		data = MenuSchema,
		audience = { scope = "everyone" :: "everyone", kind = "owner" :: "owner" },
	})
local _notAScope = nw.state({ -- netweave:reject `audience` must come from nw.audience
	data = MenuSchema,
	audience = { scope = "nobody" :: "nobody", kind = "everyone" :: "everyone" },
})

--[[ And G3 for an audience that is one of two: not provably everyone, so there is no `broadcast`.
     This declaration was a type-function crash before (`M6-38`), which took every other channel's
     methods with it; `tests/api_ok.luau` holds that it is a declaration now. ]]
local eitherWay = nw.namespace("eitherWay", {
	scores = nw.state({
		data = MenuSchema,
		audience = if math.random() > 0.5 then nw.audience.everyone else nw.audience.owner,
	}),
})

eitherWay.server.scores:broadcast({ screen = 1 }) -- netweave:reject Key 'broadcast' not found

return nil
