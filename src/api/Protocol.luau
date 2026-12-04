--!strict
--!optimize 2

--[=[
	@class Protocol

	What two peers must agree on before a single packet between them means anything, and a record of
	who has agreed.

	Internal. `nw.protocol()` is the public read of it.
]=]

--[[
	The hash covers the lowered IR, not the channel names — corrected in M3 phase 5 (`PLAN-M3` D-7).

	Until then it was FNV-1a over the sorted qualified names, which catches a channel added, removed
	or renamed and misses the change that actually bites: a **field's type**. Changing `seq` from
	`t.u8` to `t.u16` left the hash identical, so a stale client connected successfully and was then
	refused on every packet for the rest of the session, with nothing anywhere saying why. That is
	the failure this file exists to convert into one legible line at join.

	What goes in is everything both peers need in order to read each other's bytes:

	  * the qualified name, because that is what the id is sorted from
	  * the class, because a peer that thinks a channel is a `signal` where this one thinks it is a
	    `command` is running a different program
	  * the lowered node tree of every schema the channel carries — `data`, or `args` and `returns`,
	    and for `replicate` the **`subject`** as well as the patch layout derived from `data`. That
	    sentence was true of the code for every class but the seventh: `subject` was left out for the
	    whole of M4, so two builds differing only in it hashed identically while one of them read a
	    change one byte short (M4 phase 8, and `Protocol.signatureOf`)
	  * the derived layout numbers, which are a cross-check: if two peers' node trees somehow agree
	    while their framing or their maximum size does not, the lowering itself has diverged

	What stays out is everything only one side enforces: `rate`, `burst`, `maxBytes`, `authorize`,
	`audience`, `unreliable`. Those are the server's policy, and putting them in the hash would make
	tuning a rate limit on the server force every client to redeploy — which would teach games to
	stop tuning rate limits.

	**32 bits, and that is a deploy-skew detector rather than a cryptographic claim.** Two genuinely
	different protocols collide with probability 2^-32. Nothing here resists an adversary choosing a
	collision, and nothing needs to: a client that forges a matching hash still has every field of
	every packet validated against the schema it claims to share.
]]

local Ir = require("../codec/Ir")

local Protocol = {}

--[=[
	@interface Protocol
	@within Protocol
	.hash number -- FNV-1a over the lowered IR of every channel
	.count number -- how many channels were numbered
	.names { string } -- sorted, so `names[id]` is the channel with that id

	What both peers must agree on before any packet is meaningful.
]=]
export type Protocol = {
	hash: number,
	count: number,
	names: { string },
	--[[ One entry per namespace, each hashing that namespace's channels alone, so a mismatch can be
	     named (`PLAN-M5` D-7). The whole `hash` still decides.

	     In **channel order**, which is name order only while no name is a prefix of another followed
	     by a byte below `.`: `a-b.x` is numbered before `a.x`, so `a-b` comes before `a` (issue 11).
	     This said "in name order" and `Protocol.difference` believed it. Nothing may pair two of
	     these lists by position. ]]
	namespaces: { NamespaceDigest },
}

--[=[
	@interface NamespaceDigest
	@within Protocol
	.name string
	.hash number -- FNV-1a over the signatures of that namespace's channels, in id order
]=]
export type NamespaceDigest = { name: string, hash: number }

