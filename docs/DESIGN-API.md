# netweave API design

**Status:** implemented. `spike/inference/` resolved §7 and §10 Q1-Q3; M1 phase 5 built the surface
in `src/api/` and corrected §6 where measurement contradicted it (`spike/declare/`).
What remains open is disclosure, not shape: §10.5 and §10.6.

Security and structure are the first-order goals of this library. Performance is a supporting
claim — the benchmark in `bench/` exists to show that enforcing the guarantees below costs
little, not to win a throughput contest. Everything here traces to `docs/RESEARCH-AND-PLAN.md`.

---

## 0. Who this is for

netweave is **strict by theme**. The guarantees in §2 are the product; performance is a
supporting claim, and optimization is deliberately deferred until the guarantees are in place
and the benchmark says where to spend (`PLAN-M1` phase 6).

That choice narrows the audience, and pretending otherwise would set the wrong expectation:

| | Fit |
|---|---|
| Writes `--!strict`, has used ByteNet/Blink/Zap | **the target.** The declaration is no longer than ByteNet's, and the rate limits and authorization checks they already scatter by hand move into one reviewable place. |
| Does not use `--!strict`, does not know the solver setting | **not the target.** Half the guarantees are type errors; without the new solver they are nothing, and the user sees analysis errors inside code they did not write (§7) — ~~measured 2026-09-11 with luau-lsp 1.69.0 and `--flag:LuauSolverV2=false`: **390 errors inside `src/`**, `This syntax is not supported` on every `type function` and `read keyword is illegal here` on every read-only field, while `tests/api_reject.luau` yields 76 errors and none of its 24 declared ones.~~ **Those numbers were stale, and one was never right** (M6 audit, `M6-49`): the source had grown, and the version was not the cause — 1.69.0 and 1.70.1 count alike. Re-measured 2026-12-04 with luau-lsp 1.70.1 and `--flag:LuauSolverV2=false`, on `develop` with all of that audit's second phase merged (`3d20d15`): **637 errors over `src/`** — 162 `This syntax is not supported`, 162 `read keyword is illegal here`, the rest what follows from a type that did not reduce — and analysing `tests/api_reject.luau` alone gives 143, **129 of them inside `src/` and 14 in the file**, against the 73 the file declares; none of the fourteen is one of its refusals of G1, G2, G3 or G6. A consumer file that breaks all four (`audit-types/probes/old_consumer.luau` in the audit archive) gets 7 diagnostics under the new solver and **none in its own file** under the old one, beside 129 in `src/`. The counts move with every type function added; what does not move is that the old solver reports nothing where the mistake is. |

Blink and Zap serve anyone who can run a CLI. netweave asks for a typed codebase first. That is
a smaller slice of the ecosystem, chosen on purpose.

### The target audience is the group that does *not* get the new solver by default

