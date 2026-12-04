# Netweave Security & Correctness Report — M6

**Scope:** the whole of `src/` at commit `88e0252` on `develop` (2026-12-04, "Record D-13 and D-14 in
PLAN-M6, and what they found"), frozen as the branch `audit/m6-snapshot`, by area: the codec
(`src/codec/` and the runtime validation in `src/types/init.luau` that lowering relies on), the
transport (`src/transport/` and `src/api/Observer.luau`), replication (`src/replication/` and the
replicated paths of `Inbound`), the public API (`src/netweave.luau` and `src/api/`), the type layer
(the `t.*` constructors and their type functions, and the exported types of `src/netweave.luau` and
`src/api/`), and a tracker pass over everything earlier audits and `PLAN-M6` §6 left open. `tests/`,
`tools/` and `docs/` were read as evidence where a finding touches them and were not scopes of their
own, as they were in M4-1. The previous report (`SECURITY-REPORT-M4-1.md`) audited `7737e09`; 117
commits landed between the two, all of M5 and M6.

**Line numbers:** every `file:line` in this report is a line at `88e0252`, as the auditors and
verifiers wrote it. `develop` has since moved by the contract-header commits of `PLAN-M6` D-15, which
add comments and change no code line, so the numbers do not match the current tree; `git show
88e0252:<path>` does. None was re-derived for this report.

**Method:** two stages, neither with Roblox Studio.

1. **Six auditors**, all Claude Fable 5.2, ran in parallel, each on its own worktree of the snapshot:
   codec (effort xhigh), transport (xhigh), replication (high), api (high), types (medium), tracker
   (medium). A finding had to name a location, an actor and an input, and a wrong outcome — a throw on
   wire data, a batch lost to one packet, a value reaching a handler that its schema refuses, state
   wrong on one side with nothing said, a documented guarantee the code does not keep — with evidence
   marked *measured* (a probe and its output) or *inferred* (reasoning and sources). Style, naming,
   comment wording and preferred refactors went to a Notes section and are not counted. A documented
   decision is a finding only where its premise is wrong; a known defect was established from the code,
   not inherited, and marked `known`. Each auditor wrote a full report and, separately, the same
   findings as bare claims: id, location, actor and input, and a falsifiable outcome — no reasoning, no
   severity, no evidence.
2. **Four verifiers** (Fable 5.2, effort high), each on its own worktree, received only those claims
   and were told to refute each one with a probe of their own: CONFIRMED, PLAUSIBLE (cannot be run
   without Studio and the reasoning holds), or REJECTED (*does not reproduce*, *documented decision*,
   *not a wrong outcome*, *misread*), with their own severity, rated without seeing the auditor's. The
   owner asked for this second stage because auditors told to find bugs can report conventions and
   preferences as defects. `verify-1` took TRACK and API, `verify-2` TYPES and REPL, `verify-3`
   TRANSPORT, `verify-4` CODEC and DOC.

**The `DOC` claims** are twelve defects noticed by the workers who wrote the contract headers of
`PLAN-M6` D-15, not by an auditor: a header has to say what a function changes and what it raises, and
writing that down turned these up. Their line numbers were in a later tree, so they were given to
`verify-4` as claims naming the function (`_coordinator/doc-claims.md`), held to the same bar, and
located at `88e0252` by the verifier. Three workers wrote the headers, and
`_coordinator/contract-codec-report.md` records which claim came from which: the codec and types worker,
DOC-1, DOC-2, DOC-3, DOC-4, the first half of DOC-5 and the `check` half of DOC-6; the replication and API
worker, the second half of DOC-5, the rest of DOC-6, DOC-7, DOC-11 and DOC-12; the transport worker, DOC-7
(noticed by both), DOC-8, DOC-9 and DOC-10. A finding that rests on a DOC claim alone has no auditor's severity and no "a fix has to
guarantee" line, because no auditor wrote one; the same line is absent from the few known defects an
auditor re-established without writing one.

**Final severity** is the verifier's, because it was rated without seeing the auditor's. For a merged
group it is the highest verifier severity in the group. The auditor's is shown beside it wherever the
two differ, with the verifier's reason for the move.

**Baseline:** green. `pwsh scripts/check.ps1` printed `all 31 steps green` in every auditor's worktree
before any probe (48.2 s to 71.3 s). The Studio half (`tests/roblox_runtime.luau`) was not run.
**None of what follows is caught by the suite.**

**Evidence:** every probe and its output is archived read-only outside the repository, in a directory
named `netweave-audit-m6/`: `audit-<area>/REPORT.md`, `CLAIMS.md` and `probes/` for each auditor,
`verify-<n>/VERDICTS.md` and `probes/` for each verifier, and `_coordinator/` for the specifications
both stages were given and the DOC claims. A probe path below is relative to that directory. This
report is a synthesis of those files and re-ran nothing; every number in it is copied from one of them,
and where two disagree both are given.

## Severity
- 미미 — cosmetic, or a limit the documentation already states elsewhere
- 경고 — a real defect with a bounded blast radius, or a documented guarantee that is weaker than stated
- 위험 — a client can cause measurable harm without a game bug; a type hole lets untrusted data reach an authoritative function without a spelled-out cast; a checker passes on something that would silently remove a guarantee; a number the plans rely on cannot be reproduced from a committed artifact
- 중대 — a guarantee the library sells is broken, ordinary traffic is refused or lost, a test passes with the guard it claims to pin removed, or a claim in a results document is contradicted by its own artifact
- 심각 — remote code execution, cross-player data exposure, or authoritative state changed without a policy

The M4-1 rubric, unchanged. The auditors and verifiers were handed the same five lines without the two
clauses about plans and results documents, which no scope of this audit covers.

## Verdicts at a glance

| Area | Claims | Verifier | CONFIRMED | PLAUSIBLE | REJECTED |
|---|---|---|---|---|---|
| TRACK | 2 | `verify-1` | 2 | 0 | 0 |
| API | 11 | `verify-1` | 10 — API-5 for its lune half only | 0 — API-5's Studio half | 1 — API-9 |
| TYPES | 11 | `verify-2` | 10, then 11 | 1, then 0 — TYPES-8 | 0 |
| REPL | 11 | `verify-2` | 11 | 0 | 0 |
| TRANSPORT | 15 | `verify-3` | 14 | 0 | 1 — TRANSPORT-14 |
| CODEC | 7 | `verify-4` | 7 | 0 | 0 |
| DOC | 12 | `verify-4` | 12 | 0 | 0 |
| **Total** | **69** | | **67** | **0** | **2** |

As the verifiers wrote them the totals were 66 CONFIRMED, 1 PLAUSIBLE and 2 REJECTED. Two things moved
or qualify that:

- **TYPES-8** was PLAUSIBLE in `verify-2` only because the auditor's probe was not in the verifier's
  worktree. The coordinator ran `audit-types/probes/matrix.luau` from the archive and it printed `78 of
  130 disagree between V2 analysis and runtime`: 74 where analysis accepts and load refuses, and 4 where
  analysis reports and load accepts (#76, #77, #84, #106). None of the 78 is a channel that runs without
  a policy, a rate or an audience, so it is CONFIRMED as written.
- **API-5** is CONFIRMED for what runs under lune and PLAUSIBLE for the two things only Studio can show.
  It is counted once, as CONFIRMED, and its severity is conditional (M6-7).

By severity, the verifiers' own, per claim: 심각 2, 중대 7, 위험 7, 경고 34, 미미 17 — 67 claims.
**After merging: 54 findings — 심각 1, 중대 6 (one of them conditional on its Studio half), 위험 4,
경고 30, 미미 13.**

| # | Original ids | Final | Auditor's, where different | Known | One line |
|---|---|---|---|---|---|
| M6-1 | TRANSPORT-1, CODEC-1 | 심각 | | no | an `nw.observe` callback that yields: one player's batch read as another's |
| M6-2 | TRANSPORT-6 | 중대 | 경고 | no | an intent whose payload is `nil` is erased on both ends |
| M6-3 | REPL-1 | 중대 | | no | an element behind a hole in an exact array of optionals is never replicated |
| M6-4 | REPL-2, DOC-2 | 중대 | REPL-2 위험 | root: M4 #23 | a bare vector the writer accepts and the reader refuses starves its channel |
| M6-5 | REPL-3 | 중대 | 위험 | `PLAN-M6` §6, worse than written | a subject that is an unseen Instance stops the channel's other subjects |
| M6-6 | REPL-6, TYPES-1 | 중대 | REPL-6 경고 | no | a table- or buffer-valued subject never converges |
| M6-7 | API-5 | 중대, conditional | 경고 | no | a second module instance attaches a second endpoint to the same remotes |
| M6-8 | CODEC-2, TYPES-5 | 위험 | TYPES-5 경고 | no | a map or set under its declared minimum reaches the handler |
| M6-9 | CODEC-3 | 위험 | | reopens M4-1's pattern-cost finding | optional pattern items backtrack exponentially and the rule calls them bounded |
| M6-10 | TRANSPORT-2, API-1, TRACK-1 | 위험 | TRACK-1 경고 | in part, `PLAN-M6` §6 | an agreeing hello re-arms the hello and digest bound |
| M6-11 | TYPES-2 | 위험 | | no | a variadic handler carries an untrusted payload into `Trusted<T>` |
| M6-12 | CODEC-4 | 경고 | | no | `t.array(X, 0)` around an element with flag bits: the reader raises |
| M6-13 | CODEC-5 | 경고 | | reopens M4 #2 | a container that can only be empty passes `carriesNothing`: two bytes, 65,535 tables |
| M6-14 | CODEC-6 | 경고 | | no; class of M4-1's malformed pattern | two matcher limits raise on the receive path |
| M6-15 | TRANSPORT-3 | 경고 | | in part, `PLAN-M6` §6 | a peer-chosen namespace name is the peer's refusal reason from then on |
| M6-16 | TRANSPORT-4 | 경고 | | no | a client's first `unreliable` sends leave before its hello |
| M6-17 | TRANSPORT-5 | 경고 | | no | the listener-less queue is one ring for all senders |
| M6-18 | TRANSPORT-7 | 경고 | | no | D-12's doubling gap restarts whenever the kept-back set empties |
| M6-19 | TRANSPORT-8 | 경고 | | no | "in the order they were sent" is not kept across destinations, nor for an intent |
| M6-20 | TRANSPORT-9, API-11 | 경고 | API-11 미미 | M4 #13 | a nested `Observer.emit` overwrites the record |
| M6-21 | TRANSPORT-11 (first half), TRACK-2 | 경고 | 미미, both | no | a change packet is not checked to end where its length says |
| M6-22 | TRANSPORT-12, DOC-7 | 경고 | TRANSPORT-12 미미 | no | a held intent the schema refuses raises in the frame step |
| M6-23 | TRANSPORT-13 | 경고 | 미미 | M4 #75 | a client asks for a channel again once per refused change |
| M6-24 | TRANSPORT-15, DOC-8 | 경고 | TRANSPORT-15 미미 | no | a non-buffer first argument is dropped with no report |
| M6-25 | REPL-4 | 경고 | 위험 | `PLAN-M6` §6, one more route | past `baselinesPerClient` a removal never reaches the client |
| M6-26 | REPL-5 | 경고 | | no | the kept-back ask costs what the documents say only at zero latency and equal tick rates |
| M6-27 | REPL-7 | 경고 | | `PLAN-M6` §6 | a patch in flight is accepted as a whole value, with defaults |
| M6-28 | REPL-8 | 경고 | 미미 | route past M4 #24's gate | a NaN in a checked field is tried and reported per recipient per tick |
| M6-29 | REPL-9 | 경고 | 미미 | no | two store keys that are one `f32` are one subject on the client |
| M6-30 | API-2 | 경고 | | no | `nw.all` admits a truthy `ok` that is not `true` |
| M6-31 | API-3 | 경고 | | no | a server stage that raises does not fail the seal |
| M6-32 | API-6 | 경고 | | no | a stale client is handed the server's packets mis-decoded until the hello is answered |
| M6-33 | TYPES-3 | 경고 | | no | `nw.allow(value)` replaces the payload under a `Trusted<T>` type |
| M6-34 | TYPES-4, DOC-3 | 경고 | | no | `t.optional(T, default)` accepts a default `T` refuses |
| M6-35 | TYPES-6 | 경고 | | M4 #43, recorded closed | a policy written for another payload attaches cleanly |
| M6-36 | TYPES-7 | 경고 | 미미 | M4 #40 and an M4 "nice to have" | a hand-written audience table whose `scope` and `kind` disagree |
| M6-37 | TYPES-8 | 경고 | 미미 | M4 #41 | analysis and load disagree on 78 of 130 declarations |
| M6-38 | TYPES-9 | 경고 | 미미 | (b): M4 #40 | two valid declarations fail analysis with a raw type-function message |
| M6-39 | DOC-10 | 경고 | — | no | a departed player's handlers run after `forget` |
| M6-40 | DOC-11 | 경고 | — | no | the server's first frame seals the protocol |
| M6-41 | DOC-12 | 경고 | — | no | an observer that raises is swallowed with nothing said |
| M6-42 | CODEC-7, REPL-10, TRANSPORT-11 (second half) | 미미 | | `PLAN-M6` §6 | a change packet's overstated instance count is not detected |
| M6-43 | TRANSPORT-10, DOC-9 | 미미 | | no | a `RESYNC` arriving at a client raises in the read phase |
| M6-44 | REPL-11 | 미미 | | `PLAN-M6` §6 | a required field set to nil in a patch raises in the VM's words |
| M6-45 | API-4 | 미미 | 경고 | no | `burst` has no upper bound and no lint |
| M6-46 | API-7 | 미미 | | no | `nw.namespace` accepts a name the digest cannot carry |
| M6-47 | API-8 | 미미 | | M4 #9 | `nw.internal` is typed, needs no cast, and is unfrozen |
| M6-48 | API-10 | 미미 | | M4 #16 | a declaration that fails half way leaves its channels claimed |
| M6-49 | TYPES-10 | 미미 | | documented | old solver: the recorded numbers are stale |
| M6-50 | TYPES-11 | 미미 | | M4-1 #38's residue | the `PayloadOf` docstring prescribes a spelling that does not resolve |
| M6-51 | DOC-1 | 미미 | — | no | `t.vector3` accepts a hand-built component table |
| M6-52 | DOC-4 | 미미 | — | no | three reader refusals build their reason per packet |
| M6-53 | DOC-5 | 미미 | — | no | two bad arguments raise in the VM's words |
| M6-54 | DOC-6 | 미미 | — | partly, M4-1 | declaration errors name a line inside `src/`, a wrong line, or none |

## Merging

Twenty-five claims describe twelve defects between them. Each group is reported once, with every
original id and every auditor's and verifier's severity in the finding.

| Finding | Claims | Why it is one defect |
|---|---|---|
| M6-1 | TRANSPORT-1, CODEC-1 | the same `xpcall` at `Observer.luau:384` inside the read phase, the same module-global reader |
| M6-10 | TRACK-1, API-1, TRANSPORT-2 | the same clear at `Protocol.luau:554-558`; the three sets of numbers differ only by rig |
| M6-6 | TYPES-1, REPL-6 | the client keys a baseline by a table it decodes afresh; `verify-2` says so in both rows |
| M6-8 | TYPES-5, CODEC-2 | checked: both cite the map reader's assignment (`Serdes.luau:3511-3513`, `:3512`) and both name the two routes, a repeated key and an absent optional value. CODEC-2 is the wider as written — ranged counts, a zero-entry result, the endpoint, the replicated reader; TYPES-5 as written is the exact-count form at the codec, and `verify-2` widened it to the ranged forms and the endpoint |
| M6-4 | REPL-2, DOC-2 | DOC-2 is the writer and reader disagreeing; REPL-2 is what that costs a replicated channel. Root: M4 #23 |
| M6-42 | REPL-10, CODEC-7, TRANSPORT-11's second half | the change branch tests "more Instances than counted" only; `PLAN-M6` §6 |
| M6-21 | TRACK-2, TRANSPORT-11's first half | the same branch never compares the cursor with the packet's end |
| M6-20 | TRANSPORT-9, API-11 | M4 finding 13, re-measured twice |
| M6-43 | TRANSPORT-10, DOC-9 | `resyncs[sender] = seen` with a client's nil sender |
| M6-22 | TRANSPORT-12, DOC-7 | `pacer.tick()` unguarded in front of `outbound.flush()` |
| M6-24 | TRANSPORT-15, DOC-8 | `Link`'s `type(packed) == "buffer"` with no other branch |
| M6-34 | TYPES-4, DOC-3 | **merged by this report, not in the coordinator's list**: the same function, `checkDefault`, and the same declaration |

**One claim is split.** TRANSPORT-11 states two things — a change packet with bytes left over, and one
with an overstated instance count — which `verify-3` confirmed together at 미미. The first half is
M6-21, where `verify-1` rated TRACK-2 경고; the second is M6-42. Both are the same missing signal
(`Sink.change` does not say whether it read to the end) and each cross-references the other.

**Kept apart, on purpose:**

- **M6-31 and M6-40** (API-3, DOC-11) both concern the server's protocol seal, by different triggers: a
  stage that raises at the seal, and the first frame sealing before any packet. Two findings,
  cross-referenced.
- **M6-16 and M6-32** (TRANSPORT-4, API-6) are a stale peer's packets decoded before a hello is judged,
  in opposite directions with different mechanisms.
- **M6-4, M6-5 and M6-6** share one mechanism — a refused change gives up the whole channel, and M6-23
  multiplies the asks — with three triggers and three fixes at the trigger.
- **M6-26 and M6-18** (REPL-5, TRANSPORT-7) are both D-12's back-off outside the case it was measured
  in: latency and tick rate in one, an alternating value in the other.
- **M6-15 and M6-10**: the peer-chosen namespace name holds without the re-arm; the re-arm removes its
  last bound.
- **M6-29 and M6-6**: two keys that become one, where M6-6 is one key that becomes many.

## Findings — 심각

### M6-1 [심각] An `nw.observe` callback that yields lets one player's batch be read as another player's
- Ids: TRANSPORT-1, CODEC-1. Severity: 심각 from both auditors and from both verifiers (`verify-3`, `verify-4`). Both verifiers add the same condition: if the owner rules that a yielding observer is a game bug, this is 중대 and the documents have to say so.
- Evidence: measured under lune, four probes by four agents. Inferred: that Roblox resumes a remote callback parked inside `xpcall` as lune does, and that a second `OnServerEvent` runs while the first is parked — the premise `Inbound.luau:279-284` states itself.
- Known: no. No document says an observer must not yield (`verify-4`: `grep -i "observer.*yield"` over `docs/`, `src/` and `tests/` is empty), while `PLAN-M5` phase 7 detects a handler that yields.
- Location: `src/api/Observer.luau:384` (`xpcall(observer, report, record)` — game code, and `xpcall` is yieldable), reached from `src/transport/Inbound.luau:400-402` (`report`) by every refusal of the read phase started at `:1537`; the reader it interrupts is module state, `src/codec/Buffer.luau:56-72`, replaced whole by `beginRead` (`:974-987`); the resumed reader continues at `src/transport/Batch.luau:1036-1039`. The premise it breaks is written twice: `Inbound.luau:289-292` ("The read phase calls no game code and therefore cannot yield") and `:347-353`.
- Actor and input: a game whose observer yields — `task.wait`, a DataStore write, an HTTP post — and two players. One batch holds a packet the read phase refuses (a second packet on a `rate = 1` signal is enough); the other batch arrives while the observer is parked. Either player can be the hostile one.
- Wrong outcome: the second batch's `beginRead` replaces the buffer and cursor. The first read resumes at offsets computed for its own batch inside the other batch's bytes and decodes what is there, with `sender` still the first player: a command only B sent runs a second time with `ctx.player = A`, through A's policy and A's budget, and A's own remaining packets are neither delivered nor reported. With chosen bytes (CODEC-1's second scenario) an ordinary `note` from the hostile client, whose text holds the four bytes of a `pay` packet, is dispatched to the `pay` command as the honest player. `Inbound.luau:275-286` calls this "the worst shape a networking bug can take" and says it is closed structurally.
- Probes: `audit-transport/probes/observer_yield.luau` — `payments dispatched with ctx.player = alice, who sent none: 1`, `alice's own pings (11, 12) delivered: 0 of 2`. `audit-codec/probes/observer_yield.luau` — `PAY handler: ctx.player=alice amount=60000 to=66`, from mallory's bytes. `verify-3/probes/t01_observer_yield.luau` — `act delivered as alice with bob's values (78/79): 2`, `act delivered as alice with her own values (11/12): 0`. `verify-4/probes/codec1.luau` — both forms; its control, the same two batches with an observer that does not yield, delivers `ctx.player=A amount=5 to=2`.
- Verifiers: confirmed as written. `verify-3`: it is symmetric — whichever batch has a refusal in its read phase resumes onto the other's bytes. `verify-4`: it does not need an attacker; two honest batches interleave the same way.
- A fix has to guarantee: no game code runs between a batch's `beginRead` and the end of its read phase — or the reader's state is per batch, or a reader that resumes can tell the cursor is no longer its own and stops with a report. And a test whose observer yields on a read-phase refusal, with two senders, confirmed to fail before the fix.

## Findings — 중대

### M6-2 [중대] An intent whose payload is `nil` is erased by the tables that hold it, on both ends
- Ids: TRANSPORT-6. Severity: 중대 (`verify-3`); auditor 경고. Why it moved: "ordinary traffic on a legal declaration, lost silently: a server never learns 'no target any more'" — and a top-level optional payload is a tested shape (`tests/api_ok.luau:428`). The blast radius is that one shape.
- Evidence: measured. Known: no.
- Location: server, `src/transport/Inbound.luau:1283-1298` — `byPlayer[sender] = value` at `:1295` deletes the entry when `value` is nil, and the delivery loop at `:1677-1695` walks what is left. Client, `src/transport/Pacer.luau:92-96` — `held[channel] == nil` is the test for "nothing held", so a held nil re-inserts the channel into `waiting` on every send, and `tick` (`:101-112`) pushes one stale nil per duplicate.
- Actor and input: an honest game. `nw.intent({ data = t.optional(t.u8), rate = 30 })`; the client sends `7`, then `nil` ("released"), then `9` and `nil` in one frame.
- Wrong outcome: the server's handler is called for `7` and never again — the `nil` is not delivered, and the `nil` behind a `9` in the same tick erases the `9` as well; zero reports; the same frames on a signal deliver `7, nil`. On the client, over its rate, five held sends of `nil` and then one of `8` go out as `8, nil, nil, nil, nil, nil`: the last value the server is sent is not the last the game sent.
- Probes: `audit-transport/probes/intent_nil.luau` — `the intent's handler saw:  7`, `the last value the server is sent: nil; the last value the game sent: 8`. `verify-3/probes/t06_optional_intent.luau` — `server handler calls: 1: aim(7)`, `reports: 0`; control with `t.u8`: `3: plain(7) plain(0) plain(0)`.
- A fix has to guarantee: "a value is held" is not represented by the value being non-nil, on either end — or the declaration refuses an intent whose payload can be nil.

### M6-3 [중대] An element behind a hole in an exact array of optionals is never replicated, and nothing says so
- Ids: REPL-1. Severity: 중대 from the auditor and from `verify-2`.
- Evidence: measured; the auditor confirmed the cause by a mutation, then reverted it. Known: no. Same family as M4-1's "Arrays of optionals are measured with `#`", which was closed in the codec and in `Tick.snapshot` (`Tick.luau:229` walks `shape.count`) and not here.
- Location: `src/replication/Delta.luau:219` (`#a ~= #b`) and `:223` (`for index = 1, #a`) in `sameFor`'s array branch, consumed by `buildDiffer` at `:412`.
- Actor and input: an honest game. `data = t.struct({ hp = t.u8, slots = t.array(t.optional(t.u8), 4) })` — the exact length is what `t.array` requires for an array of optionals (`src/types/init.luau:1827`). The game builds the value by assignment, `slots[1] = 1; slots[4] = 5`, so `#slots` is 1, and later writes `slots[4] = 6`.
- Wrong outcome: `Tick.moved` sees the change; `Delta`'s comparison walks to the border and answers "the same", so no packet is written. The client keeps `slots[4] = 5` for as long as the border stays where it is, with no report on either side, and the tick attempts the encode again every frame for every recipient. The arrival is right, because the snapshot path walks the declared count; only the change is lost.
- Probes: `audit-replication/probes/holes.luau` — `slot 4 := 6        server: hp=10 slots=[1,nil,nil,6] | client: hp=10 slots=[1,nil,nil,5] | bytes down 0 | attempts 2`, `rejections: 0`; and unaimed, `converge.luau 40 slots`: 3 of 800 (client, subject) pairs disagree at rest, 0 of 800 without the field. `verify-2/probes/repl1.luau` — `after slots[4] = 6, 100 frames: 0 bytes written, listener calls = 0, client slots[4] = 5, encode attempts = 100, resyncs = 0`; `repl1_many`: three recipients, 150 encode attempts.
- Verifier: as written. The trigger is narrow — a fixed array of optionals, built by assignment, with a hole before the changed slot — "and that shape is what an inventory or an equipment bar is".
- A fix has to guarantee: for every array the schema gives an exact length, `Delta`'s equality visits every declared position, the same positions the writer and `Tick.snapshot` visit, with no reading of `#`. And a test that fails on the current code: a value built by assignment whose changed element is past the border.

### M6-4 [중대] One value the writer accepts and the reader refuses stops a replicated channel for every recipient
- Ids: REPL-2, DOC-2. Severity: 중대 (`verify-2`, on REPL-2); `verify-4` rated DOC-2, the codec half alone, 경고 ("a game bug starts it"); auditor 위험 for REPL-2. DOC-2 is from the codec contract-header worker. Why it moved: "A zero facing for an idle character and a NaN from a division are ordinary game bugs, and the cost lands on the other nineteen."
- Evidence: measured under lune on a stand-in `Vector3` — the auditor's is `@lune/roblox`'s, `verify-2` ran the native `vector` type and `@lune/roblox`'s with the same counts, `verify-4`'s computes `Magnitude` and nothing else. The refusals are the library's own lines. Bare `t.cframe` is inferred (`Serdes.luau:2059-2148` writes with no finiteness check, `:3693` and `:3748` refuse). A real `Vector3` and `CFrame` need Studio.
- Known: the root is M4 finding 23 (datatype writers accept NaN and non-unit values), open for the bare vectors, `t.cframe` and `t.color3`, and rated 경고 there on what `nw.validate` brands; the tracker re-measured the writer half (`audit-tracker/probes/rows_b.luau x`). What it does to a replicated channel is recorded nowhere.
- Location: the cause, `src/codec/Serdes.luau:2031-2050` (the bare `t.vector3` / `t.unitVector3` writer: three `f32` writes, no check) against the readers at `:3640`, `:3659` (non-finite) and `:3647`, `:3671` (not a unit vector). The effect, `src/transport/Inbound.luau:1416-1420` (a refused change gives up the whole channel; `desync` at `:424-462` clears every baseline the client holds for it), `:1162-1240` (the server answers once per `resyncTicks`), `src/replication/Tick.luau:484` (a NaN never compares equal, so it is written again every tick).
- Actor and input: an honest game with one bad value in its own state: `at = Vector3.new(0/0, 0, 0)` on `t.vector3`, or the zero vector — or `{ X = 400, Y = 0, Z = 0 }` — on `t.unitVector3`, in one of twenty subjects.
- Wrong outcome: `codec.check` calls the value conforming and the writer sends it; every reader refuses it. On a replicated channel each client then clears every baseline it holds for the channel and asks again; every patch for every other subject is refused for having no baseline, each with its own ask and its own report; the server's answer, one per window, carries the bad value again. Healthy subjects update about once per `resyncTicks` for as long as the value stays. Other channels are untouched and it recovers the frame the value is repaired.
- Probes: `audit-replication/probes/poison.luau` (two clients) — `one NaN on subject 1: alice asked 5810 times | frames alice's listener was behind on a healthy subject: 290/300 (subject-frames 5510) | control channel behind: 0 | reports 23238`. `verify-2/probes/repl2.luau native` — `healthy 19: listener calls = 196 …, frames behind the server = 290`, `RESYNC packets sent = 5804 (19.346666666666668 per frame), bytes down = 78380`, against 29,200 bytes per 120 healthy frames. `verify-4/probes/doc2.luau` — `codec.check: nil`, then `codec.read of those bytes: ok=true value=nil failure=vector3 is not a unit vector`.
- Verifiers: as written. The auditor measured the zero unit vector as position-dependent (first subject in the batch: 30 asks, 1 of 300 frames behind; last: 5,502 and 289); `verify-2` saw the full cost without that condition (196 calls, 290 frames, 5,804 RESYNC). The auditor's contrast holds: a NaN in a field whose *writer* checks (`t.f32`) costs that one subject.
- A fix has to guarantee: either no value leaves the server that the client's reader refuses — the writer and the reader agree for every type, which is M4 #23 — or a change the client refuses costs that subject and not the channel. The first without the second leaves M6-5 standing; the second without the first leaves one subject wrong and loud.

### M6-5 [중대] A subject that is itself an unseen Instance stops the channel's other subjects
- Ids: REPL-3. Severity: 중대 (`verify-2`); auditor 위험; the tracker auditor, rating the same `PLAN-M6` §6 item, 경고. Why it moved: "Reachable by an honest game with streaming on, which is why it is 중대 although it is recorded."
- Evidence: measured.
- Known: `PLAN-M6` §6, first entry ("Not for a subject that is itself an unseen Instance"); `DESIGN-API.md:486`, `WIRE-FORMAT.md:613`. Worse than written: the entry costs it as its ancestor, "the server resends every subject, once per `resyncTicks`".
- Location: `src/transport/Batch.luau:969-972` (the subject fails to read, `sink.refuse`), `src/transport/Inbound.luau:1494-1496` (`refuse` on a replicated channel gives the channel up), `:424-462`.
- Actor and input: an honest game with streaming on. `subject = t.instance`, ten subjects, two required fields in the data, every subject changing every frame; one of the ten Instances is nil in the client's sidecar.
- Wrong outcome: every frame the unseen subject's change is refused, the client clears the channel and asks, and the patches for the nine subjects it can see are refused for having no baseline. Their listener is called about once per window. With the store at rest (the tracker's run) each cycle still re-delivers every visible subject to the game's listener.
- Probes: `audit-replication/probes/unseen.luau 1 0`, part B — `B subject 1 of 10 is an unseen Instance: 300 server frames | asks 2620 | frames a healthy subject was behind 290 (longest run 29) | reports 5239`. `verify-2/probes/repl3.luau 4` — `alice: frames behind on a subject she can see = 290, RESYNC packets = 2907`, `bob  : frames behind = 0, RESYNC packets = 0`. `audit-tracker/probes/m6_open.luau a` (store untouched, 1,200 frames, `resyncTicks = 30`) — alice asks again 41 times, her listener is called 41 times for the visible subject, 656 bytes down against 16 to bob.
- Verifier, wider: position in the batch is not a condition (`repl3 1`: 290 frames and 2,910 RESYNC; `repl3 10`: 289 and 2,901). The auditor saw nine of ten positions give that shape and the one the server writes first give 20 asks and 1 frame behind. The auditor's probe note stands: the schema needs two required fields with one at rest, because with one every patch is accepted as a whole value (M6-27) and the other subjects appear to keep up.
- A fix has to guarantee: a change whose subject cannot be read costs the client nothing it held for other subjects. Both options `PLAN-M6` §6 names would do it — a "this change is whole" bit, or a subject in `RESYNC`'s body — and both are D-2 questions; the status quo is not "one resend per window" and should not be costed as that when choosing.

