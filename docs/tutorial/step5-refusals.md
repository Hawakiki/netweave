# Step 5 — Read the refusals

**What you have at the end:** every refused packet accounted for, ~~in the console by default~~ in a
counter you can put on a screen, in your own observer when you attach one, and in the console for
every stage but the one a game reaches in normal play.

## Nothing is thrown

The second send in Step 4 was refused by a policy. ~~Run it and the server console says:~~ **Run it
and the server console says nothing.** This page said otherwise until it was checked against the
code: the `authorize` rule defaults to `"off"`, because a policy saying no is expected to fire in
normal play (`docs/DESIGN-API.md` §10), and a severity of `"off"` prints nothing. The refusal still
happened and was still counted — `nw.diagnostics()` below has it, and so does an observer. To see it
in the console, turn the rule up:

```lua
nw.configure({ rules = { authorize = "warn" } })
```

and the same send prints:

```
[netweave] combat.equip refused at authorize from Player1: slot 7 is past the 3 this player owns
```

That line is the default sink. Every refusal, whether or not anything is listening, is a value
with a channel, a player, a stage and a reason, ~~and by default it is written to the console~~ and
it is written to the console at its stage's severity: `authorize` is the one stage that is `"off"`
by default, and every other stage prints without being asked. The console goes quiet on its own: one channel and stage prints three times, then says further reports
are suppressed. That is what makes it safe to report everything — under a flood the rejection path is
the hot path, and a library that printed a line per refused packet would be the outage
(`docs/DESIGN-API.md` §9).

## The stages

Each report names the stage that refused. Reading them tells you where in the pipeline a packet
stopped, and most of them can only be reached by a peer that is broken or hostile:

- `parse` — the bytes did not decode against the channel's schema: a value out of range, a length
  that runs past the batch, an instance of the wrong class in the sidecar. One of these an honest
  peer does reach: `missing instance` is an Instance the sender named and this peer cannot see — in
  `ServerStorage`, or streamed out — and it costs that one packet. On a `replicate` channel the
  subject it was about is kept back until its value names only Instances that arrived (Step 6).
- `budget` — over the declared `rate`, or a payload claiming more bytes than the schema can produce,
  or a batch holding more packets than the server admits per batch.
- `direction` — a packet on a channel this peer is the sender of. A client wrote a server-only id.
- `protocol` — the peer is on a different set of declarations; every packet between them would
  decode as the wrong channel, so the whole peer is refused.
- `authorize` — a policy said `nw.deny`.
- `handler` — the game's own handler raised. The packet cost nothing else. Also, with channel `?`
  and no player: an observer of yours yielded, or raised for the first time (below).
- `queue` — nothing is listening on that channel yet and the backlog is full. A query keeps no
  backlog, so a request that arrives with no `:handle` attached is reported here at once, on the
  server, and declined.
- `send` — this side could not send: an unreliable packet over 908 bytes (the payload plus a few
  bytes of envelope, Step 7), an audience that returned something that is not a player.
- `query` — the caller's side of a request that produced no answer. On a server, with the player
  set: a call id sent again while its first use is still in flight, or a player already holding
  `callsInFlight` calls.
- `replicate` — a resync asked for inside the window, or on an id that is not replicated.

## Attach your own

```lua
nw.observe(function(rejection)
	-- rejection.channel, rejection.player, rejection.stage, rejection.reason, rejection.bytes
	if rejection.stage == "authorize" then
		warn(`{rejection.player} was refused {rejection.channel}: {rejection.reason}`)
	end
end)
```

~~Attaching an observer replaces the console output~~ **Attaching an observer does not replace the
console output**: the observer is called and then the console line is written as before, so with
`authorize = "warn"` the snippet above prints its own line and the `[netweave] …` one. What silences
the console is the rule's severity, in the last section of this page. An observer does not make the
refusals stop, and nothing is suppressed for it — it receives every report, including the ones the
console has gone quiet on and the ones at a stage set to `"off"`. `nw.observe` returns a function that detaches it.

**An observer must not yield.** No `task.wait`, no datastore call, no HTTP request inside the
callback. A refusal is reported while a batch is still being read, and a callback that waited there
used to hold the read open while the next player's batch arrived — which let one player's packets be
read as another's. So the callback runs on a thread of netweave's own, and one that yields is
**detached and not called again**; the yield is reported once, at stage `handler` on channel `?`,
with a console line carrying the stack of the callback that waited. Copy what you need and let the
slow work wait somewhere else. An observer that *raises* stays attached, and its first raise is
reported the same way, with its error in the reason; later raises by the same callback are not:

```lua
nw.observe(function(rejection)
	task.spawn(saveRefusal, rejection.channel, rejection.stage, rejection.reason)
end)
```

Copy, because `rejection` is one record refilled for every report: a field read after a wait belongs
to whichever refusal came last.

`rejection.bytes` is the size of the refused packet as it crossed the wire, which is its payload plus
the channel id and frame in front of it: a refused one-byte payload reports 2. The same goes for the
`bytes` beside each `count` in `nw.diagnostics()` below, which adds them up.

## Count them

Because the console goes quiet, `nw.diagnostics()` is what is left when you want a number:

```lua
local seen = nw.diagnostics()
print(seen.total)                                    -- every refusal since the counters were reset
print(seen.channels["combat.equip"].authorize.count) -- by channel, then by stage
```

It is frozen on read and built on read, so counting a refusal stays two increments and a diagnostic
screen cannot become a way to reset the counters by accident. This is the question the survey in
`docs/RESEARCH-AND-PLAN.md` found no library could answer: is this channel refusing more than it was
an hour ago, which is the difference between a bug and an attack.

## Severity is about output, never enforcement

```lua
nw.configure({
	rules = { authorize = "warn", budget = "off" },
	limits = { queueCapacity = 512 },
})
```

Each rule takes `"error"`, `"warn"` or `"off"`, and the setting changes what the console prints and
nothing else: a rule set to `"off"` still refuses the packet and still counts it. `error` adds a stack
trace to the first reports, which is right for `direction` and `protocol` in a game and wrong for a
test that provokes them on purpose. A misspelled rule or limit is refused at the call site, at
analysis, because a setting that reads as "configured" while the default silently stays in force is
the one thing a settings table must not allow (`docs/DESIGN-API.md` §10).

There are eleven rules. Ten are the stages above, one per stage, and the eleventh is
`rateUnbounded`: a channel declared with a `rate` above what any client could reach — `rate =
100000` — is a channel whose budget cannot bind, and the console says so once at declaration, at
`warn` by default, because guarantee G2 has then been satisfied on paper only. Turn it off for a
channel where that is deliberate, and say why in the declaration.

The third section of the table is `contextGuard`. In Studio every `ctx` is wrapped in the guard Step
3 describes, at two allocations per packet; `nw.configure({ contextGuard = false })` turns that off,
which is what the benchmark does so that a debug facility no competitor has is not charged to
netweave's numbers. Production never pays for it either way.

Two calls read the configuration back. `nw.config.snapshot()` returns what is in force — `rules`,
`limits` and `contextGuard` — frozen at every level, so a diagnostics screen cannot become a way to
reconfigure the library by accident; `nw.configure` returns the same snapshot. `nw.config.describe()`
lists every rule with its current setting, its default and one line on what it reports, which is
the list to print when someone asks what they can configure.

**Next:** [Step 6 — Replicate a store](step6-replicate.md)