--[[
	The node attributes that reach the wire, listed rather than walked.

	A `Node` also carries `offset`, `chunkIndex`, `mask` and the rest of the bit-packing positions.
	Those are derived deterministically from everything below, so two peers whose trees agree have
	the same offsets, and including them would be noise. What is here is the set that *decides* the
	bytes.

	It is a hand-kept list, which is the shape that drifts — the phase 4 audit found `limitNames` in
	`Config` missing an entry for exactly that reason. `tests/protocol_runtime.luau` is the guard: it
	changes each attribute in turn and asserts the hash moves.
]]
local ATTRIBUTES: { string } = {
	"bits",
	"fixedSize",
	"instances",
	"storage",
	"min",
	"max",
	--[[ `t.string(1, 20, { pattern = "%d+" })` and a plain `t.string(1, 20)` are the same bytes and
	     different protocols: a peer without the pattern accepts what a peer with it refuses. Same
	     argument as `unit` on a vector, which has always been here. ]]
	"utf8",
	"pattern",
	--[[ `t.quantized(-1, 1, 2 / 254)` and `t.quantized(-1, 1, 2 / 200)` lower to the same storage,
	     the same bounds and different meanings for every byte on the wire. Without this they hashed
	     identically and printed byte-identical signatures — the `subject` failure below, in a third
	     place. ]]
	"step",
	--[[ `t.u53` is an f64 on the wire with a wholeness check; `t.f64(0, 2^53)` is the same storage
	     without it. Same bytes, different protocols — one peer refuses 1.5 and the other delivers
	     it — and until M4-1 they hashed identically, the `step` failure above in a fourth place.
	     Every reader-side attribute belongs here for the same reason. ]]
	"whole",
	"unit",
	"class",
	"lengthStorage",
	"count",
}
table.freeze(ATTRIBUTES)

--[[
	Does: writes one lowered node as text, and every node under it: its kind, each of `ATTRIBUTES`
	      that is set, its literal and default with their types, then its children in wire order.
	      Two nodes that would read different bytes, or accept different values, give different
	      text.
	Effects: appends strings to `out`. Reads the node and changes nothing on it.
	On error: none.
	Requires: `node` from `Ir.lower` or `Ir.patch`.
]]
local function describe(node: Ir.Node, out: { string })
	table.insert(out, node.kind)
	table.insert(out, "(")

	for _, name in ATTRIBUTES do
		local value: any = (node :: any)[name]

		if value ~= nil then
			table.insert(out, `{name}={tostring(value)};`)
		end
	end

	--[[ With its type, because `tostring` folds `1` and `"1"` together and a peer declaring the
	     string where this one declares the number is a peer that disagrees. ]]
	if node.literal ~= nil then
		table.insert(out, `literal={typeof(node.literal)}:{tostring(node.literal)};`)
	end

	--[[ Same again: a default is read on one side and never sent, so the two declarations meet
	     only here. ]]
	if node.default ~= nil then
		table.insert(out, `default={typeof(node.default)}:{tostring(node.default)};`)
	end

	--[[ Variant order is the wire's tag order (`WIRE-FORMAT.md` §5), so it is written in the order
	     the lowering fixed rather than re-sorted here. ]]
	if node.variants then
		table.insert(out, "variants[")

		for _, variant in node.variants :: { string } do
			table.insert(out, `{variant};`)
		end

		table.insert(out, "]")
	end

	if node.inner then
		table.insert(out, "inner:")
		describe(node.inner :: Ir.Node, out)
	end

	if node.key then
		table.insert(out, "key:")
		describe(node.key :: Ir.Node, out)
	end

	if node.value then
		table.insert(out, "value:")
		describe(node.value :: Ir.Node, out)
	end

	if node.element then
		table.insert(out, "element:")
		describe(node.element :: Ir.Node, out)
	end

	--[[ A union's branch *names* come through `variants` above, which is the tag order. These are
	     what each name carries, and two builds that agree on the names and disagree on one branch's
	     schema is the same failure as two builds disagreeing on a struct field. ]]
	if node.branches then
		table.insert(out, "branches[")

		for _, branch in node.branches :: { Ir.Field } do
			table.insert(out, `{branch.name}:`)
			describe(branch.node, out)
			table.insert(out, ";")
		end

		table.insert(out, "]")
	end

	--[[ A fixed-length array with per-position flags lowers one node per position, and those nodes
	     can differ from one another — so each is written, not just the first. ]]
	if node.elements then
		for index, positioned in node.elements :: { Ir.Node } do
			table.insert(out, `[{index}]`)
			describe(positioned, out)
		end
	end

	--[[ Fields are already in sorted name order, because that is the order they reach the wire in.
	     Re-sorting here would hide a lowering that stopped sorting. ]]
	if node.fields then
		for _, field in node.fields :: { Ir.Field } do
			table.insert(out, `{field.name}:`)
			describe(field.node, out)
		end
	end

	table.insert(out, ")")
