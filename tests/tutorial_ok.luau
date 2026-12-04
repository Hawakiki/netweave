--!strict

--[[
	Every declaration and every call `docs/tutorial/` shows, in one file the analyzer has to accept.

	The tutorial is prose with code in it, and prose is not checked. This is the half that can be:
	each step's snippets, with the tutorial's `require(ReplicatedStorage.netweave.netweave)` replaced
	by the relative path so the types resolve, and nothing else changed. A method the tutorial names
	that does not exist, a field a class forbids, a payload shape that does not match its schema — all
	of those are diagnostics here before they are a reader's confusion there.

	Analysis only, like every `_ok` file: the Studio runner picks up `_runtime` modules and lune runs
	the same list, so nothing in here executes. The step each block comes from is named above it.
]]

local nw = require("../src/netweave")

--[[ Required directly rather than taken as `nw.types`, because the type names — `t.PayloadOf`,
     `t.Type`, `t.InstanceOptions` — hang off the module and a value cannot carry them. Step 9 says
     so; the values are the same either way. ]]
local t = require("../src/types")

local refusals: { string } = {}
local held: { [number]: { hp: number, gold: number }? } = {}

-- ---------------------------------------------------------------------------------------------
-- Step 2 — a placeholder policy, and the first two channels
-- ---------------------------------------------------------------------------------------------

local Equip = t.struct({ slot = t.u8(0, 9) })

local allow = nw.policy(function()
	return function()
		return nw.allow()
	end
end)

--[[ The vocabulary block, each spelling as the step shows it. ]]
local _u8 = t.u8
local _u16 = t.u16
local _u32 = t.u32
local _i8 = t.i8
local _i16 = t.i16
local _i32 = t.i32
local _f32 = t.f32
local _f64 = t.f64
local _narrowed = t.u16(0, 1000)
local _boolean = t.boolean
local _text = t.string(0, 32)
local _weapon = t.enum({ primary = true, secondary = true })
local _maybe = t.optional(t.u16)
local _list = t.array(t.u8, 0, 8)
local _byName = t.map(t.string(1, 16), t.u8, 0, 32)
local _position = t.vector3
local _placed = t.vector3(t.i16(-2048, 2048))
local _direction = t.unitVector3
local _cframe = t.cframe
local _colour = t.color3
local _part = t.instance("BasePart")
local _player = t.player

-- ---------------------------------------------------------------------------------------------
-- Step 3 — two real policies
-- ---------------------------------------------------------------------------------------------

--[[
	~~Hand-written, not `t.PayloadOf<typeof(Equip)>`, for every type a policy's check names in its
	parameter.~~ **`PLAN-M5` phase 1 closed that** (item 43): `Policy<T>` is an intersection now, so
	a function type's contravariance applies and every spelling composes — the alias as the request
	type, policies kept as fields of a `local policy = {}`, a factory that takes `config`, a check
	written with the `and ... or` idiom. Re-measured at those ten spellings, zero diagnostics. So the
	alias is what this file writes, like everywhere else.
]]
type Equip = t.PayloadOf<typeof(Equip)>

local policy = {}

--[[ Where the three pieces run: the factory at load on both sides, the check on the server per
     request, and the server stage once at seal — which is where a server-only module is reached. ]]
local Offer = t.struct({ to = t.player, gold = t.u32(0, 1_000_000) })
type Offer = { to: Player, gold: number }

type Wallet = { goldOf: (Player) -> number }

local WalletModule: Wallet = {
	goldOf = function(_player: Player)
		return 0
	end,
}

policy.canAfford = nw.policy(function()
	local wallet: Wallet? = nil

	return function(ctx: nw.Ctx, offer: Offer)
		local balance = (wallet :: Wallet).goldOf(ctx.player)
		return if balance < offer.gold
			then nw.deny(`offers {offer.gold} gold, holds {balance}`)
			else nw.allow()
	end, function()
		wallet = WalletModule
	end
end)

--[[ The older spelling, a seam the server fills by hand, kept because a library before PLAN-M5
     needs it: an empty table the shared file exports, read by the check, denying when empty. ]]
local server = {} :: { wallet: Wallet? }

