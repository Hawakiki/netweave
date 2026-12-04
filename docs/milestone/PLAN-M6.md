# PLAN-M6 — the issue tracker, worked through

**Status: opened 2026-12-04**, on `develop`. The first milestone whose input is the public tracker
rather than an audit: fourteen issues filed on `github.com/Hawakiki/netweave` on 2026-11-27 and
2026-11-28 against `d9f6185`, which is the tree this milestone opens on.

## 1. Goal

When this is done, every open issue from #2 to #15 is either closed by a change with a test that was
confirmed to fail on `d9f6185`, or recorded here with the decision that leaves it open. In
particular, an honest batch is no longer lost to one Instance its receiver cannot see (#5), a client
that asks for its own protocol before its first packet still greets the server (#10), requiring
netweave in Studio's Edit mode returns at once (#15), and every place the documents say something the
code does not do says what the code does (#2, #6, #7, #13).

## 2. Why now

M5 closed on 2026-09-24 and the repository went public the next day (`CLAUDE.md` §8); these are the
first findings from outside the audit process, and three of them are failures an honest game hits
without doing anything wrong. #5 is the one `RESEARCH §3.8-R` was written to prevent — a defect in one
packet taking the rest of its batch with it, the failure Blink and Zap share and §6's second success
criterion names — arriving through the Instance sidecar (`§3.6-B3`) instead of through the length
prefix. With StreamingEnabled a Workspace part far from a player is also absent on that client, so it
is not confined to `ServerStorage`.

The rest are the categories `CLAUDE.md` §9 already has rules for: a type that admits code that cannot
work (#8, #12), a refusal path that is silent (#6), a hand-kept order believed by code that pairs by
position (#11), runtime tests that a mutation survives (#14), and documents that drifted (#2, #7,
#13). #3, #4 and #9 are a missing way to say something and a measured cost.

## 3. Scope

Each issue is worked in its own worktree (`Hawakiki/nw-<key>`) by a separate agent and lands on
`develop` as its own commit.

| Issue | Deliverable | Artifact |
|---|---|---|
| #10 | the client's hello follows the protocol it carried, not the seal | `src/transport/Driver.luau`, `tests/transport_runtime.luau` or `tests/protocol_runtime.luau` |
| #5 | a lost Instance is one lost packet | `src/transport/Batch.luau`, `docs/WIRE-FORMAT.md`, `tests/hostile_runtime.luau`, `tests/roblox_runtime.luau` |
| #15 | Edit mode installs nothing | `src/netweave.luau`, `src/api/Transport.luau`, `tests/editmode_runtime.luau` |
| #3, #4 | a bounded `t.map`/`t.set`; the 16383-byte packet field decided | `src/types/`, `src/codec/Ir.luau`, `src/transport/Batch.luau`, `tests/` |
| #14 | a test that kills each surviving mutation, or the argument that it is equivalent | `tests/*_runtime.luau` |
| #9 | the fused writer takes booleans, enums and optionals, byte-identical to the general path | `src/codec/Serdes.luau`, `bench/`, `tests/serdes_runtime.luau` |
| #6 | an unhandled query is reported on the server | `src/transport/Inbound.luau`, `src/api/Observer.luau`, `tests/query_runtime.luau`, `tests/hostile_runtime.luau` |
| #12 | the replicated client listener's value is `payload?` | `src/api/View.luau`, `tests/replicate_reject.luau` |
| #8 | `nw.all` returns `nw.Configured<T>` | `src/api/Policy.luau`, `tests/api_reject.luau` |
| #11 | `Protocol.difference` looks names up | `src/api/Protocol.luau`, `tests/protocol_runtime.luau` |
| #13 | the five documents, and the ones the fix found beside them | `docs/`, `tests/observer_runtime.luau`, `tests/tutorial_ok.luau` |
| #2, #7 | limits and tallies say packet | `src/api/Config.luau`, `src/api/Observer.luau`, `src/transport/Outbound.luau`, `docs/WIRE-FORMAT.md` §2 |

## 4. Non-goals

- **What v1.0 means.** No document defines a release: `RESEARCH §5`'s old M5 (Wally, npm, documents)
  was struck when hosting was unavailable, and the reason it gave is gone since 2026-09-25. Writing the
  release criteria — versioning, a package, CI that loads the library on every commit (`RESEARCH §6`,
  last criterion) — is the next milestone's, not this one's.
- **The type-layer work the 2026-11-03 checker survey points at** (luau-lsp ≥ 0.742, `_reject` markers
  that quote solver text). It waits on a luau-lsp release, and moving the checker is its own commit by
  the rule that survey sets.
- **A real-network measurement.** Every number here is lune or Studio loopback (`CLAUDE.md` §5).
- **Two optimisations the per-client baseline points at — written down at the owner's request
  (2026-12-04), not started.** They came from asking whether a client's baseline slot could hold a
  version number instead of a value. It would save nothing: a slot already holds a reference to one
  snapshot shared by every client sent that value in the same tick, and the tick asks whether a client
  is up to date by comparing references (`Tick.luau`, `send` and `baselines.of(...) == held`). A version
  would add a store of old values per subject and a rule for when to free them, where today the
  collector does it. What the idea points at instead:
  1. **Encode a patch once per old value, not once per recipient.** `Outbound.change` diffs and encodes
     for each recipient, and recipients holding the same old value get the same bytes. A cache for one
     tick, keyed by the old value's reference, would write those bytes once and copy them. No wire
     change. Inferred, not measured: `bench/tick` decides whether it is worth it.
  2. **A client that says which version it holds.** A RESYNC carrying "I hold v", answered with a
     patch from v while the server still keeps it, and further on, acknowledged deltas for unreliable
     replication. It changes the wire and the hash, so it is a D-2 decision. Before `1.0.0` the format
     can still move at the cost of a prerelease (D-20); after it, at the cost of a major version. When
     it lands is the owner's call.

## 5. Design decisions

Recorded as each issue lands; an entry here is written from the worker's report and the diff, and
says what was chosen over what.

### D-1 — one issue, one worktree, one commit; the coordinator owns git

Each issue is fixed by its own agent in its own worktree, which leaves the change uncommitted; the
coordinator reviews the diff, commits it on the worktree's branch, rebases it onto `develop` and
fast-forwards. `develop` stays linear (`CLAUDE.md` §8). Issues that interact are one task: #3 and #4,
because #4's suggested refusal at declaration would refuse every channel holding a map until #3 lands;
#2 and #7, because they are one mismatch and need one wording. The commit names both models — the one
that wrote the change and the one that made the commit — because `CLAUDE.md` §8 asks for the model
that actually did the work, and here that is two.

### D-2 — a change to the frozen wire format is the owner's, asked before it is written

`docs/WIRE-FORMAT.md` is frozen v1. A description that was wrong about existing bytes is corrected
in place with a strikethrough (#13's length-past-the-batch, #11's digest order); a change to the bytes
is put to the owner with its options and costs first (#5, and #4 if it comes to that).

### D-3 — `nw.all` returns `nw.Configured<T>` (#8)

A composition has no factory to hand a configuration to, so the call always raises, and the type
said it was fine. The narrower return type turns the load-time failure into an analysis error; the
runtime error stays for code nothing type-checks. It is a visible typing change: a game that annotated
the result `nw.Policy<T>` now writes `nw.Configured<T>`. No research section; the rule is
`CLAUDE.md` §9, "a rejection count guarding a feature with no positive test guards nothing", applied
the other way round.

### D-4 — an unhandled query is reported at `queue` (#6)

Not a stage of its own and not `handler`. `queue` already means "the game attached no listener", and
a query keeps no backlog, so its first request is the overflow; a new stage would add a rule and a
default for a condition the vocabulary has. `handler` would print a traceback of netweave's own
receive path, and since repeat suppression is per channel and stage, three of these would silence the
first real raise. The reason is one constant string, because the peer chooses the rate (`CLAUDE.md`
§9, "Count it instead of weighing it").

### D-5 — Edit mode: the game must be running and there must be an endpoint to be (#15)

`RunService:IsRunning()` alone installs under a plugin's `RunService:Run()`; an endpoint test alone
(`IsServer()` or a `LocalPlayer`) installs in an Edit session that has a `LocalPlayer`. Both, at the
cost that a first require made while a playtest is paused installs nothing. The Team Create case is
recalled, not measured — Studio pass, §6.

### D-6 — the words follow the bytes (#2, #7)

The unreliable limit compares the whole buffer and a refusal is counted from its channel id; both are
right, because the buffer is what Roblox measures (`RESEARCH §3.7-F`) and a refused packet's id and
frame crossed the wire too. The documents move; the code does not. One exception, found by doing it: a control packet did not
count itself in either direction — a refused one reported its body alone, an accepted one handed its
sink the rest of the batch — so those are code changes, and now every refusal counts from its id.

### D-7 — the hello is owed to the protocol, not to whoever sealed (#10)

The driver remembers the protocol table it greeted for and compares by identity. Not a flag: a flag
of the driver's own once outlived `Namespace.reset()` (`PLAN-M4-BUG` phase 6). Not the hash: the same
declarations after a reset are a new protocol to a peer told nothing. The step moved out of
`Driver.install` into `Driver.opening`, because only that makes it reachable under lune.

### D-8 — a lost Instance costs its own packet; a count that disagrees with its payload costs the batch (#5)

The reader no longer measures the sidecar. Each packet is bound to the entries its own count names; a
nil inside them is one Instance that did not arrive, refused as that packet's, and the batch carries
on — the isolation `RESEARCH §3.8-R` and §6's second criterion ask for, through the sidecar
(`§3.6-B3`). No byte changed, so D-2 did not apply. Two choices inside it, made by the worker and
open to the owner's reversal:

- **Refused, not delivered as `nil`, even under `t.optional(t.instance)`.** The sender wrote "this
  one"; `nil` tells a handler "none", which games give a meaning to. An opt-in type for "nil when
  unseen" would be new API.
- **A payload that reads more or fewer instances than its packet counted still stops the batch**, now
  in both directions: the old length check caught neither an understated count nor an overstated one
  inside the sidecar, and measured against the old reader both hand a packet another packet's
  Instance.

It stands on one inference: that a lost entry leaves a hole at its own index rather than closing up.
Roblox documents the `nil`, not the table's shape. `tests/roblox_runtime.luau` probes it and fails if
it is false, and then positions on the wire would be needed — a D-2 question.

### D-9 — map and set counts are bounded twice, and the 16,383 cap is gone (#3, #4)

The owner chose, of three: an explicit range (`t.map(k, v, min, max)`, `t.set(e, min, max)`) **and** a
bound from the key's cardinality (2 for a boolean, n for an enum, `max - min + 1` for a whole range).
Not the range alone, which leaves `t.map(t.boolean, …)` at a ceiling of 131,072 until its author
edits it; not letting the key bound narrow the count prefix, which saves a byte and changes the bytes
of existing declarations. The cost accepted: the protocol hash of channels holding such maps moves,
and a `maxBytes` above the new derived ceiling is refused at declaration (one in the repository,
`tests/fuzz_runtime.luau`).

The 16,383-byte frame was the writer's alone — `Buffer.readVarint` takes five bytes and
`WIRE-FORMAT.md` §2 says `length:varint` — so the writer widens as far as the value needs and nothing
is refused. This reverses `PLAN-M3` phase 9 (struck there): its cost, a byte on every counted packet,
is not paid by a writer that reserves one byte and shifts only when it must. It also supersedes M4
finding 24, closed in `PLAN-M4-BUG` by leaving a change past 16,383 alone.

### D-10 — a mutation is killed or argued equivalent; neither is assumed (#14)

The issue named descriptions, not lines, so each was applied to every line it fits, in the literal
reading and in the zero-is-false reading: 53 mutants, 51 surviving on `d9f6185`, 37 killed now, 16
argued equivalent in the worker's report. One case was written against the old sidecar measurement
and moved onto D-8's reader when the two met.

### D-11 — a second unrolled pair, not a wider first one (#9)

A struct mixing fixed-size numbers with booleans, enums and optionals gets its own unrolled writer and
reader: flag bits gathered in a register and stored once, an absent optional's bytes handed back with
`Buffer.release`. Not by widening the numbers-only pair, because sending a numbers-only struct through
the flagged one costs 1.15–1.18x to encode. The wire is byte-identical, asserted over 400 random
schemas, and `RESEARCH §3.8-P`'s bitfield is what both routes write. Under lune, fastest of 200 passes,
the issue's `snapshot` shape encodes 2.0x and decodes 1.6x faster (1.4x by median), against the
issue's 3x estimate from a hand-written writer a closure cannot reach; the control moved 1.3%. Lune
only — `CLAUDE.md` §5 says a number for `bench/RESULTS.md` comes from Studio, and none was taken.
`Serdes.luau` grew by some 1,500 lines to do it.

### D-12 — keep the subject back, not the channel (the resync loop)

A refused replicated change costs the channel because the server advances its baseline the moment it
writes, so after a refusal it believes the client holds a value the client does not, and `RESYNC`
names a channel and nothing smaller. A missing Instance is the one refusal where the client can know
what the server believes: the Instance travels beside the buffer, so the change decodes whole and only
the reference is absent. So the reader takes a stand-in there (`Buffer.allowUnseen`, a mode only the
replicated reader turns on and `beginRead` turns off), `Inbound` keeps the value back under its
subject, folds later changes into it, and delivers it the moment it names only Instances that arrived.
The listener is not called in between — what it saw before — and is told nothing new. The other
subjects are no longer cleared and re-delivered every window.

Nothing on the wire says the Instance has since arrived, so the channel is asked for again at a gap
doubling from one `resyncTicks` window to 64 (32 s at the defaults; a constant, not a `Config` limit).
Measured with the real tick at rest: 40 windows cost 5 asks and 115 bytes where they cost 45 and 920.
Weighed and lost: refusing the subject without a stand-in (cannot recover — the next patch carries one
field against a value never read), backoff alone (the untroubled subjects go stale between asks),
handing the listener `nil` (D-8), a subject in `RESYNC` (D-2). The server has no new path: the ask is
the packet a client could always send, under the same window.

### D-13 — the reader takes a struct of absent optionals against nothing

A change against nothing left a nested struct's bit clear when nothing under it was present, and the
merger read that clear bit against no baseline as a hole and refused it: the client gave the channel
up, asked again, and was sent the same two bytes — a standing loop on a value the schema accepts. The
reader was the wrong side, because `WIRE-FORMAT.md` already says an endpoint with no baseline accepts a
change carrying every field the schema requires, and the root had handled the all-absent case since
M4. So the merger builds such a struct blank, from the schema at declaration, and a required leaf
anywhere below keeps the refusal. The same question had a second wrong answer, now fixed: an optional
with a default arrived as nil against nothing, in a field the declaration types as never nil — a
change games can see, on a subject's first arrival. The cost, shared with a top-level optional: a
patch against a baseline the client lost, leaving such a struct alone, is the same bytes and merges.
D-14 made the writer set that bit, so this path now reads only an earlier writer's bytes and that
patch.

### D-14 — a change against nothing sets every bit (owner's choice under D-2)

"Against nothing" is the sender's belief, not the receiver's state: a resync answered late lands on a
client an earlier answer refilled, and a client past `baselinesPerClient` is written whole every tick
while holding the last value. The differ run against nil left an absent optional's bit clear —
*unchanged* — so the optional the server had cleared stayed on the client, with nothing said. No fix
that leaves the writer alone was found, because a client cannot tell a snapshot from a patch that moved
every required field. The owner chose, of four:

- **W, taken**: the writer sets every presence bit against nothing — an absent optional as *changed,
  not there now*, a nested struct's bit always. No bit, byte or length is added and the protocol hash
  does not move: it is byte for byte the patch that clears that optional, which a v1 writer already
  emits and a v1 reader already reads. **What moved is the flag bits of such a snapshot.** A value
  missing a required field is refused at the sender now, naming the field by its path.
- X, leave the writer and record the defect open: closes none of the three routes.
- Y, answer a resync with a removal then the value: 2–3 bytes per subject per answer, a listener that
  sees nil then the value, and the `baselinesPerClient` route covered only by doing it every tick.
- Z, an explicit "whole" bit: hash-visible, and buys nothing W does not.

Beside it, with no byte changed: the server marks a resyncing client's baselines stale
(`Baseline.stale`) rather than clearing them, so a subject destroyed or an audience left between an ask
and its answer is still taken off that client.

### D-15 — a contract header on every internal function that needs one

The owner read `src/` in a plain editor, without an IDE, and found it hard going where the comments
were present and plentiful: most files carry more comment lines than code, but those comments say why
a shape was chosen, and `CLAUDE.md` §4 kept *what* for moonwave, which only public functions get. Of 347
named functions, 102 had no comment above them and 88 a "why" alone. So a third kind of comment, at the
owner's request and in the shape of a Linux kernel-doc: what the function does, its effects, what
happens on error, and what the caller must have made true — all four, "none" where it applies, each
read off the code and its callers (`CLAUDE.md` §4). Public functions gain `@error` and a `:::caution`
where moonwave left those out. Written while the M6 audit runs against `audit/m6-snapshot`
(`88e0252`), which it does not move; it lands before any finding is fixed, so the fixes are made on
commented code.

### D-16 — an observer cannot suspend a read (owner's choice; M6 audit TRANSPORT-1, CODEC-1)

The read phase calls one piece of game code: the `nw.observe` callbacks, through `Observer.emit`, on a
refusal — whose timing a peer chooses. A callback that yields suspends the remote handler with the read
cursor half-way through a batch; the cursor is module-level, so the next batch's `beginRead` takes it,
and the first resumes into the second's bytes under its own sender: one player's packet runs as
another's command. The owner chose, of three: observers run on one reused thread, so `emit` returns
when a callback yields; the yield is reported, and that callback is not called again. Nothing is
allocated while nothing yields. Weighed and lost: holding reports until the read phase ends (a record
per refusal, at a rate a peer chooses) and a `task.spawn` per report (the same cost, and the order of
reports becomes the scheduler's). What games see: an observer may not yield, and is told so once.

Landed in `04c52da`. Not literally one thread: one runner per `emit` nesting depth, each made once,
because a report an observer itself provokes cannot run on the runner that observer is busy on. The yield
is reported at stage `handler`, channel `"?"`, with the parked thread's traceback; 10,000 reports to
three observers leave the heap where it was. The nested-emit record overwrite (M6-20, M4 finding 13) is
fixed with it, because nesting became a path of its own. For the Studio half: an observer calling
`task.wait()`, the traceback's format, and the `gcinfo()` assertion in Roblox's VM.

### D-17 — a subject must decode to the key it was stored under (owner's choice; TYPES-1, REPL-6)

The client keys a replicated channel's baselines by the decoded subject. A subject kind that decodes to
a fresh table, buffer or userdata on every read is a new key on every packet: its patches never find
the baseline the snapshot stored, and the channel loops on resync with nothing it can fix. The owner
chose refusal at declaration — in the type and at load, naming the fix — over keying subjects by
something the wire carries (a wire change). Which kinds are refused is measured, not listed from
memory: a kind is kept if decoding the same bytes twice gives two values that index the same entry.

Landed in `d2fd91c`. Kept: number, string, boolean, enum, literal, instance. Refused: struct, array,
map, set, union, buffer, optional (an absent subject is nil, which cannot be a key), vector2, vector3,
cframe, color3. Measured under lune; instance and the four datatypes rest on stand-ins there. A native
`vector` indexes by value under lune, so a `Vector3` subject may well work in Roblox; it is refused
anyway, and `api_runtime` prints the Roblox measurement in Studio for the owner to relax it on.

### D-18 — against nothing, a change is whole only with every bit set (REPL-7, REPL-3, REPL-2)

Since D-14 a change written against nothing sets every presence bit, so a reader holding no baseline
can tell a whole value from a patch without a new bit: it refuses a change whose bits are not all set.
That is the reader rule §6 held as a D-2 question for REPL-7, where a patch in flight after a give-up
is taken as the whole value with defaults the server never held. **The owner took it on a condition:
the cost — one more ask and one more resend per such patch — is measured first, and if it is more
than slight the rule comes back to the owner.**

The same rule lets the two refusals that still cost a channel cost their subject: a subject that is
itself an unseen Instance (REPL-3) and a value the reader refuses (REPL-2). The client drops that
subject's baseline, so the next patch for it is refused rather than applied to a value the server no
longer believes it holds, keeps every other subject, and asks at D-12's doubling gap. Of the two
options §6 gave for REPL-3, this is the first — a whole bit — with W's bits as the bit, so no byte and
no hash moves; the second, a subject in `RESYNC`'s body, moves the hash and adds per-peer pacing state
to the server. The owner confirmed the first.

Landed in `f985638`; the condition held, measured by `bench/resync` on the real tick. The rule alone is
one more ask (5 bytes up) per refused patch and no extra resend; with the subject-level handling a give-up
with patches in flight costs one ask where it cost two or three, the subject-frames holding a value the
server never held go from 25 to 0 with one subject and 250 to 0 with ten, and a channel nobody gives up
costs exactly what it did. Three things beyond the entry above, each tested:

- **The sweep.** "Holds no baseline for that subject" is true only of an Instance the client never had.
  One it held and that streamed out keeps a baseline the client cannot tie to the unreadable change, and
  the first patch after it returns would fold into it with nothing said — the loop traded for a silent
  wrong value. So a batch carrying an unread change drops every baseline on that channel whose subject
  has left the DataModel (`Config.departed`, by default `not s:IsDescendantOf(game)`), once per batch.
- **The first ask waits a window** after a refusal pinned on a subject, then doubles to 64, on D-12's one
  schedule; an immediate ask overtook the answer under latency and bought a second resend.
- **A nil or NaN subject still costs the channel**: it cannot be marked, and marking it would raise over
  wire data.

For the Studio half: that a streamed-out Instance answers `false` to `IsDescendantOf(game)` and returns
as the same object; whether deferred signals can deliver a nil argument after the Instance has streamed
back; and the suites that build a client with an unparented `harness.instance`, which the default
predicate calls departed.

### D-19 — a second copy on one side refuses to load (API-5)

The "already installed" guard is a module-local, so a second instance of the package on one side — a
dependency carrying its own copy, a script under an `Actor`, a plugin requiring game modules in a
playtest — installs a second endpoint on the same remotes. On a server it seals an empty protocol,
answers every hello as wrong, and the client then refuses every packet the real endpoint sends, with
nothing reported on the server. The guard moves to state both copies can see, and the second raises at
require, naming the fix. Chosen over leaving the second copy without a transport, which is quiet: its
channels would do nothing and say nothing. API-5's Roblox half is inferred, so the fix is checked in
Studio with the rest.

Landed in `d2fd91c`. The claim is a `Folder`, `Archivable = false`, under the reliable remote, one
name per side (the server's replicates to clients), taken before anything connects. An uninstall does not
free it: `Link`'s receive stays connected, so a freed claim would let a second copy listen beside
handlers still listening. A copy's own guard answers first, so installing twice from one copy says that
and not "another copy". For the Studio half: a second package and a script under an `Actor` each see
the marker and raise; a client's marker survives the server's replicating under the same remote.

### D-20 — the first release is `1.0.0-beta.1`, not `0.x` (owner's choice)

netweave has had no release version: `nw.milestone` is the coarsest true thing it says. The owner chose
to start at 1.0 rather than 0.x, because a 0.x series has no stated exit and the reason to leave it is
always one milestone away; a prerelease carries its exit in its name. Each step is tied to something
checkable:

| Version | When |
|---|---|
| `1.0.0-beta.1` | audit fixes phase 2 landed, every lune-side check green — the Studio half not yet run |
| `1.0.0-rc.1` | the Studio half and `live/`'s two-client run green with the console read: §7 item 4, this milestone's close |
| `1.0.0` | the rc used without a defect that would change the public surface |

Beta and not rc for the first, because a release candidate is what ships if nothing is found, and a
build never run on its one platform cannot promise that: M3 found four Studio suites red behind
fourteen green lune runs (`CLAUDE.md` §9). Tagging and publishing each one is the owner's call at the
time (`CLAUDE.md` §8).

## 6. Tasks

Started 2026-12-04, all twelve at once. Merge order is the order they settle.

- [x] #12 — replicated listener value `payload?` — `d5d46aa`
- [x] #15 — the Edit-mode guard and `tests/editmode_runtime.luau` — `699b75b`
- [x] #8 — `nw.Configured<T>` — `40e6e46`
- [x] #11 — `Protocol.difference` by lookup; the digest-order wording in `WIRE-FORMAT` and `Batch` — `fc1b43e`
- [x] #13 — the five documents; `DESIGN-API`'s observer and `ctx.player` lines found beside them — `54e35a7`
- [x] #10 — the hello — `7effcde`
- [x] #2, #7 — packet, not payload; control packets counted like the rest, both ways — `0740e8b`
- [x] #6 — unhandled query at `queue`; `Query.enter`'s per-packet reasons (found while fixing it) — `fa1cbc5`
- [x] #5 — the lost Instance — `e4e758c`
- [x] #3, #4 — map/set bounds; the 16,383 field — `1ac8147`
- [x] #14 — the surviving mutations — `13b3a45`, moved onto #5's reader in `29034c2`
- [x] #9 — the fused writer — `dfc8cf3`
- [x] the standing resync loop below, for a *value* naming an unseen Instance — `b8fc21c` (D-12)
- [x] `CLAUDE.md` §6 check list and `README.ko.md` brought in step with what landed; `PLAN-M3` phase 9's
      cap struck
- [x] Contract headers (D-15): codec and types, transport, replication and api — three workers —
      `3342d7d` (the rule), `4d0579a`, `aced360`, `c9874c5`
- [x] The security audit against `audit/m6-snapshot` (`88e0252`): six auditors, ~~three~~ four verifiers
      that see only the claims, then `docs/SECURITY-REPORT-M6.md` and its tracker here. The fourth took
      twelve claims the contract-header workers noticed (`DOC-1`…`DOC-12`). Report: `830e1a2`,
      54 findings (심각 1, 중대 6, 위험 4, 경고 30, 미미 13); its outputs are kept outside the tree, at
      `../netweave-audit-m6/`
- [x] Audit fixes, phase 1 — the findings rated 심각, 중대 or 위험 after verification, four workers:
  - [x] the read path: an observer that yields (D-16); a nil intent; an agreeing hello re-arming the
        hello and digest bound — `04c52da` (M6-1, M6-2, M6-10; M6-20 with M6-1)
  - [x] the API: a second copy (D-19); subject kinds (D-17); a variadic handler into `Trusted<T>` —
        `d2fd91c` (M6-7, M6-6, M6-11 — the last written down as the trust brand's fifth limit, with a
        canary in `api_reject`, because Luau checks no unannotated pack under either solver)
  - [x] replication: an exact array of optionals with a hole; D-18 and the two refusals it scopes —
        `f985638` (M6-3, M6-27, M6-4, M6-5)
  - [x] the codec: a map or set under its minimum; the `?` pattern cost; the bare vector writers —
        `7c981e5` (M6-8, M6-9, M6-4's writer half). A `color3` channel outside 0..1 is still clamped,
        because a Roblox colour above 1 is legal; only NaN is refused
- [x] Audit fixes, phase 2 — 경고 and 미미, after phase 1 lands. Seven workers, Fable 5.2 on the checks,
      the send side, the codec and the type layer and Opus 5.5 on the receive side, the API and
      replication; every fix run against the pre-fix source first. The owner's choices say so:
  - [x] the checks — `851148b`: a runtime, `tools/` or `bench/` step is green only if its OK line is
        the last thing it printed, and `check/parked` is green only while that rule refuses a file that
        parks
  - [x] the receive side — `46d552d` (M6-15, M6-21 with M6-42, M6-24, M6-39, M6-43): a peer's
        namespace name escaped and cut at 64 bytes, and its refused RESYNC reported on the channel it
        names — two of three `?` lines per connected peer remain, written down in `Observer`; a change
        held to its frame and an overstated instance count refused; a call that carried no batch, and
        an empty batch, reported with one reason; a RESYNC at a client refused at `direction`; a player
        who leaves while a handler holds their batch has none of the rest run for them
  - [x] the codec — `632a1e2` (M6-12, M6-13, M6-14, M6-51, M6-52, M6-53's first half, M6-54's `check`
        half): `t.array(X, 0)` lowers to nothing (owner's choice; the hash moves only for such
        declarations, every packet of which raised); a container that can only be empty is refused at
        declaration, exact-count maps included (owner's choice; reopens M4 finding 2, see `PLAN-M4`
        §9); a 33rd capture refused; `check` names the game's line, its cause isolated — inlined at
        `--!optimize 2`, so a fixed level landed one frame out
  - [x] the API — `daf9acb` (M6-30, M6-31, M6-41, M6-45, M6-46, M6-47, M6-48, M6-53's second half,
        M6-54's API half; M6-40 written down): a stage that raises or yields closes the channels whose
        policy carries it instead of raising out of the seal; an observer's first raise reported;
        `Blame` finds the game's frame. **Public surface, owner's choice:** `nw.config` is
        `{ snapshot, describe }` and no longer the `Config` module; `nw.internal` is typed `unknown`
        and the modules behind it are frozen; a namespace name over 255 bytes, and a 1,025th namespace,
        are refused
  - [x] replication — `397f200` (M6-18, M6-23, M6-26, M6-28, M6-44; M6-25 and M6-29 written down): a
        destroyed subject's listener is told nil when the sweep drops it (owner's choice, A: a part
        streamed out and changed while out is told nil too, and arrives whole at the next ask); one ask
        per channel per batch; the periodic ask no longer gives the channel up. M6-25 stays a limit by
        the owner's choice (A)
  - [x] the send side — `6bf1453` (M6-16, M6-17, M6-19, M6-22, M6-32): the hello and digest leave at
        once, as a reliable batch of their own (option 1); the server's answer to a mismatch leaves
        during the read; a full listener-less queue drops from whoever holds the most (`bench/queue`,
        now a check step); send order kept across destinations; a paced intent encoded at the send,
        and every frame step under `xpcall` with the flush after
  - [x] the type layer — `3d20d15` (M6-34, M6-35, M6-36, M6-37, M6-38; M6-33, M6-49 and M6-50 are
        documentation; M6-49's counts re-measured on the merged tree in `4ee4dac`): a single policy's
        request type is compared with the channel's payload
        (`bindPolicy`; reopens M4 finding 43, which `PLAN-M5` recorded closed); a `t.optional` default
        its own field refuses is refused at load; analysis and load disagree on 61 of 130 declarations,
        down from 78, and the matrix is a test (`matrix_reject`, `matrix_runtime`), so the number cannot
        move unnoticed. **Public surface, owner's choice:** `nw.all` is typed over eight members and
        folds their request types into one (`Policy.Composed`), so a check written with no annotation
        composes beside a typed one; a ninth member runs and is not folded. `nw.state`, `nw.event` and
        `nw.replicate` refuse at load an audience `nw.audience` did not build, by identity — a
        hand-written table that agrees with itself and a `table.clone` of `nw.audience.everyone`
        included
  - Found by the phase-1 workers, each settled where it says:
    - ~~`scripts/check.ps1` judges a runtime file by its exit code alone, and under lune a main thread
      that parks ends the run with exit 0 and no summary: twelve FAIL lines, then a green step
      (measured)~~ `851148b`
    - ~~a removal whose subject Instance arrives as nil never reaches the listener — every removal
      behind a `Destroy`, inferred; the same before phase 1~~ `397f200`; measured there: 400 frames on,
      the game's mirror still held the destroyed subject
    - ~~a batch abandoned part-way loses the changes for other replicated channels behind the stop, and
      does not give those channels up (read, not measured)~~ `46d552d`; measured there: the listener
      left at `{ n = 3, m = 1 }` against the server's `{ n = 3, m = 2 }`, nothing asked or reported
    - ~~a subject that decodes to NaN raises in `Baseline.keep` on the client's success path~~ **did
      not reproduce** (`397f200`): the `f32` and `f64` subject readers refuse NaN at parse, first
    - ~~a pattern with more than 32 captures is accepted at declaration and raises at match time, on
      wire data~~ `632a1e2`
    - ~~`Tick.moved` walks the declared count, so an element past an exact array's length goes
      unnoticed until another field moves~~ `397f200`
    - ~~tests that keep the shared `Rejection` record compare the last refusal with itself
      (`replication_runtime`, `roblox_runtime`)~~ `851148b`; the two in `roblox_runtime` wait for the
      Studio pass
    - ~~`Batch.writePacket` called directly leaves partial bytes after a writer raise~~ **no defect**
      (`46d552d`): every caller in `src/` rolls back to a mark or discards; a caution says so
    - ~~`Delta` passes no path to `Serdes.nodeCodec`, and the number writers name none, so those
      refusals say "this value"; `Inbound` matches `Serdes`' missing-instance reason by its opening
      words~~ `397f200`, `632a1e2`
    - ~~`Config`'s `handler` rule, `Batch.read`'s caution and several `Inbound` headers still describe
      the read phase before D-16~~ `46d552d`, `daf9acb`
- [x] `1.0.0-beta.1` (D-20) — after phase 2; the tag and the release are the owner's call. Tagged
      `v1.0.0-beta.1` on `d478226` at the owner's word and pushed with it (2026-12-04); no GitHub
      release page
- [ ] Found while fixing, not fixed — each a decision for this milestone's close or the next:
  - ~~a replicated value naming an Instance part of its audience cannot see is a **standing resync
    loop**: the change is refused, the client asks again, the server resends every subject, once per
    `resyncTicks`. Reachable by an honest game with streaming on. Before D-8 the client kept stale state
    silently instead (#5)~~ Fixed for a value in `b8fc21c` (D-12). **Not for a subject that is itself an
    unseen Instance**: there is no key to keep its change under, and tolerating it is unsound without
    the wire, because a change for a subject with no baseline cannot be told from a snapshot. Two
    options, both D-2 questions: a "this change is whole" bit (no byte if it fits the flag byte,
    hash-visible), or a subject in `RESYNC`'s body (one subject down instead of the channel, and
    per-peer pacing state on the server bounded by `baselinesPerClient`)
  - ~~**a second standing loop, on honest data**: a subject whose nested struct holds only absent
    optionals can never arrive. `t.struct({ n = t.u8, extra = t.struct({ a = t.optional(t.u8) }) })`
    with `{ n = 1, extra = {} }` — `Delta.write(nil, v)` leaves the nested bit clear and `apply(nil)`
    answers "a change patched a subject this endpoint has no baseline for" (found with the resync
    fix)~~ Fixed in `1b9132f` (D-13)
  - ~~**a snapshot folded into a baseline the client still holds keeps an optional the server
    cleared**: `write(nil, { n = 2, tag = nil })` over `{ n = 1, tag = 9 }` gives `{ n = 2, tag = 9 }`.
    Reachable when the server honours a deferred resync, the client was refilled meanwhile, and an
    optional went absent that tick. **Silent** — wrong state with nothing said (found with the resync
    fix)~~ Fixed in `3e2fd35` (D-14). Reachable three ways, not one: the deferred ask; a client past
    `baselinesPerClient`, written whole every tick with no resync at all, which made it permanent on
    honest traffic; and the nested form, `extra = {}` over a held `extra = { a = 4 }`
  - ~~a removal in the same tick as a resync never reaches the listener: the server's baseline for the
    client was just cleared, so the removal pass sends nothing and the game's mirror keeps the subject
    (found with the resync fix)~~ Fixed in `3e2fd35`: the server marks a resyncing client's baselines
    stale (`Baseline.stale`) instead of clearing them, so both removal passes still know who was told
  - ~~a subject removed while its client is past `baselinesPerClient` is never taken off that client:
    there is no record, so neither removal pass fires (found with D-14)~~ The M6 audit found it wider
    (M6-25: an audience exit too), and it stays, written down as a limit by the owner's choice, in
    `Baseline`'s refusal text and step 6 (`397f200`)
  - ~~after a client gives a channel up, a patch in flight that moves every required field is accepted
    as a whole value, and the listener is told it without the optionals that did not move, until the
    answer lands — a frame or two, up to `resyncTicks` if deferred. Since D-14 there is a fix with no
    new bit: with no baseline, refuse a change whose bits are not all set, for one more ask and one
    more resend per such patch. It changes the reader rule in `WIRE-FORMAT.md`, so it is a D-2
    question (found with D-14)~~ Fixed in `f985638` (D-18, the owner's choice)
  - ~~a required field set to nil in a *patch* still reaches the leaf writer, which raises in the VM's
    words; D-14 gave the snapshot path `Serdes`' "field is missing" and the patch path did not
    change~~ Fixed in `397f200` (M6-44)
  - ~~a peer-supplied namespace name reaches the console raw, up to 255 bytes with newlines — bounded,
    once per refused peer, but a way to forge a log line (#11)~~ Fixed in `46d552d` (M6-15)
  - ~~a change packet's *overstated* instance count is not detected, only its understated one; closing
    it needs `Sink.change` to say whether it read to the end (#5)~~ Fixed in `46d552d` (M6-42)
  - `Namespace.sealed()` has no caller left in `src/` (#10)
  - `Query.invoke`'s caller-side reason is built per call; the rate is the game's own (#6)
  - `DESIGN-API` §11 item 7 ("six stages", "silence is the default") and §10's rules example comment
    for `query` (#6, #13)
  - a sender-side report for an Instance outside what the receiver can see: not written, because the
    server cannot know streaming, and whether it raises or warns is a behaviour games observe (#5)
  - found in phase 2, not fixed:
    - a batch abandoned on a client can ask twice for the channel whose packet stopped it, once from
      the refusal and once from giving every channel up; the server coalesces the second inside its
      window (`46d552d`)
    - a policy that yields while its player leaves still runs that one entry's handler: telling a
      forgotten context record from one never released needs a `Context` API (`46d552d`)
    - a peer's namespace name is escaped for ASCII control bytes, `"` and `\`, not for bidirectional or
      format Unicode (`46d552d`)
    - a handler that yields inside the intent tick still delays that frame's flush (`6bf1453`)
    - `Blame` takes any module placed inside the netweave folder for netweave's own, and names the frame
      above it (`daf9acb`)
    - the hello sent alone and the broadcast flushed first add remote calls, not measured in Studio
      (`6bf1453`)
    - `Inbound.Unseen.from` has no caller left (`397f200`)
    - a hand-written `{ __nwCheck = fn }` is a policy to both layers (the matrix's #80 and #81), the
      shape of hole the audience was (`3d20d15`)
    - `t.array(t.optional(T))` without an exact length could be refused at analysis only by giving
      `t.array`'s public signature generics (#54, #55)
    - a refused channel's diagnostic still repeats at every use of its namespace (`PLAN-M5` D-8)
    - `bindPolicy`'s leniency is reasoned, not exhaustive: a correct annotation that neither
      `issubtypeof` nor its field walk accepts would be a new type error, and a request typed as a map
      where the channel carries a struct is let through (`3d20d15`)
- [ ] The Studio half, with the console read: the suite (new probes: #5's sidecar shapes, #3/#4's
      20,000-byte publish, #2's "908 byte limit" message, #9's `fused_runtime` and a Studio timing of
      `snapshot` for `bench/RESULTS.md`), Edit mode's `RunService`/`LocalPlayer`
      answers for D-5, and in "Clients and Servers" with two players: `live/`'s `carried`/`beside`
      check for #5, and for #10 a client that calls `nw.protocol()` first with one schema changed
      on the client only; for D-12 a `replicate` channel of three subjects, one naming a Part in
      `ServerStorage` — the other two track, the asks come 30, 60, 120 … ticks apart, and the subject
      arrives within the gap once the Part is parented into `Workspace` — then the same with
      `StreamingEnabled` and a Part past the radius, the measurement `WIRE-FORMAT.md` §5 still lacks.
      Added by the audit's phase 2: `live/`'s `skew` probe, written and never run — three players, the
      third with one field `t.i8`; its 32 first-frame unreliable sends must all be refused, and how
      many `tell` packets a stale client is handed before the answer is M6-32's window; the hello as its
      own `FireServer` call, `Driver.frame` under the real `PostSimulation` and its traceback, and every
      section that publishes and broadcasts in one frame (order and call count moved, `6bf1453`); the
      queue with real `Players` and `PlayerRemoving`; what the engine hands `OnServerEvent` for an
      argument it cannot marshal (`46d552d`); a real server `Destroy`, and a part streaming out and in,
      for the sweep's nil (`397f200`); `debug.info`'s source names in a package layout, which the line
      naming in `types_runtime` and `api_runtime` rests on (`632a1e2`, `daf9acb`); the `emptied` fuzz
      channel and `NOT_AN_INSTANCE` against a real non-Instance; the two shared-`Rejection` tests in
      `roblox_runtime` (`851148b`); `matrix_runtime`, which reaches `matrix_reject` through an untyped
      `require` measured only under lune, and the audience's weak set in a real place (`3d20d15`)
- [ ] Each issue closed on GitHub with its commit — the owner's call, at the push

## 7. Acceptance criteria

1. Every issue #2–#15 is closed by a commit on `develop` or has an entry in §9 saying why not.
2. Every behavioural fix has a test that was run against `d9f6185`'s code and failed; the report
   quoted in the commit or in §9 says what it printed.
3. `pwsh scripts/check.ps1` is green on the merged tree.
4. The Studio suite is green on the merged tree with zero console errors, and #5's two-player case
   delivers the packet behind the lost Instance on both clients.
5. No byte on the wire changes without a D-entry recording the owner's decision.

## 8. Risks

- **Twelve parallel changes, one merge.** Several touch the same files (`DESIGN-API.md`,
  `Observer.luau`, `api_ok.luau`, `tutorial_ok.luau`, `netweave.luau`). Mitigation: each worker was
  told which neighbour touches its files and to keep to its lines; the check runs on the merged tree,
  not only on each worktree.
- **Agents' reports are claims.** A worker's "confirmed to fail on the pre-fix code" is evidence only
  if it says what failed. Mitigation: the coordinator reads the diff, and the report quotes the
  failure; a report without one is sent back.
- **#5 may need a wire change** that an old peer cannot read. The protocol hash already makes two
  builds that disagree refuse each other at `protocol`, so the failure is loud; D-2 is what makes it a
  decision rather than a side effect.
