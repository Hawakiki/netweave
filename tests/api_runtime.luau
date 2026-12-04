--!strict

--[[
	The declaration surface, under lune.

		lune run tests/api_runtime

	Half of what this milestone promises is a type error and lives in `tests/api_ok.luau` and
	`tests/api_reject.luau`; a type error cannot be tested by running code. What runs here is the
	other half: the checks that survive into a build with the solver switched off, the ones that
	catch a declaration coming through an `any`, and the behaviour — policy composition, the
	shared verdict, the recycled context, rejection routing, id assignment.
]]

local nw = require("../src/netweave")
local t = require("../src/types")

--[[ `nw.internal` is typed `unknown` (M6-47), so reaching it takes the cast a game would need. ]]
local internal = nw.internal :: any
local Namespace = internal.namespaces
local Observer = internal.observer
local Policy = require("../src/api/Policy")
local Context = internal.context
local Transport = internal.transport

local failures = 0

local function fail(message: string)
	failures += 1
	print(`FAIL  {message}`)
end

local function check(name: string, condition: boolean)
	if not condition then
		fail(name)
	end
end

local function equals(name: string, actual: any, expected: any)
	if actual ~= expected then
		fail(`{name}: expected {tostring(expected)}, got {tostring(actual)}`)
	end
end

--[[ Every declaration guard raises, because every one of them is a programmer error found at
     load. Nothing here is on the receive path, so G4 is not in play. ]]
local function refuses(name: string, fn: () -> (), fragment: string?)
	local ok, err = pcall(fn)

	if ok then
		fail(`{name}: expected a refusal, got none`)
		return
	end

	if fragment and not string.find(tostring(err), fragment, 1, true) then
		fail(`{name}: refusal did not mention "{fragment}": {tostring(err)}`)
	end
end

local alwaysAllows = nw.policy(function()
	return function()
		return nw.allow()
	end
end)

-- ---------------------------------------------------------------------------------------------
-- Classes: what each one requires, and what it forbids
-- ---------------------------------------------------------------------------------------------

do
	local Shot = t.struct({ origin = t.vector3, seq = t.u16 })

	refuses("a command with no rate", function()
		(nw.command :: any)({ data = Shot, authorize = alwaysAllows })
	end, "G2")

	refuses("a command with no authorize", function()
		(nw.command :: any)({ data = Shot, rate = 20 })
	end, "authorize")

	--[[ G2 says there is no unlimited, and `math.huge` is exactly that written in a way the type
	     system cannot see. ]]
	refuses("a command with an infinite rate", function()
		(nw.command :: any)({ data = Shot, rate = math.huge, authorize = alwaysAllows })
	end, "G2")

	refuses("a command with a negative rate", function()
		(nw.command :: any)({ data = Shot, rate = -1, authorize = alwaysAllows })
	end, "G2")

	refuses("an intent that authorizes", function()
		(nw.intent :: any)({ data = Shot, rate = 60, authorize = alwaysAllows })
	end, "forbids")

	refuses("a signal that authorizes", function()
		(nw.signal :: any)({ data = Shot, rate = 2, authorize = alwaysAllows })
	end, "forbids")

	refuses("a state with no audience", function()
		(nw.state :: any)({ data = Shot })
	end, "G3")

	--[[
		An audience is one `nw.audience` built, asked by identity (M6 audit, `M6-36`). The shape was
		all that was asked — a table with a string `scope` — and the two fields are read by two
		different parts: `scope` by the views, to decide whether `broadcast` exists, and `kind` by
		the transport, to decide who is sent to. So the first table below built a channel with no
		`broadcast` whose `publish(player, value)` went to every player, and the second one with a
		`broadcast` that reached one. Through `any`, because the type layer refuses all four first.
	]]
	local forgeries: { [string]: any } = {
		["a scope that is not one, with a kind that is everyone"] = { scope = "nobody", kind = "everyone" },
		["scope everyone with kind owner"] = { scope = "everyone", kind = "owner" },
		["a copy of nw.audience.everyone"] = table.clone(nw.audience.everyone),
		["a table with a scope and nothing else"] = { scope = "subset" },
	}

	for name, forged in forgeries do
		refuses(`a state given {name}`, function()
			(nw.state :: any)({ data = Shot, audience = forged })
		end, "that nw.audience did not build")

		refuses(`an event given {name}`, function()
			(nw.event :: any)({ data = Shot, audience = forged })
		end, "that nw.audience did not build")

		refuses(`a replicate given {name}`, function()
			(nw.replicate :: any)({
				subject = t.u16,
				data = Shot,
				audience = forged,
				store = nw.store.of({}),
			})
		end, "that nw.audience did not build")
	end

	refuses("an audience that is a string", function()
		(nw.state :: any)({ data = Shot, audience = "everyone" })
	end, "that nw.audience did not build, a string")

	--[[ And the four that are: each is taken, by each class that has an audience. ]]
	local audiences: { [string]: any } = {
		everyone = nw.audience.everyone,
		owner = nw.audience.owner,
		nearby = nw.audience.nearby(40),
		select = nw.audience.select(function(): { Player }
			return {}
		end),
	}

	for name, built in audiences do
		local ok, why = pcall(function()
			(nw.state :: any)({ data = Shot, audience = built });
			(nw.event :: any)({ data = Shot, audience = built })
		end)

		check(`nw.audience.{name} is an audience to a state and an event — {tostring(why)}`, ok)
	end

	refuses("a state that budgets", function()
		(nw.state :: any)({ data = Shot, audience = nw.audience.owner, rate = 10 })
	end, "forbids")

	refuses("a query with no timeout", function()
		(nw.query :: any)({
			args = t.u8,
			returns = Shot,
			rate = 2,
			authorize = alwaysAllows,
		})
	end, "timeout")

	refuses("a query with data instead of args", function()
		(nw.query :: any)({
			data = Shot,
			returns = Shot,
			rate = 2,
			timeout = 5,
			authorize = alwaysAllows,
		})
	end, "forbids")

	refuses("a channel whose data is not a netweave type", function()
		(nw.signal :: any)({ data = { origin = 1 }, rate = 2 })
	end, "netweave type")

	refuses("authorize that is not a policy", function()
		(nw.command :: any)({ data = Shot, rate = 20, authorize = function() end })
	end, "authorize")
end

--[[ The message an author actually needs is the one that names the alternative. A command with
     no policy is the single likeliest mistake, so it says what to write instead. ]]
do
	local ok, err = pcall(function()
		(nw.command :: any)({ data = t.u8, rate = 5 })
	end)

	check(
		"the missing-policy message names nw.policy",
		not ok and string.find(tostring(err), "nw.policy", 1, true) ~= nil
	)
	check(
		"and names signal as the honest alternative",
		not ok and string.find(tostring(err), "signal", 1, true) ~= nil
	)
end

-- ---------------------------------------------------------------------------------------------
-- Policies
-- ---------------------------------------------------------------------------------------------

do
	local verdict = nw.allow(7)
	equals("allow is ok", verdict.ok, true)
	equals("allow carries its value", verdict.value, 7)

	local denied = nw.deny("dead")
	equals("deny is not ok", denied.ok, false)
	equals("deny carries its reason", denied.reason, "dead")

	--[[ The record is shared on purpose (`src/api/Policy.luau`); a test that did not say so would
	     make the next reader think the aliasing was a bug. ]]
	check("the verdict is one shared record", verdict == denied)
	equals("and the last write wins", verdict.ok, false)
