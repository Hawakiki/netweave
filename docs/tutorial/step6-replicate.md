# Step 6 — Replicate a store

**What you have at the end:** a server-side table whose changes reach every client as the smallest
difference, without the game calling netweave.

## Declare it

```lua
--!strict
-- ReplicatedStorage/Vault.luau

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local nw = require(ReplicatedStorage.netweave.netweave)
local t = require(ReplicatedStorage.netweave.types)

local world: { [number]: { hp: number, gold: number } } = {}

local vault = nw.namespace("vault", {
	inventory = nw.replicate({
		subject = t.u16,
		data = t.struct({ hp = t.u8, gold = t.u16 }),
		audience = nw.audience.everyone,
		store = nw.store.of(world),
	}),
})

return { vault = vault, world = world }
```

Four fields, all required. `subject` is the type of the key, because a replicated channel keeps one
value per subject on the client and the subject goes on the wire. It has to be a kind that *can* be a
key on the client: a number, a string, a boolean, an enum, a literal or an Instance. A struct, an
array, a map, a set, a union or a buffer decodes to a new table or buffer on every packet, a
`t.vector3`, `t.cframe` or `t.color3` to a new datatype, and a `t.optional` to nil, so the client
would never find the value it stored the packet before — `nw.replicate` refuses each of them, in
the analyzer and when the declaration loads. Name the subject with an id or a name and put the rest
in `data`. `data` is the value's schema.
`audience` says who should see each subject. `store` is where the truth lives, and it is the only way
in: the server view of a `replicate` channel has no `publish`, and the absence is the guarantee that
nothing can skip the baseline and leave a client wrong in a way nothing could detect.

`nw.store.of(table)` wraps a plain table whose keys are subjects and whose values match `data`. If
your state already lives in Charm, `nw.store.charm(getter)` takes the atom's getter; for
ReplicaService, `nw.store.replica(replicas)`. netweave never requires either library. It asks a store
for two things, the subjects and the value of one of them, and adapts the store rather than the
store's own replication layer (`docs/DESIGN-API.md` §3, "Replication is a seventh class").

## The server writes its own state

```lua
local shared = require(ReplicatedStorage.Vault)

shared.world[1] = { hp = 10, gold = 500 }

task.wait(2)
shared.world[1].gold = 480
```

That is the whole server side. Once a frame, after the handlers have run and before the flush,
netweave reads the store and sends each client the difference between what it should see and what
it has. The first frame after subject 1 appears, every client in the audience gets the whole value.
The frame where `gold` moves, each of them gets the one field: on a twelve-field struct that is three
bytes against twelve for a resend, and a frame where nothing moved costs nothing at all.

## The client listens

```lua
local shared = require(ReplicatedStorage.Vault)
local held: { [number]: { hp: number, gold: number }? } = {}

shared.vault.client.inventory:listen(function(subject, value)
	held[subject] = value
end)
```

The listener takes the subject first, then the whole value — never a patch. A client that had to
know whether it was sent a snapshot or a change is a client the library has failed. `nil` is the
subject going away: it left this client's audience, or it ceased to exist, and one packet shape says
both. The type says so too: `value` is `{ hp: number, gold: number }?`, so storing it as above needs
nothing more, and reading a field of it needs the check first.

```lua
shared.vault.client.inventory:listen(function(subject, value)
	if value == nil then
		held[subject] = nil
		return
	end

	print(subject, value.gold) -- without the check: "Value of type '{ gold: number, hp: number }?' could be nil"
end)
```

(One or the other: a channel has one handler.)

The value is the client's baseline, and it is frozen. A change is folded into what the client already
had, sharing every subtree the change did not touch, which is why one field of twelve costs three
bytes. Writing into it would rewrite the base the next change is applied to, so `value.hp -= 1` for
a prediction raises rather than leaving that field wrong for ever. Copy as deep as you write.

## Joining, leaving, and asking again

A client that joins mid-session has no baseline, and no baseline is the same condition as any other
gap: the server sends everything for that channel. A client entering a `nearby` or `select` audience
is the same case. ~~A client that receives a change it cannot read gives up the channel and asks for
all of it again;~~ A client that receives a change it cannot read gives up that one subject: it keeps
every other subject on the channel, its listener keeps the value it last had for that one, and it
asks for the channel again once a gap has passed — one `resyncTicks` window, doubling to 64 of them
for as long as the subject stays unreadable. Only a batch damaged past telling which subject was
lost still costs the whole channel, at once. Either way the server honours one such resync per
`resyncTicks` window per client per channel
and reports the rest, so a peer asking every frame cannot make the server re-encode its state every
frame. A disconnecting player leaves no baseline behind.

One change a client cannot use does not cost the channel: a value that names an Instance this client
cannot see — in `ServerStorage`, or streamed out. The client keeps that subject back and its listener
is simply not called for it: it keeps the value it last had, or has none, while every other subject
carries on. The listener is handed the whole value as soon as a change leaves it naming only
Instances that arrived. If the Instance itself arrives later, the client finds out by asking for the
channel again, at a gap that doubles from one `resyncTicks` window to 64 of them, so a listener can
be called again with values it already has. Each change kept back is reported at `parse` as a
`missing instance` ([Step 5](step5-refusals.md)). If a subject must reach players who cannot see
what it names, replicate an id instead of the Instance.

A `subject` that is itself an Instance the client cannot see is stepped over in the same spirit:
there is nothing to keep its change under, so nothing is kept, the other subjects carry on, and the
listener is handed the whole value once the Instance has arrived and the next ask finds it. Until
then it hears nothing for that subject — ~~and if the subject is removed while its Instance is out of
sight, it never hears that either, which is the best reason to key a channel by an id.~~ and when a
change to a subject goes unread like that, every subject whose Instance has left the client's
DataModel is taken off the client: its listener is handed nil for it. That is how a subject behind a
`Destroy` is removed, because its removal names an Instance that no longer exists on the client. It
is also what streaming does to such a channel: a part that streams out and changes while it is out
is nil to the listener until it streams back in and the next ask brings it whole — nil, then the
value. A part that streams out and does not change keeps its value. Keying the channel by an id
avoids both.

A number subject is a key on the client as its encoding carries it. Two store keys that are one `f32`
— `1` and `1 + 1e-9` under `subject = t.f32` — are one subject there, and nothing says so. Key by
numbers the subject type holds exactly: an integer type for an id.

Reliable delivery is what makes deltas safe, which is why `unreliable = true` on a `replicate`
channel does not type-check: a dropped delta would leave that client wrong until the next full
resync, silently. On `state` and `event` the same flag is legal, because a dropped packet there costs
one tick and the next packet corrects it.

## What it costs on the server

A baseline per client per subject, for as long as that client is connected, bounded by the
`baselinesPerClient` limit. Passing it is reported at stage `replicate`, once, and the client is
re-armed when it falls below the line. That is memory proportional to players times state size,
chosen by how many people join, which is exactly the kind of number a declaration has to carry.

Past the line it costs more than bandwidth. The server keeps no record that it told that client of a
subject past it, so every such subject is sent whole on every tick, and **a subject past the limit
that is removed, or whose audience that client leaves, is never taken off that client** — its
listener keeps the last value for the rest of the session. The default is 256 subjects per client
across all replicated channels, which an `everyone` audience reaches at the 257th. Raise the limit
or narrow the audience before that.

**Next:** [Step 7 — The other classes](step7-the-other-classes.md)