policy.canAffordBySeam = nw.policy(function()
	return function(ctx: nw.Ctx, offer: Offer)
		local wallet = server.wallet

		if not wallet then
			return nw.deny("wallet not attached")
		end

		local balance = wallet.goldOf(ctx.player)
		return if balance < offer.gold
			then nw.deny(`offers {offer.gold} gold, holds {balance}`)
			else nw.allow()
	end
end)

server.wallet = WalletModule

--[[ A policy that closes over game state. ]]
local Decision = t.struct({ tradeId = t.u16, accept = t.boolean })
type Decision = { tradeId: number, accept: boolean }

type Pending = { from: number, to: number, gold: number, state: "offered" | "accepted" | "declined" }
local pending: { [number]: Pending } = {}
local parties: { Player } = {}

policy.party = nw.policy(function()
	return function(ctx: nw.Ctx, decision: Decision)
		local offer = pending[decision.tradeId]

		if not offer or offer.to ~= ctx.player.UserId or offer.state ~= "offered" then
			return nw.deny("not this player's open offer")
		end

		return nw.allow()
	end
end)

policy.alive = nw.policy(function()
	return function(ctx: nw.Ctx, _request: unknown)
		return ctx.humanoid ~= nil and nw.allow() or nw.deny("dead")
	end
end)

--[[
	A policy that reads no field of the request, written so it can go on any channel.

	~~What works is a helper that takes the schema as a witness, so `T` is inferred from the
	argument and each channel gets its own instance.~~ **One word does it since `PLAN-M5` phase 1:**
	write the request `unknown`. `Policy<T>` is `Configured<T> & ((config: any) -> Configured<T>)`,
	and a function type is contravariant in its parameters, so a check taking `unknown` is usable
	wherever one taking `Equip` is wanted and `nw.all(policy.alive, policy.ownsSlot)` composes.

	~~`any` is the one spelling still to avoid **inside `nw.all`**, and that is Luau rather than
	netweave. Measured while closing item 43 and D-8: as a channel's only policy it is clean now,
	and composed through `nw.all` it still reaches the class type function as `*error-type*` — with
	two healthy siblings in the same namespace, thirteen diagnostics, three of them the siblings'
	own views. `unknown` is clean in both positions.~~ **`any` composes too, since the M6 audit**
	(`M6-38`): `nw.all` takes each member as its own generic and `Policy.Composed` steps over the
	ones that ask nothing, so a check written `function()` — a `Policy<any>` — sits beside a typed
	one. `tests/api_ok.luau` holds both spellings; `unknown` stays the word this tutorial writes.
]]

policy.ownsSlot = nw.policy(function(config)
	local slots: number = config.slots or 3

	return function(_ctx: nw.Ctx, request: Equip)
		if request.slot > slots then
			return nw.deny(`slot {request.slot} is past the {slots} this player owns`)
		end
		return nw.allow(request)
	end
end)

--[[ What a check can see. ]]
policy.seen = nw.policy(function()
	return function(ctx: nw.Ctx, _request: Equip)
		local _player = ctx.player
		local _channel: string = ctx.channel
		local _now: number = ctx.now
		local _character = ctx.character
		local _humanoid = ctx.humanoid
		return nw.allow()
	end
end)

--[[ A value you already hold, checked without a wire. ]]
local trusted: nw.Trusted<Equip>?, reason: string? = nw.validate(Equip, { slot = 2 })
local _reason = reason

local function authoritative(_chosen: nw.Trusted<Equip>) end

if trusted then
	authoritative(trusted)
end

-- ---------------------------------------------------------------------------------------------
-- Steps 2, 4 and 7 — the namespace, with every class the tutorial declares
-- ---------------------------------------------------------------------------------------------