end

do
	--[[ `cond and nw.allow() or nw.deny(...)` is the idiom `DESIGN-API.md` §5 uses. With a shared
	     record it has to still work, because `or` sees a truthy table either way. ]]
	local function verdictFor(alive: boolean)
		return alive and nw.allow() or nw.deny("dead")
	end

	equals("the and/or idiom allows", verdictFor(true).ok, true)
	equals("the and/or idiom denies", verdictFor(false).ok, false)
	equals("and keeps the reason", verdictFor(false).reason, "dead")
end

do
	local configured = nw.policy(function(config)
		local limit = config.limit or 3

		return function(_ctx, value: any)
			return value <= limit and nw.allow(value) or nw.deny("over limit")
		end
	end)

	local check3 = (configured :: any).__nwCheck
	equals("a bare policy uses its defaults", check3(nil, 3).ok, true)
	equals("and refuses past them", check3(nil, 4).ok, false)

	local wider = (configured :: any)({ limit = 10 })
	equals("a configured policy widens", (wider :: any).__nwCheck(nil, 9).ok, true)
	equals("and the original is unchanged", check3(nil, 9).ok, false)

	refuses("configuring with a non-table", function()
		(configured :: any)(9)
	end, "table")
end

do
	--[[
		The server stage (`PLAN-M5` D-5): a factory's second return, run once on the server at seal.

		The factory runs on both sides at load, so it is not where a server-only module is reached;
		the stage is, and it is the seam the tutorial had a game write by hand, folded into the
		library. Confirmed to fail on the pre-fix tree by absence: a second return was ignored, and
		`Namespace.runStages` did not exist.
	]]
	Namespace.reset()

	local ran = 0
	local wallet: { goldOf: (any) -> number }? = nil

	local canAfford = nw.policy(function()
		return function(_ctx: nw.Ctx, offer: { gold: number })
			local attached = wallet

			if not attached then
				return nw.deny("wallet not attached")
			end

			return if attached.goldOf(nil) >= offer.gold then nw.allow() else nw.deny("poor")
		end, function()
			ran += 1
			wallet = {
				goldOf = function()
					return 100
				end,
			}
		end
	end)

	--[[ Typed to the same payload as `canAfford`, because `nw.all` composes only identical
	     `Policy<T>` (`PLAN-M5` phase 3, item 43). ]]
	local plain = nw.policy(function()
		return function(_ctx: nw.Ctx, _offer: { gold: number })
			return nw.allow()
		end
	end)

	equals("a factory's second return is the policy's stage", #Policy.stagesOf(canAfford), 1)
	equals("and a factory without one has none", #Policy.stagesOf(plain), 0)
	equals("nw.all carries its members' stages", #Policy.stagesOf(nw.all(plain, canAfford)), 1)

	refuses("a second return that is not a function", function()
		nw.policy(function()
			return function()
				return nw.allow()
			end, 42 :: any
		end)
	end, "server stage")

	--[[ Attached to two channels, one of them through `nw.all`: the stage is one function and runs
	     once. Before it runs the check fails closed, which is what the tutorial's seam did by hand. ]]
	nw.namespace("staged", {
		buy = nw.command({ data = t.struct({ gold = t.u16 }), rate = 1, authorize = canAfford }),
		sell = nw.command({
			data = t.struct({ gold = t.u16 }),
			rate = 1,
			authorize = nw.all(plain, canAfford),
		}),
	})

	local afford = (canAfford :: any).__nwCheck
	equals("before the stage runs, the check has nothing and denies", afford(nil, { gold = 5 }).ok, false)
	equals("and the stage has not run", ran, 0)

	Namespace.runStages()
	equals("after seal the stage ran once, not once per channel", ran, 1)
	equals("and the check sees what it filled", afford(nil, { gold = 5 }).ok, true)

	Namespace.runStages()
	equals("a second call runs nothing", ran, 1)

	Namespace.reset()
	nw.namespace("staged", {
		buy = nw.command({ data = t.struct({ gold = t.u16 }), rate = 1, authorize = canAfford }),
	})
	Namespace.runStages()
	equals("a reset lets the next declaration's seal run it again", ran, 2)
	Namespace.reset()

	--[[
		A stage that raises, or yields, closes the channels whose policy carries it, and nothing
		else (M6-31). It used to raise out of the opening step: the batch in hand was lost with no
		report, the stages behind it never ran, and from the next batch on every channel was served
		— the broken one and the never-attempted ones. Against the pre-fix code this block printed
		"a failed stage does not raise out of the seal", "the stages of other policies still run:
		expected 1, got 0" and "the channel whose stage raised is refused: expected false, got true".
	]]
	Observer.reset()
	Observer.setSink(function() end)

	local reports: { string } = {}

	Observer.observe(function(rejection)
		table.insert(reports, `{rejection.channel}|{rejection.stage}|{rejection.reason}`)
	end)

	local broken = nw.policy(function()
		return function()
			return nw.allow()
		end, function(): ()
			error("the wallet module is missing")
		end
	end)

	local parked = nw.policy(function()
		return function()
			return nw.allow()
		end, function(): ()
			coroutine.yield()
		end
	end)

	local behindRan = 0

	local behind = nw.policy(function()
		return function()
			return nw.allow()
		end, function(): ()
			behindRan += 1
		end
	end)

	nw.namespace("broken", {
		aBuy = nw.command({ data = t.u8, rate = 1, authorize = broken }),
		bWait = nw.command({ data = t.u8, rate = 1, authorize = parked }),
		cSell = nw.command({ data = t.u8, rate = 1, authorize = behind }),
		dBoth = nw.command({ data = t.u8, rate = 1, authorize = nw.all(behind, broken) }),
	})

	local sealed = pcall(Namespace.runStages)
	check("a failed stage does not raise out of the seal", sealed)
	equals("the stages of other policies still run", behindRan, 1)

	local function verdictOn(key: string): any
		local channel = Namespace.get("broken").channels[key]
		return channel.authorize(nil, 1)
	end

	local refusedBuy = verdictOn("aBuy")
	equals("the channel whose stage raised is refused", refusedBuy.ok, false)
	check(
		"with a reason naming the channel and the failure",
		string.find(refusedBuy.reason, "broken.aBuy raised", 1, true) ~= nil
			and string.find(refusedBuy.reason, "the wallet module is missing", 1, true) ~= nil
	)

	local refusedWait = verdictOn("bWait")
	equals("the channel whose stage yielded is refused", refusedWait.ok, false)
	check("saying it yielded", string.find(refusedWait.reason, "broken.bWait yielded", 1, true) ~= nil)

	equals("a channel whose stage finished is served", verdictOn("cSell").ok, true)
	equals("a composition carrying the failed stage is refused", verdictOn("dBoth").ok, false)

	local said = 0

	for _, line in reports do
		if string.find(line, "|handler|the server stage of a policy on broken.", 1, true) then
			said += 1
		end
	end

	equals("each closed channel is reported once, at handler", said, 3)

	Namespace.runStages()
	equals("a second call runs nothing and reports nothing", #reports, said)

	Observer.reset()
	Namespace.reset()
end

do
	local order: { string } = {}

	local function recorder(name: string, allow: boolean)
		return nw.policy(function()
			return function(_ctx, value: any)
				table.insert(order, name)
				return allow and nw.allow(value) or nw.deny(name)
			end
		end)
	end

	local composed = nw.all(recorder("first", true), recorder("second", false), recorder("third", true))
	local verdict = (composed :: any).__nwCheck(nil, 1)

	equals("all denies when a member denies", verdict.ok, false)
	equals("and reports the member's reason", verdict.reason, "second")
	equals("and stops at the first denial", #order, 2)

	--[[ Threading is what makes policies a narrowing pipeline rather than a set of gates. ]]
	local double = nw.policy(function()
		return function(_ctx, value: any)
			return nw.allow(value * 2)
		end
	end)

	local threaded = nw.all(double, double, double)
	equals("all threads the allowed value onward", (threaded :: any).__nwCheck(nil, 1).value, 8)

	--[[
		One rule for "this verdict allows": `ok == true` off a table, as `Inbound.decide` reads the
		verdict a bare policy returns (`PLAN-M3` D-2). A composition read its members' verdicts
		truthy, so `{ ok = "false" }` was refused bare and admitted through `nw.all`, and a member
		returning nothing raised in the VM's words (M6-30). Built through an `any` because the type
		of a check already refuses each of these; a game writing its verdict by hand does not.
	]]
	local malformed: { { name: string, value: any } } = {
		{ name = 'ok = "yes"', value = { ok = "yes" } },
		{ name = 'ok = "false"', value = { ok = "false" } },
		{ name = "ok = 1", value = { ok = 1 } },
		{ name = "ok = {}", value = { ok = {} } },
		{ name = "no ok", value = {} },
		{ name = "nil", value = nil },
		{ name = "true", value = true },
		{ name = '"yes"', value = "yes" },
	}

	for _, shape in malformed do
		local hand = nw.policy(function()
			return (function()
				return shape.value
			end) :: any
		end)

		local alone = nw.all(hand)
		local answered, given = pcall((alone :: any).__nwCheck, nil, 1)

		check(`all over a member returning {shape.name} does not raise`, answered)
		check(
			`all over a member returning {shape.name} is a denial, as the member alone is`,
			answered and type(given) == "table" and given.ok == false
		)

		--[[ Behind an allowing member too: the value it threads onward is not what decides. ]]
		local behind = (nw.all(double, hand) :: any).__nwCheck(nil, 1)
		equals(`all over an allow then {shape.name} denies`, behind.ok, false)
	end

	refuses("all with no policies", function()
		(nw.all :: any)()
	end, "was given none")

	refuses("all with something that is not a policy", function()
		(nw.all :: any)(double, function() end)
	end, "argument 2")
end

-- ---------------------------------------------------------------------------------------------
-- Context
-- ---------------------------------------------------------------------------------------------

do
	--[[ A stand-in for a Player: `Context` only ever reads `.Character` off it, and lune has no
	     Roblox instances. `tests/roblox_runtime.luau` is where a real one would go, and does not,
	     because nothing here depends on it being real. ]]
	local player = { Name = "tester", Character = nil }

	local first = Context.acquire(player, "combat.fireWeapon")
	equals("the context knows its channel", first.channel, "combat.fireWeapon")
	equals("and its player", (first :: any).player, player)

	Context.release(player)

	local second = Context.acquire(player, "combat.aim")
	equals("a fresh acquisition is valid", second.channel, "combat.aim")
	equals("and carries the same player", (second :: any).player, player)

	if Context.guarded() then
		--[[
			Studio only — under lune the guard is off by design, and asserting an error here would
			be asserting that lune is Studio.

			The first check is the regression. One proxy per player expires permanently on the first
			`release`, so `second` raised here even though it had just been acquired: in a real game
			every handler from the second packet onward would have thrown, in Studio only. Found by
			running this file in Studio, which is the one place the guard is on at all.
		]]
		check("an acquisition after a release still reads", (pcall(function()
			return (second :: any).player
		end)))

		--[[ And the case an `active` boolean would miss: `first` belongs to a handler that has
		     returned, and reading it while a *later* one is running must raise rather than quietly
		     hand over this packet's data. ]]
		local ok, err = pcall(function()
			return (first :: any).channel
		end)

		check("a context retained from an earlier packet is refused", not ok)
		check("and says so", not ok and string.find(tostring(err), "expired", 1, true) ~= nil)

		Context.release(player)

		check("so is one whose own handler has returned", not (pcall(function()
			return (second :: any).player
		end)))
	else
		--[[ Unguarded, `acquire` hands back the record itself. That the two acquisitions are the
		     same table is the zero-allocation claim, stated as a test rather than trusted. ]]
		check("the record is reused rather than allocated", first == second)
	end

	--[[
		A write into the production record, which the Studio guard alone used to catch. Until M4
		phase 8 every `acquire` overwrote `character` and `humanoid`, so a stray write was corrected
		by the next packet; the lazy lookup fires only while the key is absent, so the write sat in
		the shared record and reached every later policy for that player (M4-1). The three cases:
		a key that never existed, `character` before anything looked it up, and `player`, the one
		key that always exists and so cannot be caught by `__newindex` — `acquire` resets it.
	]]
	local third = Context.acquire(player, "combat.fireWeapon") :: any

	check("a key nobody declared cannot be written", not (pcall(function()
		third.cooldown = 42
	end)))

	check("nor can character be forged before it was looked up", not (pcall(function()
		third.character = "forged"
	end)))

	--[[ `player` is the one key that exists, so on the production record the write lands and
	     `acquire` undoes it; in Studio the guard proxy refuses it outright. Both are right, and the
	     first Studio pass after this section was written found the write raising there. ]]
	local wrotePlayer = pcall(function()
		third.player = { Name = "impostor" }
	end)

	check(
		"writing the player either lands or is refused, never raises elsewhere",
		wrotePlayer == not Context.guarded()
	)
	Context.release(player)

	local fourth = Context.acquire(player, "combat.aim") :: any
	equals("a stray key does not reach the next packet", fourth.cooldown, nil)
	equals("the character was not forged", fourth.character, nil)
	equals("and the player is the player again", fourth.player, player)

	Context.release(player)
	Context.forget(player)
end

do
	--[[
		**What a packet costs a player nobody looks at.**

		`Context.acquire` runs per packet, and until M4 phase 8 it read `.Character` and searched its
		children for a `Humanoid` on every one — whether or not the channel had a policy, and whether
		or not the handler ever asked. On a `signal` or an `intent` with no policy that is a tree
		search wanted by nobody, and a batch of twenty packets from one player paid twenty of them.

		The M4 report filed this one as **inferred**, because it was reasoned from the call site
		rather than measured. This is what makes it measured — and counted rather than timed, for
		`CLAUDE.md` §9's reason: a `FindFirstChildOfClass` is a Roblox call this process does not
		have, so a clock here would be timing a stand-in. How many times netweave asked is the claim
		itself, and it is the same number in both places.
	]]
	local reads = 0
	local searches = 0

	local humanoid = { ClassName = "Humanoid" }

	local character = setmetatable({}, {
		__index = function(_, key: any): any
			if key ~= "FindFirstChildOfClass" then
				return nil
			end

			return function(_self: any, class: string): any
				searches += 1
				return if class == "Humanoid" then humanoid else nil
			end
		end,
	})

	local watched = setmetatable({ Name = "watched" }, {
		__index = function(_, key: any): any
			if key == "Character" then
				reads += 1
				return character
			end

			return nil
		end,
	})

	for _ = 1, 20 do
		Context.acquire(watched, "combat.fireWeapon")
		Context.release(watched)
	end

	equals("twenty packets nobody looked at cost no character reads", reads, 0)
	equals("and no tree searches", searches, 0)

	--[[ And when something does ask, it is asked once. That was the old comment's argument for doing
	     it eagerly, and it was right about the policies of one request and wrong about the requests
	     that have none. ]]
	local ctx: any = Context.acquire(watched, "combat.fireWeapon")

	check("the character comes back", ctx.character == character)
	check("and the humanoid under it", ctx.humanoid == humanoid)
	check("and again on a second read", ctx.character == character)

	equals("a packet that reads it reads it once", reads, 1)
	equals("and searches once, for both fields", searches, 1)

	Context.release(watched)

	--[[ The next packet gets its own answer rather than the last one's, which is the difference
	     between deferring the lookup and caching it. ]]
	local later: any = Context.acquire(watched, "combat.aim")

	check("the next packet still sees a character", later.character == character)
	equals("having asked again for it", reads, 2)

	Context.release(watched)
	Context.forget(watched)
end

-- ---------------------------------------------------------------------------------------------
-- Rejections
-- ---------------------------------------------------------------------------------------------

do
	Observer.reset()

	local seen: { string } = {}

	local stop = nw.observe(function(rejection)
		table.insert(seen, `{rejection.channel}/{rejection.stage}/{rejection.reason}`)
	end)

	--[[ An observer that throws must not take the batch with it. That is G4 applied to the
	     mechanism that reports G4. ]]
	nw.observe(function()
		error("an observer that misbehaves")
	end)

	local tail: { number } = {}
	nw.observe(function(rejection)
		table.insert(tail, rejection.bytes)
	end)

	Observer.emit("combat.fireWeapon", nil, "authorize", "origin detached", 12)

	equals("the observer saw the rejection", seen[1], "combat.fireWeapon/authorize/origin detached")
	equals("a throwing observer does not stop the next one", tail[1], 12)

	--[[ And its first throw is said, once, as a rejection of its own (M6-41). ]]
	check(
		"a throwing observer's first throw is reported",
		seen[2] ~= nil and string.find(seen[2], "?/handler/an nw.observe callback raised", 1, true) == 1
	)

	stop()
	Observer.emit("combat.fireWeapon", nil, "parse", "truncated", 3)
	equals("a stopped observer sees nothing more", #seen, 2)
	equals("but the others still do, and its second throw is not reported", #tail, 3)

	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- Namespaces and ids
-- ---------------------------------------------------------------------------------------------

do
	Namespace.reset()

	local combat = nw.namespace("combat", {
		fireWeapon = nw.command({
			data = t.struct({ origin = t.vector3, seq = t.u16 }),
			rate = 20,
			authorize = alwaysAllows,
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
			authorize = alwaysAllows,
		}),

		playerState = nw.state({
			data = t.struct({ entityId = t.u16, grounded = t.boolean }),
			audience = nw.audience.nearby(120),
		}),

		roundOver = nw.event({
			data = t.struct({ winner = t.u16 }),
			audience = nw.audience.everyone,
		}),
	})

	check("the server view exists", combat.server ~= nil)
	check("the client view exists", combat.client ~= nil)

	local server: any = combat.server
	local client: any = combat.client

	check("a command listens on the server", type(server.fireWeapon.listen) == "function")
	check("and does not send there", server.fireWeapon.send == nil)
	check("a command sends on the client", type(client.fireWeapon.send) == "function")
	check("and does not listen there", client.fireWeapon.listen == nil)

	check("a query handles on the server", type(server.getLoadout.handle) == "function")
	check("and invokes on the client", type(client.getLoadout.invoke) == "function")

	check("a state publishes on the server", type(server.playerState.publish) == "function")
	check("and listens on the client", type(client.playerState.listen) == "function")

	--[[ G3 at runtime as well as in the type: `nearby` gets no broadcast, `everyone` does. The
	     type is the guarantee, but a `broadcast` that existed here and errored would mean the
	     type and the object disagree. ]]
	check("a scoped audience has no broadcast", server.playerState.broadcast == nil)
	check("an everyone audience has one", type(server.roundOver.broadcast) == "function")

	local ids: { [string]: number } = {}

	for key, channel in combat.channels :: any do
		equals(`{key} is qualified`, channel.qualified, `combat.{key}`)
		ids[channel.qualified] = channel.id
	end

	--[[ Ids are unassigned until the protocol is sealed, because an id depends on every channel in
	     the program (`WIRE-FORMAT.md` §3). Zero is reserved for control traffic and doubles as
	     "not yet". ]]
	equals("ids are unassigned before sealing", ids["combat.fireWeapon"], 0)

	local protocol = nw.protocol()
	equals("every channel is numbered", protocol.count, 6)

	local expected = {
		"combat.aim",
		"combat.fireWeapon",
		"combat.getLoadout",
		"combat.openedMenu",
		"combat.playerState",
		"combat.roundOver",
	}

	for index, qualified in expected do
		equals(`id {index} is {qualified}`, protocol.names[index], qualified)
		equals(`{qualified} carries id {index}`, (combat.channels :: any)[string.sub(qualified, 8)].id, index)
	end

	--[[ Sorted, never iterated. ByteNet numbers by walking its declaration table, and this project
	     hit the resulting silent mis-decode during M0 phase 3. ]]
	check("the hash is a 32-bit number", protocol.hash >= 0 and protocol.hash < 2 ^ 32)
	equals("sealing twice returns the same protocol", nw.protocol(), protocol)
end

do
	--[[ The hash exists to catch a stale peer. If two different declaration sets hashed the same,
	     it would catch nothing. ]]
	Namespace.reset()
	nw.namespace("a", { one = nw.signal({ data = t.u8, rate = 1 }) })
	local first = nw.protocol().hash

	Namespace.reset()
	nw.namespace("a", { two = nw.signal({ data = t.u8, rate = 1 }) })
	local second = nw.protocol().hash

	check("a different channel set hashes differently", first ~= second)

	Namespace.reset()
	nw.namespace("a", { one = nw.signal({ data = t.u8, rate = 1 }) })
	equals("the same declaration hashes the same", nw.protocol().hash, first)
end

do
	--[[
		The declaration that cannot work, refused where it is written (`PLAN-M5` D-7). `source` is what
		`nw.namespace` reads off `debug.info(2, "s")` — a module's full name on Roblox, a path under
		lune — so under lune it is handed in, and `tests/roblox_runtime.luau` is where the real value is
		measured to have this shape. Confirmed to fail on the pre-fix tree: `declare` took no source.
	]]
	Namespace.reset()

	refuses("a namespace declared under ServerScriptService", function()
		Namespace.declare(
			"admin",
			{ kick = nw.signal({ data = t.u8, rate = 1 }) },
			"ServerScriptService.Admin"
		)
	end, "ReplicatedStorage")

	refuses("or under ServerStorage", function()
		Namespace.declare("admin", { kick = nw.signal({ data = t.u8, rate = 1 }) }, "ServerStorage.Net.Admin")
	end, "ReplicatedStorage")

	--[[ Named after its source, so the reader knows which file. ]]
	refuses("naming the module", function()
		Namespace.declare(
			"admin",
			{ kick = nw.signal({ data = t.u8, rate = 1 }) },
			"ServerScriptService.Admin"
		)
	end, "ServerScriptService.Admin")

	check("and nothing was declared by the refusals", Namespace.get("admin") == nil)

	Namespace.declare("admin", { kick = nw.signal({ data = t.u8, rate = 1 }) }, "ReplicatedStorage.Net.Admin")
	check("one under ReplicatedStorage is declared", Namespace.get("admin") ~= nil)

	Namespace.reset()

	--[[ Through the public entry, where the source is a lune path, which matches neither prefix. ]]
	local declared = nw.namespace("lunePath", { ping = nw.signal({ data = t.u8, rate = 1 }) })
	check("a lune path does nothing", declared ~= nil and Namespace.get("lunePath") ~= nil)

	Namespace.reset()
end

do
	Namespace.reset()

	refuses("a namespace with a dot in its name", function()
		nw.namespace("a.b", { one = nw.signal({ data = t.u8, rate = 1 }) })
	end, "dot")

	--[[ Through `any` since the M6 audit's `M6-37`: `View.ServerView` refuses an empty literal at
	     analysis now, and `tests/matrix_reject.luau` holds that half. ]]
	refuses("a namespace with no channels", function()
		(nw.namespace :: any)("empty", {})
	end, "no channels")

	--[[ Through `any`, because the type functions refuse this at analysis time. What is under test
	     is the runtime guard, which still has to hold in a build where the solver was bypassed. ]]
	refuses("a namespace holding something that is not a channel", function()
		(nw.namespace :: any)("bad", { one = t.u8 })
	end, "not a channel")

	nw.namespace("taken", { one = nw.signal({ data = t.u8, rate = 1 }) })

	refuses("a namespace declared twice", function()
		nw.namespace("taken", { one = nw.signal({ data = t.u8, rate = 1 }) })
	end, "already declared")

	--[[ Sharing a channel record across namespaces would give it two ids and two budgets, and the
	     second would silently win. ]]
	local shared = nw.signal({ data = t.u8, rate = 1 })
	nw.namespace("first", { one = shared })

	refuses("a channel reused in a second namespace", function()
		nw.namespace("second", { one = shared })
	end, "already declared as")

	nw.protocol()

	refuses("a namespace declared after sealing", function()
		nw.namespace("late", { one = nw.signal({ data = t.u8, rate = 1 }) })
	end, "sealed")

	--[[ A server is sealed by its first frame, not by a packet, and the message named only the
	     client's cause (M6-40). ]]
	refuses("naming the server's cause too", function()
		nw.namespace("later", { one = nw.signal({ data = t.u8, rate = 1 }) })
	end, "on a server the first frame after netweave is required seals the protocol")
end

--[[
	A declaration that fails claims nothing (M6-48). The walk wrote each record's name as it went,
	so a failure on a later entry left the earlier ones belonging to a namespace that was never
	registered, and the corrected declaration was refused as "already declared as" itself. Which
	entry comes first is the hash order of the keys, so it is tried over twenty spellings; the
	verifier's measurement before the fix was "the real channel was left tagged in 20, untouched in
	0". The bad entry is a table shaped like a record, which also reached `View.build` and raised
	there in the VM's words.
]]
do
	Namespace.reset()

	local claimed = 0

	for index = 1, 20 do
		local good = nw.signal({ data = t.u8, rate = 1 })
		local key = `good{index}`

		local ok = pcall(function()
			(nw.namespace :: any)(`half{index}`, { [key] = good, bad = { primitive = "x", qualified = "" } })
		end)

		check(`a look-alike record is refused ({key})`, not ok)

		if good.qualified ~= "" then
			claimed += 1
		end

		local again = pcall(function()
			nw.namespace(`half{index}`, { [key] = good })
		end)

		check(`the corrected declaration is accepted ({key})`, again)
	end

	equals("a refused declaration claimed no channel", claimed, 0)

	--[[ Behind a channel another namespace already holds: the same, through the other refusal. ]]
	local held = nw.signal({ data = t.u8, rate = 1 })
	nw.namespace("holder", { one = held })

	local fresh = nw.signal({ data = t.u8, rate = 1 })

	refuses("a declaration naming a held channel", function()
		nw.namespace("taker", { aFresh = fresh, zHeld = held })
	end, "already declared as")

	equals("leaves the fresh one unclaimed", fresh.qualified, "")

	--[[ One record under two keys would be claimed twice and keep the last name. ]]
	local twice = nw.signal({ data = t.u8, rate = 1 })

	refuses("one record under two keys", function()
		nw.namespace("doubled", { a = twice, b = twice })
	end, "same channel record")

	equals("and that is not claimed either", twice.qualified, "")

	Namespace.reset()
end

--[[
	The names and the count a digest can carry are the names and the count a declaration accepts
	(M6-46): `Batch.readDigest` refuses a name over 255 bytes and more than 1,024 entries, so an
	honest digest past either was refused as malformed and a mismatch in it was never named.
]]
do
	Namespace.reset()

	local function one()
		return { ping = nw.signal({ data = t.u8, rate = 1 }) }
	end

	check("a 255-byte name is accepted", (pcall(nw.namespace, string.rep("n", 255), one())))

	refuses("a 256-byte name", function()
		nw.namespace(string.rep("m", 256), one())
	end, "256 bytes")

	Namespace.reset()

	for index = 1, 1024 do
		nw.namespace(`n{index}`, one())
	end

	refuses("a 1,025th namespace", function()
		nw.namespace("oneTooMany", one())
	end, "number 1025")

	Namespace.reset()
end

--[[
	Every constructor given something that is not a table names the fix, where it raised the VM's
	"attempt to index nil with 'audience'" from inside `src/` (M6-53).
]]
do
	--[[ Each through `any`: the constructors' type functions refuse a non-table at analysis, and
	     what is under test is the guard a build without the solver still has. ]]
	local constructors: { [string]: (any) -> any } = {
		command = nw.command :: any,
		intent = nw.intent :: any,
		signal = nw.signal :: any,
		query = nw.query :: any,
		state = nw.state :: any,
		event = nw.event :: any,
		replicate = nw.replicate :: any,
	}

	for class, constructor in constructors do
		refuses(`nw.{class}(nil)`, function()
			constructor(nil)
		end, `nw.{class} takes one table`)

		refuses(`nw.{class}(5)`, function()
			constructor(5)
		end, "was given number")
	end
end

--[[
	A declaration error names the game's line, not one in `src/` and not the caller's (M6-54). The
	`nw.namespace` and `nw.configure` wrappers were a frame the inner level did not count, and
	`Channel`'s small helpers, inlined under `--!optimize 2`, named one frame too far: no position
	at a module's top level, the caller's line inside a function. Each case raises on a line of
	this file inside a function called from another line, which is the case that was wrong.
]]
do
	Namespace.reset()

	local function lineOf(fn: () -> ()): (string, number?)
		local ok, err = pcall(fn)
		local text = if ok then "" else tostring(err)
		local at = string.match(text, "api_runtime:(%d+): ")

		return text, if at then tonumber(at) else nil
	end

	local cases: { { name: string, fn: () -> () } } = {
		{
			name = "a namespace name",
			fn = function()
				nw.namespace("a.b", { one = nw.signal({ data = t.u8, rate = 1 }) })
			end,
		},
		{
			name = "a namespace entry",
			fn = function()
				(nw.namespace :: any)("entry", { one = t.u8 })
			end,
		},
		{
			name = "a configure rule",
			fn = function()
				(nw.configure :: any)({ rules = { parse = "loud" } })
			end,
		},
		{
			name = "a rate",
			fn = function()
				nw.signal({ data = t.u8, rate = -1 })
			end,
		},
		{
			name = "data",
			fn = function()
				(nw.signal :: any)({ data = 5, rate = 1 })
			end,
		},
		{
			name = "authorize",
			fn = function()
				(nw.command :: any)({ data = t.u8, rate = 1 })
			end,
		},
	}

	for _, case in cases do
		local text, at = lineOf(function()
			case.fn()
		end)

		local where = debug.info(case.fn, "l") :: number

		check(`{case.name}: the error names this file`, at ~= nil)
		--[[ The line inside the case's function, one below its `function` line. ]]
		equals(`{case.name}: and the line the mistake is on`, at, where + 1)
		check(`{case.name}: not a line in src/`, not string.find(text, "src[/\\.]netweave"))
	end

	Namespace.reset()
end

-- ---------------------------------------------------------------------------------------------
-- Handlers and the transport seam
-- ---------------------------------------------------------------------------------------------

do
	Namespace.reset()

	--[[ Whatever was installed goes back at the end. In a place where the real transport is running
	     — the benchmark runs this suite and the matrix in one session — leaving it uninstalled would
	     send everything after this file into a hole. ]]
	local previous = Transport.peek()
	Transport.uninstall()

	local ns = nw.namespace("handlers", {
		ping = nw.signal({ data = t.u8, rate = 4 }),
		blast = nw.event({ data = t.u8, audience = nw.audience.everyone }),
	})

	local server: any = ns.server
	local client: any = ns.client

	server.ping:listen(function() end)
	equals("listen attaches the handler", type((ns.channels :: any).ping.handler), "function")

	refuses("a second handler on one channel", function()
		server.ping:listen(function() end)
	end, "already has a handler")

	refuses("a handler that is not a function", function()
		client.blast:listen(42)
	end, "takes the function that runs per packet")

	--[[ A `send` that silently did nothing would make this file pass and every integration fail in a
	     way that looks like packet loss.

	     ~~The message named the milestone that would land the transport.~~ It named M1 and M2 until
	     M3 phase 7, which was true when it was written and a lie once the transport shipped; what is
	     left is the case that can still reach it — netweave required where `game` does not exist. ]]
	refuses("sending with no transport installed", function()
		client.ping:send(1)
	end, "needs a transport")

	refuses("broadcasting with no transport installed", function()
		server.blast:broadcast(1)
	end, "Transport.install")

	local sent: { any } = {}

	Transport.install({
		send = function(channel: any, value: any)
			table.insert(sent, `{channel.qualified}={value}`)
		end,
		publish = function() end,
		broadcast = function() end,
		invoke = function(): (any?, string?)
			return nil, "not implemented"
		end,
		dispatch = function() end,
	})

	client.ping:send(9)
	equals("an installed transport receives the send", sent[1], "handlers.ping=9")

	refuses("installing a second transport", function()
		Transport.install(nil :: any)
	end, "already installed")

	Transport.uninstall()

	if previous then
		Transport.install(previous)
	end
end

--[[
	**A hand-built table reaches neither a channel nor `nw.validate`** (M4 report finding 7).

	Both asked the same shape test — a table with a string `kind` — so a forged descriptor declared a
	channel whose ceiling the `maxBytes` policy was then measured against, and minted a `Trusted<T>`
	out of nothing. Both ask the type library's own set now. `types_runtime` has the constructors'
	half and the reason.
]]
do
	local forged: any = { kind = "number", encoding = "u8", min = 0, max = 2 ^ 31 }

	refuses("a channel declared with a forged schema", function()
		(nw.signal :: any)({ data = forged, rate = 10 })
	end, "netweave type")

	local passes = nw.policy(function()
		return function()
			return nw.allow()
		end
	end)

	refuses("a query whose returns is forged", function()
		(nw.query :: any)({ args = t.u8, returns = forged, rate = 10, timeout = 5, authorize = passes })
	end, "netweave type")

	refuses("validating against a forged schema", function()
		(nw.validate :: any)(forged, 5)
	end, "netweave type")

	--[[ And a clone of a real one, which is the shape a field-based brand would have let through. ]]
	refuses("a channel declared with a clone of a real schema", function()
		(nw.signal :: any)({ data = table.clone(t.u8 :: any), rate = 10 })
	end, "netweave type")
end

--[[
	**The declaration table is a frozen copy** (M4 report finding 6).

	It was the caller's own table, kept by reference, so a key declared after `nw.namespace` and
	before the seal was numbered too — a channel whose `qualified` was `""`, refused later with a
	message about a different mistake. The views are built from this table, so a key added to it
	afterwards would have a view and no id.
]]
do
	Namespace.reset()

	local declared = { fire = nw.signal({ data = t.struct({ x = t.u8 }), rate = 10 }) }
	local ns = nw.namespace("frozen", declared)

	check("the namespace does not hand back the table it was given", ns.channels ~= declared)
	check("and what it hands back is frozen", table.isfrozen(ns.channels :: any))

	local late = nw.signal({ data = t.struct({ y = t.u8 }), rate = 10 })
	local added = pcall(function()
		(ns.channels :: any).late = late
	end)

	check("a key added after declaration is refused", not added)

	--[[ And the caller's own table stays writable, which is what makes the copy the fix rather than
	     freezing what was passed in: a game may keep its declaration table for its own reasons. ]]
	local theirs = declared :: any
	theirs.own = late
	check("while the caller's table is still theirs", theirs.own ~= nil)

	Namespace.reset()
end

-- ---------------------------------------------------------------------------------------------
-- validate
-- ---------------------------------------------------------------------------------------------

do
	local Settings = t.struct({
		volume = t.u8(0, 100),
		name = t.string(1, 16),
		muted = t.boolean,
	})

	local value, failure = nw.validate(Settings, { volume = 40, name = "vaxze", muted = false })
	equals("a conforming value validates", failure, nil)
	check("and is handed back", value ~= nil and (value :: any).volume == 40)

	local bad, reason = nw.validate(Settings, { volume = 400, name = "vaxze", muted = false })
	equals("an out-of-range value is refused", bad, nil)
	check("with a reason", reason ~= nil)

	local missing, missingReason = nw.validate(Settings, { volume = 40, muted = false })
	equals("a missing field is refused", missing, nil)
	check("with a reason", missingReason ~= nil)

	--[[ `validate` runs the encoder against a parked buffer. If it leaked, the next validation
	     would see the previous one's bytes and a schema with a fixed size would drift. ]]
	for _ = 1, 50 do
		local repeated = nw.validate(Settings, { volume = 1, name = "a", muted = true })
		check("repeated validation stays correct", repeated ~= nil)
	end

	local scalar, scalarFailure = nw.validate(t.u8(0, 10), 5)
	equals("a scalar schema validates", scalarFailure, nil)
	equals("and returns the value", scalar, 5)

	equals("a scalar out of range is refused", (nw.validate(t.u8(0, 10), 11)), nil)

	refuses("validating against something that is not a schema", function()
		(nw.validate :: any)({ volume = 1 }, 1)
	end, "netweave type")

	--[[
		**What comes back is a copy, holding exactly the keys the schema names** (M4 report finding 5).

		The encoder ignores the rest, so returning the caller's own table handed back a `Trusted<T>`
		with `isAdmin` still inside it, typed as though it were not there. `validate` writes the value
		and reads it back, so the result is the decode of what the encoder wrote and cannot carry
		anything the schema did not. Confirmed to fail on the pre-fix tree: `same table` was true and
		`isAdmin rides` was true.
	]]
	local source = { volume = 40, name = "vaxze", muted = false, isAdmin = true }
	local copied = nw.validate(Settings, source)

	check("a validated value is not the table that was passed in", copied ~= nil and copied :: any ~= source)
	equals("the schema's keys are there", (copied :: any).volume, 40)
	equals("and the name", (copied :: any).name, "vaxze")
	equals("a key the schema does not name does not ride along", (copied :: any).isAdmin, nil)

	--[[ And the original is untouched, so a caller who keeps both sees two values rather than one
	     aliased twice. ]]
	equals("the caller's table keeps its own extra key", source.isAdmin, true)

	source.volume = 7
	equals("and mutating it afterwards cannot reach the validated copy", (copied :: any).volume, 40)

	--[[ A nested table is copied too, for the same reason: the decode builds it. ]]
	local Nested = t.struct({ inner = t.struct({ n = t.u8 }) })
	local nestedSource = { inner = { n = 3, extra = 1 } }
	local nested = nw.validate(Nested, nestedSource)

	check("a nested table is a copy as well", nested ~= nil and (nested :: any).inner ~= nestedSource.inner)
	equals("with only the named field", (nested :: any).inner.extra, nil)
	equals("and the field itself", (nested :: any).inner.n, 3)
end

--[[ The encoder is shared between `validate` and a channel's codec, so a validation must not
     disturb an encode in progress. This is the property that makes reusing the encoder safe. ]]
do
	local Buffer = require("../src/codec/Buffer")
	local Serdes = require("../src/codec/Serdes")

	local codec = Serdes.fromSchema(t.struct({ a = t.u8, b = t.u8 }))

	codec.write({ a = 1, b = 2 })
	nw.validate(t.struct({ x = t.u32, y = t.u32 }), { x = 9, y = 9 })
	codec.write({ a = 3, b = 4 })

	local packed = Buffer.take()
	equals("a validation between two writes leaves the buffer alone", buffer.len(packed), 4)
	equals("first byte", buffer.readu8(packed, 0), 1)
	equals("fourth byte", buffer.readu8(packed, 3), 4)
end

--[[
	And the read side, which is the half that arrived with the copy: `validate` decodes now, so a
	`validate` called from inside a `:listen` would move the cursor of the batch being read and every
	packet behind it would decode from the wrong offset. Confirmed to fail with the `saveRead` pair
	removed: the second read came back `a = 0, b = 0`.
]]
do
	local Buffer = require("../src/codec/Buffer")
	local Serdes = require("../src/codec/Serdes")

	local codec = Serdes.fromSchema(t.struct({ a = t.u8, b = t.u8 }))

	Buffer.load(nil)
	codec.write({ a = 1, b = 2 })
	codec.write({ a = 3, b = 4 })
	local packed = Buffer.take()

	Buffer.beginRead(packed, {})
	local first = codec.read()
	nw.validate(t.struct({ x = t.u32, y = t.u32 }), { x = 9, y = 9 })
	local second = codec.read()

	--[[ Asked before the fields are read: with the read parking removed the second packet decodes as
	     nil, and indexing that aborts the file instead of failing the case — the `NO_REPORT` shape
	     from `hostile_runtime`, one section over. ]]
	local behind = (second :: any) or { a = -1, b = -1 }

	equals("the packet before a validation reads", (first :: any).a, 1)
	check("the one behind a validation still decodes", second ~= nil)
	equals("and is not disturbed", behind.a, 3)
	equals("to its last byte", behind.b, 4)
	equals("with nothing left over", Buffer.remaining(), 0)
end

-- ---------------------------------------------------------------------------------------------

Namespace.reset()
Observer.reset()

-- ---------------------------------------------------------------------------------------------
-- Every channel carries a byte ceiling it did not have to ask for (PLAN-M3 D-5)
-- ---------------------------------------------------------------------------------------------

do
	local allows = nw.policy(function()
		return function()
			return nw.allow()
		end
	end)

	--[[ The point of deriving it: a game that declares nothing still gets a bound, because every
	     netweave type is bounded and the layout adds them up. `RESEARCH §3.7-F` records that no
	     surveyed library checks a payload size at all — they would have to ask the author for the
	     number, and here the schema already knows it. ]]
	local tight = nw.command({
		data = t.struct({ origin = t.vector3, seq = t.u16 }),
		rate = 20,
		authorize = allows,
	}) :: any

	equals("a tight schema derives an exact ceiling", tight.maxBytes, 14)

	local loose = nw.command({ data = t.array(t.u8), rate = 20, authorize = allows }) :: any

	equals("an unbounded array derives the most its prefix can express", loose.maxBytes, 65537)

	--[[ The case a declaration is for: the type allows sixty-four kilobytes because the array has
	     no bound, and the game never sends more than three hundred. Declaring the smaller number
	     turns a theoretical ceiling into a real one. ]]
	local tightened = nw.command({
		data = t.array(t.u8),
		rate = 20,
		maxBytes = 300,
		authorize = allows,
	}) :: any

	equals("a declaration tightens it", tightened.maxBytes, 300)

	--[[ Fourteen bytes every time, and a ceiling of four is *below* that — so the upper-bound check
	     does not catch it. It is inert for a different reason: a static payload carries no length
	     prefix, so there is no claim to check and the ceiling is never consulted. Accepted and
	     silently ignored until an audit found it. ]]
	refuses("a ceiling on a statically framed channel", function()
		nw.command({
			data = t.struct({ origin = t.vector3, seq = t.u16 }),
			rate = 20,
			maxBytes = 4,
			authorize = allows,
		})
	end)

	--[[ The upper bound, on a schema where the check does run. Found by audit: the lower form of
	     the same mistake — a ceiling below what a static schema always sends — was accepted and then
	     never consulted, so the author had a limit that did nothing. ]]
	refuses("a ceiling above what a counted schema can reach", function()
		nw.command({ data = t.array(t.u8, 0, 10), rate = 20, maxBytes = 5000, authorize = allows })
	end)

	refuses("a fractional ceiling", function()
		nw.command({ data = t.array(t.u8), rate = 20, maxBytes = 12.5, authorize = allows })
	end)

	refuses("a ceiling of zero", function()
		nw.command({ data = t.array(t.u8), rate = 20, maxBytes = 0, authorize = allows })
	end)

	--[[ `maxBytes` on an outbound class is a type error, so its case lives in
	     `tests/api_reject.luau` where a file is allowed to fail analysis. ]]
end

-- ---------------------------------------------------------------------------------------------
-- A replicated subject is a key (PLAN-M6 D-17)
-- ---------------------------------------------------------------------------------------------

--[[
	**A subject kind is kept only if decoding the same bytes twice gives two values that index one
	entry** (M6 audit TYPES-1 and REPL-6).

	The client stores a baseline under the subject it decoded and looks the next change up by the
	subject *that* packet decoded. A struct, an array or a buffer is a new table or buffer each time,
	so the lookup never finds what was stored: `nw.replicate` took all three, at analysis and at load,
	and a channel with one unmoved field handed its listener 11 values in 300 frames while asking for
	a resync in 289 of them.

	Two things are asserted, and the second is what keeps the first honest. Each refused kind is
	refused, naming the kind. And **the list is tested against what it lists** (`CLAUDE.md` §9): every
	kind is run through its own codec twice here, a kept kind has to index the same entry, and a
	refused one that this runtime can decode has to be seen not to — so a kind added to the list on
	someone's recollection fails, and so does a refusal the VM no longer justifies.

	The four datatypes cannot be decoded under lune, where `Vector3` and the rest do not exist; there
	only their refusal is asserted. In Studio they are decoded and the result is **printed, not
	asserted**, because `t.vector3` is expected to answer differently there — Roblox's `Vector3` is the
	VM's native vector, which does index by value — and is refused all the same (`SUBJECT_KINDS` in
	`src/api/Channel.luau` says why). That line of the console is the Studio half of this
	measurement.
]]
do
	local Buffer = require("../src/codec/Buffer")
	local Serdes = require("../src/codec/Serdes")
	local harness = require("./harness")

	local ROBLOX = typeof(game) == "Instance"

	--[[ As `serdes_runtime` does: this section reads `Buffer.take()` after a write, and in Studio an
	     earlier suite can leave bytes parked in the shared buffer. ]]
	Buffer.take()
	Buffer.load(nil)

	local function declare(subject: any): any
		return (nw.replicate :: any)({
			subject = subject,
			data = t.struct({ hp = t.u8, mp = t.u8 }),
			audience = nw.audience.everyone,
			store = nw.store.of({}),
		})
	end

	--[[ Writes `value` once and reads those bytes twice. Returns whether the first value could be
	     a key at all, and whether the second finds what was stored under the first. ]]
	local function decodedTwice(schema: any, value: any): (boolean, boolean)
		local codec = Serdes.fromSchema(schema)

		codec.write(value)
		local bytes, written = Buffer.take()

		--[[ Invariant in its element, so a `{ Instance }` is not a `{ unknown }` to the solver. ]]
		local instances = written :: { unknown }

		Buffer.beginRead(bytes, instances)
		local first = codec.read()

		Buffer.beginRead(bytes, instances)
		local second = codec.read()

		local held: { [any]: string } = {}
		local storable = pcall(function()
			held[first] = "stored"
		end)

		return storable, storable and held[second] == "stored"
	end

	type Case = {
		kind: string,
		schema: any,
		value: any,
		kept: boolean,
		--[[ Whether this runtime can build the value and run the codec: the datatypes exist in
		     Roblox alone. ]]
		decodable: boolean,
	}

	local cases: { Case } = {
		{ kind = "number", schema = t.u16, value = 7, kept = true, decodable = true },
		{ kind = "number", schema = t.f32, value = 0.5, kept = true, decodable = true },
		{ kind = "string", schema = t.string(0, 8), value = "abc", kept = true, decodable = true },
		{ kind = "boolean", schema = t.boolean, value = true, kept = true, decodable = true },
		{
			kind = "enum",
			schema = t.enum({ red = true, blue = true }),
			value = "blue",
			kept = true,
			decodable = true,
		},
		{ kind = "literal", schema = t.literal("world"), value = "world", kept = true, decodable = true },
		{
			kind = "instance",
			schema = t.instance,
			value = harness.instance("subject"),
			kept = true,
			decodable = true,
		},

		{
			kind = "struct",
			schema = t.struct({ zone = t.u8, id = t.u8 }),
			value = { zone = 1, id = 2 },
			kept = false,
			decodable = true,
		},
		{ kind = "array", schema = t.array(t.u8, 1, 4), value = { 1, 2 }, kept = false, decodable = true },
		{
			kind = "map",
			schema = t.map(t.u8, t.u8, 0, 4),
			value = { [1] = 2 },
			kept = false,
			decodable = true,
		},
		{ kind = "map", schema = t.set(t.u8, 0, 4), value = { [1] = true }, kept = false, decodable = true },
		{
			kind = "union",
			schema = t.union({ npc = t.u16, prop = t.u8 }),
			value = { tag = "npc", value = 1 },
			kept = false,
			decodable = true,
		},
		{
			kind = "buffer",
			schema = t.buffer(1, 4),
			value = buffer.fromstring("ab"),
			kept = false,
			decodable = true,
		},
		{ kind = "optional", schema = t.optional(t.u16), value = nil, kept = false, decodable = true },

		{
			kind = "vector3",
			schema = t.vector3,
			value = if ROBLOX then Vector3.new(1, 2, 3) else nil,
			kept = false,
			decodable = ROBLOX,
		},
		{
			kind = "vector2",
			schema = t.vector2,
			value = if ROBLOX then Vector2.new(1, 2) else nil,
			kept = false,
			decodable = ROBLOX,
		},
		{
			kind = "cframe",
			schema = t.cframe,
			value = if ROBLOX then CFrame.new(1, 2, 3) else nil,
			kept = false,
			decodable = ROBLOX,
		},
		{
			kind = "color3",
			schema = t.color3,
			value = if ROBLOX then Color3.new(1, 0, 0) else nil,
			kept = false,
			decodable = ROBLOX,
		},
	}

	for _, case in cases do
		local kind = case.kind

		if case.kept then
			local ok, channel = pcall(declare, case.schema)

			check(`a {kind} subject declares ({tostring(channel)})`, ok)
			check(`and gets a subject codec`, ok and channel.subjectCodec ~= nil)
		else
			refuses(`a {kind} subject`, function()
				declare(case.schema)
			end, `cannot key its values by a {kind} subject`)

			refuses(`and the refusal of a {kind} subject names what to write`, function()
				declare(case.schema)
			end, "Use t.u16 for ids")
		end

		if not case.decodable then
			continue
		end

		local storable, found = decodedTwice(case.schema, case.value)

		if case.kept then
			check(`a {kind} subject decoded twice indexes the same entry`, storable and found)
		elseif
			ROBLOX and (kind == "vector3" or kind == "vector2" or kind == "cframe" or kind == "color3")
		then
			--[[ The Studio half of the measurement. Refused whatever this prints; see the header. ]]
			print(
				`        measured in Roblox: a {kind} subject decoded twice indexes the same entry: {found}`
			)
		else
			check(`a {kind} subject decoded twice does not index the same entry`, not found)
		end
	end

	--[[ The declaration the analyzer cannot see still names the field when it is not a type at all:
	     the kind check sits behind the same sentence every other field gets. ]]
	refuses("a subject that is not a netweave type", function()
		declare({ kind = "number" })
	end, "needs subject to be a netweave type")
end

if failures > 0 then
	error(`{failures} api assertions failed`)
end

print("OK      api_runtime")

return true
