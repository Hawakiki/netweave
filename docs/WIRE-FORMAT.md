# netweave wire format v1

Frozen by PLAN-M1 phase 2. Changing anything here after M1 ships is a breaking change, so the
reasoning is recorded alongside each decision.

~~The query correlation in §2 is the one addition since the freeze~~, and it was a gap being filled
rather than a change: `nw.query` had no implementation until M3 phase 4, so no query packet had
ever crossed the wire and there was nothing yet to break. Since then: the `RESYNC` control kind
(§2), the tagged-union layout (§5), and the M4 phase 8 kinds in §5 — quantised numbers, 53-bit
integers, componented vectors, string constraints. Each is an addition a v1 reader that predates it
refuses or steps over rather than misreads.

Two later changes are not additions to the format at all. The writer frames a payload past 16,383
bytes, which the grammar in §2 always allowed and the reader always read (issue #4). And a map or a
set may declare a count range, which lays out exactly as an array's length does (§5, issue #3); a
declaration that does not use it writes the bytes it wrote before.

Everything is little-endian, matching Roblox's `buffer` accessors. There are no alignment
requirements.

---

## 1. Transport envelope

One `RemoteEvent` call carries one batch:

```
FireServer(batch: buffer, instances: { Instance })
```

Two remotes total per side — one reliable, one unreliable — as in every batching library
surveyed. The instance array is a sidecar because instances cannot live in a buffer
(`RESEARCH §3.6-B3`); a packet's instances appear in it in the order the packet wrote them.

```
batch := version:u8  packet*
```

The version byte is per batch, not per packet. At 200 packets per frame it costs 0.005 bytes per
packet, and it is what lets this document have a v2.

A batch is never empty: a writer sends one only when it holds a packet. So an empty buffer is
refused at `parse`, and so is a remote call whose first argument is not a buffer, which the receiver
reads as an empty batch. ~~Such a call was dropped without a report~~ Until the M6 audit fixes both
were dropped with nothing reported or counted (TRANSPORT-15, DOC-8).

## 2. Packet

```
packet := id:varint  [correlation if query]  frame  payload
```

`frame` depends on the channel's **framing mode**, which is a static property of its schema and
therefore known to both peers from the id alone. Nothing about the frame is negotiated at
runtime.

| Mode | When | `frame` |
|---|---|---|
| `static` | encoded size is known at definition time | *(empty)* |
| `counted` | size depends on data — arrays, strings, buffers, maps | `length:varint` |

~~**The writer frames at most 16,383 bytes**, while `t.string`, `t.buffer` and `t.array` document
65,535 and the reader accepts a five-byte varint. A `counted` frame reserves one byte for its length
and widens it to two; past that `Batch.patchVarint` raises at send time. So the type vocabulary
describes payloads the library cannot put on the wire, and it says so here rather than in a comment
calling it "a design problem, not a runtime one".~~

**The writer frames whatever the schema allows** (issue #4). The cap above was never the format's:
the grammar says `length:varint`, and the reader takes up to five bytes of one. It was the writer's
alone, and it made a channel the declaration accepted raise at the first large `send` — or, for a
`replicate` channel, report on the tick and never deliver the subject. A `counted` frame still
reserves one byte for its length and now widens it as far as the value needs: two bytes from 128,
three from 16,384, ordinary LEB128 like every other varint here. A packet under 16,384 bytes is byte
for byte what it was, and a reader that predates the change reads a longer one, so no version moves.
`instances:varint` below is written the same way. Measured in `tests/transport_runtime.luau` at
16,383, 16,384, 20,002 and 65,537 payload bytes — the last being the ceiling of a bare `t.array(t.u8)`.

What bounds a packet is therefore its schema's ceiling and, on the unreliable remote, Roblox's 908
bytes, which `Outbound` refuses at stage `send` rather than letting the engine drop it.

A third mode, `derived` — size computable from a fixed-position bitfield, as when the only
variability is optional presence — is described in §7. It is not part of v1.

Channels that can carry a variable number of instances also carry `instances:varint` in the
frame, for the same reason the length is there: a skipped packet must skip its instances too.

**Order within the frame: length, then instances.** Both are self-delimiting varints so either
order decodes, and this one is fixed by M2 rather than left to whoever writes the second
implementation.

~~A claimed instance count is bounded by what the sidecar actually holds, and a packet claiming more
stops the batch.~~ **Wrong, corrected for GitHub #5.** What the sidecar holds cannot be measured:
an Instance the receiver cannot see arrives as nil (§5, Instances), and `#` of a table with a nil in
it is any border. The reader measured it anyway, so one hidden Part made an honest packet look like
an overstated claim and stopped the batch, taking every packet behind it.

**A packet's instance count is checked against the packet itself.** Its entries are the `count`
after the sidecar cursor, and its payload may read those and no others. A payload that reads *more*
than its count, or decodes to its end having read *fewer*, stops the batch: either one moves every
packet behind it onto entries written for another, and those would decode successfully while
holding **another packet's Instance** — a wrong association rather than a failure, which neither
side would see. No writer produces either shape, and the old check caught neither an understated
count nor an overstated one that stayed inside the sidecar.

A nil *inside* the count is neither of those. It is one Instance that did not arrive, the packet it
belonged to is refused alone, and the batch carries on.

### Both framing modes resynchronise

~~A `static` packet cannot be skipped.~~ **Wrong, corrected in M2 phase 1.** A `static` channel's
size is fixed at definition time and the id names the channel, so once the id resolves the reader
already knows where the packet ends — no prefix is needed to step over it. The claim came from
`bench/src/shared/Modes/netweave.luau`'s stand-in, which stopped the batch there; that was a limit
of the stand-in, not of the format.

The one unrecoverable case **in the bytes** is an **unresolvable id**. Without a channel there is no
framing, so the end of the packet is unknowable and everything behind it is unreachable. It is
reported rather than hidden. The sidecar has one of its own — a payload that disagrees with its own
instance count, above — and it is reported the same way, with the bytes it cost.

### Why the length is there at all

Blink and Zap have no length field, so a failed decode cannot find the next packet boundary and
the rest of the batch is lost (`RESEARCH §3.8-R`). Guarantee G5 says one malformed packet must
not stop the others, and a length prefix is what makes that possible.

It is not free, and the cost is not hidden:

| Schema | Payload | netweave | Zap | Blink |
|---|---|---|---|---|
| `ArrayHeavy` (`static`) | 600 B | **601 B** | 601 B | 601 B |
| `FlagIdiomatic` (`counted`) | 6 B | **8 B** | 7 B | 10 B |

`static` schemas pay nothing — the framing guarantee is free for them. `counted` schemas pay one
byte, which on a 6-byte payload is 14%. That is the price of G5, stated plainly rather than
buried; §7 describes how to get it back for the common case.

### What a packet adds to its payload

Three numbers a game reads are sizes of the **packet**, not of the payload the schema wrote:
`limits.unreliableBytes`, `Rejection.bytes` and `Tally.bytes`. All three were documented as payload
sizes until issues #2 and #7 measured them. This is the difference, term by term, read off
`Batch.writePacket`, `writeFramed` and `patchVarint` and pinned by `tests/transport_runtime.luau`.

| Term | Bytes | When |
|---|---|---|
| `version` | 1 | once per batch, so on every unreliable send, which is a batch of one (§1) |
| `id` | 1 | the channel's id is 1-127 (§3) |
| | 2 | it is 128-16,383 |
| `length` | 0 | `static` framing: the payload's size is known from the schema |
| | 1 | `counted`, and the payload is 0-127 bytes |
| | 2 | `counted`, and the payload is 128-16,383 bytes |
| `instances` | 0 | the schema carries a fixed number of Instances, none included |
| | 1 | the number varies — an optional Instance, an array of them — and this packet carries 0-127 |
| | 2 | it varies, and this packet carries 128 or more |
| `call` | 1-2 | a query only: one byte for call ids 1-127 and two for 128-16,383. Ids count up and wrap at 16,383, so in a long session most calls are two |
| `status` | 1 | a query's reply only |

**`limits.unreliableBytes` is compared with the whole buffer of an unreliable send**: version, id,
frame and payload, because the buffer is what Roblox measures. Queries cannot be unreliable, so that
is the payload plus **2 to 7 bytes**: 2 for a fixed-size schema on a one-byte id, 3 for a
variable-length payload up to 127 bytes, 4 past that, and one or two more for each of a two-byte id
and a variable instance count. A 196-byte `t.array(t.u8)` payload is a 200-byte buffer, and 200 is
the number compared with the limit.

**`Rejection.bytes`, and `Tally.bytes` which sums it, start at the channel id**: the version byte
belongs to the batch and is not attributed to any one packet. That is the payload plus **1 to 6
bytes**, and on a query 2 to 8 for a request and 3 to 9 for a reply. Three refused `t.u8` packets,
one payload byte each, are 6 bytes in the tally. Where a refusal ends the batch (§6) the figure is
everything from that packet to the end of the batch; a `send` refusal reports the whole buffer,
version included, since nothing of it went out.

### Request and response

A `query` is `C→S→C` on **one** wire id. The request and the reply travel in opposite directions
over the same number, because the side reading the packet already knows which of the two it can be:
a server never receives a reply and a client never receives a request. Spending a byte to say which
would be spending it to repeat something both peers know from the id alone.

```
request := id:varint  call:varint  frame(args)     args
reply   := id:varint  call:varint  status:u8  [ frame(returns)  returns  if status == 0 ]
```

**The call id is framing, not payload.** It sits ahead of the length prefix, so a `counted`
channel's length still counts exactly the bytes the schema produced — which keeps the derived byte
ceiling (`DESIGN-API.md` §3) a statement about the schema rather than a number that has to be
adjusted by however many bytes this particular call id took to write.

It is a **varint**. Blink (`Generator/init.luau:723-745`) and Zap (`client.rs:1329`) both use a
`u8`, so 256 unanswered calls is a hard ceiling and the 257th is dropped with a raise
(`RESEARCH §3.7-G`). netweave wraps at 16,383 and skips ids that are still outstanding, so two live
calls can never collide and the only bound is the one the game declares.

| Status | Name | Meaning |
|---|---|---|
| 0 | `OK` | the answer follows |
| 1 | `REFUSED` | a policy said no, or the rate budget did |
| 2 | `FAILED` | the handler raised, or its answer did not encode |
| 3 | `UNHANDLED` | nothing is attached to answer this channel |
| 4 | `BUSY` | this player already holds every call slot the server will |

**A non-zero status ends the packet.** There is no frame and no payload behind it. The alternative
— a zero-length payload — is expressible on a `counted` schema and not on a `static` one, where a
refused reply would have had to carry the schema's full fixed size in bytes of nothing. Ending at
the status byte is uniform across both framings and stays resynchronisable, because by the time the
reader has the status it has already read everything that tells it where the packet ends.

**A status is a code and never the server's reason.** A refusal's reason names the policy, the
field and sometimes the player; it is written for the game that owns the server. Sending it back
would publish the authorization model to the machine that model exists to distrust, one denied
request at a time. The reason goes to the observer on the server; the client gets the code.

### A replicated change

A `replicate` channel is `S→C`, and its packet says *which* subject it is about — the only class
that has to, because the client keeps one value per subject and has to know which one arrived.
Everywhere else the audience decides who gets a value and nothing has to say what the value is.

```
change := id:varint  length:varint  [ instances:varint ]  subject  flags  [ fields that moved ]
```

**There is one packet shape, not three.** A client with no baseline is sent a change against
*nothing*, which writes every field and costs what a whole value would have — the change's flag bits
fit in the byte the schema's own flags were already using. And the patch's root carries **one bit**
saying whether the subject is still there: set, and the bits below say what moved; clear, and there
is no body at all, because the subject has left that client's audience or stopped existing.

So a join, a resync, an audience entry, a change and a removal are five things a game can do and one
thing on the wire. There is no discriminator byte, because there is nothing to discriminate.

**"Every field" includes an optional that is not there.** Until `PLAN-M6` the writer ran its differ
against nil, and an absent optional has not moved from nil — so a change against nothing left that
field's bit clear, which reads as *unchanged*. That is the whole value only for a receiver holding
nothing, and "nothing" is the sender's belief: a resync answered a window late lands on a client an
earlier answer refilled, and a client past `baselinesPerClient` is written whole every tick while
holding the last one. There the optional the server had cleared stayed on the client, with nothing
said. A change against nothing now sets every bit — an absent optional as *changed, and not there
now*, a nested struct's bit whether or not anything under it is present — so it is the whole value
whatever it is folded into. **No bit, byte or length was added**: it is byte for byte the packet a
patch clearing that optional and moving everything else has always been, the reader is the one v1
has, and the protocol hash does not move. What changed is which of two existing packets a writer
chooses for a subject it believes the receiver does not hold.

**The subject is inside the frame.** A length that did not cover it could be stepped over into the
middle of one, and stepping over a refused packet is the guarantee the length prefix is paid for.

**A change is always `counted`**, even where the patch layout is statically sized. The same channel
emits a removal — flags and nothing behind them — and a change carrying values, so where a refused
one ends cannot be known from the schema alone.

**A change is held to its frame like any other packet.** One that reads whole and leaves bytes inside
its length is refused, and costs its subject (below); one that reads whole having taken fewer
Instances than its frame counted abandons the batch, as for every class (§6). Until the M6 audit
fixes a change was checked for neither — only for reading *more* Instances than counted — so padding
was folded in with nothing said, and an overstated count handed the packet behind it the wrong
Instance (TRANSPORT-11, TRACK-2, CODEC-7, REPL-10). No writer produces either shape.

### Asking for it all again

A change is only meaningful against the value it was computed from, so a change that did not arrive
makes every change after it ~~unreadable~~ *to that subject* unreadable. Nothing recovers from that
by itself and nothing notices later: the values would simply be wrong.

**So a patch with no baseline under it is refused rather than merged.** A change's flag bits say
which fields it carries; every other field is "unchanged", which is only readable against a value
that has it. Merged into nothing, a patch produces a value with fields missing — one the channel's
own schema refuses, reaching a handler that was promised it could not. ~~A receiver that has no
baseline for a subject therefore accepts only a change that carries every field the schema requires,
which is exactly the change written against nothing above.~~ **A receiver that has no baseline for a
subject accepts a removal, and a change in which every "did it change" bit is set, and nothing
else** (`PLAN-M6` D-18). That is exactly the change written against nothing above, since that
change sets every such bit — and it is not the old rule, which asked only for the fields the schema
*requires*. Under that one a patch that happened to move every required field was read as the whole
value, with each optional it had left alone absent or at its default: a listener was handed
`{ n = 2 }` for a subject the server has only ever held as `{ n = 2, tag = 9 }`, until the answer to
the give-up that caused it landed. An optional a patch leaves alone is "as you have it", not "not
there", and a receiver holding nothing has nothing for it to be. Anything else is a refusal, at
`parse`, and the recovery is the packet below. Found by fuzzing the client side in M4 phase 6; the
optional case by the M6 audit (REPL-7).

*Which* bits: one per field of the value's top-level struct and of every struct nested directly in
a struct, the nested struct's own included — the bits this section calls "what moved". Not the bits
a value owns, which share the bitfield: a boolean, an enum's index, an optional's "there now", a
union's branch, an exact array's per-position flags. A whole value that is all zeroes leaves every
one of those clear and is still whole. And not the root's bit, which is the removal.

**No bit, byte or length moved to say this, and neither did the protocol hash.** The writer has set
every one of those bits against nothing since "every field" above; what changed is that the reader
now asks for all of them. A build from before that paragraph wrote a struct of absent optionals with
its bit clear, and those bytes are refused against nothing now — but the two ends of a game are one
build of this library, so that writer never meets this reader.

~~**A nested struct is not itself such a field.** Its bit says something below it moved, and
a change against nothing sets it only when something below was written — so a struct whose fields
are all optional, with none of them there, goes out with its bit clear. a writer before `PLAN-M6`
D-2 set it against nothing only when something below was written, so a struct whose fields are all
optional, with none of them there, went out with its bit clear; since D-2 ("every field", above) the
bit is set. A receiver with no baseline reads that clear bit as the struct with every optional absent
(or at its default), and refuses it only where a field below is required. No byte changed to say
this: it is what a v1 writer has always sent, and the reader that refused it was the defect That
reader was a defect first: it refused what a writer then sent — the client gave the channel up,
asked again and was sent the same bytes, once per `resyncTicks` (`PLAN-M6`). It is kept for the bytes
an earlier writer sends and for the case the format cannot tell apart: a patch, written against a
baseline the receiver has lost, that left such a struct alone, which is the same bytes as the
clear-bit snapshot was, as it already was for an optional at the top level.~~ **A nested struct is
such a field, like any other** (D-18). The paragraph struck here had a receiver read a nested
struct's clear bit, against nothing, as that struct with every optional absent. That was for the
writer of the time, which sent a blank struct that way, and it could not tell that from a patch that
had left the struct alone. The writer sets the bit now, so a clear one is a patch's, and is refused.

**What a refusal costs is the subject, not the channel** (D-18). A change is one subject's, in a
frame of its own, so a receiver that refuses one — for want of a baseline, or because the value in
it did not read — drops what it holds for that subject and keeps everything else. The changes that
follow for that subject are then patches against nothing, and are refused by the rule above rather
than folded into a value the sender has moved past. What puts the subject right is the sender
writing it whole, so the receiver asks, with the packet below, at a gap that doubles from one
`resyncTicks` window to 64 for as long as a subject stays lost — the schedule §5 gives a subject kept
back for naming an unseen Instance, and the same record. Until D-18 every such refusal gave the
channel up and asked at once, and a value the reader refuses is still that value when it is resent:
one subject of twenty cost the other nineteen 290 frames in 300.

What still costs the channel is a refusal with no subject to pin it on: a frame that does not parse,
a packet refused before its subject was read, a subject that fails to read for any reason but an
unseen Instance (§5), ~~the rest of a batch that was abandoned~~ a batch that was abandoned. The
struck words were true of the packet that stopped the batch and of nothing behind it: the
changes behind the stop were never read, so nobody knew their channels, and the next patch for one of
those subjects folded into the value before the lost change. A receiver whose batch is abandoned with
packets behind the stop now gives up **every** replicated channel it holds, one ask each; a batch
that stops because its last packet runs off the end has nothing behind it, and costs that packet's
channel alone.

The peer that *refused* the packet is the one that knows, so it says so, on the reserved control id:

```
resync := 0  kind:u8 = 2  length:varint  channel:varint
```

Only a client sends one. A client that receives one refuses it at `direction` and reads on; until
the M6 audit fixes it raised inside the read phase and lost the rest of the batch (TRANSPORT-10). A
server refusing a peer at `protocol` reports that peer's ask against the channel it names, not
against no channel, so the asks of one peer cannot use up the console lines that name another's
deploy skew (TRANSPORT-3).

~~The server's answer is to forget what it believed that peer had. The next tick then finds no
baseline and writes a change against nothing~~ The server's answer is to stop believing the peer can
read a change against what it was sent. The next tick then writes each subject as a change against
nothing, which is everything — there is no separate snapshot path to invoke, because there is no
separate snapshot.

**What it does not forget is which subjects that peer was told of.** ~~The peer cleared its baselines
in order to ask, and its listener kept every subject.~~ The peer clears its baselines in order to ask
only when it gave the channel up; the ask it makes on the doubling gap keeps them (M6 audit REPL-5),
because the answer is every subject written whole, which a reader takes over whatever it holds. Either
way its listener keeps every subject. Until `PLAN-M6` the server cleared its record
too, and that record is the only thing the tick has to say who is owed a removal — so a subject
destroyed between an ask and the tick that answered it, or an audience the peer left in that gap, was
never taken off that client. The server now marks the record instead of dropping it: the value goes
whole, and the removal — the root bit clear, the same packet it always was — goes to a peer that is
known to have been told. No byte changed for this.

**There is no sequence number**, which is what a break detector usually needs. Roblox delivers a
reliable `RemoteEvent` reliably and in order, so a change netweave hands to the engine arrives; ~~the
only thing that drops one is netweave's own `pendingPerBatch`, and that reports it at the moment it
happens~~ and since M4 phase 8 nothing netweave-side drops a delivered change either — the client
applies no `pendingPerBatch` (`src/transport/Inbound.luau`, `refreshCeiling`). The gap a receiver can
have is its own refusal, which it already knows about the moment it happens. A number on the wire
would pay every change to rediscover something the receiver was already told — on a three-byte
change, a varint would have been a third of it.

It is the only packet a client sends that makes the server do work it did not choose.

~~What bounds it is that clearing a baseline already cleared costs a table lookup, and however many
arrive in a tick provoke one resend in the tick that follows — so the most a peer can extract is a
whole state per tick, which is what `nw.state` sends unconditionally.~~

**That was the wrong bound, and it was measured in M4 phase 8.** Repeats *within a tick* were never
the attack: one resync per frame is one per tick by definition, and the tick in between repopulates
the baselines, so every one lands on a fresh set. A hundred subjects went from a steady state of
zero bytes a frame to **601 bytes a frame**, bought with five bytes a frame, outside every budget —
a replicated channel declares no `rate`, so there is nothing for the token bucket to charge, and a
control packet is read before the budget is consulted at all.

The bound is now a **coalesce over frames**: an ask is honoured at once if the peer has not had one
in the last `resyncTicks` ticks (thirty by default; a `Config` limit since PLAN-M4-BUG phase 5, when it
was a constant a game could not tune), and remembered and honoured by the tick if it has — and the
deferred ask is reported at stage `replicate`, so a peer asking every frame is visible. Nothing is ever
dropped, which matters more than it sounds — a client asks once, at the moment it gave up on the
channel, and nothing retries, so a refusal would leave it holding nothing while the server believed
it held everything. An attacker gets one full resend per window however fast they ask; a client that
lost a change gets its resend on the next frame.

A peer whose hello disagreed is refused here too. Control packets are read before the budget, so the
protocol verdict is the only thing between a peer on another build and a full state re-encode; only
`hello` is exempt, because it is how a disagreement is discovered and cleared.

## 3. Channel ids

Ids are assigned from the declared string keys, never from table iteration order. ByteNet derives
packet ids by iterating its declaration table, and this project hit the resulting silent
mis-decode during M0 phase 3 — the failure mode is that every packet decodes as the wrong type,
with no error.

```
qualified := namespace .. "." .. key          -- "combat.fireWeapon"
```

All qualified names in the program are sorted with `table.sort`'s default string ordering and
assigned `1..n`. Both peers compute the same list from the same declarations, in any order.

**Id 0 is reserved** for control traffic — the handshake in §4, the resync above, and anything v2
needs. `RESYNC` is what that reservation was for: a kind was added in M4 without touching the batch
version, because the length in front of a control body is what makes an unknown kind steppable.

### Encoding

LEB128 varint: 7 bits of payload per byte, high bit set while more bytes follow.

| Channels | Bytes per id |
|---|---|
| 1-127 | 1 |
| 128-16,383 | 2 |

Identical to Blink and Zap's `u8` for any realistic project, and without their hard cap of 256
channels.

## 4. Schema agreement

Both peers derive ids from their own copy of the declarations. If those disagree — a stale client,
a partial deploy — every packet decodes as the wrong channel.

Each peer computes a 32-bit FNV-1a hash over its own declarations, and the client sends it on
reserved id 0 ~~as the **first packet of its first batch**~~ **in a reliable batch of its own, which
is the first remote call the client makes** (see "When the hello travels", below). A peer whose hash
differs is refused from that point, before decode, at stage `protocol`.

```
control := 0:varint  kind:u8  length:varint  body
hello   := kind=1  length=4  hash:u32
digest  := kind=3  length    count:varint  ( length:varint  name:bytes  hash:u32 )*
```

The length is what lets id 0 hold "anything v2 needs": a kind a reader has never heard of is
stepped over rather than fatal. Three bytes of overhead, once per session, against having to bump
the batch version to add a control message.

**The digest** (kind 3, `PLAN-M5` D-7) rides beside every hello: a client's first packet, and the
server's answer to a mismatch — the same batch as the hello in both cases. It lists the peer's namespaces ~~in name order~~ **in channel order —
the order each namespace's first channel id falls in — and a reader must not rely on the order at
all**, each with an FNV-1a
hash over that namespace's channel signatures in id order, so the peer that refuses this one can say
*which* namespace the two builds disagree in — one side lacks it, or a channel in it differs —
instead of printing two hashes. ~~A reader decodes it only for a peer it has already refused and not
yet named; every other digest is stepped over at the cost of a table read, which is what bounds a
flood of them.~~ A reader decodes **one digest per peer, for as long as that peer is connected**, and
only while the peer is refused; every other digest is stepped over at the cost of a table read, which
is what bounds a flood of them. A body claiming more than 1,024 namespaces or a name past 255 bytes
is refused as malformed, and is still the one that peer gets. They are the bounds `nw.namespace`
holds a declaration to, so an honest digest never meets them; until `PLAN-M6` phase 2 it did not,
and a 256-byte name made an honest digest malformed (M6-46). Kind 3 is steppable by a v1 reader that
predates it, which is what the length is for; the whole-program hash in the hello is still what
decides agreement, and the digest only names.

**What a peer's agreement traffic can cost the reader is bounded per peer, not per mismatch** (M6
audit TRACK-1, API-1, TRANSPORT-2). Control packets are read before any budget, so the bound is the
reader's own record: a peer is *judged* once — one reason built, one report at `protocol`, one
answer written (the server's hello and digest), one digest decoded and one report naming the
namespace — and that record outlives a hello that agrees. A hello that agrees lifts the refusal, so a
client that was wrong and is now right is accepted; one that is wrong again afterwards is refused
again, under the reason it was already given, and is not answered or reported a second time. The
record goes when the peer disconnects. The struck sentence described the bound as it was built: it
was kept in the refusal, an agreeing hello cleared it, and a peer alternating right and wrong hellos
bought a full answer for every pair — 150 pairs in one 2,101-byte batch drew 39,301 bytes back
against twenty namespaces — and a decode for every digest sent between, parsed or not. No byte of
the format changed with the fix: the server sends fewer answers, not different ones.

The struck claim described the bytes wrongly; the bytes did not change. Channel ids come from
qualified names sorted bytewise, and `-` (0x2D) sorts before `.` (0x2E), so `a-b.x` is numbered
before `a.x` and the digest of namespaces `a` and `a-b` reads `a-b, a`. The two orders agree
whenever no namespace name is another's prefix followed by a byte below `.`, which is why it went
unnoticed. A reader that paired two digests by position named the wrong namespace (issue 11); it
now looks names up, which is also the only reading that survives a peer sending any order it likes.

### The hash covers the lowered IR

~~The hash covers names only, not types. A changed field type with an unchanged name is not caught
here; the per-field validation catches it as a rejection instead, which is the right place because
it is per packet rather than per session.~~ **Wrong on both counts, corrected in M3 phase 5.**

The per-field validation refuses *every* packet for the rest of the session, and it never says why.
Measured on eleven single-change pairs, the name-only hash was identical for **ten** of them —
including a field widened from `t.u8` to `t.u16`, a channel's class changed, and a query's `returns`
changed with its `args` untouched (`tests/protocol_runtime.luau`).

What goes into the hash is everything both peers need in order to read each other's bytes: the
qualified name, the class, and the lowered node tree of every schema the channel carries — for a
`replicate` channel that is the **subject as well as the data**, because the subject's bytes come
first in a change and a peer that reads them narrower is one byte short for every packet on that
channel — plus the derived framing and size numbers as a cross-check on the lowering itself.

Of a node, exactly these attributes reach the hash (`Protocol.ATTRIBUTES`, and
`tests/protocol_runtime.luau` changes each one alone and asserts the hash moves): `bits`,
`fixedSize`, `instances`, `storage`, `min`, `max`, `utf8`, `pattern`, `step`, `whole`, `unit`, `class`,
`lengthStorage`, `count`, a `literal`'s value and an `optional`'s `default` (each with its type), and
the names of a struct's fields, an enum's variants and a union's branches through the tree walk. `utf8`, `pattern`, `step`, `whole` and `unit` are hash-visible without
being wire-visible: two peers reading the same bytes and refusing different values are two protocols.
`descendantOf` is deliberately **not** hashed — it is enforcement one endpoint does over its own tree,
like a rate limit, and two peers naming their own `workspace` mean the same thing while holding
different objects.

What stays out is everything only one side enforces — `rate`, `burst`, `maxBytes`, `authorize`,
`audience`, `unreliable`. A hash that moved when a server tuned a rate limit would force a client
redeploy for a server-side edit, which is a good way to make sure rate limits never get tuned.

**32 bits is a deploy-skew detector, not a cryptographic claim.** Two genuinely different protocols
collide with probability 2^-32, and nothing here resists an adversary choosing a collision. Nothing
needs to: a client that forges a matching hash still has every field of every packet validated
against the schema it claims to share.

**A peer that says nothing is accepted.** The handshake diagnoses deploy skew; it is not an
authorization boundary, and treating it as one would be theatre — a hostile client omits the hello
and is then held to exactly the same per-field validation as one that sent it. Refusing a silent
peer would only turn a dropped packet into a player who cannot play.

### When the hello travels

~~The hello is the first packet of the client's first batch.~~ That was true of the *reliable* batch
and of nothing else, and it left two windows (M6 audit TRANSPORT-4 and API-6, `PLAN-M6`). No byte of
the format changed in closing the first and narrowing the second; what changed is which remote call
carries the hello.

**Client to server.** A reliable batch leaves at the frame's flush, and an `unreliable` packet is a
batch of its own that leaves at the send. So a client whose first sends were on an `unreliable`
channel fired those before the batch holding its hello, and a stale client's packets reached the
server ahead of the only thing that would have had them refused: they were decoded under the
server's schema and handed to its handler as well-formed wrong values
(`tests/protocol_runtime.luau`, "The hello leaves before anything else does"). The hello and its
digest are now sent **at once**, as a reliable batch of their own, by the first send or the first
receive — one more remote call per session, and the first one on either remote.

**Server to client.** The server does not announce unprompted; it answers a hello that disagrees.
That answer used to wait in the player's batch for the frame's flush, behind whatever the server
sent that player in the same frame, and now leaves at once, during the read that found the
mismatch.

Two things this does **not** close, stated so that nobody reads the paragraph above as more than it
is:

- **The two remotes are not ordered against each other.** The hello is fired first; whether an
  `UnreliableRemoteEvent` fired after a `RemoteEvent` can be *delivered* before it on a real
  connection is not something a lune test can show, and it has not been measured in Studio — this
  sentence is inference, not measurement. If it can, a stale client's first unreliable packets are
  read under the server's schema exactly as before, for as long as the hello is in flight. `live/`
  carries the probe that would show it (`Net.luau`, the `skew` namespace): a second client on a
  different declaration whose first sends are unreliable, and a count on the server of how many
  reached a handler.
- **A stale client reads the server's packets under its own schema until the server's answer
  arrives.** The client says hello at its first send or first receive, and learns that the two
  builds disagree from the answer — a round trip later. Every batch the server sends it in that
  time is decoded by the stale build: per-field validation refuses what its schema refuses, and
  what it accepts reaches the client's listeners as a well-formed wrong value. Closing that means
  the server announcing first, to every player, before anything else it sends them; that is a
  change to what the server writes and was not made in M6.

Both follow from the sentence that ends the section above: the handshake diagnoses deploy skew, and
a diagnosis that arrives one round trip late is still a diagnosis. Neither is a route to anything a
peer could not already do by sending no hello at all.

## 5. Payload layout

Fields are written in **sorted name order**, depth first.

~~Declared order.~~ Both peers evaluate the same table literal, so hash iteration would usually
agree — but "usually" is exactly how ByteNet's id assignment behaves, and sorting costs nothing
at definition time. The same rule covers enum variant indices and channel ids: **anywhere order
reaches the wire, it comes from sorting names.**

### Flag packing

Booleans, optional presence markers and small enum tags do not get their own bytes. Each scope
accumulates them into a bitfield whose slot is reserved when the scope opens and backfilled when
it closes — Zap's pattern (`RESEARCH §3.8-P`), which reads as
`bit32.bor` on a local and one `buffer.write` at the end.

The storage width is chosen to **minimise bytes**, not to fill an accumulator:

```
bits -> ceil(bits / 8) bytes, emitted as u32 / u16 / u8 chunks, widest first
```

| Bits | Emitted | Bytes |
|---|---|---|
| 8 | u8 | 1 |
| 17 | u16 + u8 | 3 |
| 33 | u32 + u8 | 5 |

~~Zap caps accumulators at 16 bits and Blink's `set` reaches 32, so taking the wider one wins.~~
**Corrected while writing this document.** Width is irrelevant; total bytes is what counts, and a
17-bit field is 3 bytes whether it is stored as `u32` (wasting 15 bits) or as `u16 + u8`. Zap's
16-bit cap already produces the minimal byte count. There is no byte advantage available here —
netweave reaches parity with Zap and beats Blink only when a Blink author has not reached for
`set` (`RESEARCH §3.9-AA`).

The real advantage over Blink is that packing is automatic. A Blink author who does not know
about `set` pays 19 bytes where netweave pays 6.

### Enum tags

A unit enum of `n` variants costs `ceil(log2(n))` bits in the enclosing bitfield: one variant is
free, two cost one bit, three or four cost two.

### Tagged unions

~~Tagged enums fork the bit budget per branch and take the maximum, rather than summing across
branches.~~ **They do, and as of M4 phase 8 there is something that does it.** That sentence
specified `t.union` two milestones before it existed — the M4 report found it under "documented and
not implemented" — and what follows is the layout as built rather than as planned.

```
union := tag(ceil(log2 n) bits) [chosen branch's flags] [chosen branch's bytes]
```

The tag is `ceil(log2(n))` bits in the **enclosing** bitfield, numbered before any branch, and the
branches' own flags follow it **from the same slot**: branch A's first flag and branch B's first flag
are the same bit, because only one branch is ever present. The node reserves the widest branch, so a
union of two structs carrying five flags each is `1 + 5` bits and not `1 + 10` — one byte instead of
two. Zap sums, so its variants consume separate bits even though only one can be there
(`RESEARCH §3.9-Y`).

Bytes do not fork, and cannot: a byte offset is a position in a run rather than a slot in a
bitfield. So only the chosen branch's bytes are written, and the payload keeps a **static** framing
only where every branch is the same fixed size — `t.union({ a = t.u16, b = t.i16 })` is two bytes
whichever arrives; `t.union({ a = t.u8, b = t.u16 })` is counted, with a ceiling of the widest.

Branch names are sorted, so the tag is a **position** — the same rule as struct fields, enum variants
and channel ids. Adding, removing or renaming a branch renumbers the ones after it and moves the
protocol hash, which both branch names and each branch's schema reach.

A tag has room the schema does not use whenever `n` is not a power of two: three branches are two
bits, and a peer can put 3 in them. That is refused on the receive path like any other value a peer
chose, and it never reaches a branch reader.

### Numbers

Written at their declared width. A range constraint narrows the width and subtracts the lower
bound: `u16(1000..1255)` is stored as `u8` holding `value - 1000`.

**Signed integers are offset-binary, not two's complement**, whether or not a range was declared: the
lower bound of the encoding is subtracted first and the result goes into unsigned storage of the same
width. `i8` −1 is `7f` and −128 is `00`; `i16` −1 is `ff 7f`; `i32` −1 is `ff ff ff 7f`. Floats are IEEE
and are not offset (`f32` −1 is `00 00 80 bf`). A second implementation written from an earlier
version of this section would have emitted two's complement and mis-decoded every negative integer
(M4-1).

The kinds added in M4 phase 8, each measured in `tests/serdes_runtime.luau`:

  * **`quantized(min, max, step)`** — a count of steps from `min`, in the narrowest unsigned storage
    that holds the level count: `u8` up to 256 levels, `u16` up to 65,536, `u32` beyond. The value
    on the wire is `round((v − min) / step)`, so `t.quantized(-1, 1, 2 / 254)` is one byte per axis
    and the reader hands back `min + count × step`.
  * **`u53` / `i53`** — narrowed like `u32` when the declared range fits four bytes; otherwise an
    `f64` whose wholeness is checked on both sides, which is why `whole` is in the hash.
  * **componented vectors** — `t.vector3(component)` is three component nodes in x, y, z order,
    each a number node laid out by the rules above, so a `t.vector3(t.i16(-2048, 2048))` is six
    bytes and a quantised direction is three. `unit` is checked on read with a tolerance derived
    from the step. Since the M6 audit (DOC-2) the writer asks the same question before it writes —
    of the vector as its steps will carry it — and refuses a bare vector or cframe component that
    is not a finite `f32`. No byte moved: every value a writer still accepts is written as it was,
    and what it now refuses is what a reader refused.
    A `color3` is three bytes, each channel times 255, rounded and **clamped to 0..255**: a channel
    above 1 is a legal `Color3` (an overbright light) and arrives as 1, a lossy encoding like a
    quantised number's and not a refusal — a reader refuses no byte of a `color3`. The one channel
    a writer refuses, since the same audit, is NaN, which no byte means and which was stored as 0.
  * **string constraints** — `utf8` and `pattern` write nothing; they refuse on both sides and
    reach the hash.

The kinds added in `PLAN-M5` phase 5, each measured the same way:

  * **`literal(value)`** — zero bits and zero bytes. The value is in both peers' declarations and
    reaches the hash with its type (`literal=string:v3`), so a peer declaring `"1"` where this one
    declares `1` disagrees. The writer refuses any other value; the reader hands the constant back;
    a change never moves it.
  * **`set(element)`** — a `map` whose value is the literal `true`: a count, then the entries, and
    no flag byte per entry, which is what `map(k, boolean)` spends on a bit that is always set.
  * **`map(key, value, min, max)` and `set(element, min, max)`** (issue #3) — the entry count is
    laid out as an array's length is: `count − min` in the narrowest unsigned storage that holds
    `max − min`, so `0..32` is one byte, and no count at all when `min == max`. Without a range the
    count is the `u16` it always was.
  * **a count bounded by its key** (issue #3) — a map holds one entry per distinct key, so a key
    with `n` values is at most `n` entries: 2 for `boolean`, one per variant for an `enum`,
    `max − min + 1` for a whole-number range. The node's `max` becomes the smaller of that and the
    declared one, which the reader refuses a claim past and the ceiling is derived from. It is
    hash-visible and **not wire-visible**: it never narrows the count's storage, so
    `map(boolean, V)` still writes two count bytes, and only a declared range changes them.
  * **a minimum held against the entries, not only the count** (M6 audit, TYPES-5 and CODEC-2) —
    a reader builds the table by assignment, so a key that appears twice is one entry (the later
    pair wins) and an entry whose value reads as nil is none. A reader refuses a map or set that
    then holds fewer entries than `min`. Nothing on the wire changed and the hash does not move;
    a writer cannot repeat a key it holds once, so the packets this refuses are a hostile peer's
    — and one honest one: two keys that are distinct to the sender and equal on the wire (an `f32`
    rounding, one quantised step), under a declared minimum the fold takes the table beneath.
  * **`optional(inner, default)`** — the same presence bit as a plain optional, and the same bytes
    when the bit is set. A clear bit reads as the default, and the writer clears the bit for the
    default as well as for nil, so the default is never on the wire. It reaches the hash with its
    type (`default=number:16`); in a patch, absent and the default are one value to the differ, and
    a change back to it merges as the default rather than as nil. So does a change against nothing,
    which never carries a field at its default: the receiver puts the default there (`PLAN-M6`;
    until then it put nil, in a field the declaration types as never nil).

Two rules about containers that hold nothing, both from the M6 audit:

  * **an exact length of zero is no positions** (CODEC-4) — `array(E, 0)` writes no length, no
    element and no flag bit, whatever `E` is, and reads as an empty list. That was already the
    layout for an `E` without flags. With a `boolean`, an `enum`, an `optional` or a `union` as
    `E` the lowering kept one element for an array of none and gave it no bit position, so the
    reader raised on every packet and the writer refused the empty list. **No byte changed**: no
    packet could be written or read on such a declaration. Its hash does move, because the
    signature no longer lists a `[1]` position for it — and since no two endpoints could exchange
    a packet on it, none could depend on the old one. `E` itself is still in the hash: an empty
    list of booleans and an empty list of numbers are different declarations.
  * **a repeated thing that can cost nothing is refused where it is declared** (CODEC-5, widening
    M4 finding 2) — an array of varying length whose element can never put a byte, a flag bit or
    an instance on the wire is only its own length, and a peer claiming 65,535 of them is two
    bytes the honest packet cannot be told from; the same for a map whose key and value both can
    never cost anything, at any count range. "Can never" is the element's ceiling, not whether its
    size is static: `array(set(u16, 0, 0))`, `array(map(K, V, 0))` and `array(array(string, 0))`
    are refused as `array(string(0, 0))` has been since M4, with a message that says to send the
    count (`u16`). Nothing a peer can send changed; three shapes of declaration stopped lowering.

### Instances

An instance is appended to the sidecar array and nothing is written to the buffer. Its position
is implied by write order, so a decoder must consume instances in the same order — which is why
a skipped packet needs its instance count.

**The sidecar that arrives is not always the sidecar that was written**, and that is the engine's
doing rather than a peer's (GitHub #5). What is known about it, by how it is known:

| | What | How it is known |
|---|---|---|
| 1 | An Instance only the sender can see is not replicated; the receiver is passed nil in its place. The two examples given are a descendant of `ServerStorage` sent to a client, and a part a `LocalScript` created sent to the server | documented — Roblox, *Remote events and callbacks*, "Argument limitations: Non-replicated instances" |
| 2 | Of tables, the same page says only to avoid nil at any index. It does not say what a table that held such an Instance looks like on arrival | documented, as an absence |
| 3 | One never-parented Part alone in the sidecar arrives as a table of length 0 | measured — `tests/roblox_runtime.luau`, the `Link.roblox` section |
| 4 | With a packet behind it in the batch, that Part cost both clients every packet from it onward | measured — the issue's two-client run on `d9f6185` |
| 5 | In an array of several, the unseen entry is a **hole**: nil at its own index, the entries behind it where they were written | **inferred**, from 1. Probed by `tests/roblox_runtime.luau` ("Where an Instance the client cannot see leaves its nil"), which fails if the entries moved; not yet run |
| 6 | An Instance that is streamed out for the receiving client arrives the way 1 describes | **inferred**. The streaming page does not mention remotes, and nothing here has measured it |

Row 5 is what the reader stands on. A hole keeps every other entry at the index its packet will
read, so the loss belongs to exactly one packet, and the reader's part is only to stop asking the
table how long it is — which it had been doing, and which row 3 shows going wrong.

**If row 5 is false** — the entries close up — then no reader can attribute a sidecar that lost an
entry, because nothing on the wire says which one went, and every packet behind the lost one would
read its neighbour's Instance without a refusal anywhere. That would need positions the engine
cannot remove: the sidecar's length in the buffer is not enough, since it says that an entry is
missing and not which. It would be a change to this document, and the probe is there so that it is
made on a measurement rather than on this paragraph.

**What the receiver does with the nil is refuse the packet**, at `parse`, as a missing instance —
including under `t.optional`, where handing over nil was available and is wrong: the sender wrote
"this one", and a handler told "none" acts on something nobody said. The sender is not told, and
cannot be asked to check first: whether a client can see an Instance depends on streaming and on
per-player containers, neither of which the server can cheaply ask about.

~~On a `replicate` channel the refusal is a change the client could not read, so it asks for the
channel again (§2, *Asking for it all again*) — and is refused again for as long as it cannot see
the Instance, at one resend per `resyncTicks`. A replicated value that names an Instance some of its
audience cannot see is a standing cost, not a single lost packet.~~ **That was a loop, and it is
gone without a byte of this document moving** (`PLAN-M6`). An Instance is not in the buffer, so a
change that names an unseen one still decodes whole; the client reads it with a stand-in where the
Instance would be, keeps the result back under its subject as the value the next change will have
been written against, reports it at `parse` as a missing instance, and does not hand it to the
listener or give the channel up. Because nothing on the wire says an Instance has since arrived, a
client keeping a subject back sends the `resync` of §2 at a gap that doubles from one `resyncTicks`
window to 64. `DESIGN-API.md` §3 has what a listener sees and what it costs. ~~A change whose
*subject* is the unseen Instance has nowhere to be kept and is still refused as before.~~

**A change whose *subject* is the unseen Instance is stepped over** (`PLAN-M6` D-18). It has nowhere
to be kept, and until D-18 that made it a refusal that cost the channel: with ten parts replicated by
Instance and one of them out of range, the nine in range were behind for 290 frames in 300. Its
frame is whole, so the client reports it at `parse` as a missing instance that is the subject, reads
on, and asks for the channel on the same doubling gap, because nothing on the wire will say the
Instance has arrived. When it has, its changes can be read and are patches against nothing, which §2
refuses; the next ask brings it whole.

One thing has to go with the step: **what the client holds on that channel under an Instance it no
longer has.** The change it could not read moved the server's copy of *some* subject, and the client
cannot tell which. If it once had that Instance — streamed in, replicated, streamed out — it holds a
baseline under it that the server no longer believes in, and a patch arriving after the Instance
returns would be folded into it with nothing refused. So on a change with an unreadable subject the
client drops every baseline and kept-back value on that channel whose subject is an Instance outside
its DataModel, once per batch. **Inferred, and for the Studio half to confirm**: that such an
Instance answers false to `IsDescendantOf(game)` on the client, and that one streamed back in is the
object it was. If it returns as a different object, nothing was held under it and there is nothing
to drop.

**And the listener is told each such subject is gone** — nil, as a removal (the owner's choice, after
the M6 audit's phase 1). No byte moved: this is what the receiver does with what it already dropped.
It is how a removal behind a `Destroy` arrives at all, because the removal names the destroyed
Instance, which reaches every client as nil, and an Instance has no other name on the wire. The
consequence for streaming: a subject that streams out and changes while it is out is nil to the
listener until it streams back in and the next ask brings it whole — nil, then the value. One that
streams out and does not change is not noticed. Also for the Studio half: that a client has processed
a `Destroy` by the time it reads the removal written after it.

## 6. Decode failure

Nothing on the receive path calls `error`. Guarantee G4, and since M3 phase 9 that is a guard rather
than a reading of the code: the read phase and the dispatch phase each run under a `pcall` that
restores the shared state and reports the raise, because the two paths that broke it were both ones
nobody had thought of.

**The instance sidecar is wire data too.** It arrives as the remote's second argument and a client
chooses its contents, so an entry that is not an Instance is refused where it is read, per packet,
like any other field that does not match its schema.

When a packet fails to decode — an out-of-range number, an unknown enum tag, a truncated string,
an unknown id — the reader:

1. Emits a rejection value (`channel`, `stage`, `reason`, `bytes`) to the observer. `bytes` is the
   packet from its id onward, not its payload (§2, "What a packet adds to its payload").
2. Advances the cursor past this packet using its frame, and skips its instances.
3. Continues with the next packet.

A sidecar entry that is nil where the packet's schema reads an Instance is one of these: that packet
is refused and the next is read. It is what an Instance the receiver cannot see looks like (§5).

For a `static` channel the skip distance is known from the schema. For `counted` it is the length
prefix. For an **unknown id** neither is available, because an unknown channel has no framing
mode — the batch is abandoned at that point and the rejection records how many bytes were
discarded. That is the one case netweave cannot isolate, and it means an id mismatch is a
whole-batch failure, which is exactly why §4's handshake exists.

The sidecar's equivalent is a payload that reads a different number of instances than its packet
counted (§2). The bytes still say where the packet ends; what is lost is which sidecar entries
belong to the packets behind it, so the batch is abandoned there too, with the same accounting.

~~A length that would run past the end of the batch is clamped, and the packet is rejected.~~
**A length that would run past the end of the batch abandons the batch**, like an unknown id: the
reader emits one `parse` rejection (`packet length runs past the batch`, with the bytes discarded
from that packet's start) and reads nothing further. It is not clamped, because the boundary the
length claims does not exist and there is nothing to resynchronise on — whatever follows the frame
is the overrun packet's own bytes, not a next packet. The same holds for the other fields a frame
needs before it has a boundary: a truncated id, call id, reply status, length or instance count ends
the batch~~, and so does an instance count that runs past the sidecar, where stepping over the claim
would hand the packets behind it another packet's instances~~. A sidecar shorter than the counts is
what Roblox delivers for an Instance the receiver cannot see, so since issue #5 it costs the packet
whose entry is missing and no other (§5, "Instances"); a count the payload disagrees with is the
paragraph above. So the three steps above apply to a packet whose frame is intact and whose
*payload* is wrong; a frame that cannot be trusted is a whole-batch failure. "Clamped" described a
reader that `src/transport/Batch.luau` is not; an implementation written from that sentence would
have kept decoding a batch this one stops.

## 7. `derived` framing — not in v1

A schema whose only variability is optional presence has a size computable from its leading
bitfield: read the flags, add up the sizes of the present fields. Such a channel needs no length
prefix, which would take `FlagIdiomatic` from 8 bytes back to 7 and match Zap exactly.

It is deferred because the isolation it gives is weaker in one specific way: a corrupted bitfield
produces a wrong skip distance. The damage is bounded — the error is at most the sum of the
optional fields' widths, so the cursor lands near the true boundary rather than anywhere — but it
is not the clean guarantee `counted` gives.

Adding it later is backwards compatible only if the framing mode is part of the id-to-schema
mapping both peers already share, which it is. Gated on M1 phase 6 measuring whether one byte on
high-frequency flag packets is worth the weaker failure mode.