end

--[[
	Does: writes one layout of a channel as one line: the label, the layout's framing, fixed size,
	      maximum size and Instance count, then its node tree through `describe`. A nil layout — a
	      class that has no such schema — writes nothing.
	Effects: appends strings to `out`, ending with a newline.
	On error: none.
	Requires: none.
]]
local function describeLayout(label: string, layout: Ir.Layout?, out: { string })
	if not layout then
		return
	end

	local resolved = layout :: Ir.Layout

	table.insert(out, label)
	table.insert(out, "=")
	table.insert(out, `{resolved.framing}/{tostring(resolved.fixedSize)}/{resolved.maxSize}/`)
	table.insert(out, `{tostring(resolved.instances)}:`)
	describe(resolved.root, out)
	table.insert(out, "\n")
end

--[=[
	@within Protocol
	@function signatureOf
	@param channel Channel
	@return string

	One channel's contribution to the hash, as text.

	Exposed because a hash that differs tells you nothing about *why*. Two peers can print their
	signatures and diff them, and the line that differs is the declaration that differs.

	:::caution
	`channel` has to be a record a namespace has already named: before `nw.namespace` its
	`qualified` is `""`, and the signature starts with an empty name. Nothing here checks.
	:::
]=]
function Protocol.signatureOf(channel: any): string
	local out: { string } = {}

	table.insert(out, channel.qualified)
	table.insert(out, "|")
	table.insert(out, channel.class)
	table.insert(out, "\n")

	describeLayout("data", channel.codec and channel.codec.layout, out)
	describeLayout("returns", channel.responseCodec and channel.responseCodec.layout, out)

	--[[
		**The subject is on the wire, so it is in the hash.**

		A change packet is `id length [instances] subject flags [fields]` (`WIRE-FORMAT.md` §2): the
		subject's bytes come first and the patch is read at whatever offset they end. A peer that
		reads `t.u8` where the sender wrote `t.u16` is one byte short for every change on that
		channel, forever — and for a subject id below 256 the byte it reads as the flags is `0x00`,
		which is a **removal**: a well-formed packet, delivered to the handler, saying a subject went
		away. Nothing refuses it.

		Until M4 phase 8 this walked `data` and `returns` only, so two builds differing only in
		`subject` hashed identically and printed byte-identical signatures. That is exactly the
		failure class M3 phase 5 closed for field types (`PLAN-M3` D-7), reproduced by the class M4
		added — which is the argument for describing every *layout* a channel carries rather than
		listing the ones that existed when this was written.

		`tests/protocol_runtime.luau` walks node attributes and could not see it: a second layout is
		not an attribute of the first one's nodes.
	]]
	describeLayout("subject", channel.subjectCodec and channel.subjectCodec.layout, out)

	--[[ The patch layout is derived from `data` and cannot disagree with it while the derivation is
	     the same on both peers — so this is a cross-check on the derivation rather than a second
	     schema, in the same spirit as the framing and size numbers `describeLayout` already ends
	     each line with. ]]
	describeLayout("change", channel.delta and channel.delta.layout, out)

	return table.concat(out)
end

--[[
	FNV-1a, 32-bit (`WIRE-FORMAT.md` §4).

	Chosen for being four lines that both peers can be trusted to implement identically, which is
	the only property that matters here — see the note at the top about what this is not.
]]
local function fnv1a(text: string): number
	local hash = 2166136261

	for index = 1, #text do
		hash = bit32.bxor(hash, string.byte(text, index))
		hash = bit32.band(hash * 16777619, 0xFFFFFFFF)
	end

	return hash
end

--[=[
	@within Protocol
	@function signature
	@param names { string } -- qualified names, already sorted into id order
	@param byName { [string]: any } -- the channel behind each name
	@return string

	The whole program's signature: every channel in id order, one block each.
]=]
function Protocol.signature(names: { string }, byName: { [string]: any }): string
	local out: { string } = {}

	for _, qualified in names do
		table.insert(out, Protocol.signatureOf(byName[qualified]))
	end

	return table.concat(out)