local combat = nw.namespace("combat", {
	equip = nw.command({
		data = Equip,
		rate = 5,
		authorize = nw.all(policy.alive, policy.ownsSlot({ slots = 3 })),
	}),

	loadout = nw.event({
		data = t.struct({ primary = t.u16 }),
		audience = nw.audience.owner,
	}),

	aim = nw.intent({
		data = t.struct({ pitch = t.f32(-90, 90), yaw = t.f32(-180, 180) }),
		rate = 60,
	}),

	openedMenu = nw.signal({
		data = t.struct({ screen = t.u8(0, 8) }),
		rate = 2,
	}),

	getLoadout = nw.query({
		args = t.u8(0, 2),
		returns = t.struct({ primary = t.u16, secondary = t.u16 }),
		rate = 2,
		timeout = 5,
		authorize = policy.alive,
	}),

	playerState = nw.state({
		data = t.struct({ entityId = t.u16, grounded = t.boolean }),
		audience = nw.audience.nearby(120),
		unreliable = true,
	}),

	roundOver = nw.event({
		data = t.struct({ winner = t.u16 }),
		audience = nw.audience.everyone,
	}),

	placeholder = nw.command({
		data = Equip,
		rate = 5,
		authorize = allow,
	}),

	offer = nw.command({
		data = Offer,
		rate = 1,
		authorize = nw.all(policy.alive, policy.canAfford),
	}),

	decide = nw.command({
		data = Decision,
		rate = 2,
		authorize = nw.all(policy.alive, policy.party),
	}),

	resolved = nw.event({
		data = t.struct({ tradeId = t.u16, accepted = t.boolean }),
		--[[ The return is annotated: without it `if offer then parties else {}` is `{} | { Player }`,
		     and `select` wants `{ Player }`. ]]
		audience = nw.audience.select(function(subject): { Player }
			local offer = pending[subject :: number]
			return if offer then parties else {}
		end),
	}),
})

combat.server.resolved:publish(1, { tradeId = 1, accepted = true })

--[[
	Step 3's prototyping pattern. netweave ships no `nw.todo`, because a library name gets reached for
	reflexively and a command authorized by a library constant is one a reviewer cannot tell from a
	finished one (`PLAN-M5` non-goals). A game writes its own, with a name to grep for and the schema
	it was meant for.
]]
local function todo(_schema: unknown)
	return nw.policy(function()
		return function()
			return nw.allow()
		end
	end)
end

local prototype = nw.namespace("prototype", {
	equip = nw.command({ data = Equip, rate = 5, authorize = todo(Equip) }),
})

prototype.server.equip:listen(function(_ctx, chosen)
	local _slot: number = chosen.slot
end)

-- Step 4, server
combat.server.equip:listen(function(ctx, chosen)
	combat.server.loadout:publish(ctx.player, { primary = 100 + chosen.slot })
end)

-- Step 4, client
combat.client.loadout:listen(function(loadout)
	local _primary: number = loadout.primary
end)

combat.client.equip:send({ slot = 1 })
combat.client.equip:send({ slot = 7 })

-- Step 7
combat.server.aim:listen(function(_ctx, look)
	local _pitch: number = look.pitch
end)

combat.server.openedMenu:listen(function(_ctx, opened)
	local _opened = opened
end)

type Loadout = { primary: number, secondary: number }
local loadouts: { [any]: { Loadout } } = {}

combat.server.getLoadout:handle(function(ctx, slot)
	local player = ctx.player
	return loadouts[player][slot + 1]
end)

local loadout: Loadout?, failure: string? = combat.client.getLoadout:invoke(0)

if loadout then
	local _primary: number = loadout.primary
else
	local _failure = failure
end

combat.server.playerState:publish(nil, { entityId = 1, grounded = true })
combat.server.roundOver:publish(nil, { winner = 2 })
combat.server.roundOver:broadcast({ winner = 2 })

combat.client.aim:send({ pitch = 0, yaw = 0 })
combat.client.openedMenu:send({ screen = 1 })

-- ---------------------------------------------------------------------------------------------
-- Step 5 — refusals
-- ---------------------------------------------------------------------------------------------