### M6-6 [중대] A table- or buffer-valued `replicate` subject is accepted and never converges
- Ids: REPL-6, TYPES-1. Severity: 중대 (`verify-2`, both); the types auditor 중대, the replication auditor 경고.
- Evidence: measured. Inferred: whether `t.cframe` and `t.color3` subjects compare by value as table keys in Roblox.
- Known: no.
- Location: accepted at `src/api/Channel.luau:1213` (`subject = requireType(raw, "subject", "replicate")`, no kind check; `:530-541`, `ReplicateSubject` types any descriptor; the constructor is `:1196-1257`). Keyed at `src/transport/Inbound.luau:1392` (`store.of(sender, channel, subject)`) and `src/replication/Baseline.luau:191-255`. `tests/protocol_runtime.luau:1766` declares a struct subject, for the hash only; no test replicates through one.
- Actor and input: an honest game. `subject = t.struct({ … })`, `t.array(…)` or `t.buffer(…)`, and a value with one required field at rest and one changing every frame.
- Wrong outcome: analysis and load both accept it. The client keys its baselines by the decoded subject and each decode is a new table, so every patch after a snapshot patches "a subject this endpoint has no baseline for". The client asks every frame; the server honours one ask per window. The listener is called only on whole resends, each time with a subject key it has never seen, so a mirror keyed by subject grows and a removal never finds its key. The same hazard is the stated reason `t.map` refuses these kinds as keys (`src/types/init.luau:1901-1903`).
- Probes: `audit-types/probes/subject_kinds.luau` (`subject_kinds.out`) — struct: 11 listener calls, 11 distinct keys, last value 272 against the server's 300, 289 client resyncs; `t.u16` control: 300, 1, 300 of 300, 0. `audit-replication/probes/subjectkey.luau 2` — `struct { zone, id }     : 3 subjects on the server | distinct subjects in the listener's mirror 9 | listener calls 9 | asks in 60 frames 174 | reports 347`. `verify-2/probes/types1_run.luau` — `300 frames: listener calls = 11, distinct subject keys handed to it = 11`, `RESYNC packets = 289`.
- Verifier, narrower: the outcome as claimed needs a required field that does *not* move, so that the patch is partial. Where every required field moves each frame the patch is accepted as a whole value (the reader rule of M6-27) and the numbers invert — 300 calls, 300 distinct keys, 0 RESYNC — with the values right and the key a different table on every call, and the client's baseline store one entry larger per packet (`verify-2/probes/noticed.luau`: 300 held after 300 frames for one subject).
- A fix has to guarantee: every subject kind a declaration accepts is one whose decoded value finds the baseline the previous decode stored — refused at declaration with the fix named, and in the type — or both ends key a subject by something the wire determines.

### M6-7 [중대, conditional on its Studio half] A second module instance attaches a second endpoint to the same remotes, and a client is cut off by its answer
- Ids: API-5. Severity: 중대, conditional (`verify-1`); auditor 경고, "rated on the inference". Why it moved: "If the engine does what the code reading says, every client loses every server-to-client packet for the session, with a reason telling it to redeploy, in a place whose only fault is that something required the package a second time. Under lune the mechanism is shown end to end; the precondition is not."
- Evidence: the two-endpoint behaviour is measured under lune (CONFIRMED). That Roblox hands both module instances the same remotes, and that a `Script` under an `Actor` gets its own instance, is PLAUSIBLE and not run.
- Known: no. Nothing under `docs/` or `src/` mentions an Actor or a second copy.
- Location: `src/netweave.luau:115-117` (`if live() then Driver.install() end`, once per module instance), `src/api/Transport.luau:48` and `:58-70` (the guard and its module-local), `src/transport/Link.luau:57-62` and `:79-83` (a server reuses the folder and remotes it finds by name).
- Actor and input: an honest game in which netweave is loaded a second time on one side — two copies of the package in one place, a script under an `Actor`, a plugin requiring game modules during a playtest. The second requirer need not declare anything.
- Wrong outcome: the "already installed" guard never fires, because the second instance has its own `driver`. On a server the second endpoint connects to the same `OnServerEvent`, seals an empty protocol (hash `0x811c9dc5`), finds every client's hello wrong and answers; the client, which agrees with the real endpoint, records the server as refused and drops every server packet from then on at `protocol`. Client-to-server traffic keeps working. Nothing on the server reports anything.
- Probes: `audit-api/probes/second_endpoint.luau` — `server events the client's listener received: 0 of 10`, `refused on the client at protocol: 12`. `verify-1/probes/api5.luau` — `second copy installs its transport: true — no "a transport is already installed"`, `events broadcast by the first endpoint: 10; reached the client's listener: 0`.
- Verifier: one correction to the wording — the *report* names `0x811c9dc5`; the verdict the client goes on holding is rewritten by the digest behind it and reads `this peer declares a namespace "game" that the peer does not`.
- Inferred by the auditor, not run: where the second instance does declare the game's namespaces the hashes agree and the damage moves — every inbound packet admitted against a second budget and queued to `QUEUE_FULL`, every query answered a second time with `UNHANDLED` (`Inbound.luau:1273-1277`).
- A fix has to guarantee: one endpoint per DataModel side per pair of remotes, decided by something both instances can see, with the second require either refused loudly at load or left without a transport — never answering peers.

## Findings — 위험

### M6-8 [위험] A map or set under its declared minimum reaches the handler
- Ids: CODEC-2, TYPES-5. Severity: 위험 (`verify-4` on CODEC-2, `verify-2` on TYPES-5); the codec auditor 위험, the types auditor 경고. Why TYPES-5 moved: "the sender is a client, no game bug is needed, the value reaches a command handler as `Trusted`, and the suite's own invariant … passes while it is false".
- Evidence: measured. Known: no. New in M6, with D-9's count ranges (issue #3).
- Location: `src/codec/Serdes.luau:3453-3518` (`mapReader`): the count is checked once, as claimed, by `lengthReader` (`:381-405`), and `:3512` assigns `result[entryKey] = entryValue` with no test that the key is new or the value is there. The promises: `src/types/init.luau:1871` and `:1874-1876`, `docs/DESIGN-API.md:286-288`, and `Serdes.luau:4022-4023`, "a payload that decoded is valid by construction".
- Actor and input: a hostile client, on any client-to-server channel whose schema holds a `t.map` or `t.set` with a minimum or an exact count. Against `nw.command({ data = t.map(Slot, t.u8, 6), … })` with `Slot` an enum of six: the batch `01 <id> 0c 00 0b 00 0c 00 0d 00 0e 00 0f 00 10`, six entries all keyed `a`. An honest writer cannot produce it. The second route needs no repeat: an entry whose optional value is absent assigns nil.
- Wrong outcome: the handler, typed `Trusted<T>`, is called with `{ a = 16 }` — one entry of a map declared to hold exactly six. Nothing is reported. The channel's own `codec.check` refuses that table and its own writer raises on it. The upper bound holds; only the minimum is reachable.
- Probes: `audit-codec/probes/map_duplicates_e2e.luau` — `handler was called with {a=16} — 1 entry`, `the channel's own codec.check on what the handler was given: [netweave] map must hold exactly 6, got 1`; `schema_fuzz.luau`, default seed: of 130,729 accepted reads over 1,422 random schemas, 1,065 are maps or sets the schema's own `check` refuses for their count; `delta_fuzz.luau`: the replicated reader inherits it, 246 of 70,589 accepted applies on seed 2. `audit-types/probes/misc_rt.luau` — "258 accepted mutations hold fewer than the 2 entries declared; of those, 258 are refused by the same schema's check". `verify-2/probes/types5_e2e.luau` — `handler: slots holds 1 entry (declared exactly 2), tags holds 1 (declared exactly 3)`, `(no reports)`. `verify-4/probes/codec2.luau` — `t.map(t.u8, t.optional(t.u8), 2, 4) on 01 07 00 08 00 09 00`: `entries=0`.
- Why the suite is green: `tests/fuzz_runtime.luau:406-415` asserts exactly this invariant and its only map (`:144`) declares no minimum; `tests/hostile_runtime.luau:709` tests a duplicate only as the entry past the key's cardinality.
- A fix has to guarantee: a reader never returns a map or set whose entry count is outside the declared range — on the plain reader and through `Serdes.nodeCodec` — and the fuzz invariant generates a container with a minimum.

### M6-9 [위험] The pattern cost rule counts `*`, `+` and `-` and calls `?` bounded; optional items backtrack exponentially, and the rule's own refusal recommends them
- Ids: CODEC-3. Severity: 위험 from the auditor and from `verify-4`.
- Evidence: measured. The times are one machine's; the ratio between rows is the finding.
- Known: it reopens M4-1's 위험 pattern-cost finding, recorded closed at `PLAN-M4.md:1043` ("`t.string` pattern cost | closed, phase 2 (6465deb): `max^k ≤ 2^16`"), by a route the fix calls safe.
- Location: `src/types/init.luau:785-787` ("`?` is bounded"), `:872-877` (only `*`, `+`, `-` increment `unbounded`), `:1012-1022` (the rule; its message at `:1020-1021` says to rewrite as "a character class with a count, `[%w]?[%w]?`"). The matcher runs on the peer's string at `src/codec/Serdes.luau:3557`.
- Actor and input: a game declares a short optional-character field the way the message says to, `t.string(0, 40, { pattern = string.rep("%w?", 24) })`. A hostile client sends 24 bytes: 23 letters and `!`.
- Wrong outcome: one 24-byte string costs a fraction of a second of the server's frame before it is refused, the cost roughly quadruples for every two items added, and it is charged as one packet against `rate`. `PATTERN_STEPS` bounds `max^k` for k unbounded items (`:763-770`); a run of n optional items over a string that fails at its end costs about 2^n whatever `max` is, and k is 0. `max` here is 40, so the declaration admits n = 40.
- Probes: `audit-codec/probes/pattern_cost.luau` — `n=24: declared ok; honest 24-byte string 0.006 ms; hostile 24-byte string    393.35 ms (x3.5)`. `verify-4/probes/codec3.luau` — `n=24 …  fastest 0.253599 s  slowest 0.324086 s  x3.0 over n-2  x4561 over n=12`; control, 24 matching bytes: 0.000003 s.
- Verifier: as written. The game has to have declared such a pattern, "but … `t.string`'s own refusal [recommends] that shape, so it is not a game bug".
- A fix has to guarantee: the bound the declaration enforces holds for every pattern it admits — optional items counted — and no refusal message recommends a spelling with the cost it is refusing. A test: the worst string at `max`, under an accepted pattern, inside a stated budget.