end

--[=[
	@within Protocol
	@function digest
	@param names { string } -- qualified names, already sorted into id order
	@param byName { [string]: any }
	@return Protocol

	:::caution
	It keeps `names` and **freezes the caller's table**: that list becomes the `names` of the result.
	Every name has to have its channel in `byName`; one that does not raises the VM's index error,
	which is a programmer error. The order of `names` is trusted, not checked.
	:::
]=]
function Protocol.digest(names: { string }, byName: { [string]: any }): Protocol
	--[[
		One hash per namespace beside the whole, so a disagreement can be named (`PLAN-M5` D-7).

		`names` is sorted, and a namespace's channels sort together, so one pass with a running group
		is enough, and the per-namespace signature is the same block per channel that the whole hash
		is built from.

		They sort together ~~because `.` sorts before every letter~~ because they share a prefix: a
		namespace name holds no dot (`Namespace.declare` refuses one), so its channels are exactly the
		names starting `name.`, and the strings sharing any prefix are contiguous in a bytewise sort
		whatever the bytes around them are. The struck reason was not the reason and is not even
		true of every name — `-` sorts *before* `.`, so `a-b.x` < `a.x`. That leaves each group whole
		and puts the groups in channel order rather than name order, which is what
		`Protocol.difference` had to stop assuming (issue 11).
	]]
	local namespaces: { NamespaceDigest } = {}
	local current: string? = nil
	local parts: { string } = {}

	--[[
		Does: ends the namespace group being collected: hashes the signatures gathered in `parts` and
		      records the hash under the name in `current`. Does nothing before the first group.
		Effects: appends one entry to `namespaces`. It does not clear `parts` or `current`; the loop
		         below replaces both.
		On error: none.
		Requires: called from this function's loop, and once more after it.
	]]
	local function close()
		if current ~= nil then
			--[[ The list is frozen below; the entries are not, because `table.freeze` gives them a
			     read-only type that is not the `NamespaceDigest` a digest packet decodes into. ]]
			table.insert(namespaces, { name = current, hash = fnv1a(table.concat(parts)) })
		end
	end

	for _, qualified in names do
		local dot = string.find(qualified, ".", 1, true)
		local space = if dot then string.sub(qualified, 1, dot - 1) else qualified

		if space ~= current then
			close()
			current = space
			parts = {}
		end

		table.insert(parts, Protocol.signatureOf(byName[qualified]))
	end

	close()

	return table.freeze({
		hash = fnv1a(Protocol.signature(names, byName)),
		count = #names,
		names = table.freeze(names),
		namespaces = table.freeze(namespaces),
	}) :: any
end

local INSIDE = 1
local MINE_ONLY = 2
local THEIRS_ONLY = 3

--[[ How much of a namespace name a reason shows, in bytes of the name. A digest may carry 255. ]]
local NAME_SHOWN = 64

--[[ What each byte a reason must not carry raw is written as: the control bytes, which include
     the newline a forged console line needs, and the quote and backslash that would let a name
     close its own quotes. Built once. ]]