local stop = nw.observe(function(rejection)
	if rejection.stage == "authorize" then
		refusals[#refusals + 1] = `{rejection.channel} at {rejection.stage}: {rejection.reason}`
	end

	local _player = rejection.player
	local _bytes: number = rejection.bytes
end)

stop()

--[[ An observer must not yield (`DESIGN-API.md` §9.2): the slow work waits on a thread of its own,
     with copies of the fields, because the record is refilled by the next report. ]]
local function saveRefusal(_channel: string, _stage: string, _reason: string) end

local stopSaving = nw.observe(function(rejection)
	task.spawn(saveRefusal, rejection.channel, rejection.stage, rejection.reason)
end)

stopSaving()

local seen = nw.diagnostics()
local _total: number = seen.total
local _count: number = seen.channels["combat.equip"].authorize.count

nw.configure({ rules = { authorize = "warn" } })

nw.configure({
	rules = { authorize = "warn", budget = "off" },
	limits = { queueCapacity = 512 },
})

local _hash: number = nw.protocol().hash
local _signature: string = nw.signature()

-- ---------------------------------------------------------------------------------------------
-- Step 6 — a replicated store
-- ---------------------------------------------------------------------------------------------

local world: { [number]: { hp: number, gold: number } } = {}

local vault = nw.namespace("vault", {
	inventory = nw.replicate({
		subject = t.u16,
		data = t.struct({ hp = t.u8, gold = t.u16 }),
		audience = nw.audience.everyone,
		store = nw.store.of(world),
	}),
})

world[1] = { hp = 10, gold = 500 }
world[1].gold = 480

vault.client.inventory:listen(function(subject, value)
	held[subject] = value
end)

--[[ The step's second spelling, which reads a field and so has to check first: `value` is the
     payload or `nil`. A second `:listen` on one channel would raise if this file ran, and it does
     not — the step says to write one or the other. ]]
vault.client.inventory:listen(function(subject, value)
	if value == nil then
		held[subject] = nil
		return
	end

	print(subject, value.gold)
end)

-- ---------------------------------------------------------------------------------------------
-- Step 7 — unreliable on an intent, and a select audience
-- ---------------------------------------------------------------------------------------------

local function teammatesOf(_player: Player): { Player }
	return {}
end

local squad = nw.namespace("squad", {
	move = nw.intent({
		data = t.struct({ x = t.f32, z = t.f32 }),
		rate = 60,
		unreliable = true,
	}),

	teamChat = nw.event({
		data = t.string(1, 200),
		audience = nw.audience.select(function(subject)
			return teammatesOf(subject :: Player)
		end),
	}),
})

squad.client.move:send({ x = 0, z = 0 })
squad.server.teamChat:publish(nil, "go")

-- ---------------------------------------------------------------------------------------------
-- Step 5 — the rest of the settings table
-- ---------------------------------------------------------------------------------------------

nw.configure({ rules = { rateUnbounded = "off" } })
nw.configure({ contextGuard = false })

local snapshot = nw.config.snapshot()
local _queue: string = snapshot.rules.queue
local _capacity: number = snapshot.limits.queueCapacity
local _guarded: boolean? = snapshot.contextGuard

for _, described in nw.config.describe() do
	local _line = described
end

-- ---------------------------------------------------------------------------------------------
-- Step 8 — every spelling in the vocabulary, and a union that narrows
-- ---------------------------------------------------------------------------------------------

local _u53 = t.u53
local _i53 = t.i53
local _offset = t.u16(1000, 1255)
local _normal = t.quantized(-1, 1, 2 / 254)
local _heading = t.quantized(-180, 180, 0.25)
local _three = t.enum({ primary = true, secondary = true, melee = true })
local _defaulted = t.optional(t.u8, 16)
local _version = t.literal("v3")
local _counted = t.map(t.string(1, 16), t.u8)
local _capped = t.map(t.string(1, 16), t.u8, 0, 32)
local _entries = t.set(t.string(1, 16))
local _few = t.set(t.u16, 0, 8)
local _everySlot = t.map(t.enum({ head = true, body = true, feet = true }), t.u16, 3)
local _sided = t.map(t.boolean, t.u8)
local _digits = t.set(t.u8(1, 10))
local _named = t.string(1, 20, { utf8 = true, charset = "%w_" })
local _shaped = t.string(1, 20, { pattern = "%a+%d?" })
local _exact = t.array(t.u8, 100)
local _bytes = t.buffer(0, 900)
local _flat = t.vector2(t.i16(-1024, 1024))
local _compact = t.unitVector3(t.quantized(-1, 1, 2 / 254))
local _where: t.InstanceOptions = { descendantOf = workspace }
local _contained = t.instance("BasePart", _where)

local Action = t.union({
	move = t.struct({ x = t.u8, y = t.u8 }),
	wait = t.u8,
})

type Action = t.PayloadOf<typeof(Action)>
local _actionSchema: t.Type<Action> = Action

local function cost(action: Action): number
	if action.tag == "move" then
		return action.value.x + action.value.y
	end

	return action.value
end

local _cost: number = cost({ tag = "wait", value = 3 })

-- ---------------------------------------------------------------------------------------------
-- Step 9 — the types, named
-- ---------------------------------------------------------------------------------------------

local function equipFor(_player: Player, _chosen: nw.Trusted<Equip>) end

combat.server.equip:listen(function(ctx, chosen)
	equipFor(ctx.player, chosen)

	--[[ Step 9 said a handler's `ctx.player` was `unknown` long after the views were typed with
	     `Context.Ctx` (issue 13). The annotation is the claim: against an `unknown` player this line
	     is a diagnostic, where a bare `local player = ctx.player` would not be. ]]
	local _sender: Player = ctx.player
end)

combat.server.openedMenu:listen(function(_ctx, opened)
	local _screen: number = opened.screen
end)

local authored = ({ slot = 1 } :: any) :: nw.Trusted<Equip>
equipFor(nil :: any, authored)

local SPAWN = Vector3.new(0, 0, 0)

local function nearSpawn(ctx: nw.Ctx): boolean
	local character = ctx.character
	return character ~= nil and (character:GetPivot().Position - SPAWN).Magnitude < 50
end

policy.nearSpawn = nw.policy(function()
	return function(ctx: nw.Ctx, _request: Equip)
		return nearSpawn(ctx) and nw.allow() or nw.deny("too far from spawn")
	end
end)

--[[ Step 9 told a game not to name `t.PayloadOf` in a policy's request, which stopped being true
     at `PLAN-M5` phase 1 (issue 13). Everything `combat` composes pairs an alias-typed check with
     the payload-agnostic `alive`, so nothing above puts two alias-typed checks through one
     `nw.all` — the shape the old advice was about. This does: a table field written with the
     `and ... or` idiom, and a factory that takes `config`. ]]
local _aliased = nw.namespace("aliased", {
	equip = nw.command({
		data = Equip,
		rate = 5,
		authorize = nw.all(policy.nearSpawn, policy.ownsSlot({ slots = 3 })),
	}),
})

local Shot = t.struct({ origin = t.vector3, seq = t.u16 })
type Shot = t.PayloadOf<typeof(Shot)>
local _shotSchema: t.Type<Shot> = Shot
local _shot: Shot = { origin = Vector3.zero, seq = 1 }

local function wire(namespace: nw.Views<typeof(combat.channels)>)
	namespace.server.equip:listen(function(_ctx, _chosen) end)
end

--[[ Cast at the call, not passed bare. Measured while writing the tutorial: `wire(combat)` — and
     a parameter typed `typeof(combat)` alike — turns the payloads of the handlers written on
     `combat` *above* this line into `unknown`, retroactively, on a namespace that has already been
     used; `tests/api_ok.luau`'s `attach(shots)` passes because `shots` is used nowhere else. The
     cast is the spelling that keeps every handler typed, and step 9 says so (PLAN-M5 phase 1). ]]
wire(combat :: nw.Views<typeof(combat.channels)>)

local function onRejection(rejection: nw.Rejection)
	local stage: nw.Stage = rejection.stage
	local _stage = stage
end

nw.observe(onRejection)

local level: nw.Severity = "warn"
local settings: nw.Settings = { rules = { budget = level } }
nw.configure(settings)

local function verdictOf(ok: boolean): nw.Verdict
	return if ok then nw.allow() else nw.deny("no")
end

local _verdict = verdictOf(true)
local _diagnostics: nw.Diagnostics = nw.diagnostics()
local _schema: t.Type<number> = t.u8
local _ranged: t.Ranged<number> = t.u16
local _text: t.Text = t.string
local _componented: t.Componented<Vector3> = t.vector3
local _classed: t.Classed = t.instance

return true