### M6-10 [위험] A hello that agrees re-arms everything a mismatched hello costs, so the hello-flood bound and the digest bound are one packet wide
- Ids: TRANSPORT-2, API-1, TRACK-1. Severity: 위험 (`verify-1` on TRACK-1 and API-1, `verify-3` on TRANSPORT-2); the api and transport auditors 위험, the tracker auditor 경고. Why TRACK-1 moved: "A client causes it with no game bug, in one batch, outside every budget (`admit calls=0`) … It is the cost `Protocol.luau:566-569` says was measured and closed in M3 phase 9, reachable again. The answers go back to the sender, not to other players, and nothing is delivered or mis-decoded, which is why it is not higher."
- Evidence: measured, five probes.
- Known: in part. `PLAN-M6` §6 lists the raw namespace name as "bounded, once per refused peer"; that bound is what fails. The tests that pin it (`tests/hostile_runtime.luau:1696-1740`, `:2041-2122`; `tests/protocol_runtime.luau:858-868`) flood with hellos that all disagree, which is the one sequence the bound holds for.
- Location: `src/api/Protocol.luau:554-558` (the tracker auditor writes `:550-556`): a matching hash clears `refusals[key]` and `named[key]`, against the bound stated at `:560-578` and enforced at `:576`; the answer at `:592-594`; the digest's once-only mark at `:623-630`. Reached from `src/transport/Inbound.luau:1095-1108` (`sink.hello`) and `:1123-1142` (`digest`), both read before any budget (`src/transport/Batch.luau:746`; `sink.admit` is at `:930`); the answer is written at `src/transport/Driver.luau:170-173`, a hello and the full digest (`Outbound.luau:460-470`).
- Actor and input: one client, one reliable batch of N × (a hello whose hash is wrong[, a digest], a hello carrying the server's hash). The server's hash is not secret: its own answer carries it.
- Wrong outcome: every pair is a first mismatch again — a fresh reason string, an observer report into game code, a hello plus the server's whole per-namespace digest written back, and every digest behind a wrong hello decoded and compared — outside `rate`, `burst`, `pendingPerBatch` and every other declared limit. The peer ends the batch agreed, so nothing about it stays refused.
- Probes, whose byte figures differ with the rig's namespace names: `audit-tracker/probes/hello_cycle.luau` — `300 x [wrong hello, right hello] in one 4201-byte batch: announces 300, bytes down 48901, reports 300, distinct reasons 300`, against `control, 300 wrong hellos in one 2101-byte batch: announces 1, bytes down 164, reports 1` (ten namespaces, 11.6x). `audit-api/probes/hello_alternation.luau` and `audit-transport/probes/hello_toggle.luau` (twenty namespaces) — 2,101 bytes in, 150 answers, 45,451 bytes out (21.6x); 14,000 alternating hellos, 98,001 bytes in, 2,121,001 out, 7,000 reports. `verify-1/probes/track1_api1.luau` — `batch=4201B announces=300 protocol reports=300 distinct=300 all reports=300 admit calls=0 out=8101B`; `track1_scale.luau`, twenty namespaces × 300 cycles: 4,201 bytes in, 90,901 out (21.64). `verify-3/probes/t02_hello_rearm.luau` — `N=150 pairs agree/mismatch, 20 namespaces    : batch 2101 B, …; announce x150; answer 39301 B in 1 remote call(s)`, and 24,451 B with names of two and three characters.
- Verifiers' corrections: "300 distinct reason strings" is the attacker's choice, not a property — one repeated wrong hash gives one string, and the announces and reports are 300 either way (`verify-1`). The byte figure is a property of the namespace names: each answer is `12 + Σ(5 + #name)` bytes, so the transport claim's "more than 40,000 bytes" needs names averaging 7.75 characters or more (`verify-3`). The re-arm re-opens the digest too: 100 triples decode 100 digests, against `Protocol.difference`'s stated bound of one per refused peer.
- Consequences measured beside it: the peer-chosen namespace name reaches every observer once per cycle (M6-15); and every control refusal shares the console key `?`/`protocol`, so one batch spends the server's `repeatsPerDiagnostic` allowance and a later honest deploy-skew mismatch prints nothing. Both verifiers note that three stale clients do that with no attack and that the suppression is a documented decision (`Observer.luau:272-289`); what this defect adds is one client doing it alone.
- Null result beside it (transport auditor): the CPU side is not the problem — a digest at its 1,024-name bound re-decoded 20 times cost 41–50 ns per byte, against 913–1,136 ns per byte for the same bytes spent on over-rate packets.
- A fix has to guarantee: what one peer's control traffic can cost — answers written, digests decoded, reasons built, reports emitted — is bounded per peer over time, independently of the hashes it claims; an agreeing hello does not buy a fresh allowance of any of them; and a test that alternates them pins it.

### M6-11 [위험] A variadic handler carries an untrusted payload into `Trusted<T>` with no cast
- Ids: TYPES-2. Severity: 위험 from the auditor and from `verify-2`.
- Evidence: measured, by the analyzer. Known: no. `docs/DESIGN-API.md:636` says only three things produce `Trusted<T>`, and §6's list of limits (`:714-733`) names scalars, field reads, the spelled forgery and un-annotated parameters, and not this.
- Location: `src/api/View.luau:172` (the `listen` signature the view type builds); the brand is `:179-183`.
- Actor and input: a game writes a forwarding wrapper on a `signal`, `ns.server.menu:listen(function(...) onMenu(...) end)` or `function(ctx, ...) onMenu(ctx, ...) end`, where `onMenu(_ctx: nw.Ctx, request: nw.Trusted<Menu>)`. A client sends on that signal.
- Wrong outcome: zero diagnostics. Client data that no policy ran on reaches a function annotated `nw.Trusted<Menu>`, with no cast, no `__nwTrusted` spelled anywhere, and nothing for a reviewer to grep.
- Probes: `audit-types/probes/all_an.luau` lines 67-73 (cases J, K) and `views_an.luau:111-114` — no diagnostic, while the controls in the same files fire. `verify-2/probes/types2.luau` — lines 21–23, the claim's statement, get nothing; the three controls (27, 31, 35) are reported, e.g. `types2.luau(27,7):  Expected '{ __nwTrusted: true } & { screen: number }' but got '{ __nwUntrusted: true } & { screen: number }'`.
- Verifier: as written, and the cause is the solver giving an unannotated `...` no type from the expected function type, not a mistake at `View.luau:172`. Inside a vararg handler the payload is not typed at all, not only unbranded: `local _n: string = request.screen` on a number field is unreported (lines 39–42).
- A fix has to guarantee: a handler whose parameters are a pack is checked against the channel's branded payload the way a named parameter is, or the limit is written beside the other four.

## Findings — 경고

### M6-12 [경고] `t.array(X, 0)` around an element that carries flag bits lowers to one element with no bits, and the reader raises on every packet
- Ids: CODEC-4. Severity: 경고 from the auditor and from `verify-4`.
- Evidence: measured. Known: no.
- Location: `src/codec/Ir.luau:547-559` — `sized(count)` and then `elements[1] = element` (`:555`) before asking whether `count` is at least one; `node.bits` is `element.bits * 0`. Consumed by `arrayReader` and `arrayWriter` (`src/codec/Serdes.luau:3369-3390`, `:1852-1880`), which trust `#elements`.
- Actor and input: a game declares `t.array(X, 0)` or `t.array(X, 0, 0)` with `X` a boolean, an enum of two or more, an optional, a union, or a struct holding one. Then any peer sends any packet on that channel; so does the game itself.
- Wrong outcome: for `t.struct({ on = t.boolean, extra = t.array(t.optional(t.u16), 0) })` the honest writer writes `{ on = true, extra = {} }` as `01` and the reader raises on it (G4). Through `Inbound` one such packet ends the batch as "the read phase raised" and the honest packet of another channel behind it is lost (G5). With a union element the reader hands back one element for an array declared to hold none; with a boolean or enum element the writer refuses the only legal value, `{}`.
- Probes: `audit-codec/probes/zero_exact.luau` — `reader, given [01]: RAISED Serdes:3858: invalid argument #1 to 'band' (number expected, got nil)`, and through `Inbound`, `delivered: 1 of 3 — other {n=1}`; `schema_fuzz.luau`, default seed: 1,624 raises in 255,960 reads, every one from this shape, and 18 accepted arrays of one element under "array must hold exactly 0, got 1". `verify-4/probes/codec4.luau` — `Ir.lower(t.array(t.boolean, 0)): count=0 bits=0 #elements=1`, `reports: 1 … reason=the read phase raised: …Serdes:2355: attempt to index nil with number`.
- Verifier: every bullet holds. "G4 holds only through the read-phase guard."
- A fix has to guarantee: no accepted declaration produces a reader that can raise — an exact length of zero lowers to no elements on every route (writer, reader, ceiling, patch), or is refused where it is declared.

### M6-13 [경고] A container that can only ever be empty passes `carriesNothing`, and two bytes still build 65,535 tables
- Ids: CODEC-5. Severity: 경고 from the auditor and from `verify-4` ("it needs a container declared to hold exactly nothing inside an array, so 경고 rather than 위험").
- Evidence: measured, by counting entries. Heap figures are indicative only: `verify-4`'s `gcinfo` column reads from −6 to +7,156 KB.
- Known: it reopens M4 finding 2, recorded closed at `SECURITY-REPORT-M4-1.md:59` ("zero-byte array/map elements | closed (2596da8); `carriesNothing` refuses at lowering"), by shapes that check does not recognise.
- Location: `src/codec/Ir.luau:509-511` (`node.bits == 0 and node.fixedSize == 0 and …`), asked at `:517` and `:630`. A map never gets a `fixedSize` (`lowerMap`, `:624-691`), and an exact array of a variable-size element gets nil (`:545`). The loop that pays is `src/codec/Serdes.luau:3369-3451`: the pre-allocation is capped, the iteration is not.
- Actor and input: a game declares a counted array or map whose element can cost nothing but is not statically zero: `t.array(t.set(t.u16, 0, 0))`, `t.array(t.map(K, V, 0))`, `t.array(t.array(t.string, 0))`, a struct of such things and literals, or `t.map(t.string(0, 0), t.map(t.u8, t.u8, 0))`. A hostile client sends the two-byte payload `ff ff`; the channel's derived `maxBytes` is 2, so the packet is inside every ceiling.
- Wrong outcome: the reader builds 65,535 tables and hands the handler a 65,535-entry array — the amplification the check's own message says the declaration is refused for (`:518-525`).
- Probes: `audit-codec/probes/zero_cost.luau` — `t.array(t.array(t.string, 0))`: `ACCEPTED at declaration; maxSize 2, framing counted`, `2 bytes -> accepted, 65535 entries in the value handed back, 9.55 ms`; `schema_fuzz.luau`: "131071 table entries from 2 bytes by array(set(enum17,0,0))", and with that shape left out the most is 4.5 entries per byte. `verify-4/probes/codec5.luau` — `receive of 01 01 02 ff ff: ok=true err=nil; handler saw #value=65535; +4098 KB`, `reports: 0`.
- Verifier: every bullet holds, and it reaches a handler through the real ceiling.
- A fix has to guarantee: "carries nothing" is decided by what a node can cost at most — no bits, no instances, and a byte ceiling of zero — not by whether its size is static.

### M6-14 [경고] Two limits of Lua's matcher are reachable from an accepted pattern, and both raise on the receive path
- Ids: CODEC-6. Severity: 경고 from the auditor and from `verify-4`.
- Evidence: measured. Known: no; it is the failure of M4-1's "malformed pattern" finding, which `scanPattern` closed, through two doors that fix did not close.
- Location: `src/types/init.luau:788-887` (`scanPattern` admits both); the raise is at `src/codec/Serdes.luau:3557`, outside `reject`.
- Actor and input: (a) `t.string(0, 250, { pattern = string.rep("%d?", 230) })` and a peer's string of 205 digits; (b) `t.string(0, 40, { pattern = string.rep("(%d?)", 33) })` and any string at all.
- Wrong outcome: `string.find` raises `pattern too complex` (a) or `too many captures` (b) inside the reader: a throw on wire data (G4), which ends the batch at the read-phase guard as in M6-12. In (a) strings of 100 and 199 digits are accepted, so honest traffic does not show it.
- Probes: `audit-codec/probes/pattern_cost.luau` — `a peer's string of 205 digits: read RAISED: …Serdes:3557: pattern too complex`, `a peer's string "7": read RAISED: …Serdes:3557: too many captures`. `verify-4/probes/codec6.luau` — `read of 200 digits: ok=false raised: …Serdes:3557: pattern too complex`; with 32 captures `read of 01 37: true 7 nil`; and `the sender's own write of "7": false …Serdes:1985: too many captures`.
- Verifier: both halves hold; the depth threshold is 200 digits. The capture form fails on the first send in testing.
- A fix has to guarantee: no accepted pattern can raise in the matcher on any string of the declared length — the two limits checked where the pattern is declared, or the match run so that a raise becomes a refusal.

### M6-15 [경고] A peer-chosen namespace name is the peer's refusal reason from then on, on every channel it touches
- Ids: TRANSPORT-3. Severity: 경고 from the auditor and from `verify-3`.
- Evidence: measured.
- Known: in part. `PLAN-M6` §6: "a peer-supplied namespace name reaches the console raw, up to 255 bytes with newlines — bounded, once per refused peer, but a way to forge a log line (#11)". Established as written for the name; the bound is not what the code does. The tracker re-established the same item (`audit-tracker/probes/forged_lines.luau`) and would rate the console half 미미.
- Location: `src/api/Observer.luau:300-311` (the console line is the reason, unescaped); `src/transport/Inbound.luau:1137-1140` (the digest-named reason is reported) and `:1064` (the stored verdict is the reason for every later packet of that peer, at `protocol`, on whatever channel it names); `src/api/Protocol.luau:453` (the name is interpolated raw).
- Actor and input: one client: a mismatched hello, a digest whose one name is 255 bytes containing newlines and a complete forged `[netweave] …` line, then ordinary packets on K channels.
- Wrong outcome: the forged text is the peer's refusal reason from then on. The console's repetition bound is per `(channel, stage)` (`Observer.luau:290`), so it prints `repeatsPerDiagnostic` (3) times per channel she touches plus once at `?`, and `rejection.reason` at every `nw.observe` callback carries it for every packet she sends for the rest of the session. With M6-10 the per-peer bound goes as well: each round may name a new string.
- Probes: `audit-transport/probes/forged_line.luau` — `reports at the observer: 22; of them carrying her text in rejection.reason: 21`, `console lines written: 17; of them carrying her text: 16` (five channels). `verify-3/probes/t03_digest_name.luau` — `console writes: 14; writes containing the raw name, newlines included: 13` (four channels: 13 = 3 × K + 1), `a later batch of 5 packets: 5 callbacks, 5 whose reason contains the name`.
- Verifier: the first half is wider than recorded, with one condition the claim leaves out — the name must be the first difference in name order, which a leading control byte guarantees. The second half of the claim, one batch spending the server's channel-less console allowance so that a later stale client prints nothing, reproduces (`a different client's mismatched HELLO: console lines written = 0, callbacks = 1`) and is a documented decision: three stale players do the same with no attacker and `Observer.luau:272-289` weighs exactly that. What the claim adds is that one client can spend the line alone, in 20 bytes — a mismatched hello and three `RESYNC`s, each reported at `protocol` with no channel (`Inbound.luau:1173-1179`) — with no re-arm.
- A fix has to guarantee: bytes a peer chose reach a log line or `rejection.reason` only escaped and length-bounded, and a peer cannot spend another peer's console allowance for the diagnostic that names deploy skew.

### M6-16 [경고] A client's first `unreliable` sends leave before its hello, so a stale client's packets are decoded under the server's schema
- Ids: TRANSPORT-4. Severity: 경고 from the auditor and from `verify-3`.
- Evidence: measured under lune with the real `Driver.opening`, `Outbound`, `Inbound` and `Protocol`. Inferred: the order two different remotes deliver in on a real connection; the probes deliver in the order the remote calls were made, which is the best case for the hello.
- Known: no. It is issue #10's outcome (`PLAN-M6` D-7) by another route. The opposite direction is M6-32.
- Location: `src/transport/Driver.luau:107-114` (the hello is written into the reliable buffer, on the premise that "being first in the buffer is what makes the hash the first packet of the first batch"); `src/transport/Outbound.luau:233-279` (an unreliable packet is a batch of its own, sent at once at `:275`, while the reliable buffer waits for `flush`, `:475`); `src/transport/Inbound.luau:1064` (a peer with no verdict yet is admitted).
- Actor and input: an honest client on a stale build — one field `t.i8` where the server declares `t.u8`, the pair `tests/protocol_runtime.luau` uses for #10 — whose first sends in a frame are on an `unreliable` channel: `lean x = -1, -2, -3`, then a reliable `step x = -4`.
- Wrong outcome: three remote calls leave before the batch that carries the hello. The server has nothing to refuse them by and its handler runs with 127, 126, 125 — the values `Driver.luau:86-88` and D-7 record as the defect #10 fixed. `WIRE-FORMAT.md:366-368` ("the client sends it … as the **first packet of its first batch**") is not true of a client whose first send is unreliable.
- Probes: `audit-transport/probes/hello_race.luau` — `the server's lean handler ran with: 127, 126, 125`, `refusals: ?@protocol, ?@protocol, move.step@protocol`. `verify-3/probes/t04_unreliable_before_hello.luau` — `before the frame's flush the link has been handed 3 remote calls`, `handler aim seq=127`; control, the reliable batch received first: all six refused at `protocol`.
- Verifier: both halves run as written. Bounded: a stale client, unreliable channels only, until its reliable batch lands.
- A fix has to guarantee: no packet of a peer is decoded before that peer's hello has been judged, on either remote — or the documents say that the agreement does not cover unreliable traffic until the first reliable batch lands.

### M6-17 [경고] The listener-less queue is one ring per channel for all senders: one client inside its declared rate evicts every other player's queued packets
- Ids: TRANSPORT-5. Severity: 경고 from the auditor and from `verify-3`.
- Evidence: measured. Known: no.
- Location: `src/transport/Inbound.luau:787-819` — `queues[channel]`, one ring; the drop at `:805-813` steps over the oldest entry whoever sent it, and the report at `:812` names the sender of the packet that arrived.
- Actor and input: a channel with no listener attached yet, the case the queue exists for (`Inbound.luau:43-45`, `step4-send-and-listen.md:75`). Alice and Bob each send one packet. Mallory sends 256, inside the channel's declared `burst`; or 30 a second for nine seconds on a channel that declares `rate = 30` and no burst.
- Wrong outcome: when the listener attaches it is handed 256 packets from Mallory and none from Alice or Bob. Nothing was refused at `budget`. Both `queue` reports name Mallory; no report names the players whose packets were dropped.
- Probes: `audit-transport/probes/queue_eviction.luau` — `the listener, attached afterwards, was handed: alice 0, bob 0, mallory 256`, `reports: 2 — queue/mallory 2, budget 0, anything naming alice or bob 0`. `verify-3/probes/t05_queue_eviction.luau` — `listener attached: handed 256 packets — alice 0, bob 0, carol 256`.
- Verifier: as claimed. Dropping the oldest is documented (`Inbound.luau:43-45`, `:1249-1252`); what those comments weigh is oldest against newest, not one sender against another. Bounded to the window before `:listen`.
- A fix has to guarantee: what one sender can occupy of a channel's queue is bounded independently of the others (or the drop takes the flooder's own oldest first), and a drop is reported against the sender whose packet was lost.

### M6-18 [경고] D-12's doubling gap restarts whenever the kept-back set empties, so a value that alternates costs a whole-channel resend per episode
- Ids: TRANSPORT-7. Severity: 경고 from the auditor and from `verify-3`.
- Evidence: measured through the real `Tick` on both ends. Known: no; `PLAN-M6` D-12 measures the case at rest only. Related: M6-26, the same back-off under latency.
- Location: `src/transport/Inbound.luau:904-911` (`release` deletes the channel's record with its last kept-back subject), `:884-899` (the next `holdBack` starts a new one at one window), the ask at `:1663-1673`.
- Actor and input: an honest game with a replicated field that names an Instance: for longer than one `resyncTicks` window it names one this client cannot see, then for a frame one it can, and again — an NPC whose `target` moves between a part outside the client's streaming radius and one inside it. Ten subjects on the channel, one of them doing this.
- Wrong outcome: D-12 measured "40 windows cost 5 asks" and says "the other subjects are no longer cleared and re-delivered every window". Both hold at rest. Under alternation the gap never grows, the client gives the channel up once per episode, and the listener is handed every subject of the channel again each time.
- Probes: `audit-transport/probes/unseen_flap.luau` (`resyncTicks = 8`, 40 windows) — `steady: hidden for the whole run   asks   5   bytes down    362   listener calls   45` against `hidden 9 frames, visible 1         asks  31   bytes down   2649   listener calls  311`; over 640 windows, 15 asks against 511. `verify-3/probes/t07_unseen_flapping.luau` — `over 320 frames: client asked for the channel 32 times`, `bytes down: 2720; listener calls: 320, of which for the nine subjects that never changed: 288`, against 5 asks and 362 bytes.
- Verifier: 32 asks, not the claim's "about 31" (the auditor's rig measured 31); 7.5× the bytes. The reset is written down (`Inbound.luau:901-903`), "so this is a decision, but not one that weighed this case". Bounded by one ask per window per (client, channel).
- A fix has to guarantee: the back-off a channel has earned survives the kept-back set emptying for long enough that an alternating value cannot hold the ask rate at one a window.

### M6-19 [경고] "Packets from one peer arrive in the order they were sent" is not kept across destinations, nor for a reliable intent
- Ids: TRANSPORT-8. Severity: 경고 from the auditor and from `verify-3`.
- Evidence: measured under lune. Inferred: which of the two batches Roblox's table iteration puts first with real `Player` keys; that the order does not follow the send order is what was shown.
- Known: no.
- Location: `src/transport/Outbound.luau:475-515` — `flush` walks `parked` (`:478`) and makes one remote call per destination (`:221-225`), so a broadcast and a packet published to one player in the same frame are two calls in table order. `src/transport/Inbound.luau:1283-1298` and `:1677-1695` — an intent is set aside and delivered at the tick, after the packets behind it in its own batch. The claim it falls short of: `docs/tutorial/step4-send-and-listen.md:70`.
- Actor and input: an honest server that, in one frame, publishes `owned 8` to Alice and then broadcasts `spawned 8`, both reliable events; and an honest client that sends a reliable intent `aim 90` and then a command `fire 1` in one frame.
- Wrong outcome: Alice's client hears `spawned 8` before `owned 8` whichever was sent first; the server runs `fire 1` before `aim 90`.
- Probes: `audit-transport/probes/order.luau` — `alice's client heard: spawned 8, then owned 8`, `the server ran: fire 1, then aim 90`. `verify-3/probes/t08_order.luau` — both frames give `remote calls, in order: FireAllClients, FireClient(alice)` whichever was sent first; `after PostSimulation's inbound.tick(): fire(2), aim(1)`.
- Verifier: which of the two frames is reversed changed between two runs of the probe, because `flush` walks `parked` in hash order and a player's key hashes by address. The intent's coalescing is documented (`DESIGN-API` §3); that it reorders an intent behind a command sent after it is not. "A documented guarantee weaker than stated."
- A fix has to guarantee: either the order one peer's reliable sends reach the other end's handlers is the order they were made in, or the tutorial states the two exceptions (per destination buffer; intents at the tick).

### M6-20 [경고] A nested `Observer.emit` overwrites the record for the outer emit's remaining observers
- Ids: TRANSPORT-9, API-11. Severity: 경고 (`verify-3` on TRANSPORT-9 and `verify-1` on API-11); the transport auditor 경고, the api auditor 미미. Why API-11 moved: "A later observer is handed another rejection's channel, stage, reason and `player`, silently, so a game that acts on `rejection.player` acts on the wrong one."
- Evidence: measured, four times (the tracker's `small_edges.luau` as well).
- Known: `SECURITY-REPORT-M4` finding 13 (경고); M4-1 disposition row 13, "open (re-measured: observer J sees `inner` twice)"; `PLAN-M4` §9, "open and not yet placed". Unchanged at `88e0252`.
- Location: `src/api/Observer.luau:367-391` — the shared `record` is filled at `:368-372`, the loop at `:380-386` hands the same table to each observer, and nothing is restored after an observer provokes another emit.
- Actor and input: a game with two observers; the first does something netweave refuses while handling a rejection — `Query.invoke` at its call limit, an oversized unreliable `publish`, an audience that returns a non-player (`Query.luau:208`, `Outbound.luau:262`, `Recipients.luau:137`).
- Wrong outcome: the second observer is called twice with the inner rejection and never with the outer one. The counters and the console line are right, because both are fed from `emit`'s parameters.
- Probes: `audit-transport/probes/nested_emit.luau` — `the second observer was called with:` `chat.say@send (inner, 3 B)`, twice. `verify-3/probes/t09_nested_emit.luau` — `observer 2 saw the outer rejection (n.once, budget) 0 time(s) and the inner one (n.big, send) 2 time(s)`. `verify-1/probes/api8_11.luau` — `the second observer was ever called with channel == "outer.channel": false; calls: 2`.
- A fix has to guarantee: every observer registered at the time of an emit is handed that emit's rejection, whatever an earlier observer did.

### M6-21 [경고] A change packet is not checked to end where its length says
- Ids: TRANSPORT-11 (first half), TRACK-2. Severity: 경고 (`verify-1` on TRACK-2); `verify-3` rated TRANSPORT-11, both halves together, 미미; both auditors 미미. Why TRACK-2 moved: `docs/tutorial/step8-types-and-bytes.md:173` lists "a payload that does not end where its length says" among what the decoder refuses and `PLAN-M4-BUG` phase 6 says the invariant "is enforced in `Batch.read`", both without exception; "what is missing is the tripwire for a writer and reader that drift, which is what the invariant was added for". `verify-3`'s reason for 미미: only a server writes a change, and a client's server is "not a peer to be checked" (`Inbound.luau:599-600`).
- Evidence: measured. Known: not listed; `PLAN-M6` §6 has the neighbour, the overstated instance count (M6-42), which is the same missing signal for the sidecar.
- Location: `src/transport/Batch.luau:957-990` — the change branch hands the cursor to `sink.change` and never compares it with the packet's end; the `UNCONSUMED` check at `:1011-1013` (`:1011-1012` in the tracker's report) is in the other branch only. The claim it falls short of: `docs/milestone/PLAN-M4-BUG.md:183-185`.
- Actor and input: whoever writes a change packet — only a server, on the real wire: a change whose length field covers one or two bytes the patch never reads.
- Wrong outcome: the packet is delivered, folded into the baseline, and nothing is reported at any stage, where the same bytes behind any other packet class are refused at `parse`.
- Probes: `audit-tracker/probes/m6_open.luau i`, last line: padded change → `reports = 0`, `delivered n = 7`. `audit-transport/probes/client_side.luau`, case 2 — `baseline kept: true; reports: 0; resyncs asked: 0`, against `control, the same byte behind a counted event: delivered 0, reports 1`. `verify-1/probes/track2.luau` — `padded patch: delivered=2 reports=0 resyncs=0 console lines=0`. `verify-3/probes/t11_change_frame.luau`, part (a).
- Verifier, narrower (`verify-1`): the filler has to fit under the channel's byte ceiling. A whole value is already at the ceiling, so two extra bytes are refused at `budget` and the channel is asked for again (`padded change: delivered=1 reports=1 resyncs=1`); a patch or a removal is shorter, and there the claim holds exactly. Corrected claim: "a change whose declared length exceeds what it reads by no more than `maxBytes` minus what it reads is delivered with no report; the same bytes on any other class are refused at `parse`."
- A fix has to guarantee: `Sink.change` reports whether it read to the end, and a change that did not consume exactly its bytes is refused like any other packet — or the documents say that changes are exempt and why.

### M6-22 [경고] A held intent value the schema refuses raises in the frame step, not at the send, and that frame's flush is skipped
- Ids: TRANSPORT-12, DOC-7. Severity: 경고 (`verify-3` and `verify-4`); auditor 미미. DOC-7 was noticed by the transport and the API contract-header workers both. Why it moved: "the raise arrives on netweave's own callback with no line of the game's in it — the opposite of what `Outbound.luau:206-208` re-raises for — and every other packet parked for that frame, the game's commands and query requests included, leaves a frame late."
- Evidence: measured for the raise out of `pacer.tick()`, in a frame step each probe builds in `Driver`'s order. Inferred: that `Driver.install`'s own step behaves the same (it needs `RunService`), and that a raise in a `PostSimulation` connection ends that callback, which is the engine's rule.
- Known: no.
- Location: `src/transport/Pacer.luau:92-98` (a held value is stored unencoded and `send` returns `false`), `:108-109` (encoded at the tick; `release` runs before `push`, `:109-111`); `src/transport/Driver.luau:258-260` — `pacer.tick()` is unguarded and runs before `outbound.flush()`.
- Actor and input: a client game bug: an intent sent with `yaw = 999` against `t.u8` while the channel is over its rate, so the value is held.
- Wrong outcome: the send that carried the bad value does not raise; a later frame step does, with a traceback that does not name the caller and where the game's `pcall` around `:send` cannot catch it; everything parked for that frame waits a frame; and the value is gone.
- Probes: `audit-transport/probes/intent_nil.luau`, last section — `raised at the send that carried it: false`, `frames whose PostSimulation step raised: 1 of 4; first: src\codec\Serdes:886: [netweave] 999 is outside the declared range 0..255`. `verify-3/probes/t12_pacer_raise.luau` — `frame 2 (the token is back): PostSimulation raised = true; on the wire: (nothing)`, then `frame 3 … on the wire: frame 3: fire(42)`. `verify-4/probes/doc7.luau` — `after frame 2: 0 buffer(s) left this endpoint`, `pacer holds: nil`.
- Verifiers: as claimed. A game bug starts it; the cost is one frame for every channel; it heals itself.
- A fix has to guarantee: a value is refused at the call that supplied it, and no step of the frame can cost the flush behind it.

### M6-23 [경고] A client asks for a channel again once per refused change, not once per batch
- Ids: TRANSPORT-13. Severity: 경고 (`verify-3`); auditor 미미. Why it moved: two things the claim does not say, both measured — an honest server reaches it, and it costs a second full resend.
- Evidence: measured.
- Known: `SECURITY-REPORT-M4-1` row 75, "server side coalesced; client `desync` still per refusal (44 refusals → 44 calls)"; open in `PLAN-M4` §9. The tracker re-measured it: 200 unreadable changes in one batch → 200 callback calls, 200 reports, 200 RESYNC packets (801 bytes) upstream (`audit-tracker/probes/rows_b.luau d`).
- Location: `src/transport/Inbound.luau:1488-1496` (`sink.refuse` → `desync`), `:459-461` (`onDesync` per call); `src/transport/Driver.luau:205-209`; `src/transport/Outbound.luau:337-340` (one `RESYNC` written per call).
- Actor and input: a server batch of forty changes, each a patch against a subject the client does not hold.
- Wrong outcome: forty `RESYNC` packets in the client's next batch; the server honours one and reports thirty-nine as deferred.
- Probes: `audit-transport/probes/client_side.luau`, case 4 — `reports: 40; times the client asked for the channel again: 40`. `verify-3/probes/t13_desync_per_change.luau` — `client: flushed 1 batch of 161 B holding 40 RESYNC packets for the same channel`, `server report x39: replicate: a resync arrived inside the window since the last one was acte…`.
- Verifier, wider: (1) an honest server reaches it — one unreadable change clears every baseline, so each ordinary patch behind it in the same batch is refused in turn: `one unreadable change in front of 40 readable patches -> 41 asks`. (2) The server honours the first ask and defers the other thirty-nine (`Inbound.luau:1230-1235`), then honours the deferred ask when the window closes: `Baseline.stale` a second time, where one `RESYNC` causes one — `a second full resend for one loss`. Counted as calls to `stale`, not as bytes. This is the multiplier in M6-4, M6-5 and M6-6.
- A fix has to guarantee: one ask per channel per batch (or per frame) on the client.

### M6-24 [경고] A remote call whose first argument is not a buffer is dropped with no report
- Ids: TRANSPORT-15, DOC-8. Severity: 경고 (`verify-3` and `verify-4`); auditor 미미, inferred from reading. DOC-8 is from the transport contract-header worker. Why it moved: the verifiers ran `Link.roblox()` itself on `tests/editmode_runtime.luau`'s stand-in DataModel, and "this is a refusal of a peer's remote call that neither `nw.observe` nor `nw.diagnostics()` can see at any volume".
- Evidence: measured on the stand-in DataModel. Needs Studio: what the engine hands `OnServerEvent` for an argument it cannot marshal.
- Known: no.
- Location: `src/transport/Link.luau:137-145` (server) and `:149-153` (client) — `if type(packed) == "buffer" then handler(…) end`, with no other branch (`verify-4` cites `:141` and `:150`); a non-table `instances` is replaced by `{}` the same way.
- Actor and input: a client that fires either netweave remote with anything but a buffer — `FireServer("x")`, a table, nil, a number.
- Wrong outcome: nothing is tallied, no observer is called, no console line is written. The comment there calls the sender "a hostile peer, not a bug"; it is the one refusal on the receive path that `nw.observe` and `nw.diagnostics` never hear of (`CLAUDE.md` §9, "nothing on the receive path is silent").
- Probes: `verify-3/probes/t15_link_non_buffer.luau` — `2000 more non-buffer calls: observer calls 0, diagnostics total +0, console lines 0`, against `control: FireServer(buffer of 3 x 0xff): Inbound.receive calls 2; observer calls 2; nw.diagnostics().total +2; console lines 2`. `verify-4/probes/doc8.luau` — `8,000 calls with a string, a table, nil, a number: handed to the transport 0, delivered 0, observer reports 0, diagnostics.total 0`.
- Verifiers: as claimed. The drop is deliberate (`Link.luau:138-140`) and costs the server one `type` call, so there is no harm to measure; what is wrong is the silence.
- A fix has to guarantee: a call the link refuses is reported once per call, with a constant reason, against the player who made it.

### M6-25 [경고] Past `baselinesPerClient`, a removal or an audience exit never reaches the client
- Ids: REPL-4. Severity: 경고 (`verify-2`: "bounded to a client already past a limit the library has reported once"); auditor 위험; the tracker auditor, rating the same `PLAN-M6` §6 item, 경고 "at the top of it".
- Evidence: measured, three times.
- Known: `PLAN-M6` §6 ("a subject removed while its client is past `baselinesPerClient` is never taken off that client: there is no record, so neither removal pass fires"). Two additions: a second route nobody listed — the client leaves the subject's audience — and the premise the limit's own comment and message rest on.
- Location: `src/replication/Baseline.luau:208` (the refusal keeps no record), `src/replication/Tick.luau:556` and `:575` (both removal passes send only where a record exists; the tracker cites `:546-560` and `:566-580`). The premise: `Baseline.luau:210-213`, "a full encode and a full packet for this subject on every tick rather than a patch — **correct and expensive**"; the text a game is shown, `:45-48`, names bandwidth as the whole cost; `docs/tutorial/step6-replicate.md:119-122` says the limit bounds memory and is reported once.
- Actor and input: an honest game over the limit. `baselinesPerClient = 4`, six subjects visible to one client through `nw.audience.select`. Then (1) the server destroys subject 5; (2) the client leaves subject 6's audience.
- Wrong outcome: in both, the client's listener is never called with nil and the client keeps the subject and its last value for the rest of the session; its own baseline store holds it too. Under the limit the same two events deliver a removal. The only report is the one about bandwidth, once, at the crossing. Route 2 leaks nothing new: the value the server wrote after the exit never reaches the client.
- Probes: `audit-replication/probes/limit.luau` — `route 1  subject 5 destroyed on the server     -> alice's listener still holds: {hp=5, secret=105}`, `100 frames later: alice still holds 5: {hp=5, secret=105}, 6: {hp=6, secret=106}; bytes down in those frames 0`, `reports in total: 1`. `audit-tracker/probes/m6_open.luau e` — limit 2, three subjects: 200 frames carry 0 bytes. `verify-2/probes/repl4.luau` — `(a) destroyed, no server record (subject 5), 100 frames later: listener nil calls = 0, mirror = still hp=5, client baseline = still held`; both controls deliver one nil.
- Verifier: as written. Case (b) is not spelled out in the plan "and is the one with a disclosure flavour — a client keeps the last value of a subject it was taken out of the audience for — though it learns nothing newer".
- A fix has to guarantee: a client that was told a subject exists is told when it stops existing for that client, whichever side of the limit it is on — or the limit's message and the tutorial say that past it removals are lost, in those words. The default (256) with an `everyone` audience is reached from subject 257 (`SECURITY-REPORT-M4-1.md:218`).

### M6-26 [경고] The kept-back ask costs what the documents say only at zero latency and equal tick rates
- Ids: REPL-5. Severity: 경고 from the auditor and from `verify-2`.
- Evidence: measured under lune. Inferred: that a Roblox client ticks faster than its server — `Driver` ticks on `RunService.PostSimulation` (`Driver.luau:242`), which on a client fires per rendered frame.
- Known: no; not in `PLAN-M6` §6. Related: M6-18, the same back-off under an alternating value.
- Location: `src/transport/Inbound.luau:888-890` and `:1668-1669` (the gap between asks is counted in the client's `ticks`, `:1624`), against `:1230` (the server's window is counted in the server's); `:1416-1420` (every refused patch sends its own ask). The claim: `DESIGN-API.md:477-482` ("half a second to thirty-two at the defaults … 40 windows cost 5 asks") and `Inbound.luau:105-107`.
- Actor and input: an honest client. A replicated channel whose value names an Instance the client cannot see (D-12's case), other subjects changing every frame; the client either ticks four times per server frame, or sits three frames of latency from the server, or both.
- Wrong outcome: when the back-off expires the client clears the channel and asks. Until the whole resend lands, every patch for a healthy subject is refused, each with one more ask. Latency stretches that gap by the round trip; a faster client's doubling gap is shorter in server ticks than the server's window, so the ask is deferred and the client holds nothing until the window opens.
- Probes, 600 server frames: `audit-replication/probes/unseen.luau <client ticks per server frame> <latency>`, part A —

  | client ticks / server frame | latency each way | asks | frames a healthy subject was behind (longest run) | reports |
  |---|---|---|---|---|
  | 1 | 0 | 4 | 0 (0) | 5 |
  | 2 | 0 | 5 | 0 (0) | 6 |
  | 4 | 0 | 258 | 28 (14) | 513 |
  | 1 | 3 | 220 | 24 (6) | 441 |
  | 4 | 3 | 708 | 78 (20) | 1418 |

  `verify-2/probes/repl5.luau <clientTicks> <delay> 6` (six subjects) — 4 RESYNC packets and 0 frames behind at 1×/0; `RESYNC packets sent = 174`, `behind … on 28 frames, longest run = 14` at 4×/0; 124 and 20 frames (longest 5) at 1×/3.
- Verifier: as claimed. The counts scale with the subject count — with three subjects the 4× row is 90 and the latency row 64, with twelve the latency row is 244 — which is why the two tables differ; one frame of latency each way already gives 28. Bounded: the back-off still converges and the damage is bursts.
- A fix has to guarantee: the gap between a client's asks for one channel is never shorter than the server's window as the server counts it, whatever the two tick rates are; and one give-up costs one ask, not one per patch that was already on its way. Or the documents state the cost with latency in it.

### M6-27 [경고] A patch in flight is accepted as a whole value, with defaults the server does not hold
- Ids: REPL-7. Severity: 경고 from the auditor and from `verify-2`.
- Evidence: measured.
- Known: `PLAN-M6` §6 ("after a client gives a channel up, a patch in flight that moves every required field is accepted as a whole value, and the listener is told it without the optionals that did not move, until the answer lands — a frame or two, up to `resyncTicks` if deferred"), with a fix proposed and deferred as a D-2 question. Established as written, and its bound holds. Slightly wider than that sentence: for an optional with a default the listener is told the **default**, a value the server never held.
- Location: `src/replication/Delta.luau:575-592` (a nested struct built blank, D-13) and `:608-614` (a leaf's default filled in), reached from `src/transport/Inbound.luau:1392-1401` with no baseline.
- Actor and input: an honest client and an honest server. Schema `{ n = t.u8, tag = t.optional(t.u8), mode = t.optional(t.u8, 3), extra = t.struct({ a = t.optional(t.u8), b = t.optional(t.u8, 7) }) }`. The client gives the channel up while its ask falls inside the server's window, and the server then sends an ordinary patch moving only `n`.
- Wrong outcome: the listener is handed `{ n = 2, mode = 3, extra = { b = 7 } }` while the server holds `{ n = 2, tag = 9, mode = 5, extra = { a = 4, b = 8 } }`. Every field passes the schema; nothing is reported at `parse`; it stays that way until the deferred resend.
- Probes: `audit-replication/probes/inflight.luau` — `the listener's value differed from the server's for 26 frames after the patch`, `reports at parse while it was wrong: 0`. `audit-tracker/probes/m6_open.luau f` — listener called with `hp = 3, tag = nil` while the server holds `tag = 9`. `verify-2/probes/repl7.luau` — `frame 7: listener <- { n = 2, tag = nil, mode = 3, extra = { a = nil, b = 7 } }`, corrected at frame 32: wrong for 25 frames.
- A fix has to guarantee: a listener is never handed a value assembled from a patch and defaults when the client holds no baseline — the rule the plan's entry already proposes (refuse a change whose bits are not all set).

### M6-28 [경고] A NaN in a checked field is tried and reported per recipient per tick, for ever
- Ids: REPL-8. Severity: 경고 (`verify-2`); auditor 미미. Why it moved: "the gate M4 #24 was closed with does not hold for the one value most likely to be stuck. The console is protected by the repeat suppression (3 lines); an observer and the encoder are not — N refused encodes and N reports per tick, each report carrying a freshly built reason."
- Evidence: measured.
- Known: this is M4 finding 24's cost ("attempted once per recipient per tick for ever, with the same report each time"), closed by the `jammed` gate and reachable again by one value.
- Location: `src/replication/Tick.luau:484` and `:494` (the gate needs `moved` to say "not moved"; a NaN is never equal to itself), against the comment at `:486-493`, "the game is told once per value that cannot be sent".
- Actor and input: an honest game with a NaN in a `t.f32` field of one subject, left there.
- Wrong outcome: one encode attempt, one raise caught, one `tostring` of it and one report, per recipient, per tick. An out-of-range value in the same place is tried and reported once.
- Probes: `audit-replication/probes/isolation.luau` — `the NaN subject: 60 reports in 60 frames, 1 distinct reason(s)`, against `an out-of-range value (hp = 300), left alone for 60 frames: 1 report(s)`; in `poison.luau`, two recipients: 600 reports in 300 frames. `verify-2/probes/repl8.luau` — `speed = 0/0 (t.f32), 10 recipients, 60 ticks untouched: replicate-stage reports to an observer = 600 (10 per tick), encode attempts = 600, console lines = 3`.
- A fix has to guarantee: the gate recognises a value that has not been written to since it could not be sent, including one that is not equal to itself.

### M6-29 [경고] Two store keys that are one `f32` are one subject on the client
- Ids: REPL-9. Severity: 경고, "low reachability" (`verify-2`); auditor 미미. Why it moved: the verifier measured two things the claim leaves out — before the removal the listener is handed `hp=20 mp=5`, a value no server subject holds (one subject's patch applied to the other's baseline), and the removal of one subject takes the client's only copy of the other.
- Evidence: measured. Known: no. Same family as M6-6, in the other direction: two keys become one, where there one becomes many.
- Location: `src/replication/Tick.luau:503-531` and `Baseline.luau:191` key by the store's number; `src/transport/Inbound.luau:1392` keys by the number the subject codec read back.
- Actor and input: an honest game with `subject = t.f32` and store keys `1` and `1 + 1e-9`.
- Wrong outcome: the client holds one subject where the server holds two, with whichever value was written last; destroying one on the server removes the client's only copy while the other still exists. Nothing is said when it happens.
- Probes: `audit-replication/probes/subjectkey.luau 5` — `f32, keys 1 and 1 + 1e-9: 2 subjects on the server | distinct subjects in the listener's mirror 1 | reports 0`, `after the server destroyed [1 + 1e-9] only: listener's key 1 -> nil (server still holds [1] = hp 1)`. `verify-2/probes/repl9.luau` — `distinct keys the listener was given: 1`, `server still holds a subject at 1: true (hp=10 mp=5)`.
- Verifier: as claimed, and a report does arrive, once, when the surviving subject next changes and its patch finds no baseline (`1 x game.things @parse`, one RESYNC). A game has to key a store on doubles closer than an `f32` can tell apart to meet it.
- A fix has to guarantee: two subjects the server tells apart are two on the client, or a subject schema that cannot promise that is refused or documented.

### M6-30 [경고] `nw.all` admits a verdict the transport refuses: a truthy `ok` that is not `true`
- Ids: API-2. Severity: 경고 from the auditor and from `verify-1`.
- Evidence: measured. Known: no. `PLAN-M3` D-2 ("A verdict is `== true` or it is a refusal. Not truthy") and `DESIGN-API.md:123` state the rule without exception; `tests/hostile_runtime.luau:828-836` and `tests/transport_runtime.luau:2548-2572` pin it for a bare policy only.
- Location: `src/api/Policy.luau:425` (`if not verdict.ok then`) and `:434` (`return Policy.allow(current)`), against `src/transport/Inbound.luau:509-521` (`shaped.ok ~= true`).
- Actor and input: an honest game whose policy builds its own verdict table rather than calling `nw.allow` or `nw.deny` — `return { ok = player:GetAttribute("Verified") }` — attached through `nw.all(...)`, including `nw.all(thatPolicy)` alone. Any client then sends on the command.
- Wrong outcome: composed, the verdict is rewritten into the shared record with `ok = true` and the handler runs; the same policy attached bare is refused. Whether a command is authorised depends on whether its policy was wrapped.
- Probes: `audit-api/probes/all_truthy_verdict.luau` — for `{ ok = "yes" }`, which `PLAN-M3` acceptance 2 names: `bare                    -> refused (authorize: denied)`, `nw.all(policy)          -> HANDLER RAN`. `verify-1/probes/api2.luau` — `{ ok = "false" }   | refused (authorize: denied)        | HANDLER RAN`.
- Verifier, wider: every truthy non-`true` `ok` is admitted through a composition, `"false"` and `{}` included. It needs a policy that returns a malformed verdict, which `Check<T>`'s return type refuses in strict code, "so it is a game bug that D-2 promises to fail closed and a composition fails open — onto a `command`, the class G1 is about".
- A fix has to guarantee: there is one definition of "this verdict allows", and a member verdict that `Inbound.decide` would refuse is refused by the composition.

### M6-31 [경고] A server stage that raises does not fail the seal: one batch is lost unreported, the stages behind it never run, and every later packet is served
- Ids: API-3. Severity: 경고 from the auditor and from `verify-1`.
- Evidence: measured. Known: no. See M6-40 for the other defect at the server's seal.
- Location: `src/api/Namespace.luau:454-506` — `stagesRan = true` at `:461`, before the loop; the two `error(...)` exits at `:485-502`. Called from `src/transport/Driver.luau:71-74`, in front of every receive (`:230-233`) and every send.
- Actor and input: an honest game with two or more policies that return a server stage (`Policy.luau:313-322`'s shape), one of whose stages raises at first use — a `require` of a module that errors, a renamed child of `ServerStorage`. Then the first client batch arrives.
- Wrong outcome: `Namespace.runStages`' docstring, `Policy.luau:325-327`, `DESIGN-API.md:597` and `step3-policies.md:134-136` say such a stage "fails the seal". What happens: the raise leaves `ensure()` on the remote's callback thread, so that client's batch is never read and nothing reaches `nw.observe` or `nw.diagnostics()`; the seal has already succeeded and `stagesRan` is already true, so from the second batch on the server serves every channel — the command whose stage failed, and every command whose stage is later in the walk and was never attempted.
- Probes: `audit-api/probes/stage_raise.luau` — `batch 1: RAISED out of the remote callback  handlers run: a=0 b=0 c=0  reports=0`, `batch 2: read  handlers run: a=1 b=1 c=1  reports=0`, `stages that ran:  first=true second=false third=false`. `verify-1/probes/api3.luau` — `stage calls: a=1 b=1 c=0; completed: a=true b=false c=false`.
- Verifier: both claims reproduce, and what decides the severity is what the claim leaves out. A check that tolerates an unfilled dependency fails open for `b` and for `c`, and `c`'s policy is correct code whose stage was never called; a check written as `step3-policies.md` teaches, a cast and no guard, fails closed for the session with a traceback per packet. `PLAN-M5` phase 7 decided *raise once* and that premise holds; it did not weigh what the second batch meets, and the tutorial's conclusion that "the check can cast `wallet` without a guard" is false from the second batch on. The first claim on its own is the designed loud error and the verifier would not count it.
- A fix has to guarantee: no packet reaches a check whose stage has not completed — a failed stage either keeps its channels (or the endpoint) closed and says so on every batch it costs, or is retried — and one stage's failure does not skip the stages of unrelated policies. The batch in hand when a stage fails is reported, not dropped by an escaping raise.

### M6-32 [경고] A stale client is handed the server's packets, mis-decoded, until the server's answer to its own hello comes back
- Ids: API-6. Severity: 경고 from the auditor and from `verify-1`.
- Evidence: measured on loopback at zero latency; the window on a real network is longer by a round trip. Inferred, not probed: on a `replicate` channel the window covers a joining client's whole initial snapshot.
- Known: no. The transport auditor's notes call the server-to-client direction a documented limit ("a peer that says nothing is accepted"); `verify-1` examined that and says it is not a documented decision: `WIRE-FORMAT.md` §4 is argued for a hostile *client* held to per-field validation, and here the silent peer is the server, the receiver is the stale client, and the validation passes. The opposite direction is M6-16.
- Location: `src/transport/Driver.luau:61-75` (the server "does not announce unprompted", `:68-69`) with `src/transport/Inbound.luau:1063-1069` (the verdict is all that stops a decode) — against the claims at `src/api/Namespace.luau:352-354`, `src/netweave.luau:344-347` and `docs/tutorial/step8-types-and-bytes.md:154-156`.
- Actor and input: an honest client on a build whose declarations differ from the server's in a field type — a partial deploy, a cached client — receiving `state`, `event` or `replicate` traffic. No hostile party.
- Wrong outcome: server-to-client batches carry no hello, so the client decodes and delivers everything that arrives before the server has received the client's hello, found it wrong, and had its answer delivered. Those payloads are well-formed and wrong, and nothing is reported for them on either side.
- Probes: `audit-api/probes/stale_listener.luau` — `what the server sent first:     -1, -2, -3, -4, -5`, `what the client's handler got:  127, 126, 125, 124, 123, 122, 121, 120, 119, 118`. `verify-1/probes/api6.luau` — `values handed to the client's listener: 10; of those, not what the server sent: 10`; control with the same declaration: 20 and 0.
- Verifier: as claimed. The second frame is lost as well because the server's hello is parked under the player and the broadcast under "everyone", and `Outbound.flush` walks `parked` in hash order — which of the two reaches the client first is not decided by anything.
- A fix has to guarantee: either a client hands no server packet to a handler before it knows the two protocols agree, or the documents say that agreement is established one round trip late in the server-to-client direction and what a handler can be handed meanwhile.

### M6-33 [경고] `nw.allow(value)` replaces the payload under a `Trusted<T>` type
- Ids: TYPES-3. Severity: 경고 from the auditor and from `verify-2`.
- Evidence: measured, at run time and by the analyzer. Known: no.
- Location: `src/api/Policy.luau:192` (`allow(value: any?)`), `src/transport/Inbound.luau:646-651` (the handler is called with whatever the verdict carried), `src/api/View.luau:179-180` (the handler's type is derived from `data` alone).
- Actor and input: a game's policy on `nw.command({ data = t.struct({ slot = t.u8(0, 8) }), ... })` returns `nw.allow({ item = "sword", slot = request.slot + 1000, admin = true })`, or `nw.allow("not a table")` — the "resolve an id to the object it names" use the docstring at `Policy.luau:189-190` suggests. A client sends `{ slot = 3 }`.
- Wrong outcome: no diagnostic at the `nw.allow` call or the declaration. The handler, typed `Trusted<{ slot: number }>`, receives a value the channel's own schema refuses, or a string. `docs/DESIGN-API.md:655-657` states that by the time a handler runs a ranged field is in range.
- Probes: `audit-types/probes/allow_swap.luau` (`allow_swap.out`) — `equip handler (typed Trusted<{ slot: number }>, slot declared 0..8) received: { admin=true, item=sword, slot=1003 }`, `other handler (typed Trusted<{ slot: number }>) received: string not a table`; analyzer half, `views_an.luau:29`: no diagnostic. `verify-2/probes/types3_run.luau` — `nw.validate of it against the declared schema: [netweave] 1003 is outside the declared range 0..8`, `(no reports)`; `types3_an.luau` analyzes clean.
- Verifier: considered for *documented decision* and not rejected on it. That a policy rewrites the request is documented and deliberate (`Policy.luau:189-190`, `docs/tutorial/step3-policies.md:59`); what neither weighs is that `Policy.allow(value: any?)` is unbound from the channel's payload while the handler's parameter is still typed as the schema's. "Nothing untrusted is involved — the value is the game's own policy's — which is what keeps this at 경고."
- A fix has to guarantee: what a handler is handed is either what its type says or is refused before the handler runs.

### M6-34 [경고] `t.optional(T, default)` accepts a default `T` refuses
- Ids: TYPES-4, DOC-3. Severity: 경고 (`verify-2` on TYPES-4, "low end: the default is the game's own constant"); `verify-4` rated DOC-3, the pattern case alone, 미미 for the same reason; auditor 경고. DOC-3 is from the codec contract-header worker. Merged by this report: both claims are `checkDefault` and the same declaration.
- Evidence: measured. Known: no.
- Location: `src/types/init.luau:1631-1680` (`checkDefault`); `:1656-1663`, a string default is checked for type and length only, and a number for range and wholeness but not for a quantised step.
- Actor and input: a game declares `t.optional(t.string(1, 8, { pattern = "%d+" }), "abc")`, `t.optional(t.string(0, 8, { utf8 = true }), "\255\254")` or `t.optional(t.quantized(0, 1, 0.25), 0.3)`. Any peer then omits the field.
- Wrong outcome: the declaration is accepted. The field arrives as the default: a string its own pattern refuses, bytes that are not UTF-8 on a field declared `utf8`, a number off its step. The optional's `check` passes the default and refuses its neighbour; `nw.validate` returns the default inside a `Trusted<T>`. D-13 types the field never-nil and its declared constraints are what a handler relies on.
- Probes: `audit-types/probes/codec_gaps.luau` (`codec_gaps.out`) — the bare field's check says `"abc" does not match the pattern %d+`; the optional field's check of `"abc"` is nil and of `"abd"` is a refusal; `nw.validate(schema, { n = 1 })` returns `name = "abc"`. `verify-2/probes/types4.luau` — `a peer sends { n = 1 } as 00 01; read -> name = "abc", refusal = nil`; controls `t.optional(t.u8(0, 8), 9)` and `t.optional(t.string(1, 2), "abc")` are refused at declaration. `verify-4/probes/doc3.luau` — `handler was given { n = 1, pin = abc }`.
- Verifiers: as claimed. For the quantized case the inner check accepts 0.3 (the writer would snap it), so there the wrong outcome is only that an absent field reads as 0.3 where a sent 0.3 reads as 0.25. `verify-4` adds that a value equal to an optional's default is written as absent without being checked: `Batch.writePacket(code, { n = 1, pin = "abc" })` is accepted.
- A fix has to guarantee: a default is a value the inner type's own `check` accepts and the inner codec reproduces.

### M6-35 [경고] A policy written for another payload attaches cleanly
- Ids: TYPES-6. Severity: 경고 from the auditor and from `verify-2`.
- Evidence: the analysis half measured by both; the run-time half inferred by the auditor and measured by the verifier.
- Known: `SECURITY-REPORT-M4.md` #43, "`Policy<T>` never binds to the channel payload" — open in the M4-1 tracker, ticked in `PLAN-M5` phase 3 ("43 — `Policy<T>` as an intersection", `:300`). The auditor wrote "adjacent to M4 #43"; `verify-2` says it is that finding, recorded closed. `docs/tutorial/step9-naming-the-types.md:72-74` records the re-measurement as "swapping one of them for a hand-written type that does not match is refused at the declaration", which is true only of two policies inside one `nw.all` conflicting with each other.
- Location: `src/api/Channel.luau:377-393` (`CommandPayload` checks that `authorize` is present, not what it is over).
- Actor and input: a game attaches a policy whose check is annotated `(ctx: nw.Ctx, request: { y: string })` to `nw.command({ data = t.struct({ screen = t.u8 }), ... })`, directly or as `nw.all(forMenu, forOther)`.
- Wrong outcome: zero diagnostics in both spellings. At run time the check reads fields the payload does not have.
- Probes: `audit-types/probes/views_an.luau:41` and `all_an.luau:46` (case E): no diagnostic. `verify-2/probes/types6.luau` — clean; `types6_run.luau` — `handlers ran: 0 of 2`, `types6.single @authorize: the policy raised: …types6_run:10: attempt to get length of a nil value`.
- Verifier, wider: it fails closed at run time, per request. A single policy whose request is `{ screen: string }`, `string`, or `{ screen: number, admin: boolean }` on a channel whose data is `{ screen: number }` gets no diagnostic (`types6b.luau`, lines 26–28); the only reported lines are 35 and 36, two policies inside one `nw.all` conflicting with each other. Corrected claim: "the declaration never compares a policy's request type with the channel's `data`; `nw.all` compares the policies with each other and nothing else."
- A fix has to guarantee: a check's request type is tied to the channel's payload at the declaration, or the documentation stops implying it is.

### M6-36 [경고] A hand-written audience table whose `scope` and `kind` disagree is accepted, and delivery follows `kind`
- Ids: TYPES-7. Severity: 경고 (`verify-2`); auditor 미미, on an inference. Why it moved: the verifier ran the delivery — "a subset-typed channel whose `publish(player, value)` goes to every player … is the same gap in the direction that discloses, and is not written down". Not higher "because the table is hand-written by the game against four frozen sentinels that exist so it need not be".
- Evidence: acceptance measured by both; delivery inferred by the auditor and measured by the verifier.
- Known: in part. The second declaration below is `SECURITY-REPORT-M4.md:549`, "nice to have"; the crash a plain-table audience causes inside a namespace is M4 #40, open, which the tracker re-measured in both halves and would rate 경고.
- Location: `src/api/Channel.luau:763` (only `type(audience.scope) == "string"` is asked); `src/api/View.luau:440` (`broadcast` exists when `scope == "everyone"`); `src/transport/Recipients.luau:380-398` (recipients are chosen by `kind`).
- Actor and input: a game writes `audience = { scope = "nobody", kind = "everyone" }` or `{ scope = "everyone", kind = "owner" }`.
- Wrong outcome: the scope the type and the view go by and the kind delivery goes by disagree. The first has no `broadcast` in its view and its `publish(p1, value)` goes to every player.
- Probes: `audit-types/probes/matrix.luau`, cases #102–#105: analysis and load both accept. `verify-2/probes/types7_run.luau` — `first = { scope = "nobody", kind = "everyone" }:` `server view has broadcast: false`, `publish(p1, value): sendAll — every player (3 B)`.
- Verifier, narrower on "analyzes clean": outside a namespace the two declarations are clean (`types7c.luau`); the same literals inside `nw.namespace` are reported, seven diagnostics, the first a type-function crash (`types7.luau` — M4 #40); with the scope annotated as a singleton through the library's exported type, `local nobody: nw.Audience<"nobody"> = …`, it is clean, namespace and all, and `ns.server.second:broadcast(...)` on the `kind = "owner"` channel is accepted (`types7b.luau`). So the claim holds for a game that annotates the table with `nw.Audience<S>`, which accepts any `S`.
- A fix has to guarantee: an audience is one `nw.audience` built.

### M6-37 [경고] Analysis and load disagree on 78 of 130 declarations
- Ids: TYPES-8. Severity: 경고 (`verify-2`); auditor 미미. `verify-2` gives no reason for the difference; M4-1 rated the same finding 경고 at nineteen.
- Evidence: measured. `verify-2` marked it PLAUSIBLE because `matrix.luau` was not in its worktree; the coordinator's run of the archived probe reproduces the count.
- Known: `SECURITY-REPORT-M4.md:316` (seven, 미미), `SECURITY-REPORT-M4-1.md:274` (nineteen, 경고), `PLAN-M4` §9 "open and not yet placed: … 41". The tracker re-measured it on 29 declarations of its own (18 silent in analysis). The claim's contribution is the count.
- Location: `src/types/init.luau` constructors and `src/api/Channel.luau` `require*` helpers throughout; the generator is `audit-types/probes/matrix.luau`, the table `matrix.out`.
- Actor and input: a game writes any of: a nested optional, `t.struct({})`, numeric bounds reversed or fractional, a misspelt `TextOptions` key (`patern`), a refused map key kind, a default out of range, `authorize = true` / a bare function / `Policy?` / an `any` holding nil, `rate = math.huge | 0 | -1 | NaN`, `burst < rate`, `timeout = -1`, `nw.all()`, a namespace named `""` or `"a.b"`, `nw.configure` with an unknown severity.
- Wrong outcome: clean analysis, then an error at load. `DESIGN-API.md` §2 calls G1–G3 type errors, and for these spellings they are load errors only.
- Probes: `audit-types/probes/matrix.out` ends `78 of 130 disagree between V2 analysis and runtime`. Its rows divide into 74 where analysis accepts and load refuses, and 4 where analysis reports and load accepts: #76 `t.struct({ a = t.u8, b = nil })`, #77 `t.struct({ a = (t.u8 :: any) })`, #84 `nw.command({ data = S, rate = 20, authorize = nw.all(allow, onlyY) })` and #106 `nw.state({ data = S, audience = eitherAudience })` — the last two are the shapes of M6-38. The other 52 agree (41 both accept, 11 both refuse). None of the 78 is a channel that runs without a policy, a rate or an audience. `verify-2/probes/mini_matrix.luau`, 52 declarations of the verifier's own — `28 of 52 get a different verdict from the analyzer than from the runtime; 0 built channels break G1, G2 or G3`, all 28 one way.
- One sentence this table does not bear out: the auditor's heading, "analysis accepts what load refuses, 78 of 130", is wider than its own table by those 4. The claim as the verifier received it — 78 get a different verdict, and none is unsafe — holds.
- Verifier: not all are numeric bounds, the class `PLAN-M4` §9 says "cannot be closed at analysis": `authorize = 5`, `authorize = function() end` and `store = {}` are shapes.
- A fix has to guarantee: nothing new for safety; the documents should say which half of each guarantee is a type error.

### M6-38 [경고] Two valid declarations fail analysis with a raw type-function message
- Ids: TYPES-9. Severity: 경고 (`verify-2`, both halves); auditor 미미. Why it moved: the first is the shape the documents' own examples have, no message names the fix (`CLAUDE.md` §9), and `DESIGN-API.md` says of this family that "the `any`-in-`nw.all` case was the one a game hit by accident, and it is gone". "It fails closed — a false refusal, not a hole — which is why it is 경고."
- Evidence: measured.
- Known: in part. (a) `tests/tutorial_ok.luau:160-164` records it for a request typed `any`. (b) is M4 #40 (open), and the knock-on diagnostic on a good channel is what `DESIGN-API.md` "One bad channel is not one bad channel" documents as a limit.
- Location: `src/api/Channel.luau:551-575` (`OutboundScope`), `src/api/View.luau` `channelView` (reported as `[string "channelView"]:125`), and `nw.all` at the `CommandPayload` call.
- Actor and input: (a) `nw.all(bare, forMenu)` where `bare`'s check is `function() return nw.allow() end` or `function(ctx) ... end` — the shape `docs/DESIGN-API.md:566-570` and `src/api/Policy.luau`'s own examples use. (b) `audience = x` where `x: nw.Audience<"everyone" | "subset">`.
- Wrong outcome: (a) `Type functions do not currently support types of the form '*error-type*'` on the declaration, which the run time accepts and serves; annotating the composition `nw.Configured<T>` clears it. (b) `type.value: expected self to be a singleton, but got union instead`, on the namespace and on every view call of every channel in it, the honest ones included.
- Probes: `audit-types/probes/all_an.luau` cases A, B, C, G, H; `holes_an.luau:23-38` (`holes_an.out`). `verify-2/probes/types9a.luau` — eleven diagnostics for one declaration; `types9a_run.luau` — `runtime accepts the declaration: true`, `handler received screen = 4; reports = 0`; `types9b.luau` — line 16, `ns.server.other:listen(...)`, a signal with nothing wrong with it: `does not have key 'other'`.
- A fix has to guarantee: the auditor wrote none. Both messages are type-function failures that name neither the channel nor the fix.

### M6-39 [경고] A departed player's remaining handlers run after `forget`, and leave a context record nothing removes
- Ids: DOC-10. Severity: 경고 (`verify-4`). From the transport contract-header worker; no auditor examined it.
- Evidence: measured. Known: no. `forget`'s own comment (`Inbound.luau:1717-1727`) describes this outcome as the defect it fixed for queued packets.
- Location: `src/transport/Inbound.luau`, `forget` and the dispatch walk over a pending list; `src/api/Context.luau:77`, `:151` (a strong table, and `acquire`).
- Actor and input: a player's packets are being dispatched when one of their handlers yields; the player leaves (`PlayerRemoving` → `forget`) before the walk resumes.
- Wrong outcome: when the walk resumes, the remaining handlers run for the player who left, and `acquire` rebuilds a record for them which nothing forgets again.
- Probe: `verify-4/probes/doc10.luau` — `after forget: Context.generation(alice) = 0 (0 is "no record")`, `n=2 ctx.player=alice after she left=true`, `after the walk: Context.generation(alice) = 2 (above 0 is a record that exists again)`.
- Verifier, one word corrected: the context *is* released — `Context.release` runs after each handler. What never happens is `Context.forget`. It needs a handler that yields, which `mistakes.md` 5 documents as a mistake and netweave chose to report rather than refuse. One record and one `Player` reference per occurrence.

### M6-40 [경고] The server's first frame seals the protocol, with no packet sent or received
- Ids: DOC-11. Severity: 경고 (`verify-4`). From the API contract-header worker; no auditor examined it.
- Evidence: measured with the frame copied by hand and the modules real. Needs Studio: that `PostSimulation` fires between `require(netweave)` and the line after a one-frame yield.
- Known: no. M4 #35 (open) is the server sealing on a client's first packet (`Driver.luau:230-233`), a different trigger. See M6-31 for the other defect at the server's seal.
- Location: `src/transport/Driver.luau:253-255` (the server's frame calls `replicate()` unconditionally), `src/replication/Tick.luau:597` (the tick calls `channels()`), `src/api/Namespace.luau:384-390` (`Namespace.replicated`, which seals).
- Actor and input: a server script requires netweave, declares one namespace, yields one frame, then declares a second namespace.
- Wrong outcome: the second declaration raises because the protocol was sealed by the first frame's tick. Every document says "before the first packet" (`step2-declare.md:102-118`, `Namespace.luau:109`, `DESIGN-API.md:235`, `README.md:171`), and the error names a client cause on a server.
- Probe: `verify-4/probes/doc11.luau` — `buffers sent 0, batches received 0`, `the next namespace: ok=false`, `…src\netweave:333: the namespace shop was declared after the protocol was sealed. … on a client the first packet to arrive seals the protocol, so a yield before this line is enough to lose the race.`
- Verifier, wider: a server that requires netweave and yields before declaring *anything* is sealed empty, and every declaration after it raises. It is loud and happens on every start, so a game finds it at once; what is wrong is the contract.

### M6-41 [경고] An observer that raises is swallowed with nothing said
- Ids: DOC-12. Severity: 경고 (`verify-4`). From the API contract-header worker; no auditor examined it. The transport auditor has the line as a note.
- Evidence: measured. Known: no.
- Location: `src/api/Observer.luau:184-186` (`report` returns its message), `:384` (`xpcall(observer, report, record)`, whose results are dropped).
- Actor and input: a game registers an `nw.observe` callback that raises; a rejection is then emitted.
- Wrong outcome: the raise goes nowhere: no console line, no report, no count says the observer failed. A handler's raise is reported at stage `handler`; the game's own monitoring failing on every refusal is not reported anywhere.
- Probe: `verify-4/probes/doc12.luau` — `the raising observer was called 5 times; the observer after it 5 times; the rig's own collector saw 5`, `lines or reports that mention the observer's failure: 0`.
- Verifier: the docstring promises that a throwing observer "does not stop the others or the batch", which is true and is the right half; that it is also silent is promised nowhere.

## Findings — 미미

### M6-42 [미미] A change packet's overstated instance count is not detected, and the packet behind it reads the wrong Instance
- Ids: CODEC-7, REPL-10, TRANSPORT-11 (second half). Severity: 미미 from all three auditors and all three verifiers.
- Evidence: measured, five times. Known: `PLAN-M6` §6, "a change packet's *overstated* instance count is not detected, only its understated one; closing it needs `Sink.change` to say whether it read to the end (#5)", and `Batch.luau:978-983` says the same in its own comment. Established as written; not worse than listed. The byte half of the same missing signal is M6-21.
- Location: `src/transport/Batch.luau:957-990` — the change branch tests "more than counted" only (`:984`, `Buffer.instanceCursor() > instanceEnd`), against the ordinary branch at `:992-1021`, which checks both; the bound itself is `Buffer.limitInstances` (`src/codec/Buffer.luau:719`).
- Actor and input: whoever writes a change packet — a server; nothing in netweave writes such a packet and no client-to-server class carries a change. A change whose frame says two Instances and whose payload reads one, with a packet behind it.
- Wrong outcome: the packet behind it reads its Instance one entry late and is delivered with the wrong one. The same lie on an ordinary packet is refused at `parse`.
- Probes: `audit-codec/probes/sidecar_count.luau` — `delivered: world[1] who=a; shout who=c n=2          (the honest batch delivers who=b)`. `audit-replication/probes/overcount.luau` — `subject 2: server names B, listener was told C`, `reports: 1` (about subject 3's missing Instance, not about a count). `audit-transport/probes/client_side.luau`, case 3 — `the listener heard: carry 1=nobody, carry 2=first`, `reports: 0; resyncs asked: 0`. `verify-4/probes/codec7.luau`, `verify-2/probes/repl10.luau`, `verify-3/probes/t11_change_frame.luau` part (b): the same.
- A fix has to guarantee: a change that consumed fewer Instances than it counted is refused, as one that consumed more already is.

### M6-43 [미미] A `RESYNC` arriving at a client raises inside the read phase and costs the rest of the batch
- Ids: TRANSPORT-10, DOC-9. Severity: 미미 from the auditor, `verify-3` and `verify-4`. DOC-9 is from the transport contract-header worker.
- Evidence: measured. Known: no.
- Location: `src/transport/Inbound.luau:1221-1226` — `resyncs[sender] = seen` at `:1225` with `sender == nil`, which is what a client's sender always is; `sink.resync` (`:1162-1240`) has no `isServer` exit. The raise is caught at `:1537` and reported at `:1544`.
- Actor and input: a server that is not netweave's — hostile, or a build with a bug — sending `note 1, RESYNC(mirror), note 2, note 3` to a client that has a baseline store, which a real client has.
- Wrong outcome: `table index is nil` inside the read phase; `note 2` and `note 3` are never delivered (G5), and the report names a source line.
- Probes: `audit-transport/probes/client_side.luau`, case 1 — `notes the listener heard: 1`, `report: ? parse [11 B]: the read phase raised: …\src\transport\Inbound:1225: table index is nil`. `verify-3/probes/t10_resync_at_client.luau` — the same, and `the next honest batch on that endpoint: delivered 9, reports 0`. `verify-4/probes/doc9.luau`.
- Verifier: nothing in netweave puts that packet in front of a client. What it shows is a `Batch.read` path that raises ("Nothing here raises", `Batch.luau:662`), "which is G5 held by the guard rather than by the reader". On whether the suite's fuzzer could reach it, the two sources differ; see "Noticed but not rated".
- A fix has to guarantee: a control packet a client has no business receiving is refused with a constant reason and stepped over, like any other.

### M6-44 [미미] A required field set to nil in a patch raises in the VM's words
- Ids: REPL-11. Severity: 미미 from the auditor and from `verify-2`.
- Evidence: measured. Known: `PLAN-M6` §6 ("a required field set to nil in a *patch* still reaches the leaf writer, which raises in the VM's words; D-14 gave the snapshot path `Serdes`' 'field is missing' and the patch path did not change"). Established as written.
- Location: `src/codec/Serdes.luau:462`, reached from `Delta`'s patch writer; the snapshot path has its own message at `src/replication/Delta.luau:509`.
- Actor and input: an honest game that sets a required field to nil on a subject a client already holds.
- Wrong outcome: the report reads `…\src\codec\Serdes:462: attempt to compare number <= nil` — no field name, no fix — where the same mistake on a first send reads `[netweave] field "n" is missing`. Contained: the subject is not sent, other subjects are.
- Probes: `audit-replication/probes/inflight.luau`, last two lines; `audit-tracker/probes/m6_open.luau g` (reported once, 0 more in 50 frames; the client keeps `gold = 5` while the store holds nil); `verify-2/probes/repl11.luau` — `contains "attempt to compare number <= nil": true; names the field: false`.
- A fix has to guarantee: both paths name the field.

### M6-45 [미미] `burst` has no upper bound and no lint
- Ids: API-4. Severity: 미미 (`verify-1`); auditor 경고. Why it moved: "Only the game's author can write it and the number has to be typed."
- Evidence: measured. Known: no.
- Location: `src/api/Channel.luau:661-682` (`checkedBurst`: whole, finite, not below `rate`, nothing else) beside `:598-634` (`BINDING_RATE`, `lintRate`, which look at `rate` only); `src/transport/Budget.luau:142-153` (a sender's bucket opens holding `burst` tokens).
- Actor and input: a game declaring `nw.signal({ data = …, rate = 1, burst = 2^53 })`. Any client then floods the channel.
- Wrong outcome: `rate = math.huge` is refused and `rate = 1e6` is linted; `rate = 1, burst = 2^53` is accepted silently by both layers and admits every packet a client can send, with `rate = 1` as the line a reviewer reads.
- Probes: `audit-api/probes/burst_unbounded.luau` — `rate = 1, burst = 2^53 : 1000000 of 1,000,000 packets admitted in one instant`. `verify-1/probes/api4.luau` — `deep: admitted=1000000 refused=0`, `plain: admitted=1 refused=999999`.
- Verifier: worth a line because `DESIGN-API.md` §10 says `rateUnbounded` exists for a declaration where "G2 has been satisfied on paper only", and this is the same declaration spelled with the other field.
- A fix has to guarantee: a bucket depth that cannot bind is treated as a rate that cannot bind is — the same rule, the same severity knob.

### M6-46 [미미] `nw.namespace` accepts a name the digest cannot carry
- Ids: API-7. Severity: 미미 from the auditor and from `verify-1`.
- Evidence: measured. Known: no.
- Location: `src/api/Namespace.luau:66-97` (`checkName`: non-empty, no dot, not a duplicate — no length or byte check), against `src/transport/Batch.luau:217-218` and `:602` (`DIGEST_MAX_NAME = 255`) and the reason at `src/transport/Inbound.luau:228-229`.
- Actor and input: an honest game with a namespace name longer than 255 bytes, on two builds that disagree.
- Wrong outcome: the peer's honest digest is refused at `parse` as claiming "a longer name than any declaration can hold" — a declaration holds it — so the mismatch is reported as two hashes and never named, which is what `PLAN-M5` D-7 added the digest for.
- Probes: `audit-api/probes/surface.luau`, section C — `namespace names accepted: 256 bytes=true  a NUL=true  a newline=true  a pipe=true`. `verify-1/probes/api7.luau` — at 255 bytes `protocol reports naming a namespace: 1`, at 256 bytes `0`.
- A fix has to guarantee: the set of names a declaration accepts and the set a digest reader accepts are the same set.

### M6-47 [미미] `nw.internal` is typed, needs no cast, and the modules behind it are unfrozen
- Ids: API-8. Severity: 미미 from the auditor and from `verify-1` ("game code switching off its own library, by a name that says internal"). The tracker auditor would rate the same row 경고: "the public, typed `nw.config` is an unfrozen module table: one assignment silences a wire rule or resets configuration, with no cast".
- Evidence: measured. Known: M4 finding 9 (`SECURITY-REPORT-M4.md:130`; open in the M4-1 disposition table; `PLAN-M4` §9, "open and not yet placed"). Unchanged.
- Location: `src/netweave.luau:522-529`.
- Actor and input: a game script calling `nw.internal.observer.setSink(function() end)`, `.namespaces.reset()`, `.transport.uninstall()`, `.context.setGuarded(false)`, or the public `nw.config.reset()`.
- Wrong outcome: all analyze clean with no cast and all work; the only spelling-out is the `@private` docstring.
- Probes: `audit-api/probes/types_probe.luau` (last five lines: 16 diagnostics, none on them) and `surface.luau` A. `audit-tracker/probes/small_edges.luau` — `nw.config.severityOf = function() return "off" end` through the public table succeeds. `verify-1/probes/api8_11.luau` — `table.isfrozen(nw)=true table.isfrozen(nw.internal)=true`, `table.isfrozen(nw.config)=false; nw.config == nw.internal.config: true`.

### M6-48 [미미] A declaration that fails half way leaves its channels claimed
- Ids: API-10. Severity: 미미 from the auditor and from `verify-1`.
- Evidence: measured. Known: M4 finding 16 (open in the M4-1 disposition table; `PLAN-M4` §9), and M4-1's "duck-typed non-channel" 미미. The raw `View` message for a table that is not a channel is the one detail those reports do not have.
- Location: `src/api/Namespace.luau:181-213` writes `key` and `qualified` before `View.build` at `:240-241` can fail.
- Actor and input: a game whose `nw.namespace` call raises — `{ good = realSignal, bad = { primitive = "x", qualified = "" } }` — and a second attempt in the same VM: a test or a hot reload.
- Wrong outcome: the first call raises `View:440: attempt to index nil with 'scope'`, the VM's words; declaring the corrected table again is refused with "first.good is already declared as first.good".
- Probes: `audit-api/probes/surface.luau` B. `verify-1/probes/api8_11.luau` — `over 20 key spellings: the real channel was left tagged in 20, untouched in 0`.

### M6-49 [미미] Old solver: nothing is reported in the game's file, and the recorded numbers are stale
- Ids: TYPES-10. Severity: 미미 from the auditor and from `verify-2`.
- Evidence: measured. Known: the requirement is documented (`DESIGN-API.md` §7); the record is what is wrong.
- Location: `docs/DESIGN-API.md:24` and `:876-898`; `src/netweave.luau:40-44`.
- Actor and input: a strict-mode place that has not opted into the new solver (`--flag:LuauSolverV2=false`) and a game file with seven guarantee violations.
- Wrong outcome: new solver, 7 diagnostics in the file; old solver, 0 in the file and 115 inside `src/`. `DESIGN-API.md:24` says 390 errors inside `src/` and 76 for `tests/api_reject.luau`; measured at this commit, analysing that file gives 125, 115 of them inside `src/` and 10 in the file, against 40 on the new solver. Every ranged constructor call (`t.u8(0, 10)`) is `Cannot call a value of type Type<number>` in the game's own file, so a game on the old solver sees errors on correct declarations and none on wrong ones. G1, G2 and G3 still hold at load and G6 by absent methods; the `Trusted` brand and payload typing do not exist.
- Probes: `audit-types/probes/old_consumer.luau` and the auditor's table of nine suite files (`api_ok` 130 total and 15 in the file, down to `replicate_reject` 115 and 0). `verify-2/probes/an_ver.sh` with `count.sh` — `false, tests/api_reject.luau: total=125 under-src=115 under-tests=10 under-audit=0`; a stand-in consumer of the verifier's: 7 on the new solver, 115 and 0 in the file on the old.
- Verifier: 125 and 115 as claimed. Two more: analysing all of `src/` on the old solver gives 580, not 390, with luau-lsp 1.69.0 and 1.70.1 alike, so the version is not the cause; and the document says `api_reject` has "24 declared ones" where its header is `-- netweave:expect 40`. The decision the stale numbers support is unchanged or stronger.

### M6-50 [미미] The `PayloadOf` docstring prescribes a spelling that does not resolve
- Ids: TYPES-11. Severity: 미미 from the auditor and from `verify-2`.
- Evidence: measured. Known: `SECURITY-REPORT-M4-1.md:95`, #38, "the path the docstring prescribes … is still `Unknown type` (new finding)". The limit itself is stated in `docs/tutorial/step9-naming-the-types.md:76-78`, `step1-install.md:54`, `mistakes.md:204` and `example-trade.md:24`; the source docstring does not say it.
- Location: `src/types/init.luau:11` (`local t = require(Packages.netweave).types`) with `:203` (`type Shot = t.PayloadOf<typeof(ShotType)>`); `README.md:214-216` puts "`nw.types` is the schema library" and "`t.PayloadOf<typeof(schema)>`" in one sentence.
- Wrong outcome: following the module's own docstring gives `Unknown type 't.PayloadOf'`, and the same for `t.Type` and `t.Descriptor`.
- Probes: `audit-types/probes/payloadof_an.luau:15, 45, 46`. `verify-2/probes/types11.luau` — `types11.luau(7,13): TypeError: Unknown type 't.PayloadOf'`; the control requiring the module resolves and reduces.

### M6-51 [미미] `t.vector3` accepts a hand-built component table
- Ids: DOC-1. Severity: 미미 (`verify-4`). From the codec contract-header worker. No auditor rated it; the codec auditor has it as a note and the tracker as row 41's case A15.
- Evidence: measured. Known: no.
- Location: `src/types/init.luau:1362` (`vectored` checks `type(component) == "table"` and `component.kind == "number"` and nothing else); the comment at `:1378` says "a forged table is refused either way"; the raise is at `src/codec/Ir.luau:389`.
- Actor and input: a game calls `t.vector3({ kind = "number", min = 0, max = 10 })`, and separately `t.vector3({ kind = "number" })`.
- Wrong outcome: the first returns a value for which `t.isType` is true and which lowers to 3 bytes; the second is accepted by `t.vector3` and `Ir.lower` then raises in the VM's words.
- Probe: `verify-4/probes/doc1.luau` — `t.vector3({ kind = 'number', min = 0, max = 10 }): accepted = true`, `Ir.lower: false …src\codec\Ir:389: attempt to perform arithmetic (sub) on nil`.
- Verifier: the comment is false. Only a game's own declaration can do it and strict mode refuses the argument.

### M6-52 [미미] Three reader refusals build their reason per packet
- Ids: DOC-4. Severity: 미미 (`verify-4`). From the codec contract-header worker; no auditor rated it.
- Evidence: measured, by counting distinct strings as `CLAUDE.md` §9 asks. Known: no; `PLAN-M6` §6 carries the same residue for `Query.invoke` (see the rejected TRANSPORT-14).
- Location: `src/codec/Serdes.luau:3427` (the array reader's "array claims …"), `:3475` (the map reader's "map claims …"), `:3811` (the instance reader's "the sidecar holds a <type> …").
- Actor and input: a client sends 2,000 packets on one channel, each with a different out-of-range element count, or a different non-Instance type in the sidecar.
- Wrong outcome: the rule §9 states and `Observer.luau:217` promises — the rejection path allocates nothing a flood can drive — is not kept by these three.
- Probe: `verify-4/probes/doc4.luau` — `t.array(t.u8), 2,000 packets each claiming a different count: 2000 refusals ({ parse = 2000 }), 2000 distinct reasons`; `control: t.u8(10, 20) out of range, 2,000 packets: 2000 refusals, 1 distinct reasons`.
- Verifier, narrower for the map: its reason is distinct per count only up to what D-9 lets the key name — 257 distinct for a `u8` key, 2,000 of 2,000 for a `u16` key; the sidecar reason is one string per type name (9 distinct), formatted on every refusal. Each packet was admitted by the budget first, so the cost is one short string per packet inside the declared rate; "it harms nothing measurable".

### M6-53 [미미] Two bad arguments raise in the VM's words
- Ids: DOC-5. Severity: 미미 (`verify-4`). The `t.array` half is from the codec contract-header worker, the `nw.command(nil)` half from the API one. No auditor rated it; the tracker's null results note the first.
- Evidence: measured. Known: no.
- Location: `src/types/init.luau:1836`, `:1837` (`t.array`'s length check); `src/api/Channel.luau:777` (the constructors' first read of the spec, `rejectForbidden`).
- Actor and input: a game calls `t.array(t.u8, "x")`, and separately `nw.command(nil)`.
- Wrong outcome: `attempt to compare number <= string` and `attempt to index nil with 'audience'`, with no netweave message, where `t.map` and `t.set` given the same bad bound raise one that names the fix.
- Probe: `verify-4/probes/doc5.luau` — `t.array(t.u8, "x")      -> …src\types:1836: attempt to compare number <= string`, `nw.command(nil)         -> …src\api\Channel:777: attempt to index nil with 'audience'`.
- Verifier: all seven constructors answer `nil` at `Channel.luau:777`. `tools/messages` reads `error(` calls and cannot see a raise the VM makes. Strict mode refuses both calls.

### M6-54 [미미] Declaration errors name a line inside `src/`, a wrong line, or no line
- Ids: DOC-6. Severity: 미미 (`verify-4`). The `src/types` `check` half is from the codec contract-header worker, the namespace, `configure` and `Channel` half from the API one. No auditor rated it.
- Evidence: measured under lune; the cause of the second group was not isolated. Known: in part — the first four rows below are the open M4-1 미미 ("`nw.namespace` / `nw.configure` errors point into netweave"), which the tracker re-measured (`src\netweave:333`, `src\netweave:275`). The other five are not in that finding.
- Location: `src/netweave.luau:275` and `:333` (the `nw.configure` and `nw.namespace` wrappers take the level); the helpers that raise at level 3: `src/types/init.luau:681`, `src/api/Channel.luau:587`, `:639`, `:708`.
- Actor and input: a game script makes one mistake in each of eleven declarations, each on a line of its own, at a module's top level and inside a function.
- Wrong outcome: nine of eleven are misplaced. A namespace name, a namespace entry, a `configure` limit and a `configure` rule report `src\netweave:333` or `:275`. A range, a struct field, a rate, `data` and `authorize` report no position at a module's top level and, inside a function, the *caller's* line — "a wrong line presented as the right one". The forbidden-field and `validate` cases name the game's line.
- Probe: `verify-4/probes/doc6.luau` with `doc6cases/` — `range              | no position                        | game file, line 10 (the mistake is on 7)`.
- Verifier, wider than "a `src/types` frame": lune's stack shows the game's line directly above the helper with no constructor frame between, so the level lands one frame too far; inlining under `--!optimize 2` fits and was not tested. The traceback still shows the game's line.

## Rejected claims

- **API-9** — "the channel record is not frozen, so a cast removes a policy" (auditor 미미, known M4 finding 6). REJECTED by `verify-1`, *documented decision*: the run-time half reproduces, but the decision is written at `Channel.luau:90-106` and in `PLAN-M5` with its cost ("a forgery you have to write is one a reviewer sees"), its premise holds at `88e0252` — the same writes without the cast are refused as read-only (`verify-1/probes/api9_types.luau`) — and the claim's own input spells the `:: any` the decision turns on.
- **TRANSPORT-14** — "`Query.invoke` builds its over-limit reason per call" (auditor 미미, inferred; known, `PLAN-M6` §6). REJECTED by `verify-3`, *not a wrong outcome*: the line interpolates as claimed, and 2,000 refused calls produce one distinct string, nothing is written to the wire, and the only party that can make the call is the game's own client code (`verify-3/probes/t14_invoke_reason.luau`: `2000 more calls: requests written 0, reports 2000, distinct reason strings 1`).

## The tracker's re-establishment

The tracker auditor took every item earlier audits left open — `PLAN-M6` §6's "Found while fixing, not fixed", the M4 report's rows not recorded closed, and M4-1's own findings not recorded closed — and established each from the code at `88e0252`: measured (m), read (r), or not re-established. Its report (`audit-tracker/REPORT.md` §2) has one row per item and no totals; the counts below are counted from its rows by this report.

| List | Rows | Open | Open in part | Closed | Closed differently | Changed | Not re-established |
|---|---|---|---|---|---|---|---|
| `PLAN-M6` §6 | 14 | 10 | 0 | 4 | 0 | 0 | 0 |
| M4's rows not recorded closed | 36 | 25 | 0 | 4 | 1 | 1 | 5 |
| M4-1's own findings not recorded closed | 15 | 9 | 1 | 2 | 0 | 1 | 2 |
| **Total** | **65** | **44** | **1** | **10** | **1** | **2** | **7** |

The tracker labels the `PLAN-M6` §6 rows `M6-1` to `M6-4` and `M6-a` to `M6-m`. They are written `§6-1`, `§6-a`, … here, because `M6-n` is this report's finding number.

Rows whose status changed, and rows not re-established — the open rows that stayed open as recorded are in the tracker's report and not repeated:

| Item | Recorded as | At `88e0252` | Evidence, or why not |
|---|---|---|---|
| §6-1, a value naming an unseen Instance is a standing resync loop | struck, `b8fc21c`, D-12 | **closed** (m) | `replication_runtime` over `b8fc21c~1` `src/`: 12+ FAILs, e.g. `and the channel is not asked for again: expected 0, got 1`; green at `88e0252` |
| §6-2, a nested struct of absent optionals can never arrive | struck, `1b9132f`, D-13 | **closed** (m) | over `1b9132f~1`: `replication_runtime` fails (`40 windows at rest are no asks…: expected 0, got 43`), `delta_runtime` fails |
| §6-3, a snapshot folded into a held baseline keeps a cleared optional | struck, `3e2fd35`, D-14 | **closed** (m) | over `3e2fd35~1`: `replication_runtime` 9 of 271 fail, `delta_runtime` 10 of 312 fail |
| §6-4, a removal in the same tick as a resync never reaches the listener | struck, `3e2fd35` | **closed** (m) | the same run; `baseline_runtime:143` calls `stale`, which does not exist before the fix |
| §6-a, a subject that is itself an unseen Instance | open, costed as one resend per `resyncTicks` | **open, worse than written** | M6-5 |
| §6-e, a subject removed past `baselinesPerClient` | open, one line | **open, one more route** | M6-25 |
| §6-h, a peer-supplied namespace name reaches the console raw | open, "bounded, once per refused peer" | **open, and changed**: the bound does not hold for observers | M6-10, M6-15 |
| M4 #24, patch-length varint | open | **closed differently** (r) | superseded by M6 D-9: `Batch.luau:317-333` widens the length in place |
| M4 #34, Edit-mode install guard | open in `PLAN-M4` §9 | **closed** (r); the tracker is the stale side | `netweave.luau:101-117` (`live()`), `tests/editmode_runtime.luau` green; M6 closed it (#15). Pre-fix run not done |
| M4 #51, `WIRE-FORMAT` §6 "clamped" | open | **closed** (r) | struck through and corrected at `WIRE-FORMAT.md:647-659` |
| M4 #52, "`nw.observe` replaces the console" | open | **closed** (r) | struck at `DESIGN-API.md:126` and `:1027` |
| M4 #53, "`error` reports every occurrence" | open | **closed** (r) | struck at `DESIGN-API.md:1091`, explained `:1094-1097` |
| M4 #69, stale `src/` docstrings | open | **changed**: partly fixed (r) | fixed: `Driver.luau:265`, `Inbound.luau:374-379`. Still stale: `Channel.luau:945`, `Transport.luau:56`, `Recipients.luau:37`, `types/init.luau:11`, `tests/example_runtime.luau:8`, `tools/messages.luau:6` |
| M4-1, `Driver` / `Link.roblox` Studio sections | open | **closed** by reading only (r) | `tests/roblox_runtime.luau:791-878` has the section. Not run: Studio |
| M4-1, `findLuauLsp`, selene scoping, the checkers | open | **closed** by the baseline only | `analyze`, `selene`, `tools/*` green; not mutated |
| M4-1, `CLAUDE.md` false statements | open | **changed**: one new (m) | §6 says a rokit shim falls back to the home manifests; `lune` run from a directory with no manifest in any ancestor answered "Failed to find tool 'lune' in any project manifest file". True for `luau-lsp` as measured there, not for every tool |
| M4-1, the dispatch loop loses a batch to one raise (row 32) | open | **closed** (r) — by the transport auditor | `Inbound.luau:687-780`: `pcall` per entry, reported at `handler` with the channel and player |
| M4 #8, `readVarint` past 32 bits | — | **closed** (r) — by the codec auditor | `Buffer.luau:1293-1316` |
| M4-1, `t.string` pattern cost | closed, `PLAN-M4.md:1043` (`6465deb`) | **reopened** | M6-9 |
| M4 #2, zero-byte array and map elements | closed, `SECURITY-REPORT-M4-1.md:59` (`2596da8`) | **reopened** | M6-13 |
| M4 #43, `Policy<T>` never binds to the channel payload | closed, `PLAN-M5` phase 3 | **reopened** | M6-35 |
| M4 #24's cost, one attempt per recipient per tick for ever | closed by the `jammed` gate | **reachable again** by a NaN | M6-28 |
| The hello flood's cost | `Protocol.luau:566-569` says measured and closed in M3 phase 9 | **reachable again** | M6-10 |
| M4-1, arrays of optionals measured with `#` | closed in the codec and `Tick.snapshot` | **residue** in `Delta` | M6-3 |
| M4-1, a malformed pattern raises during matching | closed by `scanPattern` | **two more doors** | M6-14 |
| M4 #23, bare vector writers take NaN and infinity | open | open on the writer (m); **reader not re-established** | the reader needs `Vector3` and cannot run under lune. See M6-4 |
| M4 #31, joiner snapshot on real remotes | open | **not re-established** | Studio only |
| M4 #56, acceptance criterion 4 | open | **not re-established** | the tracker gives no reason |
| M4 #62, the Forbids column | open | **not re-established** beyond `:110` reading "—" for `nw.command` | |
| M4 #64, scope tables naming artifacts | open | **not re-established** | the tracker gives no reason |
| M4 #71, root static payload not spanned | open | **not re-established** | the tracker gives no reason |
| M4-1, `tools/messages`: the repair-marker list; extraction | open | **not re-established** (the first part, that it reads `src/api` only, is open) | `tools/messages.luau:204-252` |
| M4-1, `Roster.has` optional; `Delta.apply` contract in a `--[[ ]]`; `Budget.admit` refusal; free list; instance-reader concat; five smaller suite defects; six smaller bench defects; § citations; acceptance criteria 9 and 11 | open | **not re-established** | the tracker gives no reason |
| `PLAN-M5` leftovers: the Down-cell outlier; view mappers cannot localise; bare-namespace erasure has no canary; D-2 union alias | open | **not re-established** | the first needs Studio (`PLAN-M5.md:404, 680`) |

Severities the tracker auditor would rate differently from how the item is listed: §6-e 경고, "at the top of it"; §6-a 경고, with a cost the text does not state; §6-h 미미 for the console; M4 row 25 (`Baseline.keep(nil)`) 미미, because no caller in `src/` can pass nil; row 9 (`nw.internal`) 경고; row 40 (hand-built audience) 경고, because one malformed channel removes the typed views from every channel of the namespace.

## Null results

Checked and found sound, by area, as each auditor wrote it. In these lists `audit/probes/x` is `audit-<area>/probes/x` in the archive, an original claim id (`CODEC-2`, `REPL-4`, …) is the finding the table under "Verdicts at a glance" maps it to, and "see Notes" or a `§` number points into that auditor's own `REPORT.md`.

### Codec

Checked and found sound. Counts are from the runs named; seeds are arguments.

| Question | Probe | Result |
|---|---|---|
| Do the two unrolls write the bytes and read the values the per-field loop does, on shapes `tests/fused_runtime.luau` does not generate (`i8`, `i32`, narrowed `u53`/`i53`, ranged `f64`, quantised at `u16` and `u32` storage, enums of 17 and 300, defaults at a range's ends, two-level nesting, unions of two structs, exact arrays of optional structs, enum-keyed maps)? | `fused_diff` (seeds 20261204, 1, 2, 3, 5, 9) | 0 of 49,000 honest values differ in bytes or in what is read back; 0 of 588,000 mutated packets get a different verdict, value or cursor; 0 of 19,980 corrupted values (the two seeds that count them, 20261204 and 5) differ in whether the two routes refuse or in the words |
| Is every slot of the four unrolled bodies the same text as slot 1? | `slots` | 0 lines naming two slots outside a declaration list; slots 2–8 identical to slot 1 in all four, number rubbed out |
| Does removing a refusal from an unrolled reader or writer turn something red? | `mutants` (57 mutants) | All 57 go red somewhere. `tests/fused_runtime` alone stays green on 13 — see Notes |
| Does any byte sequence make a reader raise, overrun, or return a value its schema refuses, outside CODEC-2/4/5? | `schema_fuzz … plain` (seeds 11, 12, 13, 21, 22) | 1.28 million reads, 655,000 accepted: 0 raises, 0 overruns (150,000 of them with the packet limit short of the buffer), 0 refused by `check`, 0 unstable round trips; at most 4.5 table entries per byte |
| The same for the replicated reader (`Delta.apply`, `Serdes.nodeCodec`), with a deep-frozen baseline | `delta_fuzz 1 800 plain` | 151,400 applies, 16,698 honest patches: 0 raises, 0 overruns, 0 baselines touched, 0 results `check` refuses, 0 honest patches misapplied |
| Can `Buffer.UNSEEN` reach a listener, a baseline, a later packet, a later batch, `nw.validate`? Tried as a map key, a set member, an array element, a hole in an exact array of optionals, a union branch, an optional | `unseen_reach` | 0 listener calls handed it; no baseline holds it; an event behind the change in the same batch is refused as a missing instance; `allowUnseen` left on by hand is turned off by the next `beginRead` |
| Is the write state (`blockDepth`, the block cursor, a flagged writer's unreleased claim, bytes used, the sidecar) what it was after a raise from game data? | `fused_diff` (state check) | 36,192 mid-batch raises on seeds 20261204 and 5, each rewound as `Outbound.guarded` does and once more through `codec.check`: 0 batches differ from the batch without the raise, on either route |
| Do derived ceilings still hold past 16,383 bytes — honest side? | `ceilings` (seeds 20261204, 77) | 2,880 schemas written at their largest value, 253 of them past 16,383 bytes, widest 3.8 MB: 0 over `maxSize`; the same values as a replicated snapshot: 0 over the patch ceiling |
| — hostile side? | `ceilings` part 3 | Twelve frames (20,001 against a declared 20,000; 65,538 against 65,537; a 4 GB claim; five `0xFF`; a varint that never ends; an inner length past its frame; bytes left over): each refused at `budget` or `parse` without a raise, with the honest packet behind it delivered wherever the frame's own length could be trusted |
| Does the writer's frame widening (`patchVarint`, `Buffer.shift`) keep bytes and Instances in order when both varints widen? | `wide_frames` | 60 batches, 286 packets, plus 84 corners of 0–300 Instances × 0–40,000 bytes: 0 wrong, 0 raises, 0 reports |
| Does a value at the edge of a narrowed range come back accepted (`t.quantized` at min/max, `t.f32` with bounds no single holds)? | `quantized_ends` | 94,048 quantised and 36,000 f32 writes on four routes: 0 refused by the reader, 0 outside the range |
| Is a minimum above what a key can name refused? | `notes_checks` | Refused at `Ir:678` for `map(boolean, …, 3, 5)`, `set(enum2, 3)`, `map(u8(0,1), …, 5, 9)` |

Read and reasoned, not probed: `readVarint` refuses past 32 bits (`Buffer.luau:1293-1316`, M4 finding
8 is closed at this commit); `readInstance` moves the cursor on a refused read so `Batch.read` can
tell outrun from failure (`:1340-1356`); `holdsUnseen`'s stop at frozen tables is sound because only
delivered values are hardened and the merger clones the path to every changed leaf.

### Transport

Checked and found sound. Each line says how.

| What was checked | How | Result |
|---|---|---|
| A refused packet costing more than an accepted one | `audit/probes/refusal_cost.luau`: 50,000 packets in one batch, four kinds of refusal against an accepted control | 1.1–2.3 µs per refused packet against 2.6 µs accepted; 1–2 distinct reason strings per 50,000 refusals |
| A per-packet reason a flood can drive, in the read phase | read `Batch.read` and every `sink.*`; counted distinct reasons in the probe above | constants everywhere a peer sets the rate; `Batch.luau:681`, `:798` end the batch (one per batch); `:779` is once per batch, `ANOTHER_CONTROL_KIND` after; the over-ceiling reason is cached per ceiling (`:96-104`) |
| The digest re-decoded per round as a CPU amplifier | `hello_toggle.luau`, last section | cheaper per byte than over-rate packets by ~20× |
| A non-buffer or non-table reaching `Inbound.receive` | read `Link.luau:137-152` | `type(packed) == "buffer"` checked, `instances` coerced; `buffer.len` on wire junk is unreachable (that the drop is silent is TRANSPORT-15) |
| A client clearing the server's baselines, or a replicated id decoded on the server | read `Inbound.luau:424-462`, the direction check before decode | `desync` returns on the server; G6 refuses before a byte of payload is read |
| A varint past 32 bits; an instance count as a loop bound | read `Buffer.luau:1293-1316` (`:1310`), `Batch.luau:903-910` | fifth byte over `0x0F` refused; the count is a limit, never iterated |
| One `RESYNC` per frame buying a state per frame | read `Inbound.luau:1162-1240`; `WIRE-FORMAT.md:318-325` | one honoured per `resyncTicks` per (peer, channel); the deferred ask is reported at `replicate` with a constant reason; a refused peer's `RESYNC` is refused first |
| `Query.enter`: repeated call id, the in-flight ceiling | read `Query.luau:262-300` | constant reasons; slot returned on every exit |
| A refused query request as an amplifier | read `Inbound.luau:1488-1515`, `Outbound.reply` | one status reply per request, no larger than the request |
| A reply nobody is waiting for | read `Query.luau:406-424` | dropped without a report, by a decision written there (the timeout already reported); only a server sends replies |
| The dispatch loop losing a batch to one raise (M4-1 row 32) | read `Inbound.luau:687-780` | **closed**: `pcall` per entry, reported at `handler` with the channel and player |
| State left behind by a player who left | read `Inbound.forget` (`:1702-1769`), `Query.forget`, `Budget.forget`, `Outbound.forget`, `Driver.luau:264-280` | resync windows, owed asks, coalesced intents, queued entries, call slots and the parked buffer are all released |
| The pending-list pool | read `Inbound.luau` `claim`/`dispatch` | capped at 8 lists; returned after the walk, not before |
| D-12 itself: can `Buffer.UNSEEN` reach a listener, a baseline or a frozen value | read `Buffer.luau:1359-1417`, `:984`, `Inbound.luau:1341-1484` | no: the stand-in exists only while a subject is kept back, and the mode is turned off by `beginRead` |
| D-12 at rest | `unseen_flap.luau`, "steady" rows | 5 asks in 40 windows, as `PLAN-M6` D-12 measured; 15 in 640 |
| D-14's stale marker read by `Inbound` | read `Inbound.luau:1239`, `Baseline.luau:310-321` | marks without releasing a slot; nothing counted moves |
| A client held to unbounded memory by a netweave server | read `Baseline.new(false)`, `Driver.luau:186-191`, the queue, `Query` | the listener-less queue is `queueCapacity`; calls are `callsInFlight`; kept-back subjects and client baselines are bounded only by what the server sends (see Notes) |
| `Recipients` | read in full | no finding |
| `Budget` | read in full; `bench/pace` green in the baseline | no finding |

**Not established** (Studio-only): whether Roblox can deliver a remote from a player after
`PlayerRemoving` has run `forget` for them, which would re-create per-player entries nothing clears.

### Replication

Checked and found sound. Each line says how.

**Audience — nothing reached a player outside it.** `audit/probes/audience.luau`, three players, a
`select` channel of 40 subjects and an `owner` channel:

- An outsider asking for the channel 6,000 times in 120 frames was sent **0 bytes** for it and its
  listener was never called; `Baseline.stale` only marks records that exist.
- A player joining later, in the audience of one subject, was told that subject and no other.
- `nw.audience.owner`: each of two players holds only their own subject.
- A subject destroyed, and another whose audience the client left, **between an ask and its answer**:
  both removals reached the listener (the STALE marker of D-14 does what it says).
- A departure with the store still listing the player's subject: the server holds 0 records for them
  afterwards.
- Everything the outsider's listener was told in the whole run: its own `purse` subject.
- In the random walk below, a client outside a subject's audience at rest holds nil for it in all
  800 comparisons.
- The one place a client keeps a subject it should no longer have is REPL-4, and that is data it was
  entitled to when sent.

**Server work per client is one resend per window per channel.** Same probe: a client in the
audience asking 6,000 times in 120 frames (24,120 bytes up) bought 160 encode attempts — four whole
resends of 40 subjects in four windows — and 1,284 bytes down. Every other ask cost one report.
`resyncs` and `owed` are keyed by peer and channel and cleared in `forget` (`Inbound.luau:1702-1769`,
read; the record count after a departure is measured above). Not measured: memory by weight, per
`CLAUDE.md` §9.

**Every value a listener was handed is one its schema accepts.** `audit/probes/converge.luau 40`:
forty seeded walks of 300 frames over a schema with required, optional, defaulted, nested, deeply
nested, array, map, union and optional-Instance fields; subjects created and destroyed, audiences
changing, Instances hidden from one client and shown again, unprovoked asks, latency of 0–3 frames
each way. 13,308 listener calls: 0 that the channel's own writer refuses, 0 holding the unseen
stand-in, 0 with a defaulted field nil. The walk did reach the paths in question: 1,612 changes kept
back, 1,391 folded into a kept-back copy, 705 refused for no baseline, 780 deferred asks.

**Client and server agree at rest.** Same run: after the walk stops and the longest kept-back gap has
passed twice, 0 of 800 (client, subject) pairs differ. The exception is REPL-1, which the same walk
finds when given the shape.

**A raise from game data stays in its channel.** `audit/probes/isolation.luau`, four channels on one
tick for 60 frames: a store whose `read` raises on one subject, a selector that raises on one
subject, a NaN in a checked field, and a healthy channel. The healthy channel delivered all 60
frames. Each raising channel was reported once per frame and recovered completely within five frames
of the raise stopping, including two removals made while it was raising. See the first note for what
happens inside the raising channel.

**A value the writer itself refuses costs one subject.** Same probe: NaN in `t.f32` and `hp = 300` in
`t.u8` leave the other five subjects current.

**No numeric type running under lune has a writer/reader gap.** `audit/probes/asymmetry.luau`: 370,186
(schema, value) trips over random `t.quantized`, ranged `t.f32`/`t.f64`, ranged `t.i32`/`t.u53`/`t.i53`
at their bounds and inside, and the bare floats at their edges: 370,172 written, **0 then refused by
the reader**. So REPL-2's trigger is confined to the Roblox datatypes.

**D-13 and D-14 do what they say on honest snapshots.** A nested struct of absent optionals arrives
against no baseline, and a snapshot over a held baseline clears an optional the server cleared: both
are among the mutations of the walk above (`extra = { a = nil, b = nil, deep = {} }`), with 0
disagreements.

**Read, not run:** a change sent *by a client* on a replicated channel is refused for direction on
the server and does not reach `desync` (`Inbound.luau:1488-1515`, the `isServer` return); the
audience scratch tables in `Recipients.of` and `Tick` are cleared per use and are not shared across
a raise.

### API

Checked and found sound. "Probe" means run here; "read" means established by reading only.

| What was checked | How | Result |
|---|---|---|
| A client packet on a `state`, `event` or `replicate` id (G6 on the wire) | probe, `surface.luau` F | 200 of 200 refused at `direction` before decode, no handler ran, nothing raised |
| `ctx.player` is the sender, across two players' interleaved batches, `signal` and `command` | probe, `surface.luau` F | 100 handler calls, 0 with the wrong player. The sender is captured per pending entry (`Inbound.luau:1325`), contexts are per player (`Context.luau:151-213`) |
| A listener reached with no policy on a `command`/`query` | read + probe | `requirePolicy` (`Channel.luau:704-717`) refuses a non-policy at load; `types_probe.luau` line 59 is the type error; the only route is the cast in API-9 |
| A policy returning `nil`, `true`, `{}`, `{ ok = false }` | probe, `all_truthy_verdict.luau` | refused bare and composed |
| The type layer M6 touched: `nw.all(...)` cannot be called (#8), `nw.Configured<T>` accepts both forms, the replicated value is `T?` (#12); and G1, G2, G3, G6, the trust brand | analysed, `types_probe.luau` | exactly the 16 expected diagnostics, none unexpected |
| `nw.configure`: every limit at its edges (0, max+1, fraction, NaN, inf, string), unknown limit / rule / section, bad severity, non-table | probe, `surface.luau` D | 14 of 14 refused at the call, every message names `nw.configure` |
| `nw.configure` applies nothing when one entry is wrong | probe, `surface.luau` D | a bad limit beside a good rule and a good limit: both left at their defaults |
| Limit pairs that could defeat each other | probe + read | `callsInFlight > pendingPerBatch` is accepted and now harmless: only a client reads replies and a client applies no ceiling (`Inbound.luau:917-918`). `unreliableBytes = 1` is accepted and makes every unreliable send a loud `send` refusal — see Notes |
| A severity turning enforcement off | read | `Config.raises` is false for every `wire` rule (`Config.luau:794-798`); `severityOf` is read only by `Observer.announce` and `lintRate` |
| The protocol hash and number printing (the `step`/`whole` failure class, a fifth place) | probe, `surface.luau` E | Luau prints shortest round-trip: `f64(0, 2^53)` vs `f64(0, 2^53-1)`, `f32(0, 0.3)` vs `f32(0, 0.1+0.2)`, `optional(u8, 1)` vs `optional(u8, 2)` all hash differently |
| A default or literal whose `tostring` is an address (a hash that differs per process) | read | defaults and literals are `string \| boolean \| number` only (`types/init.luau:1636-1657`, `Ir.luau:125-126`) |
| `Protocol.difference` (#11): same name from both ends, any order, first in name order | probe, `surface.luau` E | 20,000 random pairs over names chosen to sort differently from their channel order (`a-b`, `a`, `a b`, `""`…): wrong name 0, asymmetric 0, order-dependent 0 |
| Who is refused for saying nothing; what lifts a refusal | probe, `surface.luau` H | a silent peer is accepted, a disagreeing hello refuses the rest of its batch, a later agreeing hello lifts it — all three as `WIRE-FORMAT.md` §4 states (the third is what API-1 abuses) |
| A client choosing a hash that makes the server accept a mismatched schema | read | forging the hash buys what omitting the hello buys, which the documents state; every field is still validated by the channel's own codec |
| `Namespace.sealed` (#10) and the hello owed per protocol | read + suite | `Driver.opening` compares the protocol table by identity (`Driver.luau:97-115`); `Namespace.sealed()` has no caller in `src/` (already in `PLAN-M6` §6); `tests/protocol_runtime` green |
| The Edit-mode guard (#15): Edit, a plugin's `Run()`, an Edit session with a `LocalPlayer`, server, client | suite | `tests/editmode_runtime` green in the baseline, one process per row of the guard's truth table. The paused-playtest cost is as `netweave.luau:93-96` states it |
| `Driver.install` leaving a half-installed transport when it fails | read | no yield and no raise between `link.receive` (`Driver.luau:230`) and `Transport.install` (`:283`) on a server; on a client the only failure is `Link`'s wait, which is before anything is connected |
| `nw.validate` returning the caller's table or its extra keys | read | write-then-read copy (`Trust.luau:363-390`); both buffer sides parked and restored on both exits |
| A production `ctx` taking a new key | probe, `surface.luau` G | refused by `__newindex` (`Context.luau:199-206`) |
| `Audience.nearby` / `select` argument validation | read | NaN, ≤ 0, inf and non-functions refused at declaration with the fix named |

### Types

- **Every `_reject` case fails for its stated reason.** The diagnostics of `api_reject` (40),
  `types_reject` (26), `replicate_reject` (2) and `config_reject` (8) were dumped and each read
  against its `-- netweave:reject` text.
- **`_ok` halves exist for the M6 additions.** Map/set ranges (`tests/types_ok.luau:126-129`,
  `tutorial_ok.luau:461-466`), defaulted optionals (`types_ok.luau:130-133`), the replicated
  listener's `payload?` (`api_ok.luau:281, 302`, `trade_ok.luau:217`, `tutorial_ok.luau:398`),
  `nw.Configured<T>` (`api_ok.luau:480-496`). `tools/exports` is green and `UNCOVERED` is empty.
- **D-13 through the delta path.** `audit/probes/delta_defaults`: 167 transitions over seven schemas
  (defaults at the root, nested, inside an optional struct, a union branch, an array element, a map
  value), each applied against nothing and against every other value: 0 where the replicated value
  differs from what a `state` channel delivers, and no nil in a defaulted field.
- **D-13 in the type.** A defaulted optional reads `number`, an undefaulted one `number?`; sending
  without the defaulted field is refused by the analyzer (`payloadof_an.luau:32`) though the writer
  accepts it — stricter than the runtime, not looser.
- **Brand controls.** Annotated handler, separately declared handler, intent payload, list, list
  element, map, union inner value, `table.clone`: all refused into `Trusted<T>`.
- **`ctx`.** `ctx.playr` is refused; `ctx.player.UserId` reads; `character` and `humanoid` are typed
  optional.
- **Query handlers.** A handler returning nothing and one returning the wrong shape are refused.
- **Channel record.** `handler` and `audience` are read-only to the analyzer. Writes to
  `audience.kind` and `codec.maxSize` are not refused by analysis; `nw.audience` values are frozen
  (`src/api/Audience.luau:67, 79, 112, 149`), so the first raises at runtime (inferred from the
  freeze, not run).
- **`rate = (nil :: any)`** is refused by analysis (`requireRate`); `authorize = (nil :: any)` is
  not, and is refused at load.
- **A forged policy** `{ __nwCheck = fn }` is accepted by both and does not crash the seal; it is a
  spelled forgery.
- **One channel in two namespaces, or under two keys of one,** is refused at load with both names.
- **NaN map keys** are refused; an enum index past the last variant is refused; unsatisfiable counts
  (`t.map(t.boolean, t.u8, 3)`) are refused when a channel is declared.
- **Hand-kept lists.** `Rules` (11) and `Limits` (7) in `Config`'s types match `RULES` and `LIMITS`.

### Tracker

- **The three M6 §6 fixes are real fixes.** Each regression suite fails against its pre-fix source, in
  the assertions that name the defect (§2.1).
- **The forged console line does not multiply.** 100 cycles of TRACK-1 with a hostile name produce 3
  console lines, one carrying the name; the repeat suppression holds on that route.
- **The understated instance count is still caught**, and the packets behind it are not misattributed.
- **`nw.validate` returns a copy** holding only the schema's keys; the extra-key half of row 5 stays
  closed.
- **A wrong-hello flood without an agreeing hello** is judged once: 1 announce, 1 report, 164 bytes.
- **`nw` and `nw.internal` are frozen** at the top level; `nw.audience` and `nw.types` are frozen.
- **Runtime declaration checks are complete for the matrix tried**: 27 of 29 malformed declarations
  are refused with a `[netweave]` message. The two that are not are `t.instance("")` (row 29) and
  `t.array(t.u8, "5")`, which is refused but in the VM's words ("attempt to compare number <= string").
- Struck-through corrections for rows 51, 52 and 53 are present in the documents.

## What needs Studio

Nothing in this audit ran in Roblox Studio. Each line is a half that lune cannot settle and the probe that would, as the auditors and verifiers described it; "none described" means the archive names the gap and no probe.

| Finding | What is inferred | The Studio probe |
|---|---|---|
| M6-1 | Roblox resumes a remote callback parked inside `xpcall` the way lune does, and runs a second `OnServerEvent` while the first is parked | two clients, an observer that calls `task.wait()` on a `budget` refusal, client A over its rate; the server handler prints `ctx.player` for a command only client B sent |
| M6-7 | both module instances are handed the same remotes; a `Script` under an `Actor` gets its own instance | "Clients and Servers", the package at `ReplicatedStorage.A.netweave` and `ReplicatedStorage.B.netweave`, the server requiring both and declaring through `A` only — or the second require from a `Script` under an `Actor`: (1) no raise and `#NETWEAVE:GetChildren() == 2`; (2) the client's console prints a `protocol` refusal naming `0x811c9dc5`; (3) `nw.diagnostics()` on the client counts the game's `event`/`state` channels at `protocol` while a listener on them stays silent |
| M6-16 | the order two different remotes deliver in | "Clients and Servers", one schema field changed on the client only, the client's first call an `unreliable` intent; the server handler prints 127 |
| M6-4 | the readers' refusals on a real `Vector3`; bare `t.cframe`, which was read and not driven | the same three lines for a real `Vector3` and `CFrame`: `non-finite vector3` at `parse` on the client, then `no baseline` reports for the other subjects, with their listeners called once per window |
| M6-26 | a client ticks per rendered frame, so faster than its server | a client's `inbound.tick` count against the server's over the same ten seconds with the frame-rate cap raised |
| M6-6 | whether `t.cframe` and `t.color3` subjects compare by value as table keys | replicate through each and count listener calls |
| M6-19 | which of two same-frame batches Roblox's table iteration puts first with real `Player` keys | none described; that the order does not follow the send order is what was shown |
| M6-22 | `Driver.install`'s own frame step behaves as the hand-built one; a raise in a `PostSimulation` connection ends that callback | none described; `verify-4` calls the second the engine's rule |
| M6-24 | what the engine hands `OnServerEvent` for a non-buffer argument | an observer attached, a client calling `FireServer("x")` a hundred times; `nw.diagnostics().total` stays 0 |
| M6-40 | the frame was copied by hand | that `PostSimulation` fires between `require(netweave)` and the line after a one-frame yield |
| M4 #31 (tracker) | joiner snapshot on real remotes | a second client joining mid-session mirrors a subject changed in its absence on the first frame |
| M4 #23 (tracker) | the vector readers, which need `Vector3` | none described by the tracker; M6-4's covers it |
| Not established (transport, replication) | whether Roblox can deliver a remote from a player after `PlayerRemoving` has run `forget` for them, which would re-create per-player entries — `resyncs[sender]` among them — that nothing clears | none described; it needs Roblox's ordering of `PlayerRemoving` against the last remote event |
| Not established (transport contract-header worker) | whether `task.spawn` on Roblox raises for a thread that is dead or was cancelled while parked in `:invoke`; under lune `task.spawn(deadThread)` does not | none described |
| Read, not run (codec) | the datatype codecs (`vector3`, `cframe`, `color3`, real `Instance`); M4-1's open findings on them (#23, #28) were not re-examined by the codec auditor | none described |
| Closed by reading only (tracker) | `Driver` / `Link.roblox` Studio sections | running `tests/roblox_runtime.luau:791-878`, which has the section |
| `PLAN-M5` leftover (tracker) | the Down-cell outlier | none described (`PLAN-M5.md:404, 680`) |
| The baseline | the Studio half of the suite itself | `tests/roblox_runtime.luau`, with the console read (`CLAUDE.md` §9) |

## Release blockers

What each auditor said it would block a release on, in its own order:

| Auditor | Named | Its note |
|---|---|---|
| Codec | CODEC-1, CODEC-2, CODEC-3 | CODEC-4, 5 and 6 "need a declaration nobody is likely to write on purpose; they should not hold a release" |
| Transport | TRANSPORT-1, TRANSPORT-2, TRANSPORT-4 | |
| Replication | REPL-1, REPL-2, REPL-4 | REPL-3 "is the same mechanism with a different trigger; a fix that confines a refusal to its subject closes most of both" |
| API | API-1, API-2, API-3 | API-5 "would join them the moment a Studio pass confirms the inferred half" |
| Types | TYPES-1, TYPES-2, TYPES-3 | TYPES-3 "together with TYPES-5" |
| Tracker | §6-e, §6-a, TRACK-1 | "None of the three is above 경고. If a release may ship with documented 경고 items, then none blocks and these are the three to write down in its notes." |

The union, by this report's numbers and final severity:

| Finding | Final | Named by |
|---|---|---|
| M6-1, an observer that yields | 심각 | Codec (CODEC-1), Transport (TRANSPORT-1) |
| M6-3, a sparse exact array of optionals | 중대 | Replication (REPL-1) |
| M6-4, a vector the writer accepts and the reader refuses | 중대 | Replication (REPL-2) |
| M6-5, a subject that is an unseen Instance | 중대 | Tracker (§6-a); Replication beside REPL-2 |
| M6-6, a table-valued subject | 중대 | Types (TYPES-1) |
| M6-7, a second endpoint | 중대, conditional | API, once Studio confirms |
| M6-8, a map or set under its minimum | 위험 | Codec (CODEC-2); Types beside TYPES-3 (TYPES-5) |
| M6-9, optional pattern items | 위험 | Codec (CODEC-3) |
| M6-10, the hello re-arm | 위험 | API (API-1), Transport (TRANSPORT-2), Tracker (TRACK-1) |
| M6-11, a variadic handler | 위험 | Types (TYPES-2) |
| M6-16, unreliable sends before the hello | 경고 | Transport (TRANSPORT-4) |
| M6-25, a removal past `baselinesPerClient` | 경고 | Replication (REPL-4), Tracker (§6-e) |
| M6-30, `nw.all` and a truthy `ok` | 경고 | API (API-2) |
| M6-31, a server stage that raises | 경고 | API (API-3) |
| M6-33, `nw.allow(value)` | 경고 | Types (TYPES-3) |

One finding rated 중대 was named by no auditor as a blocker: M6-2, the nil intent, which its auditor rated 경고 and `verify-3` moved.

## Noticed but not rated

Things seen along the way that did not become a claim. Unrated and unverified unless the line says otherwise.

**By the verifiers** ("Noticed while verifying", as written; a probe named in a line is under that verifier's `probes/`, and `verify-2` writes its own as `audit/probes/…`).

`verify-1`:

- Through `nw.all`, a member that returns `nil` or `true` is reported as "the policy raised: … attempt to index nil with 'ok'" with a traceback, where the same policy attached bare says "the policy returned nil, not a verdict" (`probes/api2.luau`).
- Every control-packet refusal is reported on channel `?`, so `repeatsPerDiagnostic` is shared by every peer: the fourth `protocol` report from anyone silences the console line for everyone after (`probes/track1_api1.luau`, last two blocks).
- The batch lost to a raising stage in API-3 can be the one carrying a client's hello, in which case that client is never greeted; not run.
- A second server copy that *does* declare the game's namespaces would agree on the hash and read every client packet a second time, with its own budget, queue and query replies; not run.
- `nw.namespace` bounds the number of namespaces no more than the length of a name, and `Batch.readDigest` refuses a digest past 1,024 entries; not run.
- `Channel.isChannel` is `type(value.primitive) == "string"`, so a hand-built table passes `Namespace.declare`'s own check and raises inside `View.build` in the VM's words (`probes/api8_11.luau`, API-10's first raise).
- `Outbound.flush` walks `parked` with `for destination, record in parked`, so the order in which one frame's batches to "everyone" and to one player are fired is hash order (`probes/api6.luau`, frame 2).
- `nw.config` is the `Config` module itself, unfrozen, so `nw.config.reset` and every other `Config` function are public and reassignable (`probes/api8_11.luau`).
- `tests/hostile_runtime.luau`'s two flood sections (`:1696-1740`, `:2041-2122`) assert the hello and digest bounds only for a flood with no agreeing hello in it.

`verify-2`:

- A table subject whose every required field moves each frame leaves the client's baseline store one entry larger per packet — 300 held after 300 frames for one subject (`lune run audit/probes/noticed`) — with no resync and no report.
- `subject = t.f32` with a server key of `0.1` reaches the listener as `0.10000000149011612`, so a client mirror indexed by the server's key misses (`audit/probes/noticed`).
- A fixed-count or ranged map reader takes a repeated key without a word, last value winning (`audit/probes/types5`); separate from the count it leaves behind.
- `nw.Audience<S>` accepts any `S`: `nw.Audience<"nobody">` annotates and analyzes clean (`audit/probes/types7b.luau`).
- `docs/DESIGN-API.md:24` says `tests/api_reject.luau` has "24 declared ones"; its header is `-- netweave:expect 40`.
- Under the old solver the diagnostics for all of `src/` are 580 with luau-lsp 1.69.0 and 1.70.1 alike, so the document's 390 is not a version difference.
- In a `function(...)` handler the payload is untyped as well as unbranded: `local _n: string = request.screen` on a number field is not reported (`audit/probes/types2.luau:39-42`).
- `docs/tutorial/step9-naming-the-types.md:72-74` records "a hand-written type that does not match is refused at the declaration"; measured, that holds only when two policies in one `nw.all` conflict with each other (`audit/probes/types6b.luau`).
- `PLAN-M6` §6 describes the unseen-subject loop by its ancestor's rate, "once per `resyncTicks`"; measured it is 9.7 RESYNC packets per frame for ten subjects (`audit/probes/repl3`).
- The suite's fuzz corpus has one map and it declares no minimum (`tests/fuzz_runtime.luau:144`), which is the dimension TYPES-5 is about.

`verify-3`:

- `Outbound.flush` sends destinations in `parked`'s hash order, so which of two same-frame remote calls goes first differs between runs of the same program (seen between two runs of `t08_order`).
- The agree/mismatch re-arm of TRANSPORT-2 also re-opens the digest: 100 triples decoded 100 digests, against `Protocol.difference`'s stated bound of "one digest per refused peer".
- A `RESYNC` from a peer already refused at `protocol` is reported with no channel on every packet (`Inbound.luau:1173-1179`), which is what lets one client spend the channel-less console line alone.
- `Driver.luau:108-113` says the hello is "before anything else this peer will send for this protocol"; for an unreliable channel it is behind it.
- While an observer is suspended inside `Observer.emit`, `emitting` stays above zero, so a removed observer's tombstone is not compacted and the shared record is rewritten by every refusal in between.
- `tests/fuzz_runtime.luau`'s client section has a baseline store but feeds it mutated changes only; no round writes a `RESYNC` at it, which is the case TRANSPORT-10 raises in (read from the file, not run).

`verify-4`:

- `t.string`'s refusal of a pattern with too many unbounded items recommends `[%w]?[%w]?` as the rewrite, which is the shape CODEC-3 shows is exponential.
- `src/transport/Inbound.luau:289` and `:350` state that the read phase calls no game code; `Observer.emit` is called from it, with or without CODEC-1's yield.
- `Serdes.build`'s comment that "the receive path never needs [`check`] — a payload that decoded is valid by construction" (`Serdes.luau:4023`) is contradicted by CODEC-2 and DOC-3.
- A value equal to an optional's default is written as absent without being checked: `Batch.writePacket(code, { n = 1, pin = "abc" })` is accepted on DOC-3's channel, and `codec.check` of it is nil.
- `nw.namespace("bad name!\n", { … })` is accepted; `checkName` refuses only an empty name, a dot and a duplicate, so a game's own namespace name can carry a newline into every console line that names its channels.
- `Batch.writePacket` called directly leaves the bytes it wrote before a raise in the outgoing buffer (`01 02 07` in CODEC-4's probe); `Outbound.push` guards it, a direct caller does not.
- `tests/hostile_runtime.luau:709` tests a duplicate map key only as the entry past the key's cardinality, which is why CODEC-2 is green in the suite.
- `lune run audit/probes/doc6` exits 1 although the script prints its whole table; every other probe exits 0. The cause was not looked for — the probe `pcall`s twenty-odd `require`s that raise, and lune prints each one's stack to stderr.

**By the auditors** ("Outside my scope" lines that no claim covers):

- API: `src/transport/Link.luau:72,93` — a client whose server never required netweave waits up to 30 s per `WaitForChild` and then fails `require` with "netweave remotes never replicated to the client", which names neither the cause nor the fix.
- API: `src/transport/Inbound.luau:504` — "the policy raised: …" is built per packet with a traceback, at a rate the peer chooses whenever a client-chosen input makes a game's policy raise.
- API: `Batch.writePacket` — a packet written for a channel that is not sealed yet carries id 0 and is read as a control packet. Unreachable through the driver, which seals first.
- Replication: `src/api/Observer.luau:290` — a key string is built per emit, against the "costs a report and no allocation" claim at `src/transport/Inbound.luau:865`. The transport auditor notes the same line: the string is the same each time, so it is not a "count it" failure.
- Replication: `src/transport/Outbound.luau:327` — `tostring(result)` of a caught raise reaches observers with an absolute source path.
- Codec: `Observer` hands every observer one shared `record`, so an observer that yields reads another refusal's fields when it resumes — the yielding form of M6-20.
- Codec: `src/transport/Outbound.luau:262`, `:327` — `Observer.emit` is also called synchronously from `publish` and from the replication tick. Not probed.
- Codec: `tests/fused_runtime.luau:1` and `CLAUDE.md` §6 say every refusal is fed to the unrolled reader in every slot; the file pins the flagged unroll's refusals slot by slot and not the numbers unroll's (13 of 57 mutants leave that suite green, and `tests/serdes_runtime` goes red on all 13).
- Codec: `tools/messages.luau` covers `src/api`; the codec's write-side raises are not held to "names the fix" (M4 #60, open).
- Transport: `tests/fuzz_runtime.luau` — the auditor writes that its client rig has no baseline store, so a `RESYNC` at a client (M6-43) and a padded change (M6-21) are outside its corpus; `verify-3`, reading the same file, writes that the client section has a baseline store but feeds it mutated changes only, and no round writes a `RESYNC` at it. Both agree the case is not reached; they disagree on why, and neither ran it.

**By the contract-header workers** (`_coordinator/contract-transport-report.md` and `contract-codec-report.md`; noticed in a later tree than `88e0252`, so named by function and not by line; none was given to a verifier):

- A second `Driver.install()` connects its remotes, `PostSimulation` and `PlayerRemoving` handlers before `Transport.install` raises "already installed". Misuse only.
- `Recipients.of`'s `chosenSet` is left populated if iterating what `select` returned raises (a table with a raising `__iter`); the next call would then report false duplicates.
- `Batch`'s moonwave block for `writeBody` sits above `writeFramed`; `Batch.read`'s `@param instances { Instance }?` against a signature of `{ unknown }?`; the `Sink` `@interface` lists `.hello (hash: number)` without `bytes` and omits `change`, `resync`, `digest`.
- `src/api/Transport.luau` types `dispatch` as `(channel, handler)`; `Driver`'s takes `(channel)`.
- `Serdes.build` does not restore the module-level `blocked` and `fusing` flags if a builder raises; reachable only through a layout bug. The codec auditor has the same line as a note, with no route to a raise found.
- `Buffer.saveRead` / `loadRead` do not carry the `allowUnseen` mode or its count; no current caller trips on it. Also in the codec auditor's notes.

Notes — style, comment wording, documentation drift and preferred refactors — are not in this report: each auditor's are in the "Notes (not findings)" section of its `REPORT.md` in the archive.

## Summary

| | Claims | Rejected | Confirmed | Findings after merging |
|---|---|---|---|---|
| Total | 69 | 2 | 67 | 54 |

| Final severity | Findings | Numbers |
|---|---|---|
| 심각 | 1 | M6-1 |
| 중대 | 6 | M6-2 to M6-7; M6-7 conditional on its Studio half |
| 위험 | 4 | M6-8 to M6-11 |
| 경고 | 30 | M6-12 to M6-41 |
| 미미 | 13 | M6-42 to M6-54 |

Of the 55 confirmed claims an auditor had rated — the 12 DOC claims have no auditor's severity — the verifier, rating blind, gave 36 the same severity, 17 a higher one and 2 a lower one (API-4, REPL-4). Both rejections were of claims their auditors had rated 미미 and marked known.

Three sentences the library's own source states are measured false at `88e0252`: "the read phase calls no game code and therefore cannot yield" (`Inbound.luau:289-292`; M6-1), "a payload that decoded is valid by construction" (`Serdes.luau:4022-4023`; M6-8, M6-34), and "`?` is bounded" (`types/init.luau:785-787`; M6-9).

## Appendix — probes and how to re-run them

Every probe is a lune script that requires the tree's own `src/`. To re-run one, check out `88e0252` (the branch `audit/m6-snapshot`), copy the area's `probes/` directory to `audit/probes/` at the root of that tree, and run it from the root:

```sh
lune run audit/probes/observer_yield          # audit-codec or audit-transport: M6-1
lune run audit/probes/holes                   # audit-replication: M6-3
lune run audit/probes/hello_cycle             # audit-tracker: M6-10
lune run audit/probes/matrix                  # audit-types: M6-37; matrix.out is the kept output
```

The analyzer probes — the files the findings cite as analyzed rather than run — go through `audit-types/probes/an.ps1 <file> <true|false>` or `verify-2/probes/an.sh`, which call `luau-lsp analyze` with `tools/globalTypes.d.luau` and `--flag:LuauSolverV2` set as given; M6-49 is the `false` run. Each `rig.luau` is the two-ended harness its area's probes share; every `Outbound` in a process shares one outgoing buffer and the protocol seals once, so one rig per process. The verifiers' probes are run the same way from their own `probes/` directories; `verify-4/probes/doc6.luau` exits 1 although it prints its whole table. Kept outputs are beside the probes (`audit-types/probes/*.out`) or in `audit-replication/output/`; the other areas' outputs are quoted in their reports. Timings in any of them are one machine's and one run's; the counts are exact.