local ESCAPES: { [string]: string } =
	{ ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

for byte = 0, 31 do
	local char = string.char(byte)
	ESCAPES[char] = ESCAPES[char] or string.format("\\x%02x", byte)
end

ESCAPES[string.char(127)] = "\\x7f"

--[[
	Does: returns `name` as a reason may show it: at most `NAME_SHOWN` bytes of it, cut back to the
	      start of a UTF-8 character and followed by "..." when cut, with every control byte, quote
	      and backslash escaped (`ESCAPES`).
	Effects: none. Builds the string.
	On error: none, for any string.
	Requires: none. Called only where a reason is being built, which is once per refused peer.

	A name in a reason can be the peer's: `Protocol.difference` names the first namespace the two
	builds disagree on, and one only the peer declares came off the wire. Interpolated raw, 255 bytes
	with newlines became that peer's refusal reason for the rest of the session — a forged
	`[netweave]` line in the console, on every channel it touched, and in every `nw.observe`
	callback's `rejection.reason` (M6 audit TRANSPORT-3). Escaped here, at the one place a name
	meets a sentence, rather than where the digest is decoded: there it is compared byte for byte
	with this peer's own names, which a declaration lets hold anything but a dot.
]]
local function shown(name: string): string
	local cut = #name > NAME_SHOWN
	local text = name

	if cut then
		local stop = NAME_SHOWN

		--[[ Back to a character's first byte, so the "..." does not follow half of one. ]]
		while stop > 0 and bit32.band(string.byte(name, stop + 1), 0xC0) == 0x80 do
			stop -= 1
		end

		text = string.sub(name, 1, stop)
	end

	text = string.gsub(text, '[%c"\\]', ESCAPES)

	return if cut then text .. "..." else text
end

local function find(list: { NamespaceDigest }, name: string): NamespaceDigest?
	for _, entry in list do
		if entry.name == name then
			return entry
		end
	end

	return nil
end

--[=[
	@within Protocol
	@function difference
	@param mine { NamespaceDigest } -- this peer's, in any order
	@param theirs { NamespaceDigest } -- the other peer's, as its digest packet carried them
	@return string? -- the first namespace the two disagree on, said from this peer's side; nil if none

	Which namespace a protocol mismatch is in. The whole hash says *that* two builds disagree; this
	says *where*, which is what the person at the console needs. One difference is named, the first
	in name order, because a reason is one sentence — and the same one whichever peer is asking and
	whatever order either list is in, so two consoles point at the same namespace.

	:::note
	Where a list repeats a name, the first entry is the one compared.
	:::

	:::note
	The name is shown escaped and cut: control bytes, `"` and `\` are written as `\n`, `\x1b`,
	`\"` and `\\`, and a name past 64 bytes ends in `...`. The peer chooses its names, and the
	sentence this returns is its refusal reason in the console and in every `nw.observe` callback.
	:::

	:::caution
	`theirs` is wire data and this does not raise on it, provided each entry is a `name` string and a
	`hash` number, which is what `Batch.readDigest` hands over. It changes neither list, and builds
	one string, only when there is a difference to name.
	:::
]=]
function Protocol.difference(mine: { NamespaceDigest }, theirs: { NamespaceDigest }): string?
	--[[
		Names are looked up, never paired by position (issue 11).

		This was a merge walk over two lists assumed sorted by name, and neither is. This peer's comes
		in channel order, where `a-b.x` is numbered before `a.x` because `-` sorts before `.`, so the
		list reads `a-b, a`; the peer's is wire data and comes in whatever order it was sent. With one
		side missing `a-b` the walk paired `a-b` against `a` and reported `a`, which both declare.

		Sorting copies here would allocate two arrays per call on a path a peer drives, and a map of
		`theirs` one table. The scan allocates nothing and costs `#mine * #theirs` name comparisons at
		worst, bounded by `Batch.readDigest` at 1,024 entries a digest and by the agreement at one
		digest per refused peer. `tests/protocol_runtime.luau` runs that bound.

		A candidate is only looked up if it would sort before the one already held, which is what
		makes the answer the first in name order and skips most of the scans once anything is found.
	]]
	local first: string? = nil
	local shape = 0

	for _, a in mine do
		local name = a.name

		if first == nil or name < first then
			local b = find(theirs, name)

			if b == nil then
				first, shape = name, MINE_ONLY
			elseif b.hash ~= a.hash then
				first, shape = name, INSIDE
			end
		end
	end

	for _, b in theirs do
		local name = b.name

		if (first == nil or name < first) and find(mine, name) == nil then
			first, shape = name, THEIRS_ONLY
		end
	end

	if first == nil then
		return nil
	end

	local name = shown(first)

	if shape == INSIDE then
		return `the two disagree inside the namespace "{name}": a channel in it has another `
			.. `name, class or schema on the peer`
	elseif shape == THEIRS_ONLY then
		return `the peer declares a namespace "{name}" that this peer does not`
	else
		return `this peer declares a namespace "{name}" that the peer does not`
	end
end

--[=[
	@within Protocol
	@function hex
	@param hash number
	@return string

	`0x1a2b3c4d`. Every message that names a hash uses this, so two consoles print the same eight
	characters and a human can compare them.
]=]
function Protocol.hex(hash: number): string
	return string.format("0x%08x", hash)
end

--[[
	The peer on the other end of a client's connection has no `Player` to be keyed by, and `nil` is
	not a table key. This stands in for "the server" on the client's side, and it can never collide
	with a `Player`.
]]
local SERVER: any = table.freeze({})

--[=[
	@interface Config
	@within Protocol
	.hash () -> number -- this peer's hash, read late because the protocol seals late
	.announce (who: any?) -> () -- put this peer's hello on the wire, to that peer
	.isServer boolean
]=]
export type Config = {
	hash: () -> number,
	announce: (who: any?) -> (),
	isServer: boolean,
	--[[ This peer's per-namespace digest, read late for the same reason as `hash`. Optional so a
	     rig that only tests the whole-hash verdict keeps its shape; without it a mismatch is never
	     named, only detected. ]]
	namespaces: (() -> { NamespaceDigest })?,
}

export type Agreement = {
	greet: (who: any?, hash: number) -> string?,
	verdict: (who: any?) -> string?,
	agreed: (who: any?) -> boolean,
	forget: (who: any) -> (),
	--[[ Whether a digest from this peer would change anything: refused, and not yet named. The
	     transport asks before it decodes one, so a peer sending three hundred costs a table read
	     for every one after the first (`PLAN-M5` D-7). ]]
	wants: (who: any?) -> boolean,
	--[[ The peer's per-namespace digest. Rewrites a refused peer's reason to name the namespace,
	     once, and returns the new reason so the caller can report it; nil when nothing changed.
	     `theirs` is nil for a digest that did not parse, which is still the one this peer gets. ]]
	digest: (who: any?, theirs: { NamespaceDigest }?) -> string?,
}

--[[
	What this peer made of another peer's disagreement, kept for as long as that peer is connected
	— through an agreeing hello, which lifts the refusal and leaves this.

	`reason` is the sentence the peer was last refused with: two hashes, or a namespace once its
	digest named one. `against` is this peer's own hash when the judgment was made. `digested` is
	whether the one digest this peer gets to have decoded has been.
]]
type Judgment = {
	reason: string,
	against: number,
	digested: boolean,
}

--[=[
	@within Protocol
	@function new
	@param config Config
	@return Agreement

	Tracks which peers have agreed, and refuses the ones that have not.
]=]
function Protocol.new(config: Config): Agreement
	local ours = config.hash
	local announce = config.announce

	--[[
		nil is "has not said hello", a string is the refusal, and a peer that agreed is removed
		rather than stored as `true`.

		The asymmetry is the design. A peer whose hash **differs** is refused, because their bytes
		would decode as a different channel than the one they sent and a wrong payload delivered
		successfully is worse than no payload at all. A peer who has said **nothing** is accepted,
		and that is not an oversight:

		  * The handshake diagnoses deploy skew. It is not an authorization boundary, and treating
		    it as one would be theatre — a hostile client omits the hello, and is then held to
		    exactly the same per-field validation as one that sent it. Nothing is gained.
		  * A real client's hello can be lost. Refusing them for it would turn a dropped packet into
		    a player who cannot play, which is a worse failure than the one being prevented.

		So this table only ever holds peers that are provably wrong, which also means it stays empty
		in a healthy server.
	]]
	local refusals: { [any]: string } = {}

	--[[
		Every peer that has ever been refused, and what was said about it. **This, and not
		`refusals`, is what bounds the work a peer's hellos can buy** (M6 audit TRACK-1, API-1,
		TRANSPORT-2).

		The bound used to be the refusal itself: a peer already refused is not judged again. An
		agreeing hello cleared the refusal — and with it the record that the peer had been answered,
		reasoned about and had its digest decoded, so the next wrong hello was a first offence. One
		2,101-byte batch of 150 right-then-wrong pairs bought 150 answers, each this peer's hello
		and its whole digest: 39,301 bytes back for twenty namespaces, 150 reasons, 150 reports, and
		a digest decoded for each one sent between — none of it charged to any budget, because
		control packets are read before `admit`.

		So the refusal and the judgment are two things now. The refusal comes and goes with the
		hash, because it is what keeps a wrong build's bytes away from a decoder, and a peer that
		was wrong and is right is accepted. The judgment — one reason built, one answer written, one
		report made, one digest decoded — is made once for a peer and kept until the peer leaves:
		wrong again after agreeing, it is refused again under the sentence it was given, and that
		costs a table write.

		One entry per peer that has been wrong, which in a healthy server is nobody, removed by
		`forget`.
	]]
	local judged: { [any]: Judgment } = {}

	local function keyOf(who: any?): any
		return if who == nil then SERVER else who
	end

	return {
		--[[
			Does: judges a peer's hello. `hash` is the protocol hash the peer sent and `who` the peer
			      (nil for the server, on a client). A hash equal to this peer's lifts any refusal.
			      A different one refuses the peer, and returns the reason the first time that peer
			      is wrong: a peer refused before — still refused, or accepted since and wrong
			      again — gets nil, and so does one that agrees.
			Effects: writes or clears the peer's entry in `refusals`. On the first mismatch from a
			         peer: builds the reason, writes the peer's entry in `judged`, and on a server
			         calls `config.announce(who)`, which puts this peer's own hello and digest in the
			         outgoing batch. Every later mismatch from that peer copies the kept reason back
			         into `refusals` and does nothing else. Calls `config.hash()` every time; the
			         driver's reads `Namespace.protocol()`, which seals the protocol if nothing has.
			On error: never raises on wire data. `hash` is wire data and is only compared and
			          formatted; the refusal is the string returned, for the caller to report.
			Requires: `hash` is a number, which the hello's decoder guarantees.
		]]
		greet = function(who: any?, hash: number): string?
			local mine = ours()
			local key = keyOf(who)

			if hash == mine then
				--[[ The refusal goes and the judgment stays. Clearing both is what let a hello that
				     agrees buy the next one that does not a fresh answer (`judged`, above). ]]
				refusals[key] = nil
				return nil
			end

			--[[
				A peer already known to be wrong is not re-judged, and that bound is the whole answer
				to a hello flood.

				Control packets are read before `sink.admit`, because resolving id 0 would fail and
				that failure would be the unrecoverable one — so nothing charges a hello a rate. What
				made that matter was here: every mismatched hello built a fresh reason string and
				answered with a hello of this peer's own. Measured before this line, 300 hellos in one
				2,101-byte batch cost 300 replies and 76 KB of garbage. The second one now costs a
				table read.

				The verdict cannot change either, because the only thing that lifts a refusal is a
				hash that **agrees**, and that is the branch above. So a peer that rotates its hash
				keeps the reason naming the first one it claimed — which is the one a real stale
				client would have sent every time.

				~~`if refusals[key] ~= nil then return nil end`~~ That asked whether the peer *is*
				refused, and the branch above makes that false on demand. What is asked now is
				whether it has *been* judged, which nothing a peer sends can undo — so the same
				sentence covers the peer that agreed in between: refused again, under the reason it
				already has, with no string built, nothing written back and nothing reported. The
				refusal is not silent where it matters: every packet it turns away is still
				reported at `protocol`, with that reason.

				A judgment is about this peer's own protocol, so one made against another hash does
				not count. Only `Namespace.reset()` moves that hash — a test's doing, never a
				peer's — and a peer that disagrees with the declarations made after it is owed an
				answer about those (`PLAN-M6` D-7).
			]]
			local known = judged[key]

			if known ~= nil and known.against == mine then
				refusals[key] = known.reason
				return nil
			end

			local reason = `the peer is on protocol {Protocol.hex(hash)} and this peer is on `
				.. `{Protocol.hex(mine)}. The two disagree about a channel's name, class or schema, `
				.. `so every packet between them would decode as something else. Redeploy both `
				.. `sides from the same declarations; nw.protocol() prints what this one computed.`

			refusals[key] = reason
			judged[key] = { reason = reason, against = mine, digested = false }

			--[[ Answered rather than only recorded, and only on a mismatch.

			     The failure is symmetric and the person who can act on it is usually sitting at the
			     client, watching a console that would otherwise say nothing at all. One packet per
			     mismatched peer — per peer, and not per mismatch — never on the happy path. ]]
			if config.isServer then
				announce(who)
			end

			--[[ Returned so the caller can report the hello itself. Until M3 phase 9 a mismatched
			     hello was silent here, and the disagreement first surfaced on a data packet behind
			     it — which is to say never, for a peer that sent nothing else. ]]
			return reason
		end,

		verdict = function(who: any?): string?
			return refusals[keyOf(who)]
		end,

		agreed = function(who: any?): boolean
			return refusals[keyOf(who)] == nil
		end,

		--[[
			Does: drops everything recorded about one peer, for when a player leaves.
			Effects: clears that peer's entry in `refusals` and `judged`, so a later peer under the
			         same key is judged, answered and reported afresh.
			On error: none for a player. `who` nil raises the VM's "table index is nil": unlike the
			          other methods this one does not map nil to the server.
			Requires: `who` is not nil. The one caller is the server's `PlayerRemoving`.
		]]
		forget = function(who: any)
			refusals[who] = nil
			judged[who] = nil
		end,

		--[[
			Does: answers whether a digest from this peer would be decoded: the peer is refused now,
			      and its one digest has not been looked at.
			Effects: none
			On error: none
			Requires: none. Asked once per digest packet a peer sends, before any of it is read.
		]]
		wants = function(who: any?): boolean
			local key = keyOf(who)
			local known = judged[key]

			return refusals[key] ~= nil and known ~= nil and not known.digested
		end,

		--[[
			Does: takes a refused peer's per-namespace digest and, if it shows where the two differ,
			      rewrites that peer's refusal to name the namespace and returns the new reason.
			      Returns nil when the peer is not refused, has had a digest looked at before,
			      `theirs` is nil, this side has no `config.namespaces`, or no difference is found.
			Effects: marks the peer's judgment as digested before comparing, so only the first
			         digest from a peer is ever looked at, for as long as it is connected; may
			         replace the reason in `refusals` and in the judgment. Calls
			         `config.namespaces()`.
			On error: never raises on wire data. `theirs` is wire data, read through
			          `Protocol.difference`.
			Requires: `theirs` as `Batch.readDigest` decodes it, or nil when it did not decode. The
			          caller asks `wants` first so that a digest nobody needs is not decoded at all.
		]]
		digest = function(who: any?, theirs: { NamespaceDigest }?): string?
			local key = keyOf(who)
			local known = judged[key]

			if refusals[key] == nil or known == nil or known.digested then
				return nil
			end

			--[[ Marked before the comparison, so a digest that names nothing — two hashes that differ
			     with every namespace agreeing cannot happen, but a malformed one can — is still the
			     last one this peer gets to send us. ~~That was the intent and not the effect: a body
			     that did not parse never reached here, so a refused peer could send any number of
			     them and have each decoded as far as it went.~~ The transport hands that one over
			     too now, as nil. ]]
			known.digested = true

			if theirs == nil then
				return nil
			end

			local digestOf = config.namespaces

			if not digestOf then
				return nil
			end

			local where = Protocol.difference(digestOf(), theirs)

			if not where then
				return nil
			end

			local reason = `{where}. Every packet between the two would decode as something else, so `
				.. `the peer stays refused; redeploy both sides from the same declarations, and `
				.. `nw.signature() prints what this one computed.`

			refusals[key] = reason
			known.reason = reason
			return reason
		end,
	}
end

return Protocol