~~The solver setting is a gap in what a `--!strict` author knows.~~ **It is a default that runs
against them**, and the general release is what made that precise rather than better
([devforum 4084991](https://devforum.roblox.com/t/general-release-luau-s-new-type-solver/4084991),
read 2026-09-06):

> If you use `nocheck` or non-strict mode for all of your scripts, you will be automatically moved
> to the New Type Solver with nonstrict enabled. **If you use strict mode, you will remain on the
> old solver by default**, but can opt-in via Workspace Properties.

So the row above is the wrong way round on the axis that matters. A `nocheck` author is moved to the
new solver and gets nothing from it here, because netweave's guarantees are `--!strict` annotations
they do not write. A `--!strict` author — netweave's stated target — keeps the **old** solver until
they go and turn it on.

Two things follow, and both are improvements on where this document was:

- **The instruction is now concrete.** It used to be a Studio beta toggle; it is a per-project
  setting under **Workspace Properties → Scripting**, which is a sentence netweave can put in its
  own README rather than a paragraph about betas.
- **The transition has an end.** Roblox is "committed to keep the old type inference engine
  available through 2026", so the opt-in is a migration step with a horizon rather than a standing
  condition. §7's decision does not change; what changes is that it stops being permanent.

### The guarantees are layered

The inner layer is unconditional: framing, rate declaration, audience declaration, direction.
No user code can opt out of it.

The outer layer — whether a channel's *class* is honest — depends on the author. `command`
requires `authorize`, but nothing forces a state-changing packet to be declared a `command`
rather than a `signal`, which forbids `authorize` and is therefore the shortest thing to
write. §6's `Untrusted<T>` closes that route for any function annotated `Trusted<T>`, and only
for those.

This is a real limit, not an oversight. Stated here so the library does not appear to promise
enforcement it cannot deliver. See §10.5.

## 1. The question this design answers

Not "how does a user send a packet" — every library in `RESEARCH §1` answers that, and they all
answer it about the same way. The question is **what the API refuses to let you write.**

The five libraries surveyed all treat validation as schema conformance: *is this a Vector3?*
That is parsing. It says nothing about whether this player was entitled to send this Vector3
right now. No library in the ecosystem makes that distinction first-class, and it is where the
actual exploits live.

## 2. Guarantees

| | Guarantee | Violating code |
|---|---|---|
| G1 | An inbound channel that changes authoritative state has no listener until a policy is attached | type error |
| G2 | Every inbound channel declares a rate budget. There is no "unlimited" | type error |
| G3 | Every server-to-client channel declares its audience. `broadcast` exists only where the audience is everyone | type error |
| G4 | Wire data never reaches `error()`. Rejections are values, routed to an observer | not expressible |
| G5 | Length-prefixed framing: one malformed packet cannot stop the rest of its batch | not expressible |
| G6 | Direction is a class, not a string field | type error (see §7) |

**G4 is enforced rather than inspected, since M3 phase 9.** It was stated unconditionally and held
for the byte stream and not for the two paths an external review found: a non-Instance in the
instance sidecar, which is wire data that does not travel in the buffer, and a pooled pending list
that two dispatch loops both believed they owned. Both are closed — but fixing the paths somebody
found does nothing for the next one, so the read phase and the dispatch phase now each run under a
guard that restores the shared state, returns the pending list and reports the raise. The claim
costs two `pcall`s per batch and stops resting on an argument.

G4 and G5 are transport properties, settled by the wire format in `PLAN-M1` phase 2. G1 through
G3 and G6 are what the declaration syntax has to carry.

Both codegen libraries fail G4 and G5 today: a failed `assert` inside their receive loop aborts
the whole batch, and neither has a length field to resynchronise on (`RESEARCH §3.8-R`).

### "Type error" means two layers, and load checks what types cannot

Every declaration is checked twice: by the type functions when the file is analysed, and by the
constructors when it loads. The table above says "type error" because that is the layer that
reports first and on the line that is wrong — but the two layers do not refuse the same set, and
until the M6 audit nobody had counted how far apart they were. Its matrix of 130 declarations, one
mistake each, found them disagreeing on **78**: 74 that analysis accepted and load refused, and 4
the other way about (`M6-37`).

That matrix is a test now — `tests/matrix_runtime.luau` and `tests/matrix_reject.luau` — with each
row written once and the four counts asserted, so the number cannot move without a diff saying so:

| | rows | |
|---|---|---|
| both accept, or both refuse | 69 | |
| **analysis accepts, load refuses** | 59 | the documented class, below |
| analysis refuses, load accepts | 2 | a policy typed for another payload, alone and through `nw.all`: nothing at run time knows what a check's parameter was annotated as, so only analysis can refuse it |

**The 59 are what a type cannot see, not a backlog.** To a type function a number is `number`
whatever its value, a string is `string` whatever it holds, and a schema's `kind` is the whole
union of kinds. So everything that depends on a *value* is load's to refuse: a range that is
backwards or outside its encoding (`t.u8(0, 300)`), a length that is fractional or past the
ceiling, a string option that is misspelt, a pattern that carries its own anchors or could
backtrack across a long field, a `t.optional` default the field itself refuses, a `rate` of zero
or `math.huge`, a `burst` under the rate, a `timeout` that is negative, a namespace name with a
dot in it, a `nearby` radius that is negative or not a number, a setting out of its range. Each
raises at the declaration, with the fix in the message, before a packet moves — which is the same
line, one step later. A few rows are in the class for a neighbouring reason: a `t.literal` map key
and a default on a `t.literal` (a literal's payload is an enum's, so the kind is what cannot be
seen), an optional array element without an exact length (the length is a value), and a query
returning an optional *with* a default (its payload is never nil).

What a type function *can* see cheaply was closed in the same pass, which took the class from 74
to 59: a nested optional, an empty struct or namespace, numbered entries where names belong, an
enum variant that is not `true`, a map or set keyed by something that decodes fresh, a query
returning an optional, a store with no `subjects` and `read`, an `authorize` that is not a policy,
and an audience that `nw.audience` did not build. And the four where analysis was the stricter
one are gone or meant: a struct field written `= nil` or built at runtime, and an audience chosen
between two real ones, are declarations to both layers now; the policy pair above is the two that
remain.

**An audience is one of four values, to both layers** (`M6-36`). A table with a string `scope` used
to be enough for the constructor, and the two fields of an audience are read by two different
parts: `scope` by the views, to decide whether `broadcast` exists, and `kind` by the transport, to
decide who is sent to. `{ scope = "nobody", kind = "everyone" }` therefore built a channel with no
`broadcast` whose `publish(player, value)` reached every player. Load asks by identity now —
`nw.audience.everyone`, `nw.audience.owner`, or what `nearby` and `select` returned — and analysis
refuses a table whose scope is not a singleton or whose two fields disagree. An audience chosen
between two of the four at run time is taken by both, and is typed as a subset: no `broadcast`.

## 2.1 The whole surface, on one page

Six classes, and the class name is the security documentation. What each one requires is what it
cannot work without; what each one forbids is what would make its name a lie.

| Class | Direction | Requires | Forbids | The handler receives |
|---|---|---|---|---|
| `nw.command` | C→S | `data`, `rate`, `authorize` | — | `Trusted<T>` |
| `nw.intent` | C→S | `data`, `rate` | `authorize` — per-packet approval is the wrong model for 60 Hz input | constrained `T`, at most one per player per frame |
| `nw.signal` | C→S | `data`, `rate` | `authorize` — if it needs approving it was a command | `Untrusted<T>` |
| `nw.query` | C→S→C | `args`, `returns`, `rate`, `authorize`, `timeout` | a top-level optional `returns` | `Trusted<T>`, and the handler may yield |
| `nw.state` | S→C | `data`, `audience` | `rate`, `burst`, `maxBytes`, `authorize` — the server is the sender | `T` |
| `nw.event` | S→C | `data`, `audience` | `rate`, `burst`, `maxBytes`, `authorize` — same reason | `T` |

Everything else on the surface:

| | What it is | The one thing to know |
|---|---|---|
| `nw.namespace(name, channels)` | a group of channels, declared once and required by both sides | declare every one at startup; ids depend on all of them (`WIRE-FORMAT.md` §3) |
| `nw.types` | the schema library: `t.u8`, `t.string(0, 32)`, `t.array`, `t.struct`, `t.enum`, `t.optional`, `t.union`, `t.quantized` | every type is bounded, which is where each channel's byte ceiling comes from |
| `nw.policy(factory)` | two stages: the factory runs once, the check runs per request | a verdict is `nw.allow(value)` or `nw.deny(reason)`, and `ok == true` or it is a refusal |
| `nw.all(...)` | composes policies, threading the allowed value onward | it stops at the first denial; the result is an `nw.Configured<T>`, which attaches and cannot be called with a configuration. Any number of members run; the first eight are typed, so nest compositions past that (§5) |
| `nw.audience` | `everyone`, `owner`, `nearby(studs)`, `select(fn)` | only `everyone` gives a channel `broadcast`; these four are the only audiences, and a table written by hand is refused by both layers (§2, "what load checks") |
| `nw.observe(fn)` | every rejection, with its stage | ~~attaching one replaces the default console output~~ attaching one adds to the console output and does not replace it (§9.1); it does not make refusals stop. The callback must not yield: one that does is detached and reported (§9.2) |
| `nw.configure(settings)` | severities per rule, and numeric limits | a severity governs output and never enforcement |
| `nw.protocol()` / `nw.signature()` | what both peers must agree on, and the text it is hashed from | a mismatched peer is refused at stage `protocol` |
| `nw.validate(schema, value)` | check a value you already hold | the escape hatch that produces `Trusted<T>` without a wire; it decides by running the encoder, so it is exactly as strict as the encoder is — which since the M6 audit includes what the decoder refuses of a bare vector, a direction and a `CFrame` (a NaN, an infinity, a length off 1), and a NaN `Color3` channel; a finite channel outside 0..1 is clamped, not refused |
| `nw.diagnostics()` | every refusal since the counters were reset, by channel and stage | frozen on read; a rule set to `"off"` still counts |

### One worked example

Declaring, sending, authorizing, refusing and observing, in sixty lines. This is not a sketch:
`tests/example_runtime.luau` runs it in the suite, and `tools/messages.luau` asserts that the code
below is the same text. A document quoting code it does not execute rots on the first rename.

<!-- example: tests/example_runtime.luau -->
```lua
--[[ One file, required by both sides. Everything a reviewer needs to know about this channel's
     security is on the line that declares it. ]]
local t = nw.types

local Equip = t.struct({ slot = t.u8(0, 9) })
type Equip = { slot: number }

local policy = {}

policy.alive = nw.policy(function()
	return function(ctx: nw.Ctx, _request: Equip)
		return ctx.humanoid ~= nil and nw.allow() or nw.deny("dead")
	end
end)

policy.ownsSlot = nw.policy(function(config)
	local slots: number = config.slots or 3

	return function(_ctx: nw.Ctx, request: Equip)
		if request.slot > slots then
			return nw.deny(`slot {request.slot} is past the {slots} this player owns`)
		end
		return nw.allow(request)
	end
end)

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
})

--[[ The server. `chosen` is `Trusted<{ slot: number }>` — it decoded, it was inside the declared
     rate, and the policy allowed it. Nothing else in the process can produce that type by
     accident, which is what makes the annotation on an authoritative function worth writing. ]]
--[[ Nothing is annotated: `chosen` is `Trusted<Equip>` and `ctx.player` is a `Player`, both from
     the declaration (`DESIGN-API.md` §8 on how the class reaches a handler). ]]
combat.server.equip:listen(function(ctx, chosen)
	combat.server.loadout:publish(ctx.player, { primary = 100 + chosen.slot })
end)

combat.client.loadout:listen(function(loadout)
	equipped[#equipped + 1] = loadout.primary
end)

--[[ Every refusal, whether or not anything is listening. Attaching this adds to the console
     output and does not replace it; detaching it does not make the refusals stop. ]]
nw.observe(function(rejection)
	refusals[#refusals + 1] = `{rejection.channel} at {rejection.stage}: {rejection.reason}`
end)
```

What is *not* in it is as much the point. There is no middleware chain, no per-call options
table, no place to pass a validator at the send site, and nothing that would let a second file
change what `equip` accepts. The declaration is the whole security model.

### The same file, replicating

The seventh class in the same shape. The server never calls it: `store` is the only way in, so
the absence of `publish` on the server view is the guarantee rather than a convention.

<!-- example: tests/example_runtime.luau replication -->
```lua
--[[ The server never calls this channel. `store` is the only way in, so there is no `publish` on
     the server view to be called by mistake — the absence is the guarantee. ]]
local world: { [number]: { hp: number, gold: number } } = {}

local vault = nw.namespace("vault", {
	inventory = nw.replicate({
		subject = t.u16,
		data = t.struct({ hp = t.u8, gold = t.u16 }),
		audience = nw.audience.everyone,
		store = nw.store.of(world),
	}),
})

--[[ The subject, then the value. `nil` is that subject leaving this client's audience or ceasing
     to exist — the one packet shape says both. ]]
vault.client.inventory:listen(function(subject, value)
	held[subject] = value
end)

--[[ The game writes its own state and tells netweave nothing. Once a frame netweave reads the
     store and sends each client the difference between what it should see and what it has: the
     first frame is the whole value, and a frame where one field moved is that field. ]]
world[1] = { hp = 10, gold = 500 }

--[[ Everything is declared before anything is sent, and that is a rule rather than a habit: a
     namespace declared after the first packet has moved raises, because an id depends on every
     other channel in the program (`WIRE-FORMAT.md` §3). ]]
combat.client.equip:send({ slot = 1 })
combat.client.equip:send({ slot = 7 })
```

## 3. Channel classes

The taxonomy is by **security obligation**, not by transport. The class name is the security
documentation — a reader sees `nw.intent` and knows the server does not approve each packet.

| Class | Direction | Required | Forbidden | Handler receives |
|---|---|---|---|---|
| `command` | C→S | `data`, `rate`, `authorize` | — | `Trusted<T>` |
| `intent` | C→S | `data`, `rate` | `authorize` | constrained `T` |
| `signal` | C→S | `data`, `rate` | `authorize` | `Untrusted<T>` |
| `query` | C→S→C | `args`, `returns`, `rate`, `authorize`, `timeout` | — | `Trusted<T>` |
| `state` | S→C | `data`, `audience` | `rate`, `burst`, `maxBytes`, `authorize` | `T` |
| `event` | S→C | `data`, `audience` | `rate`, `burst`, `maxBytes`, `authorize` | `T` |

**Direction is checked on arrival, not only in the views.** ~~The reason `state` and `event` forbid
`rate` is that the server is the sender, so there is nobody to budget.~~ That was true of the views
and not of the wire: a client could put any id in a packet it writes, and until M3 phase 9 the
server resolved it, found no rate to charge, decoded it and queued it. Six hundred such packets
measured `budget=0`. A packet arriving on a channel this peer is the sender of is refused before
decode, at stage `direction`, which G6 needed to be a guarantee about peers rather than about the
game's own code.

**Every channel carries a byte ceiling, and it derived it from the schema.** Every netweave type is
bounded — a number by its encoding, a string, array or map by its range, an unbounded one by the 65535
its prefix can express — so the layout can add them up. `t.struct({ origin = t.vector3, seq = t.u16 })`
can never be more than fourteen bytes, and a packet claiming more is refused before a byte of it is
decoded, at stage `budget`, with the game having declared nothing. `RESEARCH §3.7-F` records that no
surveyed library checks a payload size at all; the reason is that they would have to ask the author
for the number.

~~and a packet claiming more is provably a lie~~ — **it was provably a lie only where the schema had
no flags below its top level.** `Ir.ceiling` counted the root's bitfield and not the one a dynamic
array or map element opens per element, so `t.array(t.boolean, 0, 10)` derived one byte where ten
elements cost eleven, and an honest three-element packet was refused at stage `budget` against its
own sender. Corrected in M3 phase 9, and `tests/ir_runtime.luau` now asserts the property the number
claims — encode at the maximum, assert it fits — rather than a table of examples that all happened
to work.

**A map and a set are bounded twice.** Until issue #3 they were bounded by nothing but the 65,535
their count can express, because `t.map` and `t.set` took no count: `t.map(t.boolean, t.u8)`, which
can hold two entries and is six bytes at its fullest, derived a ceiling of 131,072, and any channel
holding a map derived one no real payload approaches. Both now take the range `t.array` takes —
`t.map(key, value, min, max)`, `t.set(element, min, max)`, one number for an exact count — and the
count is also held to the number of values the key can take, where the schema can count them: two
for `t.boolean`, one per variant for an enum, `max - min + 1` for a whole-number range. The smaller
bound wins, and it is one number in three places: the writer refuses a table past it, the reader
refuses a claimed count past it before reading an entry, and the ceiling is derived from it. A
minimum the key cannot reach is refused at declaration, since no table could satisfy it.

**And a third time, on the table rather than on the count** (M6 audit, TYPES-5 and CODEC-2). Both
bounds above are held against the number a peer wrote. The table is built by assignment, so a key
sent twice is one entry and an entry whose optional value is absent is none: `01 05 01 06` on
`t.map(t.u8, t.u8, 2)` claimed two entries and handed a `command` handler one, as `Trusted<T>`, in a
table `nw.validate` refuses. The reader now counts the entries it stored and refuses a table under the
declared minimum, in fixed words. A repeated key that leaves the table inside its range is still
folded, the later pair winning, because an honest sender can repeat one — two float or quantised keys
that share a level, the line below — and that has a cost worth knowing: with such keys *and* a
minimum, a table the writer accepted can arrive one short and be refused. Key by something exact
where the count matters.

The declared range also narrows the count on the wire, as an array's does. The key's bound does
not: `t.map(t.boolean, V)` keeps the two count bytes it always wrote, so no declaration changed its
bytes when the bound arrived, and `t.map(t.boolean, V, 0, 2)` is how an author asks for the one
byte. A float key, a string key and a quantised key are not counted — a float range is a magnitude
rather than a number of values, and a quantised key rounds, so two keys a game holds can share a
level.

**Nothing the schema allows is too large to frame.** ~~`WIRE-FORMAT.md` §2: the writer frames at most
16,383 bytes~~ — until issue #4 a `counted` packet's length was written in at most two bytes and a
larger one raised at `send`, on a channel the declaration had accepted, while `t.string`, `t.buffer`
and `t.array` document 65,535. The writer widens the length as far as it needs now; the reader always
could read it. The ceiling above is the limit, and for an unreliable channel so is Roblox's 908 bytes.

An inbound class may declare **`maxBytes`** to *tighten* that ceiling, and only to tighten it. Two
declarations are refused rather than accepted, because both would let an author believe they had set
a limit: a ceiling above what the schema can produce, and **any** ceiling on a statically framed
channel — a static payload carries no length prefix, so there is no claim to check and the number
would never be consulted. It is for the schema whose bound is
honest and useless — `t.array(t.array(t.u8, 0, 1000), 0, 1000)` derives 1,002,002, and `maxBytes = 2048`
at `rate = 20` turns that into 40,960 bytes per second.

Every class that declares a `rate` may also declare a **`burst`**, the depth of its token bucket.
It defaults to `rate` — one second's worth, the safe reading of silence — and it cannot be
declared below `rate`, because tokens accrue at the rate and a shallower bucket would throw the
difference away every second, leaving the declared rate unreachable and therefore fiction. Above
10,000 it is linted as a rate is (`rateUnbounded`, below): a sender's bucket opens full, so
`rate = 1, burst = 2^53` admitted a million packets in one instant with `rate = 1` as the line a
reviewer reads (M6 audit API-4, M6-45).

`rate` is a *sustained* rate, enforced by a bucket rather than a window. A window that resets on a
boundary admits a full allowance on each side of it: a channel declared `rate = 20` measured ~~**39
admissions across ten milliseconds**~~ **40 admissions inside a sliding 1.0 s span** before M3 phase 0
(`PLAN-M3` D-3, which is the document the earlier numbers claimed to quote — M4-1). The guarantee is
now "no more than `rate` per second in any second", not "in the seconds netweave happened to draw".

**`command`** changes authoritative state. Authorization is not optional, because a command
without it is the exact shape of every Roblox exploit writeup.

**`intent`** is a continuous observed input — movement, aim. Per-packet approval is the wrong
model and too expensive at 60 Hz; the server decides authority during its own tick. The class
says that out loud so nobody mistakes it for an RPC.

**`signal`** carries no authority. `authorize` is *forbidden* here so the class stays honest:
if you need to approve it, it was a `command`. Its payload arrives branded `Untrusted<T>`.

**`query`** is a `command` that answers, and the differences all follow from the answer. `timeout`
is required and has no unlimited value, because a request that never resolves is a leak
(`RESEARCH §3.7-G`). `returns` may not be a top-level `t.optional`, because `invoke` reports failure
as `nil` and an answer that may itself be nil would be indistinguishable from a call that never came
back (§7). Its reply gets a derived ceiling of its own from `returns`, which is not declarable —
`maxBytes` exists to police a peer, and on a query the peer is the client asking the question, not
the server answering it.

It is also **the one class whose handler may yield**, which is what a query is for: a datastore
read, a `WaitForChild`, an HTTP call. Three things follow. The handler runs on its own thread, so
the rest of the batch is not waiting on it. It receives a context of its own rather than the shared
per-player one, which is refreshed out from under anything that yields (§8). And a player's parked
handlers are a resource they can spend, so `callsInFlight` bounds how many of them one player may
hold at once.

**`state`** and **`event`** must name their audience. Broadcasting everything to everyone is how
positional data leaks to wallhacks; making the recipient set a declaration rather than a call
site turns that into a reviewable line of code.

### `intent` changes behaviour, not just documentation

An `intent` channel **coalesces: at most one value per player per tick is delivered.** Stale
input has no value, and an attacker filling the rate budget cannot convert that into per-packet
server work. This also makes `rate` mean something concrete rather than being a cap nobody hits.

This is the one place where merging is semantically safe. `RESEARCH §3.7-E` argues batching
unreliable traffic is a semantic error in general — losing one datagram loses N events — and
`intent` is the exception that proves it, because losing a superseded input is free.

**And since `PLAN-M5` phase 7 the client side means it too.** Measured writing the tutorial: a
`send` in every `RenderStepped` against `rate = 30` was forty refusals a second at stage `budget`,
reported on the server and invisible on the client, while the handler saw one value a tick anyway —
wasted bytes and a refusal count that reads as an attack. The client view now holds the newest value
per intent channel and pushes it at the declared rate through the same token bucket the server runs,
keyed by channel rather than by sender (`src/transport/Pacer.luau`). A held value is superseded,
never dropped and never reported; `nw.diagnostics().paced` counts what was held. `bench/pace.luau`
is the number: sixty sends a second for three seconds, before and after. `signal` and `command` are
not paced, because there every packet is a packet, and the server's budget stays the enforcement
either way — the pacer is the courtesy that makes it quiet on honest traffic (D-6 of that plan).

**A nil is a value here, and until `PLAN-M6` it was not.** `nw.intent({ data = t.optional(...) })`
is a legal declaration, and a released input or a dropped aim target is a natural nil. Both ends
kept "a value is waiting" as *the value being there*: the server's latest-value table erased the
entry when a nil was stored, and the client's pacer read a held nil as nothing held. So the two
sentences above were false for exactly that payload. On the server a nil was never delivered, and
one arriving behind another value in the same tick took that value with it — `7`, then `nil`, then
`9` and `nil` together reached the handler as `7` and nothing else, unreported, since nothing had
been refused. On the client each over-rate nil was queued again, and the ticks that followed sent
the newest value first and a stale nil behind it for every duplicate, so the server's last word was
not the game's (M6 audit TRANSPORT-6). Both now keep the mark apart from the value — the server by
the packet's size, which is never nil, and the pacer by the channel's place in its waiting list —
and that sequence delivers `7`, `nil`, `nil`. Optional intents were not forbidden instead: the
declaration is honest, and the defect was in the bookkeeping.

**A held value is checked when it is held, and is the value as it was then.** The pacer kept the
table the game passed and encoded it in the frame step, a frame or more later. So a value the schema
refuses raised there instead of at the `:send` that passed it: out of netweave's `PostSimulation`
listener, naming no line of the game's, with that frame's flush skipped behind it — everything every
other channel had batched that frame waited for the next — and the value gone (M6 audit
TRANSPORT-12). A held value is now encoded at the `:send`, into bytes kept per channel, so the
refusal raises where every other send's does and nothing is held for a send that raised; and the
frame step copies bytes rather than reading the game's table again, so a table the game goes on
writing to after the send is sent as it was when it was passed. Separately, the frame step no
longer lets one of its parts take the others with it: each runs guarded, the flush runs whatever
they did, and what they raised is raised afterwards (`Driver.frame`).

**An intent is delivered by the tick, not in send order** — also when it is reliable. The handler
runs once per player per tick with the newest value, so an intent can reach its handler after a
`command` the client sent behind it in the same frame, and a client-side held value leaves in a
later frame than the sends around it. That is the class, not a defect; the tutorial's sentence about
order used to promise otherwise (M6 audit TRANSPORT-8) and now says this.

### Internally there are three primitives, not six

```
command ─┐
query   ─┼─ AuthorizedInbound   (query also owns a paired response Outbound)
intent  ─┘
signal ──── UntrustedInbound
state  ─┐
event  ─┴── Outbound
```

~~Six public classes, four implementations.~~ **Three** — the diagram above only ever listed
three, and the fourth was `query`'s response, which is not a separate primitive but the `Outbound`
that `query` already owns. Corrected in M1 phase 5. The public surface is where meaning lives; the
implementation stays small.

### Replication is a seventh class, not `state` growing up

`PLAN-M4` D-1, answered in phase 2 before any of L3 was written, because everything else in that
milestone depends on it.

**`nw.state` is not misnamed, and the plan was unfair to it.** "State" means the current state of a
subject, sent to whoever should see it, and that is exactly what it does. What it never promised was
delta compression. What was missing was a docstring saying which of the two it is.

Replication is `nw.replicate`, and three things make it a different declaration rather than a flag
on this one. Any one of them would be enough; the first is the plainest.

**They have no method in common.** `nw.state` is `publish(subject, value)` — the game holds the
value and hands it over each tick. `nw.replicate` takes a **store** at declaration and the game
never calls netweave again; netweave reads the store and decides what each client is missing. Two
surfaces with no call in common are not one class with an option.

**They sit on opposite sides of the reliability trade, and G6's argument applies exactly.** A
dropped `state` packet costs one tick of staleness and the next packet corrects it, which is why
`unreliable` is legal there and why positional data belongs on it. A dropped *delta* leaves that
client permanently and silently wrong, because every later delta is relative to a baseline it does
not have. `unreliable` is therefore **forbidden** on `replicate` — and a single class with a flag
that means "fine" on one setting and "silently wrong forever" on the other is precisely the shape
this design exists to make unwritable.

**They cost different memory on the server, and the declaration has to carry the limit.** `state`
holds one coalesced value per player per channel and releases it at the tick. `replicate` holds a
**baseline per client per subject** for as long as that client is connected — memory proportional to
players times state size, chosen by how many people join, which is `PLAN-M3` D-6 territory and needs
a declared ceiling that `state` has no use for.

| Class | Direction | Required | Forbidden | Handler receives |
|---|---|---|---|---|
| `replicate` | S→C | `data`, `subject`, `audience`, `store` | `rate`, `burst`, `maxBytes`, `authorize`, `unreliable` | `(subject, T?)` — the client listener takes the subject first, and `nil` is the subject going away |

**`subject` is a key, and only a kind that can be one is accepted** (`PLAN-M6` D-17). The client
keeps a baseline per subject under the value its subject codec decoded, so a kind is kept if decoding
the same bytes twice gives two values that index the same entry: a number, a string, a boolean, an
enum, a literal, an Instance. A struct, an array, a map, a set, a union and a buffer decode to a
fresh table or buffer, `t.vector2`, `t.vector3`, `t.cframe` and `t.color3` to a fresh datatype, and a
`t.optional` to nil — each is refused by the analyzer (on the subject's payload type) and at load
(on its kind), naming what to write instead. Until M6 both layers accepted them, and such a channel
never converged: 11 listener calls in 300 frames, 289 resyncs (M6 audit TYPES-1, REPL-6). The
measurement, and which rows of it rest on a lune stand-in, is beside `SUBJECT_KINDS` in
`src/api/Channel.luau`. `t.vector3` is refused although Roblox's `Vector3` is expected to index by
value, for the reason `t.map` refuses it as a key: a schema must not depend on whether the runtime
interns a datatype.

The one thing they do share is the receiving end: `:listen(function(value) end)` hands the client
the whole value, because a client that has to know whether it was sent a snapshot or a patch is a
client the library has failed.

They do not share what that value *is*. On `replicate` it **is the client's baseline**, frozen —
a change is folded into what the client already had and every subtree the patch did not touch is
shared with it, which is why one field of twelve costs three bytes and not a whole subject. Writing
into it would rewrite the base the next change is applied to, so a prediction written as
`value.hp -= 1` would leave that field wrong for ever with nothing on either side to say so
(M4 report, measured). ~~A game that wants one to write to takes `table.clone(value)`~~ — which is
**shallow**: `table.clone` returns an unfrozen top level over the same frozen subtrees, so
`mine.hp = 3` works and `mine.pos.x = 3` raises (M4-1, measured), on exactly the nested schemas
whose sharing motivated the freeze. A game that wants one to write to copies it as deep as it
writes, or copies out the fields it needs; the freeze is there so that requirement is a raise on the
offending line rather than a bug three patches later.

#### Reliable delivery is the answer to D-2, and netweave's own limits are the hole in it

`PLAN-M4` D-2 offered three shapes — reliable deltas, acknowledged baselines, periodic snapshots —
as though loss were possible on the reliable path. **It is not.** netweave's reliable path is a
`RemoteEvent`, which Roblox delivers reliably and in order, so a delta that netweave hands to the
engine arrives. Acknowledgements and periodic re-snapshots are answers to a problem the transport
does not have, and both cost what `PLAN-M3` spent a milestone bounding.

~~What *can* drop a delta is **netweave itself**. `pendingPerBatch` drops the tail of an oversized
batch and reports it; on a `signal` that is one lost packet and on a `replicate` it is a client
that will never be right again. So the design is reliable deltas **plus a break detector**: a
sequence per client per subject, and a client that sees a gap is sent a snapshot rather than
another delta.~~ **Neither exists.** Since M4 phase 8 (7df2228) a client applies no `pendingPerBatch`
— the ceiling is server-only, because a batch's size is chosen by an untrusted peer only when the
peer is a client — so nothing netweave-side drops a delivered change, and there is no sequence
number on the wire (`WIRE-FORMAT.md` §2). What remains is the client's own refusal: a change it
cannot read ~~for any reason~~ makes it give up the channel and ask for all of it again, which is the
resync in §2. `PLAN-M4` phase 4 struck the sequence number; this section and D-2 were left saying it
(M4-1).

~~It gives up the channel.~~ **Since `PLAN-M6` D-18 it gives up the subject**, wherever the refusal
can be pinned on one. A change is one subject's, in its own frame; a client that refuses one — the
value in it does not read, or it is a patch and the client holds nothing to fold it into — drops what
it holds for that subject, keeps every other subject on the channel, and asks for the channel when a
gap has passed rather than at once: one `resyncTicks` window, then two, up to 64, for as long as a
subject stays lost. The listener keeps what it was last handed for that subject, and is handed the
whole value when an answer brings one it can read. Giving the channel up was sound and it was not
bounded: a value the reader refuses is still that value when it is resent, so one bad subject of
twenty cleared the other nineteen on every client once a window, and their listeners were behind for
290 frames in 300 (the M6 audit's REPL-2). The channel is still given up where there is no subject to
pin the refusal on — a frame that does not parse, a batch abandoned part-way.

What makes dropping one subject enough is the rule a client reads by when it holds nothing: **a
change against nothing is taken only if it is whole** — a removal, or every field's bit set, which is
what the server writes for a subject it believes the client does not hold (`WIRE-FORMAT.md` §2).
Before D-18 "whole" meant every *required* field, and a patch still in flight after a give-up that
happened to move all of them was handed to the listener as the value, with the optionals it had left
alone missing.

**One reason is not that refusal: a value naming an Instance the client cannot see** (`PLAN-M6`).
Roblox delivers nil in place of such an Instance — one in `ServerStorage`, or with streaming on, a
part across the map — and giving the channel up for it does not end: the server resends, the value
still names the Instance, and the client asks again, one full channel a `resyncTicks` window per
client for as long as it stays unseen. But this is the one failure where the client *does* know what
the server believes it has. The Instance travels beside the bytes, so the whole change decodes and
only the reference is absent. So:

- The client reads the change with a stand-in where the Instance would be and **keeps it back**
  under its subject. That copy is the value later changes were computed against, so they are folded
  into it; the other subjects on the channel are untouched and nothing is asked for.
- **The listener is not told.** It keeps what it last had for that subject — every field of it, not
  only the Instance — or nothing, if it never had one. Not nil, and not the value with nil in it:
  the server said "this one" (`PLAN-M6` D-8). Each change kept back is reported at `parse` as a
  `missing instance`.
- When a change leaves the value naming only Instances that arrived, the listener is handed the
  whole value at once, with everything that moved while it was kept back.
- **An Instance that arrives later is not noticed by itself**, because the server believes the
  client already has the value and will not send it again. So a client keeping something back asks
  for the channel again at a gap that doubles — one `resyncTicks` window, then two, up to 64 — which
  is half a second to thirty-two at the defaults. Each ask is a full channel resend to that client,
  and its listener is handed every subject again. Measured under lune with the real tick, one client
  unable to see one Instance, at rest: 40 windows cost 5 asks and 115 bytes down where they cost 45
  asks and 920 bytes (`tests/replication_runtime.luau`).
- **The gap a channel has earned outlasts what earned it** (M6 audit TRANSPORT-7). A value that names
  an Instance the client cannot see for nine frames and one it can for the tenth used to start again
  at one window each time, and cost about one ask a window — 32 in 320 frames at `resyncTicks = 8`.
  Now a channel owed nothing keeps its gap until a whole gap passes with nothing owed, and then gives
  it back a halving at a time: the same value costs 5 asks, as many as one hidden throughout. The
  price is that a subject lost on that channel soon after waits out what is left of the gap before
  it is asked for, as a second miss does.
- **An ask gives nothing up** (M6 audit REPL-5). ~~It dropped every baseline on the channel~~ Until
  the M6 audit it dropped every baseline on the channel, so the patches for healthy subjects still
  on their way were refused and their listeners fell behind until the answer landed: 20 frames in
  600 with three frames of latency, 28 with a client ticking four times a server frame. The answer is
  every subject written whole, which a client takes over whatever it holds, so it keeps what it holds
  and the patches before the answer apply. What latency still costs is the answer's round trip, and
  what a fast client still costs is this: its gap is counted in its own ticks — a client ticks once a
  rendered frame — so its second ask can reach the server inside the window the first one opened.
  The server then remembers it and answers it when the window closes, and reports it once at
  `replicate` as a resync that arrived inside the window; that report's suspicion of a bad connection
  or an attack is wrong about such a client, which is honest. A batch of refusals that each cost the
  channel asks once between two client ticks, not once per refusal (M6 audit TRANSPORT-13: forty
  refusals asked forty times, and cost two full resends).

So it is a bounded cost and a stale subject rather than a loop, and it is still better not to pay
it: replicate an id the client can look up, or give the channel an audience that can see what its
values name. ~~**A subject that is itself an Instance the client cannot see is not covered** — there
is nothing to keep the change under — and is still the refusal above, repeated.~~

**A subject that is itself an Instance the client cannot see is stepped over** (`PLAN-M6` D-18).
There is nothing to keep its change under, so nothing is kept: the change is reported at `parse` as
a `missing instance` that is the subject, the other subjects on the channel go on taking their
patches, and the channel is asked for at the same doubling gap. Measured under lune with the real
tick, three parts moving every frame and one of them out of one client's sight: in 320 frames the
two in sight were never behind and the client asked five times, where it had been behind for 279 of
them and asked 879 times (`tests/replication_runtime.luau`).

- **The listener hears nothing for that subject until the Instance arrives and an ask finds it**,
  which is up to the gap the asks had grown to — thirty-two seconds at the defaults. It is then
  handed the whole value. Changes that reach the client in between are patches against nothing and
  are refused, not folded in.
- **A part the client had and lost is not kept current, and is not trusted either.** While it is out
  of sight the client cannot tell which subject an unreadable change was for, so it drops what it
  holds on that channel under every Instance that has left its DataModel. ~~The listener keeps the
  last value it was handed for the part~~ **The listener is told the part is gone** — `nil`, as a
  removal — and gets the whole value again after it streams back in and the next ask finds it: a
  part that streams out and changes while it is out is nil to the listener until it is back, then
  its value. Not the first patch that arrives, which would be folded into a value the server has
  moved past. A part that streams out and does not change is not noticed and keeps its value.
- ~~**A subject removed while the client cannot see its Instance is never taken off that client's
  listener**: the removal names an Instance that arrives as nil, like any other change to it, and
  the server writes a removal once. Measured under lune, and the same before D-18 as after it: 400
  frames on, the listener still has the subject. Inferred and not measured, for the Studio half: a
  *destroyed* Instance arrives as nil at every client, so this is every removal that follows a
  `Destroy`.~~ **A subject removed while the client cannot see its Instance is taken off by the
  same rule** (the owner's choice, after the M6 audit's phase 1). The removal names an Instance that
  arrives as nil, so it cannot be read; but that Instance has left the client's DataModel, so the
  client drops what it holds under it and tells the listener nil. A *destroyed* Instance arrives as
  nil at every client, so this is how every removal behind a `Destroy` arrives — before, 400 frames
  on, the listener still had the subject. Inferred, for the Studio half: that the client has
  processed the `Destroy` by the time the removal is read. Replicating an id as the subject is still
  the way to have neither question.

**A number subject is keyed on the client by the number its encoding carries** (M6 audit REPL-9).
`t.f32` holds fewer values than a Lua number, so two store keys that round to one `f32` — `1` and
`1 + 1e-9` — are one subject on the client: it holds whichever was written last, a patch for one is
folded into the other's value, and removing either takes the client's only copy. A quantised number
does the same for two keys within one step (read from its writer, not measured). Nothing reports it
when it happens. Key a store by numbers its subject type carries exactly — an integer type for an
id — or by a string.

That same path answers D-4 for free. A client entering a `nearby` audience has no baseline, which
is the same condition as a gap, so "you are out of sync, here is everything" is one mechanism
serving a join, a drop and an audience transition alike.

## 4. Declaration

Configuration objects, not builder chains. A required field in the spec type enforces a
requirement just as well as a staged builder and reads far shorter.

```lua
local nw = require(Packages.netweave)
local t = nw.types
local policy = require(Shared.Policies)

return nw.namespace("combat", {
    fireWeapon = nw.command({
        data = t.struct({ origin = t.vector3, direction = t.unitVector3, seq = t.u16 }),
        rate = 20,
        authorize = nw.all(policy.alive, policy.originNearCharacter),
    }),

    aim = nw.intent({
        data = t.struct({ pitch = t.f32(-90, 90), yaw = t.f32(-180, 180) }),
        rate = 60,
    }),

    openedMenu = nw.signal({
        data = t.u8,
        rate = 2,
    }),

    getLoadout = nw.query({
        args = t.u8(0, 2),
        returns = t.struct({ primary = t.u16, secondary = t.u16 }),
        rate = 2,
        timeout = 5,
        authorize = policy.ownsSlot,
    }),

    playerState = nw.state({
        data = t.struct({
            entityId = t.u16,
            grounded = t.boolean,
            sprinting = t.boolean,
            weapon = t.enum({ "primary", "secondary", "melee" }),
            position = t.vector3,
        }),
        audience = nw.audience.nearby(120),
    }),

    hitConfirmed = nw.event({
        data = t.struct({ victim = t.u16, damage = t.u8 }),
        audience = nw.audience.owner,
    }),
})
```

Reading only the declaration tells you the security model of this namespace. Constraints live
inside the types (`t.f32(-90, 90)`), so validation is derived rather than written twice
(`RESEARCH §3.5-S1`).

Channel ids are the string keys, qualified by the namespace name. Nothing depends on table
iteration order — ByteNet assigns packet ids by iterating its declaration table, and this
project hit the resulting silent mis-decode during M0.

## 5. Policies

Two-stage, the structural idea worth keeping from Flamework (`RESEARCH §3.5-S3`): the outer
call runs once at load, the inner runs per request. Unlike Flamework, the attachment point is
the declaration itself, so "what is enforced on this channel" is one place, not two.

```lua
-- shared/Policies.luau
local nw = require(Packages.netweave)

local policy = {}

policy.alive = nw.policy(function()
    return function(ctx)
        return ctx.humanoid and ctx.humanoid.Health > 0 and nw.allow() or nw.deny("dead")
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

Named values, so they are reusable and unit-testable without a network. `nw.all` composes.

**A policy is held against the channel it is attached to** (M6 audit, `M6-35`; M4 finding 43, which
`PLAN-M5` recorded closed and was half closed). `authorize` was only asked to be present, so a check
annotated for `{ y: string }` attached to a channel carrying `{ screen: number }` with no
diagnostic, and then ran on every request reading a field the payload does not have. The class's
type function compares the check's request parameter with the payload of `data` — `args`, on a
query — and refuses a field the channel does not carry, a field of another type, or a payload of
another shape, naming which. The comparison is by what the check may *read*, so a request that
names fewer fields than the channel has, or reads one as optional, attaches; one typed `unknown`,
or not annotated at all, asks nothing and goes on any channel. And `authorize` has to be a policy
to the analyzer as it does at load: `true`, a bare function and a policy that may be nil were each
a load error with no type error before it.

**`nw.all` takes each member as its own type** (`M6-38`). It was `<T>(...Configured<T>) ->
Configured<T>`, and a check written `function()` or `function(ctx)` — the natural spelling of a
rule that reads only the context — is a `Policy<any>` to Luau. Beside a member that names its
request, `T` was solved as `*error-type* | Request` and the declaration failed with "Type functions
do not currently support types of the form '*error-type*'": a correct composition, a message that
names nothing the author wrote, and the namespace's other channels losing their methods with it.
The signature is `<A, B, C, D, E, F, G, H>(A, B?, …, H?, ...Configured<any>) ->
Configured<Composed<A, …, H>>` now, and `Composed` folds the requests of the members that name one
and steps over the ones that do not. Eight is how many are typed, not how many run: a ninth
member is composed and executed like the rest and is not folded into the request type, so the
check against the channel above does not see it. Nest compositions to keep every member in view.

**The factory runs on both sides, and since `PLAN-M5` phase 7 there is a third piece for what may
run on one.** A declaration file is required by the client too, so a factory that reaches for
`ServerStorage` crashes the client at load; a first reader ranked that third among the mistakes
they made (`docs/tutorial/mistakes.md`). The factory may return a second function, the **server
stage**: netweave runs it once on the server when the protocol is sealed, before any packet
decodes, and discards it on the client. A policy attached to two channels runs its stage once; a
composed policy's stages are its members'; ~~a stage that raises or yields fails the seal with the
channel named~~ a stage that raises or yields closes every channel whose policy carries it — each
request refused at `authorize` with the channel and the failure in the reason, the failure reported
once at `handler` — because a check that ran before its stage did would be a policy deciding on
nothing. It raised until `PLAN-M6` phase 2, and the raise lost the batch in hand unreported, skipped
the stages behind it, and left every channel served from the next batch on (M6-31).
The structural idea is still Flamework's two-stage middleware (`RESEARCH §3.5-S3`); what is added is
a stage that knows which side it is on, which Flamework gets from `createServer` and a shared
declaration file cannot (D-5 of that plan).

```lua
policy.canAfford = nw.policy(function()
    local wallet: Wallet? = nil
    return function(ctx, offer)                                  -- per request, server only
        return (wallet :: Wallet).goldOf(ctx.player) >= offer.gold and nw.allow() or nw.deny("poor")
    end, function()                                              -- once at seal, server only
        wallet = require(game:GetService("ServerStorage").Wallet)
    end
end)
```

## 6. Trust

`Untrusted<T>` records provenance in the type: this value came off the wire.

~~`export type Untrusted<T> = T & { __nwUntrusted: true? }`~~
**Wrong for scalar payloads, corrected in M1 phase 5.** `number & { __nwUntrusted: true? }`
normalises to **`never`**, and `never` is a subtype of everything — so a branded number rejects
every legitimate use of the value (`id + 1` does not type-check) *and* satisfies every parameter
it was meant to guard, including `Trusted<number>`. That is strictly worse than no brand:
it breaks the honest caller and admits the dishonest one. Measured in `spike/declare/brand.luau`.

Both brands are therefore type functions. They intersect the tag onto **table** payloads and pass
anything else through unchanged — with one refinement since 916364b: a **union** is branded
component-wise, so `t.optional(struct)` and a tagged union carry the tag on each table member rather
than being passed through as a non-table (the M4 report's finding 4). The sample below is the
scalar/table rule; the union rule is `src/api/Trust.luau`:

```lua
export type function Untrusted(payload)   -- T & { __nwUntrusted: true? } when T is a table,
export type function Trusted(payload)     -- T otherwise
```

Only three things produce `Trusted<T>`: a `command` handler, a `query` handler, and
`nw.validate(schema, value)` — plus an explicit cast for server-authored data. **There is no
`nw.untrust`.** An unwrap function would be used reflexively and the brand would become
decoration; a cast has to be written out, which is why it is the escape hatch. (One spelling gets
past all of it without producing anything: a handler whose parameters are an unannotated `...`. It
is the fifth limit below.)

```lua
local function giveItem(player: Player, request: nw.Trusted<{ id: number, count: number }>) end

combat.openedMenu:listen(function(ctx, request)   -- request: Untrusted<{ id, count }>
    log("menu " .. request.id)                    -- fine
    giveItem(ctx.player, request)                 -- type error
end)
```

~~The example above used `data = t.u8` and a `Trusted<number>` parameter.~~ It could not have
worked, for the reason just given. A channel whose payload you intend to brand carries a struct.

### What `Trusted<T>` actually asserts

Not "this data is well-formed" — the codec already guaranteed that. By the time a handler runs, a
`t.u8(0, 100)` field **is** in 0..100; anything else was refused at the `parse` stage and the
handler was never called. `Untrusted<T>` does not mean unvalidated.

**That holds for what came off the wire, and a policy can replace it** (M6 audit, `M6-33`).
`nw.allow(value)` hands `value` to the next policy and to the handler in place of the decoded
payload, and nothing checks it against the schema again: the handler's parameter is typed
`Trusted<T>` whatever the policy passed. So the sentence above is exact for a channel whose
policies return `nw.allow()` or `nw.allow(request)`, and for one that rewrites, the field is in
range if the game's own policy kept it there. This is the game's code vouching for the game's own
value — no peer can reach it — which is why it is a documented edge and not a check: a second
validation per request would cost every channel for a mistake only a policy author can make, and
would still not see a policy that mutates the request in place and returns `nw.allow()`. Type the
value a policy passes on as the channel's payload and the analyzer holds the shape; the ranges are
the policy's to keep.

It means: **the server has not taken responsibility for this value.** The hazard is authorization
confusion, not malformed data. Both producers confer trust on that reading — a `command` handler
because a policy ran and allowed it, `nw.validate` because the caller ran a check and wrote the
failure branch. A `signal` payload is structurally perfect and nobody vouched for it.

### The tag is required

~~`Untrusted<T>` is deliberately a subtype of `T`, and only three things produce `Trusted<T>`.~~
The first half stands; **the second was false until M3 phase 3.** The tag was
`{ __nwTrusted: true? }`, and an optional property is one a table literal is inferred to satisfy by
not having it:

```lua
giveItem({ screen = 1 })                        -- compiled
giveItem({ screen = untrusted.screen })         -- compiled
```

The second line is the one that matters. The brand is on the container, so taking an untrusted
payload apart and putting it back together laundered it, in a line a programmer writes without
thinking. Making the property required rejects both; `tests/api_reject.luau` cases 16 and 17 are
those two lines, and cases 13 and 18 pin the two brands separately so neither can quietly become
`any`.

`Trusted<T>` is still a subtype of `T`, so reading fields, logging and arithmetic work with no
ceremony — that has not changed and is what a wrapper would have cost.

**The price** is a type that asserts a field the runtime has not got: `__nwTrusted` reads `nil`
where the type promises `true`. A phantom on a name nobody reads, against a wrapper that would have
misdescribed the entire value and allocated one per packet.

**Server-authored data uses a cast**, `(value :: any) :: nw.Trusted<T>`, pinned in
`tests/api_ok.luau`. Deliberately a cast rather than an `nw.trust()` helper, for the same reason
there is no `nw.untrust`: a function gets reached for reflexively and a cast does not.

### `nw.validate` is still a way to launder the brand, and that is open

`nw.validate(Schema, value)` produces `Trusted<T>`, and `value` is typed `any` — so
`nw.validate(Schema, untrusted)` is the `nw.untrust` this section refused to ship, spelled as a call
rather than a cast, and a reviewer grepping for `:: nw.Trusted` does not find it (M4 report
finding 5).

Two halves. The one about *keys* is closed: `validate` round-trips the value through the codec, so
what comes back is a schema-shaped copy and a field the schema does not name cannot ride inside a
`Trusted<T>` whose type says it is not there. The one about the *brand* is open, and the fix was
written and reverted rather than skipped: an `Unbranded<V>` type function on the value parameter,
walking an intersection for `__nwUntrusted` and `__nwTrusted`, makes `tests/api_ok.luau` report
**"Code is too complex to typecheck"** with 709 diagnostics behind it, because every call site then
solves a free generic and feeds it to a second type function beside `TrustedPayload`. The measurement
is in `src/api/Trust.luau` beside the code.

So: **do not pass a channel payload to `nw.validate`.** It arrived with its schema already run, and
its type already says what it is. Narrow it with a policy on the channel instead.

### The limits, stated plainly

**A scalar payload is unbranded.** `Trusted<number>` *is* `number`, and the type says so rather
than pretending to a guarantee Luau cannot express. `number & { tag }` normalises to `never`, which
would satisfy every parameter rather than none. Wrap a scalar in a one-field struct if the brand
matters on that channel — which is also the shape that survives adding a second field later.

**Reading a field escapes the brand, and no encoding fixes that.** `untrusted.amount` is a plain
`number`, because a scalar cannot carry the tag. Taint does not propagate into fields and cannot be
made to. The brand catches confusion about a *payload*; it cannot catch confusion about a number
that came out of one.

**A spelled-out forgery still compiles.** `giveItem({ screen = 1, __nwTrusted = true })`
type-checks. That is the cast escape hatch wearing a different hat, and the difference from the old
behaviour is the one that counts: a forgery you have to write is one a reviewer sees and `grep`
finds, where an omitted optional property was invisible.

**Enforcement is opt-in on the game's side.** Luau is structurally typed, so `Untrusted<T>`
satisfies an un-annotated `f(x: T)`. Functions that carry authority have to declare `Trusted<T>`.
netweave cannot make that automatic, and claiming otherwise would be false. Deciding which of your
functions are authoritative is the discipline this library is selling, so requiring it to be
written down is acceptable.

**A handler written with an unannotated `...` is not checked at all.** A forwarding wrapper on a
`signal` — `menu:listen(function(...) onMenu(...) end)`, or `function(ctx, ...)` — hands client data
to an `onMenu(ctx, request: nw.Trusted<Menu>)` with no diagnostic, no cast and no `__nwTrusted` to
grep for (M6 audit TYPES-2). Under the solver netweave requires, an unannotated pack is `any`
whatever the function is being checked against, so inside such a handler the payload is not merely
unbranded, it is untyped: `local _, request = ...; request.nope` compiles too. netweave's types
cannot refuse it, because `(...any) -> ()` is a subtype of every handler type. Measured on luau-lsp
1.70.1 against five ways of writing the expected function — plain, variadic, a head with a typed
tail, a generic pack, an overload: nothing at `LuauSolverV2=true`, a diagnostic in four of the five at
`=false`, where the views that would supply the expectation do not exist. **Name the parameters**, or annotate
the pack — `function(ctx: nw.Ctx, ...: nw.Untrusted<Menu>)` is checked like a named parameter. The
two unchecked spellings are pinned at the end of `tests/api_reject.luau`, beside the two controls
that are refused, so a Luau that starts typing the pack is noticed and this paragraph can come out.

**A brand that its own module never mentions silently disappears.** An `export type function` that
the module defining it does not reference anywhere reduces to `any` for a module that requires it,
with no diagnostic — so `nw.Trusted<T>` would keep compiling and stop meaning anything. This is
guarded in `src/api/Trust.luau` by two local aliases whose only job is to be that reference, and in
`src/api/View.luau` by `Views<D>`. `tests/api_reject.luau` is what would catch a regression: its
count would drop, and `analyze` fails on that. See `spike/declare/README.md` Q5.

**Four places build the tag and they cannot share code.** A `type function` body sees only the
`types` library, so `src/api/View.luau` builds its own copy of what `src/api/Trust.luau` builds.
`tests/api_ok.luau` asserts they agree by assigning one to the other; changing one side alone fails
it, which was verified rather than assumed.

*(The alternative — typing `Untrusted<T>` as a table with arithmetic metamethods while it is a
bare number at runtime — buys automatic rejection at the cost of a type that lies about the
value. Still rejected.)*

## 7. Views

```lua
-- server.luau
local combat = require(Shared.Combat).server

combat.fireWeapon:listen(function(ctx, shot) end)
combat.aim:listen(function(ctx, look) end)
combat.getLoadout:handle(function(ctx, slot) return loadout end)
combat.playerState:publish(subject, state)
-- combat.playerState:broadcast   -- absent: this channel's audience is `nearby`
```

```lua
-- client.luau
local combat = require(Shared.Combat).client

combat.fireWeapon:send(shot)
combat.playerState:listen(function(state) end)
local loadout, failure = combat.getLoadout:invoke(0)
```

### What `invoke` returns

`(R?, string?)` — the answer, or `nil` and a reason. Decided in M3 phase 4, against a shared plan
that asked for `nil` not to mean failure.

The objection to `nil` is real in general: it conflates "failed" with "returned nothing". It does
not apply here, because **a query's `returns` may not be a top-level `t.optional`**. That is
refused at the declaration, where the fix is one line the author writes once:

```lua
returns = t.struct({ found = t.boolean, value = t.optional(...) })
```

With that rule in force `nil` is unambiguous, and the alternatives cost more than they buy:

| Shape | Cost |
|---|---|
| `(R?, string?)` | none; `R?` cannot be used without a nil check under the solver netweave requires |
| `{ ok, value } \| { ok, reason }` | a table per call, to buy narrowing that `if not answer then` already gives |
| raise on failure | a refused query is an ordinary outcome, not an exception (G4) |
| `(boolean, R \| string)` | the caller cannot narrow a union off a separate boolean, so every call site casts |

The failure cannot be ignored, and the type system is what enforces that rather than a convention:
`local loadout = getLoadout:invoke(0)` types `loadout` as `Loadout?`, and reading a field off it is
a diagnostic. That is the same bargain §7 makes for direction — a guarantee that is a type error or
it is nothing.

**The reason is netweave's own words, never the server's.** A refusal's reason names the policy and
sometimes the player, and it goes to the observer on the server. What crosses the wire is a status
code (`WIRE-FORMAT.md` §2), and the caller sees a sentence built from that code plus, for a
timeout, the deadline it missed. Sending the real reason back would publish the authorization model
to the machine it exists to distrust, one denied request at a time.

**Every way a call can end resolves the caller.** A refusal, a raising policy, a raising handler, an
answer that will not encode, a missing handler, a full call budget, a rate refusal, an answer the
pending-set ceiling discarded, and a deadline — nine failure paths, each of which resumes the parked
thread, and each with a reason describing what actually happened rather than defaulting to the
timeout's wording. Blink and Zap resolve none of them: they have no timeout at all, so a peer that
does not answer parks the caller for the session (`RESEARCH §3.7-G`).

**How many calls may be open** is `callsInFlight`, and it is one number read from both ends. On the
server it bounds the threads one player can have parked inside slow handlers; on the caller it
bounds the answers one game may be waiting for. They are the same number because they count the
same player from either side.

~~`.server` and `.client` need to map each key of the declaration to a different channel type,
and Luau has no mapped types, so one of two fallbacks is required.~~

**Resolved by the spike (`spike/inference/`). No fallback is needed.**

A `type function` can branch on a singleton `__class` tag and build a different result type per
channel class, then map the whole declaration table. Payload types survive the mapping, including
inside handler parameters, and both direction violations fail at analysis time:

```
Key 'send' not found in table '{ listen: ((unknown, { origin: number, seq: number }) -> ()) -> () }'
Key 'publish' not found in table '{ listen: (({ health: number }) -> ()) -> () }'
```

G6 is a compile-time guarantee — **for a namespace value that is not annotated**. The one spelling
that removes it, and G3 and every payload type with it, is annotating the namespace with its own
exported type: `local ns: nw.Views<typeof(decls)> = nw.namespace("x", decls)` analyses clean and
then accepts `ns.client.fire:send(...)` on a server-to-client channel without a diagnostic (M4
report, finding 37; M4-1). Write `local ns = nw.namespace(...)` and let it infer. The erasure is
pinned as a canary in `tests/api_reject.luau`, and the type is documented in `src/netweave.luau`
rather than removed, because a game that has already written the annotation would otherwise lose
its type outright.

**Cast the namespace where you pass it.** A module that takes the namespace as a parameter —
`function wire(ns: nw.Views<typeof(combat.channels)>)` — has to be called
`wire(combat :: nw.Views<typeof(combat.channels)>)` rather than `wire(combat)`. Passed bare, on a
namespace of about nine channels, the payload of a handler written *earlier in the file* becomes
`unknown`: a handler that was typed stops being typed because of a call written later
(`spike/declare/passed.luau`, Q6; `PLAN-M5` phase 1). It is not the brand and not the
self-reference in the parameter's type — typing the parameter by the channel table's own local
changes nothing, and a five-channel namespace does not reproduce it — so there is nothing in
`View` to fix; it is an inference-order effect with a size threshold. The cast is one token and it
holds, which is why the tutorial writes it.

### One bad channel is not one bad channel, and where to look

A channel whose declaration the type layer refuses — no `rate`, a `data` that is not a schema, an
`any` request type composed through `nw.all` — reports at its own line, which is right, and then
reports again at the `nw.namespace(...)` line, which is not: the second diagnostic says the
namespace's views do not have the keys of the channels that were **fine**, so a reader is sent
looking for a fault in code that has none. Measured at thirteen diagnostics for one bad channel
beside two good ones, two or three of them belonging to the good ones.

`PLAN-M5` D-8 planned to have the view mappers hand a bad channel `unknown` on its own key and carry
on. **They cannot, measured twice.** `ServerView` is one type function over the whole declaration
table, and when one channel's `CommandPayload<…>` is left unreduced — which is what an `error()`
inside it produces — the whole application is stuck and the body never runs, so there is nothing for
it to give `unknown` to. The lever is upstream: the argument must not carry an unreduced application,
which would mean the payload type functions returning `unknown` instead of erroring, and that trades
away the analysis-time half of G2 and G3 for a tidier console.

So the guidance is how to read it: **the channel named inside the `ServerView<…>` type is the one to
fix.** Its own diagnostic is above, at its own line, and it says what to write. ~~The `any`-in-`nw.all`
case was the one a game hit by accident, and it is gone — `PLAN-M5` phase 3 item 43 made an agnostic
policy compose without `any`.~~ **It was not gone** (M6 audit, `M6-38`): phase 3 made a check written
`(ctx, request: unknown)` compose, and a check written `function()` or `function(ctx)` is still
`Policy<any>` to Luau, which is the spelling a game reaches for. It is gone as of that audit's fix,
by the other route — `nw.all` no longer unifies its members into one `T` (§5) — and `tests/api_ok.luau`
composes both spellings onto a command and a query. The same audit closed the second way a correct
declaration reached this section: an audience chosen between two real ones (`if hard then
nw.audience.everyone else nw.audience.owner`) raised `type.readproperty: expected self to be a table`
inside the type function, and is a declaration now, typed as a subset.

### The condition attached

`type function` requires **`LuauSolverV2`**. The stock solver rejects the syntax outright.

It does compile and run under stock Luau — verified with `luau.compile` — so it is purely an
analysis-time construct. The library loads either way; what varies is whether anything is
checked:

| | New solver on | New solver off |
|---|---|---|
| Loads and runs | yes | yes |
| Payload types inferred | yes | no |
| Direction violations caught | at analysis | not at all |
| A broken declaration is reported in the game's own file | yes, on the line | **no** — measured, §0: none of a consumer's four broken guarantees, and 129 errors in `src/` |
| Editor errors inside netweave source | no | yes |

**Decision: netweave requires `LuauSolverV2`.** Half of the guarantees in §2 are type errors or
they are nothing, and shipping a second untyped declaration path would mean maintaining a version
of this library that cannot keep its own promises. The last row above is the reason not to
pretend otherwise: on the stock solver a user sees errors in code they did not write, and telling
them to ignore those is worse than telling them to turn the solver on.

**How to turn it on, as of the general release**: Workspace Properties → Scripting, per project. A
`--!strict` codebase is *not* moved automatically and has to opt in — see §0, which has the quote and
the date. The old engine stays available through 2026, so this is a migration step rather than a
standing condition; `analyze.luau` passes `--flag:LuauSolverV2=true` explicitly either way, because a
check that depends on a tool's default is a check that changes when the tool does.

## 8. Context

`ctx` reaches every policy and every handler, so it must not be allocated per packet — that
would break the zero-hot-path-allocation criterion on day one (`RESEARCH §3.6-A4`, `§3.6-B4`).

### What a handler sees

A `:listen` handler's `ctx` is `nw.Ctx`, the same type a policy takes:

```lua
combat.server.equip:listen(function(ctx, chosen)
    Inventory.equip(ctx.player, chosen.slot)   -- ctx.player is a Player
    local pivot = ctx.character and ctx.character:GetPivot()
end)
```

So `ctx.player.UserId` type-checks, `ctx.character` narrows from `Model?`, and `ctx.playr` is a
typo the analyser catches.

~~The whole context was `unknown`.~~ **Until M3 phase 7**, which is worse than it sounds: a handler
could neither read through it nor annotate it, because `Ctx` is not a supertype of `unknown` and
`function(ctx: nw.Ctx, shot)` was rejected outright. Nothing caught it, because every handler in the
suite was written `function(_ctx, ...)` and none of them wanted the context. Writing the worked
example is what found it — `ctx.player` is the first thing a real handler reaches for.

~~`player`, `character` and `humanoid` stay `unknown`, because a `type function` body has only the
`types` library and no way to reach `Player`, `Model` or `Humanoid`, so they take a cast wherever
`unknown` is not accepted.~~ **Corrected in `PLAN-M5` phase 1: a type function cannot *name* a
Roblox class, but it can be *handed* one.** A type function's arguments are types, so `Views<D>`
instantiates the two view mappers with `Context.Ctx` and the shape arrives with its real classes.
That route was already in the codebase, unnoticed: `nw.policy`'s own signature is how
`{ player: Player, character: Model? }` reaches `Channel`'s type functions. The casts the worked
example carried are gone.

**One `ctx` per player, fields refreshed in place, valid only for the synchronous duration of
the handler.** Retaining it is a defect:

```lua
combat.fireWeapon:listen(function(ctx, shot)
    task.defer(function()
        print(ctx.player)   -- caught in Studio; ctx has been recycled
    end)
end)
```

A generation counter bumped when the handler returns makes expired access an error in Studio.
The guard compiles out in production, so the cost is zero where it matters.

**And since `PLAN-M5` phase 7, the worst case is reported in production too.** The case the guard
exists for is a handler or a policy check that yields while another packet of the same player is
dispatched: the record is refreshed under it, and every read it makes after resuming is that later
request's. The same generation counter answers that with one integer compare around the call — read
before, compared after — and a moved value is reported at stage `handler` or `authorize` with a
constant reason that spells the fix: copy the fields you need before yielding, or declare a `query`,
whose handler runs on a thread and a context of its own. The report comes after the damage, and a
yield with no packet of that player in between is neither detected nor harmed; what changed is that
"nothing on the receive path is silent" (`CLAUDE.md` §9) now holds for this path as well.
`nw.keep(ctx)` was considered and not added: nothing in the suite or the trade example keeps more
than `ctx.player` past a yield, and that is one line.

### What one shared record costs, and what was added to pay for it

The record is reused per player because a fresh one per packet is an allocation on the hot path, and
that single decision is behind three separate things a game used to have to know. `PLAN-M5` D-5's rule
was to fold what a game cannot decide and report what it can only get wrong, and this is the ledger:

| The cost | What pays it |
|---|---|
| A policy factory runs at load, **on both sides**, so a server-only `require` inside one breaks the client | A policy factory may return a second function: the **server stage**, run once at `Namespace.seal()`, before any packet decodes and never on the client (§5). The seam a game wrote by hand is the library's |
| `ctx` is refreshed under anything that yields | The generation compare above, reported at `handler` or `authorize` with the fix in the reason |
| A `ctx` kept past its handler reads somebody else's request | Studio's guard raises on the read; production reports the case that matters. No `nw.keep`, because copying the one field you need is shorter than the call would be |

The middle row is the one to read twice: it is the only place in netweave where a **report** was
chosen over a **refusal**. A yield inside a handler is legal Luau on a path netweave cannot make
atomic, so refusing it would mean refusing handlers that work; the report comes after the damage, and
says so.

## 9. Rejections

Nothing is thrown. Every rejection is a value delivered to an observer, which is also what
makes rejection rates measurable rather than invisible — the gap `RESEARCH §3-G6` identifies,
and the failure Warp demonstrates by silently blackholing players (`§3.7-K`).

```lua
nw.observe(function(rejection)
    -- channel, player, stage, reason, bytes
    -- stage: "parse" | "budget" | "authorize" | "handler"
    --      | "queue" | "send" | "protocol" | "query"
    --      | "direction" | "replicate"
end)
```

`query` is the caller's side of a request that produced no answer — a timeout, or a refusal the
server sent back as a code. It is not a duplicate of the stage that made the refusal: that one
fired on the server with the real reason, and this one fires on the end that was waiting, which is
the end that has to decide what to do next.

**Corrected (issue #6).** "That one fired on the server" was false for one code until then: a query
with no handler was declined with `UNHANDLED` and the server reported nothing, so the only record of
a mistake in the server's own code was on each client that asked. It is reported on the server now,
at stage `queue` — the stage that already meant "the game attached no listener"; a query keeps no
backlog, so its first request is the overflow. Not a stage of its own, which would have been an
eleventh name and a new default for a condition the vocabulary already had; and not `handler`, which
means the game's code ran and raised, and whose `"error"` default buys a traceback of netweave's own
receive path. `queue` defaults to `"warn"`, and the reason is one constant string, so a client
asking as fast as `rate` allows costs three console lines and no string built per request
(`tests/hostile_runtime.luau` counts 2,000 refusals to one reason).

~~`query` is the caller's side~~ **and not only that.** The server reports at `query` too, with the
player set, for the two refusals its call accounting makes itself: a call id repeated while its
first use is still in flight, and a player already holding `callsInFlight` calls. It did so before
this issue; this section and the tutorial described the caller's side alone. Both reasons are
constant strings for the same reason the one above is — they carried the call id and the held count
until the same fix, and the same suite counted fifty reasons for fifty repeated ids.

### 9.1 Observed by default

~~`nw.observe` is the only way to find out.~~ **Corrected.** M2 shipped six rejection stages and
returned early from `emit` when nothing was observing, so a game that attached no observer got
silent drops at all six — the failure `§3.7-K` faults Warp for, rebuilt with extra steps. netweave
now writes to the console by default and goes quiet on its own: one channel and stage prints three
times and then says it is suppressed. Observers are unaffected and always receive everything.

**"By default" is per stage, and two sentences of this document overstated it.** Each stage prints at
its rule's severity (§10), and `authorize` defaults to `"off"`: a policy's refusal is counted and
reaches every observer, and prints nothing until a game sets `rules = { authorize = "warn" }`. Every
other stage prints unasked. And ~~attaching an observer replaces the default console output~~ (§2.1
and the worked example said so) — it does not: `emit` calls the observers and then writes the console
line, so a game gets both, and the rule's severity is the only thing that silences the console.
`tests/observer_runtime.luau` asserts both halves.

Because the console goes quiet, `nw.diagnostics()` is what is left: every refusal since the
counters were last reset, by channel and then by stage, with a count and the bytes those packets
carried. It is frozen at every level and built on read rather than kept assembled, so counting a
refusal stays two increments and a diagnostic screen cannot become a way to reset them. A rule set
to `"off"` still counts — severity is about output, and a setting that could make refusals vanish
from a diagnostic screen would be the one thing §10 says a severity must never do.

### 9.2 An observer must not yield

A refusal is reported from where it is found, and most are found while a batch is still being read.
The decoder's cursor is one per VM, so whatever waits there holds the read open while the next
player's batch arrives. Until `PLAN-M6` an observer could: it was called on the thread that
reported, and one that yielded — a datastore write, an HTTP post, a `task.wait` — parked the remote
callback half-way through its batch. The next batch took the cursor, and the first, resumed, went on
reading at its own offsets in the other batch's bytes and dispatched what it found under its own
sender. One player's packets ran as another's, through the other's policy, and the first player's own
were lost without a report (M6 audit TRANSPORT-1 and CODEC-1, the most severe finding of that audit).
`tests/transport_runtime.luau` has the two-player form: only alice may `grant`, and before the fix
bob's two grants were refused as his and then ran as hers.

So an observer is never called on the thread that reports (D-16 of that plan). It runs on a thread
netweave keeps for the purpose, and the report returns the moment the observer yields. Three things
then happen, and all three are the contract:

- **The observer is detached. It is not called again.** The alternative is one parked thread per
  refusal, at a rate a peer chooses.
- **The yield is reported, once per observer, as a rejection of its own**: channel `"?"`, no player,
  stage `handler`, zero bytes, and a reason that is one constant string and names the fix. It
  reaches the observers that are left and the console like any other. At `handler`'s default
  severity the console line carries the stack of the *parked* observer, which is the one place the
  callback and the line it waited on are named.
- **What it was waiting for is not interrupted.** Its thread finishes when whatever it yielded on
  resumes it, and then ends. By then the record it was handed describes a later rejection (the
  caution on `Rejection`), which is the other reason to copy first.

The fix is in the reason, and it is the shape an observer that saves should have had anyway:

```lua
nw.observe(function(rejection)
	-- Copy what the work needs, then let it wait on a thread of its own.
	task.spawn(save, rejection.channel, rejection.stage, rejection.reason)
end)
```

**What it costs is nothing until something yields.** The thread is made once and reused — a resume
and a yield pass their values on the stack — so the rejection path still allocates nothing under a
flood, which is when it matters; `tests/observer_runtime.luau` counts the threads ten thousand
reports ran on, and it is one. A yield costs one more thread, once, since that observer is never
called again. Two alternatives were weighed and lost: holding reports until the read ends, which is a
record per refusal at a rate a peer chooses, and a `task.spawn` per report, which is the same cost
and hands the order of reports to the scheduler.

Two smaller things follow from the thread:

- `debug.traceback()` called inside an observer shows the observer and not the code that was
  refused. The rejection's own fields are what say where it came from.
- An observer that **raises** is caught, as it always was, and stays attached: a raise hurts only the
  observer. ~~What it raised went nowhere.~~ Its first raise is reported the way a yield is —
  channel `"?"`, stage `handler`, zero bytes, a constant front naming the fix and then the error —
  and later raises by the same function are not, because they are the same bug at a rate a peer
  chooses (M6 audit DOC-12, M6-41).
- An observer that itself does something netweave refuses — a send over a limit, from inside the
  callback — reports from inside a report. That inner report reaches every observer, and then the
  outer one carries on with its own record. It did not until the same fix: there is one record, the
  inner report refilled it, and every observer behind the first was handed the inner rejection twice
  and the outer one never (M4 report finding 13; M6 audit TRANSPORT-9, API-11).

Nothing else between a batch's first byte and its last is the game's code. Policies, handlers and a
query's resumed caller run in the dispatch phase, after the read is over; a policy's server stage
runs before the first batch is read; the codecs, the budget, the protocol agreement and the baseline
store call nothing a game supplied. That was established from the source for this fix, and the
comment above `Pending` in `src/transport/Inbound.luau` is where it is kept.

## 10. Settings

`nw.configure` takes rules in the shape ESLint made familiar, and one thing about it is not like
ESLint at all.

```lua
nw.configure({
    rules = {
        parse = "warn",       -- default
        budget = "warn",      -- default
        authorize = "off",    -- default: expected to fire in normal play
        handler = "error",    -- default: the game's own bug, so with a traceback
        queue = "warn",
        send = "warn",
        protocol = "error",
        query = "warn",       -- a call that came back without an answer
        rateUnbounded = "warn",
    },
    limits = {
        queueCapacity = 256,
        pendingPerBatch = 256,
        unreliableBytes = 908,
        repeatsPerDiagnostic = 3,
        callsInFlight = 16,   -- unanswered queries one player may hold
    },
    contextGuard = nil,       -- nil means Studio-only, as before
})
```

:::note
Every field is optional and a call that sets one leaves the rest alone. That was not true until M3
phase 4: `nw.configure` was typed `<S>(settings: S & Settings)`, which Luau rejects for every
argument, and no test called it with settings that should work — so the example above did not
compile and the rejection file's count was counting the bug. `tests/config_ok.luau` is the missing
half, and the name and value checks now both live in the `CheckedSettings` type function, one
message per mistake.
:::

**A severity governs output and never enforcement.** A packet refused at `budget` is refused
whatever `budget` is set to. There is no setting anywhere in netweave that makes a refused packet
arrive, a missing policy optional, or an unauthorised sender authorised.

That asymmetry is the whole design. A linter's `off` is safe because a linter only ever reports;
if `off` here had meant "stop refusing", then the single most copy-pasted artifact in any
ecosystem — a config block off a forum post — would be a way to delete G1 through G6 from a game
whose author never read what they pasted. Severities live in `rules`, limits live in `limits`, and
nothing can cross.

| Severity | On a wire rule | On a declaration rule |
|---|---|---|
| `"off"` | silent | the check does not run |
| `"warn"` | ~~once per channel and stage~~ up to `repeatsPerDiagnostic` times per channel and stage — three by default — and then suppressed | reported once, and execution continues |
| `"error"` | ~~**every** occurrence, with a stack~~ the same, **with a traceback** | raised |

**Corrected**, to what `src/api/Config.luau` has said since M3 phase 9. `"warn"` is not once: the
sink prints `repeatsPerDiagnostic` times and says on the last that it is stopping. `"error"` was
every occurrence until that phase, and stopped being so because a wire rule fires at a rate the
*peer* chooses and an `"error"` costs a stack walk — "every time" was a knob a hostile client could
turn. What `"error"` buys now is the traceback; `nw.observe` receives every rejection and
`nw.diagnostics()` counts every one at any severity.

`"error"` on a wire rule does not raise and **cannot be made to** — that is G4, and
`Config.raises` answers `false` for every wire rule at every severity rather than leaving it to a
convention someone has to remember. Only `rateUnbounded` raises, because it fires on the game's own
declaration, where `CLAUDE.md` §4 says raising is correct.

**`"off"` is discouraged and the caution says why.** Reach for it when a stage fires in normal play
by design and its log is drowning something else out. Reaching for it because a warning is annoying
removes the only notice a game gets that it is dropping traffic.

**`rateUnbounded` is the only lint here**, in the ESLint sense of the word: a declaration that is
legal and probably a mistake. A `rate` above 10,000 packets per second is past anything a client can
reach, so the channel is effectively unlimited and G2 has been satisfied on paper only. ~~It looks at
`rate` only.~~ A `burst` above 10,000 is the same declaration spelled with the other field, and
the same rule reports it, at the same severity (M6-45).
`bench/src/shared/Modes/netweave.luau` declares `1e6` and turns the rule off immediately above the
declaration — a considered exception, written down, which is the shape the rule exists to produce.

Limits are not all read at the same moment. `queueCapacity` is read when a channel's queue is first
created, so a queue that already exists keeps the depth it was made with (a queue is dropped when
its listener attaches, so one built again later takes the limit as it is then); `unreliableBytes` and
`repeatsPerDiagnostic` are read at the point of use and take effect immediately. Configuring before
the first channel is declared makes all three behave alike, which is why that is the advice rather
than the rule. `unreliableBytes` can only be *lowered*: ~~908 is Roblox's ceiling~~ 908 is the ceiling
netweave enforces. Roblox's own page for `UnreliableRemoteEvent` says 1000 bytes; 908 is the figure
measured on the devforum and recorded in `RESEARCH-AND-PLAN.md` §2, and `§3.7-F` records only that
no surveyed library checks any limit. The conservative number is kept; the attribution was wrong
(M4-1). **And it cannot be measured in Studio**: `tests/roblox_runtime.luau` fires raw unreliable
payloads of 900 to 65,536 bytes to a real client in Play mode and every one arrives, with or without an
instance in the sidecar — the loopback enforces no limit at all, so the figure is a property of the
production network that this repository can only cite. What the suite does assert is netweave's half:
908 is deliverable, and 1,206 is refused at the send with a report rather than dropped on the wire
(PLAN-M4-BUG phase 6).

**`unreliableBytes` limits the packet, not the payload.** ~~The largest unreliable payload that will
be sent~~ is what `Config` said until issue #2; what `Outbound` compares with the limit is the whole
buffer an unreliable send hands to the remote — a version byte, the channel id, the frame and then
the payload — and that is the right thing to compare, because the buffer is what the network
measures. So a payload is refused when it is still under the limit by less than its envelope: **2 to
7 bytes**. Two for a fixed-size schema on a channel id under 128; 3 for a variable-length payload up
to 127 bytes and 4 past that; one more for an id of 128 or over; one or two more when the schema
carries a varying number of Instances. At the default that makes 904 bytes the largest
variable-length payload that goes on a one-byte id, and the refusal for the next one says
`unreliable packet is 909 bytes on the wire, envelope included, over the 908 byte limit`.

`Rejection.bytes` and `Tally.bytes` — what `nw.observe` and `nw.diagnostics` report — are packet sizes for the same
reason and were called payload sizes for as long (issue #7). They start at the channel id, so they
leave out the version byte the batch shares: the payload plus 1 to 6 bytes, more on a query. Three
refused one-byte payloads tally 6 bytes, not 3. `WIRE-FORMAT.md` §2, "What a packet adds to its
payload", is the table both paragraphs are read from, and `tests/transport_runtime.luau` asserts it
against the writer.

**Two layers check a settings table, and they catch different things.** `Settings` catches the
values — a severity that is not one of the three, a limit that is not a number, a `contextGuard`
that is not a boolean. It cannot catch a *name*, because width subtyping accepts extra properties
and `{ rules = { handlers = "warn" } }` satisfies a type with no `handlers`. So `nw.configure` also
carries `CheckedSettings`, a `type function` that reads `properties` and refuses an unknown rule,
limit or section at the call site with the same message the runtime would have given — the answer
§4 already uses for channel specs. A misspelled rule is the case that matters: it reads as
"configured" while the default silently stays in force.

`nw.config.snapshot()` returns what is in force, frozen at every level, so a diagnostic screen
cannot become a way to reconfigure the library by accident. `nw.config.describe()` lists every rule
with its default, whether it is a wire rule, and one line on what it reports.

Those two are all `nw.config` is: a frozen table of them. ~~`nw.config` is the `Config` module.~~ It
was, unfrozen, so the public typed table also carried `reset` and the functions the library reads
its rules through — `nw.config.severityOf = function() return "off" end` silenced every rule with
no cast — and `nw.internal`, the test suite's seam, was typed in full and needed none either (M4
report finding 9; M6 audit API-8, M6-47). Since `PLAN-M6` phase 2 `nw.config` is `snapshot` and
`describe`, `nw.internal` is typed `unknown` so reaching it takes a cast, and the modules behind it
are frozen.

## 11. Open

1. ~~**Type-inference spike.**~~ **Answered** in `spike/inference/`. `type function` gives both
   per-field payload inference and directional views, under `LuauSolverV2`. See §7.
2. ~~**Does netweave require the new solver, or merely reward it?**~~ **Decided: required.** See §7.
3. ~~**Wire format.**~~ **Frozen** in `docs/WIRE-FORMAT.md` by M1 phase 2: varint ids from sorted
   qualified names, per-channel framing modes, and an FNV-1a protocol hash both peers compare.
4. **`audience` evaluation cost.** `nearby(120)` runs per publish; whether that is per-subject
   or cached per tick is a transport decision, not an API one, but it constrains the API's
   promises.
5. **The `signal` escape route.** `authorize` is mandatory on `command` and forbidden on
   `signal`, so an author who does not want to write a policy can simply declare a
   state-changing channel a `signal` — and nothing reports it. `Untrusted<T>` closes this for
   annotated code (§6), which is opt-in, so the hole is real for code that is not annotated.
   The intended answer is disclosure rather than enforcement: an `nw.audit()` that prints a
   namespace's security profile (`commands 3, intents 1, signals 9`) turns a silent failure
   into a visible smell. Deferred past M1.
7. **Observability is opt-in, and silence is the default.** `nw.observe` reports six stages of
   refusal, and a game that never attaches one sees none of them: a packet over its rate budget,
   refused by a policy, thrown out of a handler, dropped from a full queue or too large to send all
   vanish quietly. **This is the failure `RESEARCH §3.7-K` criticises Warp for** — a player silently
   blackholed with nothing anywhere saying so — reproduced by building the signal and then not
   raising it. The intended answer is a default observer that warns in Studio and goes quiet the
   moment the game attaches its own, so a rule broken for the first time is heard rather than
   memorised in advance. Deferred to M3, which owns what happens to a player who keeps overrunning.

6. **No prototyping escape hatch.** There is deliberately no "skip authorization" helper. If
   one is ever added it takes the Rust `unsafe` shape — an ugly, greppable name that also
   reports through `nw.observe` — because a pleasant name would make it the default, the same
   way `nw.untrust` would have (§6).
